#!/usr/bin/env bash
# Deploy the operators onto the AWS fleet (#7). Run on the HOST, after
# registry.sh has pushed the images (it writes the binding's images.env).
#
# CONTROL-PLANE TARGET (D2a, ADR-0047). Wherever a step previously
# assumed the fleet's EKS control member ($FLEET-mgmt), it now targets
# a resolved control plane: the shape's own control member when it has
# one (the standing behavior, byte-identical), or CONTROL_PLANE_CTX —
# an EXTERNAL control cluster's context in the caller's own kubeconfig
# (the us-west-2 shape passes the ROSA control cluster's context; the
# binding may carry it). The EKS-native control-plane steps (the
# control operator's IRSA identity, its ECR-digest kustomize overlay,
# cert-manager, the Dataplane objects) run only against the fleet's
# own EKS control member: on an external target each skips itself
# with a pointer to the OpenShift layer that owns that cluster's
# wiring (scripts/openshift/). A shape with NO control member and NO
# CONTROL_PLANE_CTX fails closed before anything runs.
#
#   scripts/aws/deploy.sh cert-manager   cert-manager on the control plane
#   scripts/aws/deploy.sh rbac           STS data-plane access on each plane:
#                                        dp-admin role, EKS access entries,
#                                        control RBAC, control assume-role
#                                        policy (the last on the EKS control
#                                        member only)
#   scripts/aws/deploy.sh operators      member operators (data planes), the
#                                        per-plane LBC, and the control
#                                        operator (the EKS control member,
#                                        from ECR), from ECR
#   scripts/aws/deploy.sh fleet-reset    destroy the fleet's whole CRD
#                                        surface (#57 order: every
#                                        EtcdCluster and Member with the
#                                        operators still live, then both
#                                        operators to 0, then the
#                                        validating webhooks, then the
#                                        trivially-complete Dataplane
#                                        finalizers, then the CRDs
#                                        waited) and sweep any residue;
#                                        requires --confirm-fleet-reset
#   scripts/aws/deploy.sh dataplanes     Dataplane objects, wait for Ready
#   scripts/aws/deploy.sh all            all of the above (except
#                                        fleet-reset), in order
#
# Fleet reset, no migration (#42, Steve 2026-11-14): nothing has been
# deployed for real, so no object is migrated, converted or patched —
# the API surface is torn down and `all` reinstalls it from this branch.
# On KIND the reset is `make clusters-down && make clusters-up` (the
# registry is recreated too, so `make images` follows): a rebuilt fleet
# has no stale CRD, which is why nothing here scripts it. On AWS the
# order matters for residue, not compatibility (#57): the quorum CRs are
# deleted while the CURRENT operators still run, so their finalizers
# retire the operator-owned NLB listener/target group, the per-quorum
# namespaces and the member PVCs; then both operators scale to 0 (a live
# reconciler would re-add what the reset strips); then the Fail-policy
# validating webhook configurations go (a webhook with no endpoints
# rejects every finalizer strip and CRD delete); then the Dataplane
# finalizers of planes that are trivially complete are stripped — a
# plane that still hosts Members or member pods is a non-trivial
# evacuation and FAILS the reset by name; then the CRDs go, waited with
# a bounded timeout. CRD deletion skips finalizers, so when the CRDs are
# already gone (the inverted order) the reset sweeps the residue itself
# and says so.
#
# Applies Kubernetes objects inside the fleet clusters and installs the
# control-plane IRSA identities: operators() runs scripts/aws/lbc.sh to
# deploy the per-plane AWS Load Balancer Controller and to create the
# control operator's NLB-lifecycle role (#35, ADR-0031). The other EKS/CFN
# calls here are read-only; no NLB, target group or listener is created by
# this script (the control operator owns those at reconcile time). Image
# references come from the binding's images.env as digests.
#
# Data-plane access is AWS-native (#18, ADR-0035). The control operator's
# mgmt IRSA role assumes the fleet's data-plane administration role
# (<fleet>-dp-admin, owned by scripts/aws/sts.sh) and reaches each plane's
# public API endpoint through an EKS access entry mapped to the
# member-operator repo's control ClusterRole. No static ServiceAccount and
# no kubeconfig Secret exists on mgmt for the AWS planes.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

usage() {
  cat >&2 <<EOF
usage: $0 all|cert-manager|rbac|operators|fleet-reset --confirm-fleet-reset|dataplanes
control plane: the shape's EKS control member (\$FLEET-$MGMT_CLUSTER), or
CONTROL_PLANE_CTX=<context> for an external control cluster (a mgmt-less
shape REQUIRES it; see the header and ADR-0047 D2a)
EOF
  exit 2
}
[ $# -ge 1 ] || usage
CMD="$1"; shift || true
# Only fleet-reset takes a further argument (the confirmation flag).
if [ "$CMD" = fleet-reset ]; then
  [ "${1:-}" = "--confirm-fleet-reset" ] || usage
else
  [ $# -eq 0 ] || usage
fi

KCFG="$AWS_STATE_DIR/kubeconfig"
DEPLOY_DIR="$ROOT/state/aws-deploy"
mkdir -p "$DEPLOY_DIR"

# --- control-plane target (D2a, ADR-0047) -----------------------------------
# CONTROL_PLANE_CTX (usually from the binding) names an EXTERNAL control
# cluster's context, resolved in the caller's own kubeconfig (the ROSA
# control cluster's context — the same file `oc login` wrote; the kind
# harness's KUBECONFIG never sees it). Without it the target is the
# shape's own EKS control member. Neither → fail closed: no step may
# silently guess where the control plane lives.
if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
  CONTROL_CTX="$CONTROL_PLANE_CTX"
  CONTROL_KCFG="${CONTROL_PLANE_KUBECONFIG:-$HOME/.kube/config}"
elif has_mgmt; then
  CONTROL_CTX="$FLEET-$MGMT_CLUSTER"
  CONTROL_KCFG="$KCFG"
else
  fail "no control-plane target: the shape has no EKS control member (AWS_CLUSTERS=${AWS_CLUSTERS[*]}) and CONTROL_PLANE_CTX is unset — pass the external control cluster's context (the us-west-2 shape passes the ROSA control cluster's, e.g. CONTROL_PLANE_CTX=\"\$ROSA_CONTEXT\"), or add the control member back to the shape"
fi

# control_is_fleet_eks — the target is the fleet's OWN EKS control
# member: the EKS-native control-plane steps (IRSA identity, the
# ECR-digest control-operator overlay, cert-manager, the Dataplane
# objects) run only then. An external target (a ROSA control cluster)
# leaves them to the OpenShift layer that owns its wiring.
control_is_fleet_eks() { [ -z "${CONTROL_PLANE_CTX:-}" ] && has_mgmt; }
# The fleet NLB lives in the dedicated, cluster-less VIP VPC and its
# private subnets (ADR-0031 D9); the control operator gets that placement
# as flags. Override NLB_VPC only for a fleet that predates the VIP VPC.
NLB_VPC="${NLB_VPC:-vip}"
NLB_NAME="$FLEET-vip"
# Resolved once per run; used to compose ARNs at deploy time (no
# account IDs or role ARNs are baked into manifests).
ACCOUNT_ID=""
# Every data plane in the fleet (dp4 is the spare for evacuation tests).
DPS=()
for c in "${AWS_CLUSTERS[@]}"; do
  if is_data_plane "$c"; then DPS+=("$c"); fi
done

# kc <member> <kubectl args...> — kubectl against one fleet cluster
kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

# kcc <kubectl args...> — kubectl against the control-plane target: the
# fleet's EKS control member (binding kubeconfig) or the external
# control cluster's context (the caller's own kubeconfig), per the
# resolution above.
kcc() { kubectl --kubeconfig "$CONTROL_KCFG" --context "$CONTROL_CTX" "$@"; }

[ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG"

load_images() {
  [ -f "$AWS_IMAGES_ENV" ] || fail "no $AWS_IMAGES_ENV — run scripts/aws/registry.sh all first"
  # shellcheck source=/dev/null
  source "$AWS_IMAGES_ENV"
  local v
  for v in IMAGE_CONTROL_OPERATOR IMAGE_MEMBER_OPERATOR; do
    [[ "${!v:-}" == *@sha256:* ]] || fail "$v is not a digest reference in $AWS_IMAGES_ENV"
  done
}

# overlay <name> <operator-dir> <image> [patch...] — render a kustomize
# overlay for the operator's default config with its manager image swapped
# to the ECR digest (checked in nowhere: the digest is run state). Optional
# JSON6902 patch files are copied in and applied to the controller-manager
# Deployment. Prints the overlay dir.
overlay() {
  local name="$1" base="$2" image="$3"; shift 3
  local dir patch
  dir="$DEPLOY_DIR/kustomize/$name"
  mkdir -p "$dir"
  cat > "$dir/kustomization.yaml" <<YAML
resources:
  - $(realpath --relative-to="$dir" "$ROOT/$base/config/default")
images:
  - name: controller
    newName: ${image%@*}
    digest: ${image#*@}
YAML
  if [ $# -gt 0 ]; then
    printf 'patches:\n' >> "$dir/kustomization.yaml"
    for patch in "$@"; do
      cp "$patch" "$dir/$(basename "$patch")"
      printf '  - path: %s\n    target:\n      kind: Deployment\n      name: controller-manager\n' \
        "$(basename "$patch")" >> "$dir/kustomization.yaml"
    done
  fi
  echo "$dir"
}

# aws_nlb_args_patch <file> — JSON6902 patch adding the aws-nlb provider
# flags (#35, ADR-0031) to the control operator. The fleet NLB lives in
# the dedicated VIP VPC and its private subnets (ADR-0031 D9), matching
# lbc.sh's assumptions; create it with `network.sh create vip`.
aws_nlb_args_patch() {
  local file="$1" vpc subnets
  vpc="$(stack_output "$(vpc_stack "$NLB_VPC")" VpcId)"
  subnets="$(stack_output "$(vpc_stack "$NLB_VPC")" PrivateSubnetIds)"
  [ -n "$vpc" ] && [ "$vpc" != None ] \
    || fail "no VpcId output from $(vpc_stack "$NLB_VPC") — run network.sh create $NLB_VPC"
  [ -n "$subnets" ] && [ "$subnets" != None ] \
    || fail "no PrivateSubnetIds output from $(vpc_stack "$NLB_VPC") — run network.sh create $NLB_VPC"
  cat > "$file" <<YAML
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-region=$AWS_REGION
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-name=$NLB_NAME
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-vpc-id=$vpc
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-subnets=$subnets
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --endpoint-port-range=${ENDPOINT_PORT_RANGE:-2379-2428}
YAML
}

# control_operator_tuning_patch <file> — JSON6902 patch for the control
# operator's throughput flags and resource posture (#43, ADR-0044; R2 of
# #36/#37/#43). The flags mirror the kind overlay
# (kustomize/control-operator/patch-manager-args.yaml);
# MAX_CONCURRENT_RECONCILES is overridable so the perf A/B can redeploy
# the operator step alone at 1 worker. Requests are raised and limits
# REMOVED so the density run reads the operator's real CPU/memory; the
# kind resources patch carries the same two operations.
control_operator_tuning_patch() {
  local file="$1"
  cat > "$file" <<YAML
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --max-concurrent-reconciles=${MAX_CONCURRENT_RECONCILES:-8}
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --dataplane-qps=50
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --dataplane-burst=100
- op: replace
  path: /spec/template/spec/containers/0/resources/requests
  value:
    cpu: 250m
    memory: 256Mi
- op: remove
  path: /spec/template/spec/containers/0/resources/limits
YAML
}

# account_id — the fleet's AWS account, resolved once per run
account_id() {
  if [ -z "$ACCOUNT_ID" ]; then
    ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
    [ -n "$ACCOUNT_ID" ] || fail "could not resolve the AWS account id"
  fi
  printf '%s' "$ACCOUNT_ID"
}

# aws_sts_args_patch <file> — JSON6902 patch adding the STS assume-role
# flag (#18, ADR-0035) to the control operator. One fleet dp-admin role
# serves every Dataplane; spec.sts.roleARN stays an optional per-plane
# override. The ARN is composed from the live account at deploy time, so
# nothing is hardcoded.
aws_sts_args_patch() {
  local file="$1" arn
  arn="arn:aws:iam::$(account_id):role/$DP_ADMIN_ROLE"
  cat > "$file" <<YAML
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-sts-role-arn=$arn
YAML
}

cert_manager() {
  if ! control_is_fleet_eks; then
    log "control-plane target $CONTROL_CTX is not the fleet's EKS control member — cert-manager there is the external control plane's own layer (on ROSA: mco-rosa-preflight checks it); skipped"
    return 0
  fi
  if kcc -n cert-manager get deployment cert-manager >/dev/null 2>&1; then
    log "cert-manager already installed"
  else
    kcc apply -f \
      "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml" >/dev/null
  fi
  for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
    kcc -n cert-manager rollout status "deployment/$d" --timeout=300s >/dev/null
  done
  log "cert-manager ${CERT_MANAGER_VERSION} ready on $CONTROL_CTX"
}

rbac() {
  # The control plane's quorum namespace holds the e2e suites'
  # EtcdClusters; per-quorum
  # namespaces on the data planes are the operator's (project.go
  # ensureNamespace creates one named after the EtcdCluster), so the
  # harness no longer pre-creates anything there.
  if control_is_fleet_eks; then
    kcc create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true

    # The mgmt IRSA role must exist before the dp-admin trust names it as
    # a principal and before the assume-role policy can attach; lbc.sh
    # also creates and annotates the control-operator ServiceAccount
    # (ADR-0031 D5). operators() repeats this idempotently so the
    # `operators` step stays self-sufficient.
    "$ROOT/scripts/aws/lbc.sh" mgmt-role
  else
    log "control-plane target $CONTROL_CTX is not the fleet's EKS control member — the quorum namespace and the control IRSA role are the external control plane's own layer's (on ROSA: mco-rosa-launch); skipped"
  fi

  # AWS-native data-plane access (#18, ADR-0035): one fleet dp-admin
  # role, one access entry per plane, the control ClusterRole/binding on
  # every plane, then the assume-role grant on the EKS control member's
  # IRSA role (an external control cluster's role carries its own grant
  # — the OpenShift layer's iam.sh).
  # decommission-static deliberately does NOT run here: it belongs after
  # the dataplanes step flips the Dataplane CRs to spec.sts, so an
  # aborted deploy never leaves the fleet with neither auth profile.
  "$ROOT/scripts/aws/sts.sh" up "${DPS[@]}"
  if control_is_fleet_eks; then
    "$ROOT/scripts/aws/sts.sh" mgmt-policy
    # Conversion is update-in-place: restart the standing operator so it
    # rebuilds its data-plane clients. A reconcile blip is acceptable.
    if kcc -n etcd-multicluster-operator get deployment \
        etcd-multicluster-operator-controller-manager >/dev/null 2>&1; then
      kcc -n etcd-multicluster-operator rollout restart \
        deployment/etcd-multicluster-operator-controller-manager >/dev/null
      # Best-effort only: if the standing Deployment is unhealthy (e.g. an
      # args patch applied over a stale image — the 2026-11-11 #18 rollout),
      # waiting here deadlocks the deploy BEFORE the operators step that
      # fixes the image. Log and continue; operators() re-apply + rollout
      # status is the authoritative gate.
      if kcc -n etcd-multicluster-operator rollout status \
          deployment/etcd-multicluster-operator-controller-manager --timeout=120s >/dev/null 2>&1; then
        log "control operator restarted for STS data-plane clients"
      else
        log "control operator restart pending (unhealthy) — the operators step redeploys it"
      fi
    else
      log "control operator not deployed yet; the operators step starts it with STS auth"
    fi
  fi
}

operators() {
  load_images
  local dp dir

  # Per-plane AWS Load Balancer Controller (#35, ADR-0031): each plane's
  # LBC reconciles TargetGroupBindings into target registrations, so it
  # must be live before any quorum declares provider aws-nlb.
  "$ROOT/scripts/aws/lbc.sh" up "${DPS[@]}"

  for dp in "${DPS[@]}"; do
    # Storage first (#13, ADR-0032): EKS Auto Mode ships no StorageClass,
    # and a member placed on this plane claims gp3. Applied in the same
    # step as the member operator because that is the step that makes a
    # plane able to host members; it is idempotent, so a re-run is safe.
    kc "$dp" apply -f "$ROOT/aws/manifests/storage-class.yaml" >/dev/null
    dir="$(overlay "member-operator-$dp" member-operator "$IMAGE_MEMBER_OPERATOR")"
    prune_legacy_operators kc "$dp"
    kc "$dp" apply -k "$dir" >/dev/null
    # Under high-density churn (110 quorums) a long-running member-operator
    # pod rotates its kubelet container log past the startup line, failing
    # fips-check.sh when deploy.sh operators re-runs unchanged. Restart only
    # when the startup line has scrolled off, keeping fips-check.sh strict.
    if ! kc "$dp" -n etcd-multicluster-member-operator logs \
        deployment/etcd-multicluster-member-operator-controller-manager \
        -c manager --tail=-1 2>/dev/null | grep -qm1 'FIPS 140-3 mode'; then
      log "member operator log on $dp rotated past startup; restarting so fips-check reads a fresh startup line"
      kc "$dp" -n etcd-multicluster-member-operator rollout restart \
        deployment/etcd-multicluster-member-operator-controller-manager >/dev/null
    fi
    kc "$dp" -n etcd-multicluster-member-operator rollout status \
      deployment/etcd-multicluster-member-operator-controller-manager --timeout=300s >/dev/null
    assert_single_operator etcd-multicluster-member-operator kc "$dp"
    # The member webhook (#41, ADR-0037) fails closed: until the freshly
    # rolled operator has patched its CA into the configuration, every
    # Member write in scope is rejected. Wait for the bundle before the
    # control operator can project a Member here (the kind deploy has the
    # same wait).
    wait_for "member webhook CA injected on $dp" 180 bash -c "
      [ -n \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp \
          get validatingwebhookconfiguration \
          etcd-multicluster-member-operator-validating-webhook-configuration \
          -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)\" ]"
    log "member operator ready on $dp"
  done

  # The control operator's IRSA role and SA annotation must exist before
  # its Deployment is applied (ADR-0031 D5). rbac() converges the same
  # role first; both calls are idempotent, and keeping this one leaves
  # the `operators` step self-sufficient. On an external control-plane
  # target this whole half is the OpenShift layer's (its control
  # operator runs from the ROSA internal registry over web identity,
  # with its own NLB pool — phase-1 part B): skip, do not fork.
  if control_is_fleet_eks; then
    "$ROOT/scripts/aws/lbc.sh" mgmt-role

    aws_nlb_args_patch "$DEPLOY_DIR/control-operator-aws-nlb-args.yaml"
    # The STS assume-role flag (#18, ADR-0035) must be on the Deployment
    # before any Dataplane moves to the sts profile: the operator fails
    # fast at startup when an sts Dataplane has no resolvable role.
    aws_sts_args_patch "$DEPLOY_DIR/control-operator-aws-sts-args.yaml"
    control_operator_tuning_patch "$DEPLOY_DIR/control-operator-tuning.yaml"
    dir="$(overlay control-operator control-operator "$IMAGE_CONTROL_OPERATOR" \
            "$DEPLOY_DIR/control-operator-aws-nlb-args.yaml" \
            "$DEPLOY_DIR/control-operator-aws-sts-args.yaml" \
            "$DEPLOY_DIR/control-operator-tuning.yaml")"
    prune_legacy_operators kcc
    kcc apply -k "$dir" >/dev/null
    # No --max-members-per-node patch: the per-node density cap is retired —
    # the control operator selects no node, ADR-0036 D13 — and the flag no
    # longer exists, so a live Deployment that still carries it from an earlier
    # deploy would crash-loop the new image on an unknown flag. That earlier
    # patch was applied outside kustomize, so re-applying the overlay does not
    # remove it: drop it explicitly (a no-op once gone).
    local density_idx
    density_idx="$(kcc -n etcd-multicluster-operator get deployment \
      etcd-multicluster-operator-controller-manager -o json \
      | jq -r '.spec.template.spec.containers[0].args | index("--max-members-per-node=0") // empty' || true)"
    if [ -n "$density_idx" ]; then
      kcc -n etcd-multicluster-operator patch deployment \
        etcd-multicluster-operator-controller-manager --type=json \
        -p="[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/args/$density_idx\"}]" >/dev/null
      log "dropped the retired --max-members-per-node=0 flag from the control operator"
    fi
    if ! kcc -n etcd-multicluster-operator logs \
        deployment/etcd-multicluster-operator-controller-manager \
        -c manager --tail=-1 2>/dev/null | grep -qm1 'FIPS 140-3 mode'; then
      log "control operator log on $CONTROL_CTX rotated past startup; restarting so fips-check reads a fresh startup line"
      kcc -n etcd-multicluster-operator rollout restart \
        deployment/etcd-multicluster-operator-controller-manager >/dev/null
    fi
    kcc -n etcd-multicluster-operator rollout status \
      deployment/etcd-multicluster-operator-controller-manager --timeout=300s >/dev/null
    # The validating webhook (ADR-0018) only serves once cert-manager has
    # injected the CA into its configuration.
    wait_for "webhook CA injected" 180 bash -c "
      [ -n \"\$(kubectl --kubeconfig '$CONTROL_KCFG' --context $CONTROL_CTX get validatingwebhookconfiguration \
          etcd-multicluster-operator-validating-webhook-configuration \
          -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)\" ]"
    assert_single_operator etcd-multicluster-operator kcc
    log "control operator ready on $CONTROL_CTX (webhook live)"
  else
    log "control-plane target $CONTROL_CTX is not the fleet's EKS control member — the control operator there is the external control plane's own layer's (on ROSA: mco-rosa-launch part B); only the member operators and plane LBCs were deployed here"
  fi

  # FIPS runtime proof (#14, ADR-0033): the same gate the kind chain runs,
  # read from each operator's own startup log rather than the manifest.
  # The control target joins only when it is the fleet's own EKS member:
  # an external control plane's operator is proven by its own layer.
  local targets=()
  for dp in "${DPS[@]}"; do
    targets+=("$FLEET-$dp:etcd-multicluster-member-operator:etcd-multicluster-member-operator-controller-manager")
  done
  if control_is_fleet_eks; then
    targets+=("$CONTROL_CTX:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager")
  fi
  KUBECONFIG="$KCFG" "$ROOT/harness/fips-check.sh" "${targets[@]}"
  log "FIPS 140-3 mode active on every operator"
}

dataplanes() {
  # Register the Dataplane objects (ADR-0027) and wait for each to report
  # Ready through its data-plane client. The shared registry carries the
  # kind kubeconfig profile; every AWS plane is then overlaid onto the
  # STS profile (#18, ADR-0035). On an external control-plane target
  # this is the OpenShift layer's verb (its Dataplane CRs live on that
  # cluster — phase-1 part B applied them from scripts/openshift/
  # deploy.sh): skip, do not fork.
  if ! control_is_fleet_eks; then
    log "control-plane target $CONTROL_CTX is not the fleet's EKS control member — the Dataplane objects there are the external control plane's own layer's (on ROSA: mco-rosa-launch part B); skipped"
    return 0
  fi
  kcc wait --for=condition=Established \
    crd/dataplanes.etcd-multicluster.managed.openshift.io --timeout=60s >/dev/null
  local dp sts_patch
  for dp in "${DPS[@]}"; do
    # The shared registry is the KIND shape (kubeconfigSecret). Apply it
    # only to create a plane that does not exist yet. On an existing,
    # sts-flipped plane, a registry change (here, #8 dropping failureDomain)
    # makes kubectl's three-way patch re-add kubeconfigSecret next to sts,
    # and the exactly-one-of webhook rejects it (observed in the #8 rollout).
    # Existing planes are converged by the merge patches below.
    if ! kcc get dataplane "$dp" >/dev/null 2>&1; then
      kcc apply -f "$ROOT/kind/manifests/dataplanes.yaml" \
        -l "harness-dataplane=$dp" >/dev/null
    fi
    # Stamp the gp3 claim template into the plane's Dataplane (#13,
    # ADR-0032). A merge patch, so the shared registry stays
    # template-free for kind and re-running is a no-op; members created
    # on this plane from now on run on PVCs, existing members keep the
    # backing they were born with (immutable for life).
    kcc patch dataplane "$dp" --type=merge \
      --patch-file "$ROOT/aws/manifests/dataplane-volume-templates.yaml" >/dev/null
    # Swap the auth profile to STS (#18, ADR-0035). A JSON merge patch:
    # an explicit null removes the shared registry's kubeconfigSecret (a
    # struct field strategic merge cannot delete) and sts replaces it in
    # one atomic update, so the exactly-one-of webhook always sees one
    # profile. Re-running is a no-op (null on an absent member), and the
    # registry is applied only to create a missing plane, so a re-run never
    # re-adds the field. The assumed role is the operator's
    # --aws-sts-role-arn, not this spec.
    sts_patch="$DEPLOY_DIR/dataplane-sts-$dp.yaml"
    sed "s/__FLEET__/$FLEET/g" \
      "$ROOT/aws/manifests/dataplane-sts-$dp.yaml.tpl" > "$sts_patch"
    kcc patch dataplane "$dp" --type=merge --patch-file "$sts_patch" >/dev/null
    wait_for "Dataplane $dp Ready" 180 bash -c "
      [ \"\$(kubectl --kubeconfig '$CONTROL_KCFG' --context $CONTROL_CTX get dataplane $dp \
          -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
  done
  log "Dataplanes ${DPS[*]} registered and Ready (STS auth, gp3 volume templates)"

  # The static identity is retired only now, with every Dataplane
  # reconciling through STS (#18, ADR-0035): running it earlier leaves an
  # aborted deploy with neither auth profile (observed 2026-11-11, when
  # the operator errored on dp-kubeconfig Secrets already removed).
  "$ROOT/scripts/aws/sts.sh" decommission-static "${DPS[@]}"
}

# scale_operators_zero (#57) — both operators' Deployments to 0 replicas
# (the control-plane target's control operator, every plane member) and
# wait for the pods to leave: the
# finalizers already did their cleanup (fleet_reset phase 1), and a live
# reconciler would re-add what the reset strips next.
scale_operators_zero() {
  local dp
  log "scaling the control operator to 0 (control plane $CONTROL_CTX)"
  kcc -n etcd-multicluster-operator scale deployment \
    etcd-multicluster-operator-controller-manager --replicas=0 >/dev/null
  wait_for "control operator pod gone on the control plane" 300 bash -c "
    [ -z \"\$(kubectl --kubeconfig '$CONTROL_KCFG' --context $CONTROL_CTX -n etcd-multicluster-operator \
        get pods -l control-plane=controller-manager -o name 2>/dev/null)\" ]"
  for dp in "${DPS[@]}"; do
    log "scaling the member operator to 0 ($dp)"
    kc "$dp" -n etcd-multicluster-member-operator scale deployment \
      etcd-multicluster-member-operator-controller-manager --replicas=0 >/dev/null
    wait_for "member operator pod gone on $dp" 300 bash -c "
      [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n etcd-multicluster-member-operator \
          get pods -l control-plane=controller-manager -o name 2>/dev/null)\" ]"
  done
}

# delete_webhook_configurations (#57) — AFTER the scale-down: both
# operators' validating webhooks fail closed, so with their endpoints
# gone every finalizer strip and CRD delete would be rejected.
delete_webhook_configurations() {
  local dp
  kcc delete validatingwebhookconfiguration \
    etcd-multicluster-operator-validating-webhook-configuration \
    --ignore-not-found >/dev/null 2>&1 || true
  for dp in "${DPS[@]}"; do
    kc "$dp" delete validatingwebhookconfiguration \
      etcd-multicluster-member-operator-validating-webhook-configuration \
      --ignore-not-found >/dev/null 2>&1 || true
  done
  log "validating webhook configurations deleted (operators at 0)"
}

# strip_dataplane_finalizers (#57) — a Dataplane whose plane hosts no
# Member object and no member pod is trivially complete: strip its
# finalizers so the CRD delete does not hang on them. Anything else is a
# non-trivial evacuation in flight and FAILS the reset by name — never
# strip a plane that still drains.
strip_dataplane_finalizers() {
  local dp members pods
  for dp in "${DPS[@]}"; do
    members="$(kc "$dp" get members -A --no-headers 2>/dev/null | grep -c . || true)"
    pods="$(kc "$dp" get pods -A -l app.kubernetes.io/name=etcd-member --no-headers 2>/dev/null | grep -c . || true)"
    if [ "${members:-0}" -gt 0 ] || [ "${pods:-0}" -gt 0 ]; then
      fail "fleet-reset: data plane $dp still hosts ${members} Member(s) and ${pods} member pod(s) — a non-trivial evacuation is in place, its Dataplane finalizers are never stripped; let the quorum deletion finish (or investigate) and re-run"
    fi
    if kcc get dataplane "$dp" >/dev/null 2>&1; then
      log "$dp: plane empty — stripping Dataplane finalizers"
      kcc patch dataplane "$dp" --type=merge \
        -p '{"metadata":{"finalizers":[]}}' >/dev/null
    else
      log "$dp: no Dataplane object"
    fi
  done
}

# delete_crds (#57) — the three CRDs, waited with a bounded timeout:
# with the webhooks gone and the trivial finalizers stripped this
# converges, and a hang must fail the reset instead of looking done.
delete_crds() {
  local crd group
  for crd in etcdclusters members dataplanes; do
    if ! kcc delete crd "${crd}.etcd-multicluster.managed.openshift.io" \
        --ignore-not-found --wait=true --timeout=600s >/dev/null 2>&1; then
      fail "fleet-reset: CRD ${crd}.etcd-multicluster.managed.openshift.io did not delete within 600s on the control plane ($CONTROL_CTX) — a finalizer holds it; investigate before re-running"
    fi
    for group in "${DPS[@]}"; do
      if ! kc "$group" delete crd "${crd}.etcd-multicluster.managed.openshift.io" \
          --ignore-not-found --wait=true --timeout=600s >/dev/null 2>&1; then
        fail "fleet-reset: CRD ${crd}.etcd-multicluster.managed.openshift.io did not delete within 600s on $group — a finalizer holds it; investigate before re-running"
      fi
    done
  done
  log "the three CRDs deleted (waited, bounded 600s each)"
}

# fleet_reset — the AWS half of the no-migration reset (#42). Gated
# behind --confirm-fleet-reset because it destroys every quorum CR on
# the fleet. Phase 1 runs while the CURRENT operators are still live:
# their finalizers are the cleanup engine (the operator-owned NLB
# listener/target group, the per-quorum namespaces on the planes, the
# member PVCs). Phase 2 (#57) stops the operators, deletes the
# Fail-policy webhooks, strips the trivially-complete Dataplane
# finalizers and deletes the CRDs waited. Phase 3 sweeps the residue
# CRD deletion would have skipped and reports it — it is a no-op when
# the earlier phases ran in order.
#
# The sweep never touches anything outside the fleet's own CRD surface:
# namespaces named after a quorum on every plane, member claims/volumes
# inside them, `available` EBS volumes tagged kubernetes.io/created-for/
# pvc/name (the CSI driver's residue), and the pool NLBs' listeners and
# target groups. Target groups are enumerated BEFORE the listener goes:
# describe-target-groups --load-balancer-arn only returns the groups a
# live listener still references.
fleet_reset() {
  local group ns dp quorum pvc pv vol lb tgs tg listener crd

  # --- what will be deleted, printed before anything moves ---------------
  log "fleet reset: enumerating the fleet's CRD surface (control plane $CONTROL_CTX)"
  local clusters="" members=""
  clusters="$(kcc get etcdclusters -A --no-headers 2>/dev/null || true)"
  for dp in "${DPS[@]}"; do
    members+="$(kc "$dp" get members -A --no-headers 2>/dev/null || true)"$'\n'
  done
  # count_lines <text> — non-empty line count; grep -c . exits 1 on zero
  # matches, which set -e (from the sourced lib) turns into the script's
  # own death on an empty fleet — count without a failing pipeline.
  count_lines() { printf '%s\n' "$1" | grep -c . || true; }
  echo "PLAN — the following will be deleted:"
  echo "  EtcdClusters (the control plane $CONTROL_CTX, every namespace — their"
  echo "  finalizers retire the"
  echo "  NLB listeners/target groups, the per-quorum namespaces and the member PVCs):"
  echo "    $(count_lines "$clusters") object(s)"
  printf '%s\n' "$clusters" | sed 's/^/    /'
  echo "  Members (data planes):"
  echo "    $(count_lines "$members") object(s)"
  echo "  Operators: both Deployments scaled to 0 (control-plane control, every"
  echo "  plane member), AFTER the quorum deletion, BEFORE anything below"
  echo "  Validating webhook configurations: both operators' (Fail-policy —"
  echo "  they must go before any finalizer strip or CRD delete)"
  echo "  Dataplane finalizers: stripped on every plane that hosts no Member"
  echo "  and no member pod; a plane that still does FAILS the reset by name"
  echo "  CRDs: etcdclusters, members, dataplanes"
  echo "    (etcd-multicluster.managed.openshift.io), waited (bounded 600s each)"
  echo "  Residue (swept only if the CRDs are already gone or the finalizers"
  echo "  left something behind): quorum namespaces, member PVCs/PVs, available"
  echo "  EBS volumes tagged kubernetes.io/created-for/pvc/name, the pool"
  echo "  NLBs ($NLB_NAME-*): listeners, target groups and the empty NLBs"

  # --- phase 1: quorum CRs first, with the operators still running --------
  if kcc get crd etcdclusters.etcd-multicluster.managed.openshift.io >/dev/null 2>&1; then
    if [ -n "$clusters" ]; then
      log "deleting every EtcdCluster while the current operators run (finalizers do the cleanup)"
      while IFS=$'\t' read -r ns quorum; do
        [ -n "$quorum" ] || continue
        kcc -n "$ns" delete etcdcluster "$quorum" --wait=false >/dev/null 2>&1 || true
      done < <(kcc get etcdclusters -A -o json 2>/dev/null \
        | jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv')
      wait_for "every EtcdCluster gone (finalizers retired NLB/namespaces/PVCs)" 900 bash -c "
        [ -z \"\$(kubectl --kubeconfig '$CONTROL_KCFG' --context $CONTROL_CTX get etcdclusters -A -o name 2>/dev/null)\" ]"
      log "every EtcdCluster is gone"
    else
      log "no EtcdClusters on the fleet"
    fi
    # Belt and braces: any Member the quorum finalizers left behind (an
    # interrupted run, an abandoned cleanup) is deleted explicitly — the
    # member operator's finalizer deletes its claims.
    for dp in "${DPS[@]}"; do
      if [ -n "$(kc "$dp" get members -A --no-headers 2>/dev/null || true)" ]; then
        log "sweeping leftover Members on $dp"
        kc "$dp" delete members -A --all --ignore-not-found >/dev/null 2>&1 || true
        wait_for "Members gone on $dp" 600 bash -c "
          [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get members -A -o name 2>/dev/null)\" ]"
      fi
    done

    # --- phase 2 (#57): operators to zero, webhooks, finalizers, CRDs ------
    # Scale-down first (a live reconciler would re-add what is stripped),
    # webhooks next (Fail-policy: no endpoints means every strip and CRD
    # delete is rejected), then the trivially-complete Dataplane
    # finalizers, then the CRDs themselves, waited.
    scale_operators_zero
    delete_webhook_configurations
    strip_dataplane_finalizers
    delete_crds
    log "operators at 0, webhooks and CRDs gone; run '$0 all' to install this branch's"
  else
    log "the etcdclusters CRD is already gone — inverted order; sweeping the residue CRD deletion skipped"
  fi

  # --- phase 3: the residue sweep (a no-op when the phases ran in order) ---
  sweep_residue
}

# sweep_residue — delete what CRD deletion (which skips finalizers)
# leaves behind, and say so. Quorum namespaces on the planes are named
# after EtcdClusters; with the CRs gone the names are recovered from the
# residue itself: member claims follow the <member>-data shape and live
# in the quorum's namespace, and the fleet NLB's target groups are named
# <quorum>-tg. Platform namespaces are never touched.
PLATFORM_NS='^(default|kube-system|kube-public|kube-node-lease|etcd-multicluster|etcd-multicluster-member-operator|etcd-multicluster-operator|cert-manager|eqo-e2e-client|eqo-multi-client|eqo-verify)$'
sweep_residue() {
  local dp ns quorum pvc pv vol lb tgs tg listener found=0

  # Quorum namespaces on every plane (member claims point at them).
  local quorum_ns=()
  for dp in "${DPS[@]}"; do
    while read -r ns; do
      [ -n "$ns" ] || continue
      printf '%s\n' "${quorum_ns[@]:-}" | grep -qx "$ns" && continue
      quorum_ns+=("$ns")
    done < <(kc "$dp" get namespaces --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null \
      | awk -v re="$PLATFORM_NS" '$0 !~ re' || true)
  done
  if [ "${#quorum_ns[@]}" -gt 0 ]; then
    found=1
    log "RESIDUE: quorum namespaces ${quorum_ns[*]} on the data planes"
    for dp in "${DPS[@]}"; do
      for ns in "${quorum_ns[@]}"; do
        kc "$dp" delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
      done
    done
    for dp in "${DPS[@]}"; do
      for ns in "${quorum_ns[@]}"; do
        wait_for "namespace $ns gone on $dp" 600 bash -c "
          ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace $ns 2>/dev/null" || true
      done
    done
  fi

  # Member claims and volumes left on the planes outside those namespaces.
  for dp in "${DPS[@]}"; do
    while read -r pvc; do
      [ -n "$pvc" ] || continue
      found=1
      log "RESIDUE: deleting PVC $pvc on $dp"
      kc "$dp" delete "$pvc" --ignore-not-found >/dev/null 2>&1 || true
    done < <(kc "$dp" get pvc -A -o name 2>/dev/null \
      | grep -E '/[A-Za-z0-9-]+-[A-Za-z0-9-]+-[ab]-data$' || true)
    # A Bound PV has a live claim somewhere outside this sweep's surface
    # (a member claim is deleted with its namespace above and its PV then
    # self-deletes — reclaimPolicy Delete); only the stragglers go.
    while read -r pv phase; do
      [ -n "$pv" ] || continue
      case "$phase" in
        Available|Released|Failed)
          found=1
          log "RESIDUE: deleting $phase PV $pv on $dp"
          kc "$dp" delete "$pv" --ignore-not-found >/dev/null 2>&1 || true
          ;;
        *) log "REPORT: PV $pv on $dp is $phase (a live claim holds it) — left in place" ;;
      esac
    done < <(kc "$dp" get pv -o custom-columns=NAME:.metadata.name,PHASE:.status.phase       --no-headers 2>/dev/null | grep . || true)
  done

  # Available EBS volumes the CSI driver created for member claims.
  while read -r vol; do
    [ -n "$vol" ] && [ "$vol" != None ] || continue
    found=1
    log "RESIDUE: deleting available EBS volume $vol (tagged kubernetes.io/created-for/pvc/name)"
    awsx ec2 delete-volume --volume-id "$vol" >/dev/null 2>&1 || true
  done < <(awsx ec2 describe-volumes \
      --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
      --query 'Volumes[?State==`available`].VolumeId' --output text 2>/dev/null \
      | tr ' \t' '\n\n' | grep . || true)

  # Every pool NLB's listeners and target groups (#36: the operator fronts
  # quorums with a pool <aws-nlb-name>-0..N, so the sweep covers $NLB_NAME-*,
  # not one named NLB). Target groups are enumerated BEFORE the listeners
  # are deleted: describe-target-groups --load-balancer-arn only returns
  # the groups a live listener references, so the reverse order would hide
  # them. A pool NLB left empty is deleted too: only the operator's delete
  # path removes an empty NLB, and with the CRs gone nothing will.
  while read -r lb; do
    [ -n "$lb" ] && [ "$lb" != None ] || continue
    tgs="$(awsx elbv2 describe-target-groups --load-balancer-arn "$lb" \
      --query 'TargetGroups[].TargetGroupArn' --output text 2>/dev/null \
      | tr ' \t' '\n\n' | grep . || true)"
    while read -r listener; do
      [ -n "$listener" ] && [ "$listener" != None ] || continue
      found=1
      log "RESIDUE: deleting the pool NLB's listener $listener"
      awsx elbv2 delete-listener --listener-arn "$listener" >/dev/null 2>&1 || true
    done < <(awsx elbv2 describe-listeners --load-balancer-arn "$lb" \
      --query 'Listeners[].ListenerArn' --output text 2>/dev/null \
      | tr ' \t' '\n\n' | grep . || true)
    while read -r tg; do
      [ -n "$tg" ] && [ "$tg" != None ] || continue
      found=1
      log "RESIDUE: deleting the pool NLB's target group $tg"
      awsx elbv2 delete-target-group --target-group-arn "$tg" >/dev/null 2>&1 || true
    done < <(printf '%s\n' "$tgs")
    found=1
    log "RESIDUE: deleting the pool NLB $lb"
    awsx elbv2 delete-load-balancer --load-balancer-arn "$lb" >/dev/null 2>&1 || true
  done < <(awsx elbv2 describe-load-balancers \
      --query "LoadBalancers[?starts_with(LoadBalancerName, '$NLB_NAME-')].LoadBalancerArn" \
      --output text 2>/dev/null | tr ' \t' '\n\n' | grep . || true)

  if [ "$found" = 0 ]; then
    log "no residue: the finalizers cleaned everything (the CRDs went last)"
  else
    log "residue swept — the order was inverted somewhere; everything named above is gone"
  fi
}

require_identity
case "$CMD" in
  all)          cert_manager; rbac; operators; dataplanes ;;
  cert-manager) cert_manager ;;
  rbac)         rbac ;;
  operators)    operators ;;
  fleet-reset)  fleet_reset ;;
  dataplanes)   dataplanes ;;
  *) usage ;;
esac

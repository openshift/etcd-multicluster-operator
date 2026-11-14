#!/usr/bin/env bash
# Deploy the operators onto the AWS fleet (#7). Run on the HOST, after
# registry.sh has pushed the images (it writes harness/state/aws-images.env).
#
#   harness/aws/deploy.sh cert-manager   cert-manager on mgmt
#   harness/aws/deploy.sh rbac           STS data-plane access on each plane:
#                                        dp-admin role, EKS access entries,
#                                        control RBAC, mgmt assume-role policy
#   harness/aws/deploy.sh operators      member operators (data planes), the
#                                        per-plane LBC, and the control
#                                        operator (mgmt), from ECR
#   harness/aws/deploy.sh backfill       patch spec.deliveredVersion onto
#                                        pre-existing harness quorums from
#                                        the ladder; REPORT foreign ones
#   harness/aws/deploy.sh dataplanes     Dataplane objects, wait for Ready
#   harness/aws/deploy.sh all            all of the above, in order
#
# Applies Kubernetes objects inside the fleet clusters and installs the
# control-plane IRSA identities: operators() runs harness/aws/lbc.sh to
# deploy the per-plane AWS Load Balancer Controller and to create the
# control operator's NLB-lifecycle role (#35, ADR-0031). The other EKS/CFN
# calls here are read-only; no NLB, target group or listener is created by
# this script (the control operator owns those at reconcile time). Image
# references come from aws-images.env as digests.
#
# Data-plane access is AWS-native (#18, ADR-0035). The control operator's
# mgmt IRSA role assumes the fleet's data-plane administration role
# (<fleet>-dp-admin, owned by harness/aws/sts.sh) and reaches each plane's
# public API endpoint through an EKS access entry mapped to the
# member-operator repo's control ClusterRole. No static ServiceAccount and
# no kubeconfig Secret exists on mgmt for the AWS planes.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 all|cert-manager|rbac|operators|backfill|dataplanes" >&2; exit 2; }
[ $# -eq 1 ] || usage
CMD="$1"

KCFG="$AWS_STATE_DIR/kubeconfig"
DEPLOY_DIR="$ROOT/harness/state/aws-deploy"
mkdir -p "$DEPLOY_DIR"
MGMT_CTX="$FLEET-mgmt"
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

[ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG"

load_images() {
  [ -f "$AWS_IMAGES_ENV" ] || fail "no $AWS_IMAGES_ENV — run harness/aws/registry.sh all first"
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
  if kc mgmt -n cert-manager get deployment cert-manager >/dev/null 2>&1; then
    log "cert-manager already installed"
  else
    kc mgmt apply -f \
      "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml" >/dev/null
  fi
  for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
    kc mgmt -n cert-manager rollout status "deployment/$d" --timeout=300s >/dev/null
  done
  log "cert-manager ${CERT_MANAGER_VERSION} ready on mgmt"
}

rbac() {
  # The mgmt namespace holds the e2e suites' EtcdClusters; per-quorum
  # namespaces on the data planes are the operator's (project.go
  # ensureNamespace creates one named after the EtcdCluster), so the
  # harness no longer pre-creates anything there.
  kc mgmt create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true

  # The mgmt IRSA role must exist before the dp-admin trust names it as
  # a principal and before the assume-role policy can attach; lbc.sh
  # also creates and annotates the control-operator ServiceAccount
  # (ADR-0031 D5). operators() repeats this idempotently so the
  # `operators` step stays self-sufficient.
  "$ROOT/harness/aws/lbc.sh" mgmt-role

  # AWS-native data-plane access (#18, ADR-0035): one fleet dp-admin
  # role, one access entry per plane, the control ClusterRole/binding on
  # every plane, then the assume-role grant on the mgmt IRSA role.
  # decommission-static deliberately does NOT run here: it belongs after
  # the dataplanes step flips the Dataplane CRs to spec.sts, so an
  # aborted deploy never leaves the fleet with neither auth profile.
  "$ROOT/harness/aws/sts.sh" up "${DPS[@]}"
  "$ROOT/harness/aws/sts.sh" mgmt-policy
  # Conversion is update-in-place: restart the standing operator so it
  # rebuilds its data-plane clients. A reconcile blip is acceptable.
  if kc mgmt -n etcd-multicluster-operator get deployment \
      etcd-multicluster-operator-controller-manager >/dev/null 2>&1; then
    kc mgmt -n etcd-multicluster-operator rollout restart \
      deployment/etcd-multicluster-operator-controller-manager >/dev/null
    # Best-effort only: if the standing Deployment is unhealthy (e.g. an
    # args patch applied over a stale image — the 2026-11-11 #18 rollout),
    # waiting here deadlocks the deploy BEFORE the operators step that
    # fixes the image. Log and continue; operators() re-apply + rollout
    # status is the authoritative gate.
    if kc mgmt -n etcd-multicluster-operator rollout status \
        deployment/etcd-multicluster-operator-controller-manager --timeout=120s >/dev/null 2>&1; then
      log "control operator restarted for STS data-plane clients"
    else
      log "control operator restart pending (unhealthy) — the operators step redeploys it"
    fi
  else
    log "control operator not deployed yet; the operators step starts it with STS auth"
  fi
}

operators() {
  load_images
  local dp dir

  # Per-plane AWS Load Balancer Controller (#35, ADR-0031): each plane's
  # LBC reconciles TargetGroupBindings into target registrations, so it
  # must be live before any quorum declares provider aws-nlb.
  "$ROOT/harness/aws/lbc.sh" up "${DPS[@]}"

  for dp in "${DPS[@]}"; do
    # Storage first (#13, ADR-0032): EKS Auto Mode ships no StorageClass,
    # and a member placed on this plane claims gp3. Applied in the same
    # step as the member operator because that is the step that makes a
    # plane able to host members; it is idempotent, so a re-run is safe.
    kc "$dp" apply -f "$ROOT/harness/aws/manifests/storage-class.yaml" >/dev/null
    dir="$(overlay "member-operator-$dp" member-operator "$IMAGE_MEMBER_OPERATOR")"
    prune_legacy_operators kc "$dp"
    kc "$dp" apply -k "$dir" >/dev/null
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
  # the `operators` step self-sufficient.
  "$ROOT/harness/aws/lbc.sh" mgmt-role

  aws_nlb_args_patch "$DEPLOY_DIR/control-operator-aws-nlb-args.yaml"
  # The STS assume-role flag (#18, ADR-0035) must be on the Deployment
  # before any Dataplane moves to the sts profile: the operator fails
  # fast at startup when an sts Dataplane has no resolvable role.
  aws_sts_args_patch "$DEPLOY_DIR/control-operator-aws-sts-args.yaml"
  dir="$(overlay control-operator control-operator "$IMAGE_CONTROL_OPERATOR" \
          "$DEPLOY_DIR/control-operator-aws-nlb-args.yaml" \
          "$DEPLOY_DIR/control-operator-aws-sts-args.yaml")"
  prune_legacy_operators kc mgmt
  kc mgmt apply -k "$dir" >/dev/null
  # No --max-members-per-node patch: the per-node density cap is retired —
  # the control operator selects no node, ADR-0036 D13 — and the flag no
  # longer exists, so a live Deployment that still carries it from an earlier
  # deploy would crash-loop the new image on an unknown flag. That earlier
  # patch was applied outside kustomize, so re-applying the overlay does not
  # remove it: drop it explicitly (a no-op once gone).
  local density_idx
  density_idx="$(kc mgmt -n etcd-multicluster-operator get deployment \
    etcd-multicluster-operator-controller-manager -o json \
    | jq -r '.spec.template.spec.containers[0].args | index("--max-members-per-node=0") // empty' || true)"
  if [ -n "$density_idx" ]; then
    kc mgmt -n etcd-multicluster-operator patch deployment \
      etcd-multicluster-operator-controller-manager --type=json \
      -p="[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/args/$density_idx\"}]" >/dev/null
    log "dropped the retired --max-members-per-node=0 flag from the control operator"
  fi
  kc mgmt -n etcd-multicluster-operator rollout status \
    deployment/etcd-multicluster-operator-controller-manager --timeout=300s >/dev/null
  # The validating webhook (ADR-0018) only serves once cert-manager has
  # injected the CA into its configuration.
  wait_for "webhook CA injected" 180 bash -c "
    [ -n \"\$(kubectl --kubeconfig '$KCFG' --context $MGMT_CTX get validatingwebhookconfiguration \
        etcd-multicluster-operator-validating-webhook-configuration \
        -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)\" ]"
  assert_single_operator etcd-multicluster-operator kc mgmt
  log "control operator ready on mgmt (webhook live)"

  # FIPS runtime proof (#14, ADR-0033): the same gate the kind chain runs,
  # read from each operator's own startup log rather than the manifest.
  local targets=()
  for dp in "${DPS[@]}"; do
    targets+=("$FLEET-$dp:etcd-multicluster-member-operator:etcd-multicluster-member-operator-controller-manager")
  done
  targets+=("$MGMT_CTX:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager")
  KUBECONFIG="$KCFG" "$ROOT/harness/fips-check.sh" "${targets[@]}"
  log "FIPS 140-3 mode active on every operator"
}

dataplanes() {
  # Register the Dataplane objects (ADR-0027) and wait for each to report
  # Ready through its data-plane client. The shared registry carries the
  # kind kubeconfig profile; every AWS plane is then overlaid onto the
  # STS profile (#18, ADR-0035).
  kc mgmt wait --for=condition=Established \
    crd/dataplanes.etcd-multicluster.managed.openshift.io --timeout=60s >/dev/null
  local dp sts_patch
  for dp in "${DPS[@]}"; do
    # The shared registry is the KIND shape (kubeconfigSecret). Apply it
    # only to create a plane that does not exist yet. On an existing,
    # sts-flipped plane, a registry change (here, #8 dropping failureDomain)
    # makes kubectl's three-way patch re-add kubeconfigSecret next to sts,
    # and the exactly-one-of webhook rejects it (observed in the #8 rollout).
    # Existing planes are converged by the merge patches below.
    if ! kc mgmt get dataplane "$dp" >/dev/null 2>&1; then
      kc mgmt apply -f "$ROOT/harness/manifests/dataplanes.yaml" \
        -l "harness-dataplane=$dp" >/dev/null
    fi
    # Stamp the gp3 claim template into the plane's Dataplane (#13,
    # ADR-0032). A merge patch, so the shared registry stays
    # template-free for kind and re-running is a no-op; members created
    # on this plane from now on run on PVCs, existing members keep the
    # backing they were born with (immutable for life).
    kc mgmt patch dataplane "$dp" --type=merge \
      --patch-file "$ROOT/harness/aws/manifests/dataplane-volume-templates.yaml" >/dev/null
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
      "$ROOT/harness/aws/manifests/dataplane-sts-$dp.yaml.tpl" > "$sts_patch"
    kc mgmt patch dataplane "$dp" --type=merge --patch-file "$sts_patch" >/dev/null
    wait_for "Dataplane $dp Ready" 180 bash -c "
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $MGMT_CTX get dataplane $dp \
          -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
  done
  log "Dataplanes ${DPS[*]} registered and Ready (STS auth, gp3 volume templates)"

  # The static identity is retired only now, with every Dataplane
  # reconciling through STS (#18, ADR-0035): running it earlier leaves an
  # aborted deploy with neither auth profile (observed 2026-11-11, when
  # the operator errored on dp-kubeconfig Secrets already removed).
  "$ROOT/harness/aws/sts.sh" decommission-static "${DPS[@]}"
}

# delivered_for <image> — the ladder's delivered version for an image
# reference, matched by digest (the pin map harness/lib.sh single-
# sources). Fails when the image is not on the ladder.
delivered_for() {
  case "$1" in
    *"$ETCD_IMAGE_V0_DIGEST") echo "$ETCD_DELIVERED_V0" ;;
    *"$ETCD_IMAGE_V1_DIGEST") echo "$ETCD_DELIVERED_V1" ;;
    *"$ETCD_IMAGE_V2_DIGEST") echo "$ETCD_DELIVERED_V2" ;;
    *"$ETCD_IMAGE_V3_DIGEST") echo "$ETCD_DELIVERED_V3" ;;
    *) return 1 ;;
  esac
}

backfill() {
  # spec.deliveredVersion is required under the #42 API (ADR-0038 D1):
  # a pre-existing EtcdCluster must declare it before any spec write —
  # the webhook skips the ordering floor when the old value is absent,
  # so the backfill patch itself is admitted. Harness-labelled quorums
  # are patched from the digest -> delivered ladder. The fleet is
  # shared (#18 steer): a FOREIGN quorum missing the field is reported
  # with the exact patch it needs and NEVER touched; so is a harness
  # quorum whose image is not on the ladder (a delivered version must
  # never be guessed — D9: the operator cannot verify a digest).
  local ns name image label delivered
  kc mgmt wait --for=condition=Established \
    crd/etcdclusters.etcd-multicluster.managed.openshift.io --timeout=60s >/dev/null
  while IFS=$'\t' read -r ns name image label; do
    [ -n "$name" ] || continue
    delivered="$(delivered_for "$image" || true)"
    if [ -z "$delivered" ]; then
      echo "REPORT: $ns/$name has no spec.deliveredVersion and its image (${image##*@}) is not on the harness ladder — set spec.deliveredVersion to the version that image actually delivers before its next spec write"
      continue
    fi
    if [ "$label" = "true" ]; then
      kc mgmt -n "$ns" patch etcdcluster "$name" --type merge \
        -p "{\"spec\":{\"deliveredVersion\":\"$delivered\"}}" >/dev/null
      log "backfilled $ns/$name: spec.deliveredVersion=$delivered (image ${image##*@})"
    else
      echo "REPORT: $ns/$name (not harness-owned) has no spec.deliveredVersion — patch it with: kubectl --context $FLEET-mgmt -n $ns patch etcdcluster $name --type merge -p '{\"spec\":{\"deliveredVersion\":\"$delivered\"}}'"
    fi
  done < <(kc mgmt get etcdclusters -A -o json 2>/dev/null \
    | jq -r '.items[]
        | select((.spec.deliveredVersion // "") == "")
        | [.metadata.namespace, .metadata.name, (.spec.image // ""),
           (.metadata.labels["harness-quorum"] // "")] | @tsv')
}

require_identity
case "$CMD" in
  all)          cert_manager; rbac; operators; backfill; dataplanes ;;
  cert-manager) cert_manager ;;
  rbac)         rbac ;;
  operators)    operators ;;
  backfill)     backfill ;;
  dataplanes)   dataplanes ;;
  *) usage ;;
esac

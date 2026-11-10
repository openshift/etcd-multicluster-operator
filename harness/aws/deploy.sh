#!/usr/bin/env bash
# Deploy the operators onto the AWS fleet (#7). Run on the HOST, after
# registry.sh has pushed the images (it writes harness/state/aws-images.env).
#
#   harness/aws/deploy.sh cert-manager   cert-manager on mgmt
#   harness/aws/deploy.sh rbac           quorum-control identity on each data
#                                        plane + its kubeconfig Secret on mgmt
#   harness/aws/deploy.sh operators      member operators (data planes), the
#                                        per-plane LBC, and the control
#                                        operator (mgmt), from ECR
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
# Data-plane credentials (interim, #7). The control operator on mgmt reaches
# each data-plane API through its PUBLIC endpoint (an EKS endpoint name
# resolves privately only inside its own VPC; the mgmt NAT address is on
# every cluster's allowlist) with a long-lived ServiceAccount token, the same
# quorum-control identity as the kind harness (harness/manifests/dp-rbac.yaml).
# The exec credential plugin (aws eks get-token) was tried first and does not
# fit today's operator: its runtime image carries no AWS CLI (Red Hat
# Hardened Images core-runtime, #14) and the only credentials on hand are the
# operator's own IAM user session, which expires within the hour. A native
# token provider replaces this ServiceAccount token.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 all|cert-manager|rbac|operators|dataplanes" >&2; exit 2; }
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
# Every data plane in the fleet (dp4 is the spare for evacuation tests).
DPS=()
for c in "${AWS_CLUSTERS[@]}"; do
  if [ -n "${DP_ZONE[$c]:-}" ]; then DPS+=("$c"); fi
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
  kc mgmt create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true
  local dp
  for dp in "${DPS[@]}"; do
    kc "$dp" create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true
    kc "$dp" apply -f "$ROOT/harness/manifests/dp-rbac.yaml" >/dev/null
    wait_for "SA token on $dp" 60 bash -c "
      [ -n \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $QUORUM_NAMESPACE \
          get secret quorum-control-token -o jsonpath='{.data.token}')\" ]"

    local token ca server kubeconfig
    token="$(kc "$dp" -n "$QUORUM_NAMESPACE" get secret quorum-control-token -o jsonpath='{.data.token}' | base64 -d)"
    # public endpoint + CA straight from EKS (read-only describe)
    server="$(awsx eks describe-cluster --name "$FLEET-$dp" --query cluster.endpoint --output text)"
    ca="$(awsx eks describe-cluster --name "$FLEET-$dp" --query cluster.certificateAuthority.data --output text)"
    [ -n "$token" ] && [ -n "$server" ] && [ -n "$ca" ] || fail "incomplete credentials for $dp"

    kubeconfig="$(mktemp)"
    cat > "$kubeconfig" <<YAML
apiVersion: v1
kind: Config
clusters:
- name: $dp
  cluster:
    server: $server
    certificate-authority-data: $ca
users:
- name: quorum-control
  user:
    token: $token
contexts:
- name: $dp
  context:
    cluster: $dp
    user: quorum-control
current-context: $dp
YAML
    kc mgmt -n "$QUORUM_NAMESPACE" create secret generic "${dp}-kubeconfig" \
      --from-file=kubeconfig="$kubeconfig" --dry-run=client -o yaml \
      | kc mgmt apply -f - >/dev/null
    rm -f "$kubeconfig"
    log "$dp: quorum-control identity + ${dp}-kubeconfig secret on mgmt ($server)"
  done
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
    log "member operator ready on $dp"
  done

  # The control operator's IRSA role and SA annotation must exist before
  # its Deployment is applied (ADR-0031 D5).
  "$ROOT/harness/aws/lbc.sh" mgmt-role

  aws_nlb_args_patch "$DEPLOY_DIR/control-operator-aws-nlb-args.yaml"
  dir="$(overlay control-operator control-operator "$IMAGE_CONTROL_OPERATOR" \
          "$DEPLOY_DIR/control-operator-aws-nlb-args.yaml")"
  prune_legacy_operators kc mgmt
  kc mgmt apply -k "$dir" >/dev/null
  # Match the kind harness overlay (harness/kustomize/control-operator):
  # uncapped member density so the multi-quorum suites can place K members
  # per plane (#5). The binary default (2) stays the production setting
  # (ADR-0009/0030). Found at the #5 AWS cue point: awsq2 placement failed
  # with "all nodes on dp1 at member density cap (2)".
  kc mgmt -n etcd-multicluster-operator patch deployment \
    etcd-multicluster-operator-controller-manager --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--max-members-per-node=0"}]' >/dev/null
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
  # Ready: its kubeconfig Secret resolves and its apiserver answers a
  # placeable node. The harness manifest names dp1..dp4.
  kc mgmt wait --for=condition=Established \
    crd/dataplanes.etcd-multicluster.managed.openshift.io --timeout=60s >/dev/null
  kc mgmt apply -f "$ROOT/harness/manifests/dataplanes.yaml" >/dev/null
  local dp
  for dp in "${DPS[@]}"; do
    # Stamp the gp3 claim template into the plane's Dataplane (#13,
    # ADR-0032). A merge patch, so the shared registry stays
    # template-free for kind and re-running is a no-op; members created
    # on this plane from now on run on PVCs, existing members keep the
    # backing they were born with (immutable for life).
    kc mgmt patch dataplane "$dp" --type=merge \
      --patch-file "$ROOT/harness/aws/manifests/dataplane-volume-templates.yaml" >/dev/null
    wait_for "Dataplane $dp Ready" 180 bash -c "
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $MGMT_CTX get dataplane $dp \
          -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
  done
  log "Dataplanes ${DPS[*]} registered and Ready (gp3 volume templates)"
}

require_identity
case "$CMD" in
  all)          cert_manager; rbac; operators; dataplanes ;;
  cert-manager) cert_manager ;;
  rbac)         rbac ;;
  operators)    operators ;;
  dataplanes)   dataplanes ;;
  *) usage ;;
esac

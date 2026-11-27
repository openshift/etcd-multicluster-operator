#!/usr/bin/env bash
# Shared library for the OpenShift layer scripts (#9). Source this from
# every scripts/openshift/*.sh script.
#
# These scripts run on the HOST, not in the devcontainer: they need the
# host's AWS CLI credentials (the AWS site binding's profile), oc
# authenticated to the ROSA cluster, kubectl with the fleet kubeconfig
# and skopeo.
#
# Binding order (#45, D2 — WHO/WHERE before WHAT SHAPE, fail closed):
#   1. scripts/lib.sh          log/fail/wait_for, the operand ladder
#   2. scripts/aws/lib.sh      the AWS site binding (profile, region,
#                              fleet) + the fleet shape + $AWS_STATE_DIR
#   3. scripts/openshift/site.env   the OpenShift site binding — the
#                              EXISTING cluster's identifiers only
#                              (gitignored; MCO_OPENSHIFT_SITE_ENV
#                              redirects; the example documents it);
#                              a binding whose ROSA_CLUSTER_ID is EMPTY
#                              declares "no existing cluster" and the
#                              fields below come from run state instead
#                              (the hydrate seam, #9 Phase 2)
#   4. scripts/openshift/params.env the OpenShift shape — object names
#                              and label keys, checked in
# Run state is keyed by the AWS binding ($AWS_STATE_DIR/rosa), so a
# second fleet or a second ROSA cluster gets its own rendered overlays,
# tokens and image refs.

# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../aws/lib.sh"

OPENSHIFT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The OpenShift site binding: the existing ROSA cluster's identifiers.
ROSA_SITE_ENV="${MCO_OPENSHIFT_SITE_ENV:-$OPENSHIFT_DIR/site.env}"
if [ ! -f "$ROSA_SITE_ENV" ]; then
  printf '[%s] FAIL: no OpenShift site binding: cp scripts/openshift/site.env.example scripts/openshift/site.env and fill it in\n' \
    "$(basename "$0")" >&2
  exit 1
fi
# shellcheck disable=SC1090,SC1091 # the binding is site-local and gitignored
source "$ROSA_SITE_ENV"

# The hydrate seam (#9 Phase 2, the ONE-PATH rule): ROSA_CLUSTER_ID
# declares which side the existing-cluster fields come from. SET — the
# binding describes a STANDING, Red Hat-managed cluster attached by
# hand (Phase 1's shape); its fields are used verbatim below. EMPTY or
# absent — there is no existing cluster, and the layers hydrate the
# CREATED cluster instead: the same seven fields (plus ROSA_CLUSTER_ID
# itself) come from RUN STATE, the record scripts/openshift/create.sh
# wrote at $AWS_STATE_DIR/rosa/cluster.env (a copy of the role record
# cluster-<role>.env; re-pointing the layers at the other role is a
# copy of that record over cluster.env). State is sourced AFTER the
# binding so it wins on any overlap. Same scripts, same skills either
# way — only the field source differs.
if [ -z "${ROSA_CLUSTER_ID:-}" ]; then
  _cluster_env="$AWS_STATE_DIR/rosa/cluster.env"
  if [ ! -f "$_cluster_env" ]; then
    printf '[%s] FAIL: the OpenShift site binding declares no existing cluster (ROSA_CLUSTER_ID empty) and no created-cluster state exists at %s — either fill ROSA_CLUSTER_ID plus the cluster fields in %s (an existing cluster), or run scripts/openshift/create.sh create <role> first\n' \
      "$(basename "$0")" "$_cluster_env" "$ROSA_SITE_ENV" >&2
    exit 1
  fi
  # shellcheck disable=SC1090,SC1091 # run state, written by create.sh
  source "$_cluster_env"
fi
unset _cluster_env

# The OpenShift shape (checked in): object names and label keys, may
# compose names from the binding's $FLEET.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$OPENSHIFT_DIR/params.env"

for _v in ROSA_CONTEXT ROSA_API ROSA_INFRA_ID ROSA_VPC ROSA_NODE_SG \
          ROSA_BASTION_EIP ROSA_OIDC_ISSUER; do
  if [ -z "${!_v:-}" ]; then
    printf '[%s] FAIL: OpenShift site binding variable %s is empty — fill in %s\n' \
      "$(basename "$0")" "$_v" "$ROSA_SITE_ENV" >&2
    exit 1
  fi
done
unset _v

# The mgmt VPC CIDR is DERIVED from the AWS fleet shape (VPC_CIDR[mgmt]
# in scripts/aws/params.env) — never a literal here: which VPC plays
# mgmt is the binding's, and the node-SG opening must follow it.
MGMT_CIDR="${VPC_CIDR[mgmt]:-}"
[ -n "$MGMT_CIDR" ] || fail "no mgmt VPC CIDR in the AWS shape (VPC_CIDR[mgmt])"

# Run state keyed by the AWS binding (#45, Task 0.2): rendered overlays,
# tokens, cordoned-node lists and the resolved ROSA-side image refs all
# live under the binding's state directory.
ROSA_STATE="$AWS_STATE_DIR/rosa"
mkdir -p "$ROSA_STATE"
# Resolved ROSA-side image refs (images.sh up writes them).
ROSA_IMAGES_ENV="$ROSA_STATE/images.env"

# Account ID for ARN composition (deploy.sh resolves the same value; the
# libs leave it to callers).
ACCOUNT_ID="${ACCOUNT_ID:-$(aws --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  sts get-caller-identity --query Account --output text 2>/dev/null || true)}"
[ -n "$ACCOUNT_ID" ] || fail "cannot resolve the AWS account ID"

# rc <args...> — oc against the ROSA cluster (explicit context).
# scripts/lib.sh exports KUBECONFIG to the KIND fleet's state file, which
# hides the ROSA context from oc; this harness talks to the fleet through
# kc() (--kubeconfig, explicit) and to ROSA through oc, so the user's own
# kubeconfig is the right one for oc.
export KUBECONFIG="${HOME}/.kube/config"
rc() { oc --context "$ROSA_CONTEXT" "$@"; }

# kc <member> <args...> — kubectl against one fleet cluster. The kubeconfig
# is the binding's (state keyed by fleet.region, #45 Task 0.2).
kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }
KCFG="$AWS_STATE_DIR/kubeconfig"
[ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG"

# rosa_images — source the resolved ROSA-side image refs.
rosa_images() {
  [ -f "$ROSA_IMAGES_ENV" ] || fail "no $ROSA_IMAGES_ENV — run scripts/openshift/images.sh up first"
  # shellcheck source=/dev/null
  source "$ROSA_IMAGES_ENV"
}

# rosa_registry — the internal registry's in-cluster service DNS name.
rosa_registry() { echo "image-registry.openshift-image-registry.svc.cluster.local:5000"; }

# rosa_role_arn — the OpenShift control role's ARN.
rosa_role_arn() { printf 'arn:aws:iam::%s:role/%s' "$ACCOUNT_ID" "$ROSA_CONTROL_ROLE"; }

# iam_role_arn / dp_admin_name — the same helpers scripts/aws/{lbc,sts}.sh
# define (not sourced here: those are verb scripts, not libraries).
iam_role_arn()  { printf 'arn:aws:iam::%s:role/%s' "$ACCOUNT_ID" "$1"; }
dp_admin_name() { echo "$DP_ADMIN_ROLE"; }

# oidc_provider_arn_rosa — the ROSA cluster's IAM OIDC provider (created by
# ROSA itself; already registered with clientIDs sts.amazonaws.com). The
# issuer URL comes from the site binding — it is a cluster identifier.
oidc_provider_arn_rosa() {
  printf 'arn:aws:iam::%s:oidc-provider/%s' "$ACCOUNT_ID" "$(oidc_issuer_host_rosa)"
}
oidc_issuer_host_rosa() { echo "$ROSA_OIDC_ISSUER"; }

# overlay_rosa <name> <operator-dir> <image> [patch...] — render a kustomize
# overlay for an operator's default config with its manager image swapped to
# the ROSA internal-registry copy, plus optional JSON6902 Deployment patches
# (mirrors scripts/aws/deploy.sh's overlay()).
overlay_rosa() {
  local name="$1" base="$2" image="$3"; shift 3
  local dir="$ROSA_STATE/kustomize/$name"
  mkdir -p "$dir"
  cat > "$dir/kustomization.yaml" <<YAML
resources:
  - $(realpath --relative-to="$dir" "$ROOT/$base/config/default")
images:
  - name: controller
    newName: ${image%:*}
    newTag: ${image##*:}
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

# ---------------------------------------------------------------------------
# Helpers shared by several layer scripts.

ensure_ns() { # ensure_ns <name> — create namespace + the layer label, idempotent
  local ns="$1"
  rc create namespace "$ns" >/dev/null 2>&1 || true
  rc label namespace "$ns" --overwrite "$OPENSHIFT_LABEL_KEY=$ROSA_PLANE" >/dev/null
}

# link_pull_secret <namespace> — create the internal-registry docker-registry
# secret in <namespace> (from the puller SA's token) and link it to the
# namespace's default SA and the operator controller SA when present.
link_pull_secret() {
  local ns="$1"
  [ -f "$ROSA_STATE/puller-token" ] || fail "no puller token — run scripts/openshift/images.sh up first"
  local token; token="$(cat "$ROSA_STATE/puller-token")"
  if ! rc -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
    rc -n "$ns" create secret docker-registry rosa-registry-pull \
      --docker-server="$(rosa_registry)" \
      --docker-username="$OPENSHIFT_PULLER_SA" --docker-password="$token" >/dev/null
  fi
  local sa
  for sa in default \
            etcd-multicluster-member-operator-controller-manager \
            etcd-multicluster-operator-controller-manager; do
    if rc -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
      rc -n "$ns" patch serviceaccount "$sa" \
        -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    fi
  done
}

# cond_true helpers — passed to wait_for BY NAME (never as `bash -c`
# strings: child shells cannot see functions, and nested jsonpath filter
# quoting breaks; the skill's known wait_for pitfall).
mgmt_cond_true() { # <resource> <name> <condition> [namespace]
  local out
  if [ -n "${4:-}" ]; then out="$(kc mgmt -n "$4" get "$1" "$2" -o json 2>/dev/null)"
  else out="$(kc mgmt get "$1" "$2" -o json 2>/dev/null)"; fi
  echo "$out" | jq -e --arg c "$3" '.status.conditions[]? | select(.type==$c and .status=="True")' >/dev/null 2>&1
}
rosa_cond_true() { # <resource> <name> <condition> [namespace]
  local out
  if [ -n "${4:-}" ]; then out="$(rc -n "$4" get "$1" "$2" -o json 2>/dev/null)"
  else out="$(rc get "$1" "$2" -o json 2>/dev/null)"; fi
  echo "$out" | jq -e --arg c "$3" '.status.conditions[]? | select(.type==$c and .status=="True")' >/dev/null 2>&1
}

# quorum_wait <mgmt|rosa> <name> <condition> <timeout>
quorum_wait() {
  local cl="$1" name="$2" cond="$3" tmo="$4"
  case "$cl" in
    mgmt) wait_for "$name $cond" "$tmo" mgmt_cond_true etcdcluster "$name" "$cond" "$QUORUM_NAMESPACE" ;;
    rosa) wait_for "$name $cond" "$tmo" rosa_cond_true etcdcluster "$name" "$cond" "$QUORUM_NAMESPACE" ;;
    *) fail "unknown cluster $cl" ;;
  esac
}

# vip_node / vip_ip — the VIP pod's node and that node's internal IP
# (the quorum's endpoint host; deploy.sh vip and the verify pilots share
# them).
vip_node() { rc -n "$QUORUM_NAMESPACE" get pod -l app="$ROSA_VIP_NAME" -o jsonpath='{.items[0].spec.nodeName}'; }
vip_ip()   { rc get node "$(vip_node)" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'; }

# wait_for predicates run as `bash -c` strings in CHILD shells, which cannot
# see this shell's functions (the known wait_for pitfall): export the
# wrappers and the variables they close over.
export ROSA_CONTEXT KCFG FLEET QUORUM_NAMESPACE
export -f rc kc

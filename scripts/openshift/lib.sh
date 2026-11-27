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
# tokens and image refs. In hydrate mode a SECOND record may stand
# beside the active one — the CONTROL record (cluster-mgmt.env, #9
# C3c): the active record defines the member side, the control record
# the cluster the fleet's control plane lives on (see the control-plane
# target block below).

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
# way — only the field source differs. The MODE is captured BEFORE the
# record is sourced (the record sets ROSA_CLUSTER_ID itself): in
# hydrate mode a SECOND record may stand beside the active one — the
# CONTROL record below (#9 C3c, the mixed fleet).
ROSA_HYDRATE=0
if [ -z "${ROSA_CLUSTER_ID:-}" ]; then
  ROSA_HYDRATE=1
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

# ---------------------------------------------------------------------------
# The control record + the control-plane target (#9 C3c, the mixed
# fleet). ONE binding, TWO clusters: the ACTIVE record above defines
# the MEMBER side (the member operator, the VIP, that cluster's network
# and images); the CONTROL record names the cluster the fleet's control
# plane lives on — part B's control operator, every Dataplane CR (the
# member plane's kubeconfigSecret one AND the EKS planes' sts ones),
# and the OIDC issuer the control role's web-identity trust pins. The
# target resolves exactly the way scripts/aws/deploy.sh resolves its
# own (D2a, ADR-0047 — a parameter, never a fork), in order:
#   1. CONTROL_PLANE_CTX — an explicit override: an external control
#      cluster's context in the caller's own kubeconfig (the same
#      parameter the EKS-side scripts take).
#   2. the shape's EKS control member (has_mgmt) — phase 1's target;
#      kcc then issues the same kubectl invocation `kc mgmt` did
#      (byte-identical commands).
#   3. the CONTROL RECORD — $ROSA_STATE/cluster-mgmt.env, the record
#      create.sh wrote for the created mgmt cluster (the mixed fleet's
#      ROSA control; its context resolves in the caller's own
#      kubeconfig, the same file create.sh's oc login wrote).
# In BINDING mode (a standing cluster) the control side IS the active
# cluster — the control fields alias the active ones and no record is
# read (phase 1, byte-identical). Nothing resolves → the control-side
# steps fail closed; no step may guess where the control plane lives.

# control_record — the control record's path (present iff create.sh
# created the fleet's mgmt cluster; a standing binding has none).
control_record() { echo "$ROSA_STATE/cluster-mgmt.env"; }

# control_field <VAR> — one field of the control record, empty when the
# record is absent. Read by sed, never sourced: the record's variable
# names are the ACTIVE record's, and sourcing it would clobber the
# member side's fields.
control_field() {
  if [ -f "$ROSA_STATE/cluster-mgmt.env" ]; then
    sed -n "s/^$1=//p" "$ROSA_STATE/cluster-mgmt.env"
  fi
}

CONTROL_CTX="" CONTROL_KCFG="" CONTROL_FROM_RECORD=0
if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
  CONTROL_CTX="$CONTROL_PLANE_CTX"
  CONTROL_KCFG="${CONTROL_PLANE_KUBECONFIG:-$HOME/.kube/config}"
elif has_mgmt; then
  CONTROL_CTX="$FLEET-$MGMT_CLUSTER"
  CONTROL_KCFG="$KCFG"
elif [ -f "$ROSA_STATE/cluster-mgmt.env" ]; then
  CONTROL_CTX="$(control_field ROSA_CONTEXT)"
  CONTROL_KCFG="${CONTROL_PLANE_KUBECONFIG:-$HOME/.kube/config}"
  CONTROL_FROM_RECORD=1
  [ -n "$CONTROL_CTX" ] \
    || fail "the control record $ROSA_STATE/cluster-mgmt.env carries no ROSA_CONTEXT — re-run scripts/openshift/create.sh create mgmt"
fi

# The control side's cluster identity: the OIDC issuer the control
# role's trust pins and the VPC the node-SG opening scopes to. Binding
# mode aliases the active (standing) cluster; hydrate mode reads the
# CONTROL record — never the active record's fields: with the pointer
# at a dp record they would stamp the member plane's issuer into the
# control role's trust (and a member plane is IAM-free — the
# portability gate's own rule).
if [ "$ROSA_HYDRATE" = 1 ]; then
  CONTROL_ISSUER="$(control_field ROSA_OIDC_ISSUER)"
  CONTROL_VPC="$(control_field ROSA_VPC)"
else
  CONTROL_ISSUER="$ROSA_OIDC_ISSUER"
  CONTROL_VPC="$ROSA_VPC"
fi

# control_target_resolved — a control-plane target stands (part A's
# Dataplane CR and the control role need one).
control_target_resolved() { [ -n "$CONTROL_CTX" ]; }

# control_is_fleet_eks — the target is the fleet's OWN EKS control
# member: the quorum namespace there is the fleet launch's
# (mco-launch-eks), not this layer's; an external target carries this
# layer's own.
control_is_fleet_eks() { [ -z "${CONTROL_PLANE_CTX:-}" ] && has_mgmt; }

# control_is_active — the resolved target IS the active cluster (the
# hydration pointer at the mgmt record): the active cluster plays
# CONTROL, not member — part A does not register a control plane under
# itself. An EKS control member or an explicit CONTROL_PLANE_CTX is
# never the active ROSA cluster, so those target the record only.
control_is_active() {
  [ "$CONTROL_FROM_RECORD" = 1 ] \
    && [ "$(control_field ROSA_CLUSTER_ID)" = "$ROSA_CLUSTER_ID" ]
}

# kcc <args...> — kubectl against the control-plane target: the fleet's
# EKS control member (the binding kubeconfig) or the external control
# cluster's context (the caller's own kubeconfig), per the resolution
# above — the ROSA-side twin of scripts/aws/deploy.sh's kcc. Phase 1
# resolves to the exact kubectl invocation `kc mgmt` issued.
kcc() { kubectl --kubeconfig "$CONTROL_KCFG" --context "$CONTROL_CTX" "$@"; }

# The control-plane VPC's CIDR — the node-SG opening's scope (which VPC
# plays control follows the binding and the records, never a literal):
# the EKS control member's VPC_CIDR entry when the shape has one
# (phase 1); on a mgmt-less shape, the created control cluster's
# machine CIDR (ROSA_MGMT_CIDR — the CIDR create.sh built its VPC from;
# params is the one definition the same way VPC_CIDR[mgmt] is the EKS
# shape's).
MGMT_CIDR="${VPC_CIDR[mgmt]:-}"
if [ -z "$MGMT_CIDR" ] && [ "$ROSA_HYDRATE" = 1 ] && [ -n "$CONTROL_VPC" ]; then
  MGMT_CIDR="$ROSA_MGMT_CIDR"
fi
[ -n "$MGMT_CIDR" ] || fail "no control-plane VPC CIDR for the node-SG opening: no VPC_CIDR[mgmt] in the AWS shape and no control record stands at $ROSA_STATE/cluster-mgmt.env — a mgmt-less shape needs the created mgmt cluster (scripts/openshift/create.sh create mgmt)"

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

# oidc_provider_arn_rosa — the CONTROL side's IAM OIDC provider (created
# by ROSA itself; already registered with clientIDs sts.amazonaws.com).
oidc_provider_arn_rosa() {
  printf 'arn:aws:iam::%s:oidc-provider/%s' "$ACCOUNT_ID" "$(oidc_issuer_host_rosa)"
}

# oidc_issuer_host_rosa — the CONTROL side's OIDC issuer (host/path):
# the standing cluster's (binding mode) or the CONTROL record's
# (hydrate mode — create.sh's mgmt record). NEVER the active member
# record's: the control role's web-identity trust belongs to the
# control plane's provider, and stamping a member plane's issuer would
# break it (the member plane is IAM-free — the portability gate's own
# rule).
oidc_issuer_host_rosa() {
  if [ -z "$CONTROL_ISSUER" ]; then
    fail "no control-side OIDC issuer: no control record stands at $(control_record) and the binding names none — the control role's trust has nothing to pin (create the mgmt cluster: scripts/openshift/create.sh create mgmt)"
  fi
  echo "$CONTROL_ISSUER"
}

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

# rosa_plane — the plane name this layer's objects carry: the standing
# cluster's plane (binding mode — ROSA_PLANE, phase 1's concept,
# untouched) or the CREATED cluster's (hydrate mode — ROSA_DP_PLANE).
# Both are dp0-rosa today and the value is load-bearing either way (see
# params.env: founding placement is name-ordered, and part A's member
# must land on the ROSA plane); the distinct constants keep the binding
# path's plane and the created clusters' independently movable.
rosa_plane() {
  if [ "$ROSA_HYDRATE" = 1 ]; then echo "$ROSA_DP_PLANE"; else echo "$ROSA_PLANE"; fi
}

ensure_ns() { # ensure_ns <name> — create namespace + the layer label, idempotent
  local ns="$1"
  rc create namespace "$ns" >/dev/null 2>&1 || true
  rc label namespace "$ns" --overwrite "$OPENSHIFT_LABEL_KEY=$(rosa_plane)" >/dev/null
}

# puller_token — the puller SA's token for the cluster rc() targets.
# images.sh caches ONE token per binding (the cluster it last ran
# against); with two records in one binding (the mixed fleet) that
# cache can name the OTHER cluster, so the token is verified against
# THIS cluster and re-minted (the same SA images.sh created, another
# 90d) when it does not authenticate there. Phase 1 (one cluster) the
# cached token verifies and is used verbatim.
puller_token() {
  [ -f "$ROSA_STATE/puller-token" ] \
    || fail "no puller token — run scripts/openshift/images.sh up first"
  local token; token="$(cat "$ROSA_STATE/puller-token")"
  if rc whoami --token="$token" >/dev/null 2>&1; then
    printf '%s\n' "$token"
  else
    log "the cached puller token does not authenticate on this cluster — minting a fresh one (one binding, two clusters: the other record's token was cached)"
    rc -n "$OPENSHIFT_IMAGE_NS" create token "$OPENSHIFT_PULLER_SA" --duration=2160h
  fi
}

# link_pull_secret <namespace> — create the internal-registry docker-registry
# secret in <namespace> (from the puller SA's token) and link it to the
# namespace's default SA and the operator controller SA when present.
# The token is only read when a secret must be created — an existing
# secret carries its own (the verify-and-mint rule above).
link_pull_secret() {
  local ns="$1" token
  if ! rc -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
    token="$(puller_token)"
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
# mgmt_cond_true reads through kcc — the CONTROL-PLANE TARGET (the
# fleet's EKS control member in phase 1, byte-identical to the old
# `kc mgmt`, or the external control cluster): the Dataplane and
# EtcdCluster conditions live there.
mgmt_cond_true() { # <resource> <name> <condition> [namespace]
  local out
  if [ -n "${4:-}" ]; then out="$(kcc -n "$4" get "$1" "$2" -o json 2>/dev/null)"
  else out="$(kcc get "$1" "$2" -o json 2>/dev/null)"; fi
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

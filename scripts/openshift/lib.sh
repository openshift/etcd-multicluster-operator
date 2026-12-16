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

# ---------------------------------------------------------------------------
# The member-side and control-side ROSA seams (#9 C3d, the mixed fleet).
# verify.sh and teardown.sh address THREE clusters, never through the
# hydration pointer's position (mco-rosa-launch Step 13 deliberately
# leaves it at the CONTROL record for the CI verbs): kcc above — the
# control-PLANE target; rmc — the MEMBER-side ROSA cluster (part A's
# member operator, the VIP, the pilot member pods); crc — the
# CONTROL-side ROSA cluster (part B's operator, its Dataplanes and
# EtcdClusters). In BINDING mode both alias the standing cluster, so rmc
# and crc issue rc's own invocations — phase 1, byte-identical.

# MEMBER_CTX / MEMBER_NODE_SG — the member side: the DP RECORD's
# (cluster-dp.env) when one stands, else the ACTIVE record's (the
# single-created-cluster shape). A lone control record has no member
# side: the part-A gate below refuses instead of aiming member-side
# steps at the control cluster.
MEMBER_CTX="$ROSA_CONTEXT"
MEMBER_NODE_SG="$ROSA_NODE_SG"
MEMBER_FROM_RECORD=0
if [ "$ROSA_HYDRATE" = 1 ] && [ -f "$ROSA_STATE/cluster-dp.env" ]; then
  MEMBER_CTX="$(sed -n 's/^ROSA_CONTEXT=//p' "$ROSA_STATE/cluster-dp.env")"
  MEMBER_NODE_SG="$(sed -n 's/^ROSA_NODE_SG=//p' "$ROSA_STATE/cluster-dp.env")"
  [ -n "$MEMBER_CTX" ] && [ -n "$MEMBER_NODE_SG" ] \
    || fail "the dp record $ROSA_STATE/cluster-dp.env lacks ROSA_CONTEXT/ROSA_NODE_SG — re-run scripts/openshift/create.sh create dp"
  MEMBER_FROM_RECORD=1
fi

# rmc <args...> — oc against the MEMBER-side cluster.
rmc() { oc --context "$MEMBER_CTX" "$@"; }

# CRC_CTX — the CONTROL-side ROSA cluster: the standing binding's
# (binding mode — rc's own target) or the CONTROL record's (hydrate
# mode). Empty when no control side stands (a dp-only hydration): part
# B's steps refuse on part_b_applies instead of guessing.
CRC_CTX="$ROSA_CONTEXT"
if [ "$ROSA_HYDRATE" = 1 ]; then
  CRC_CTX="$(control_field ROSA_CONTEXT)"
fi

# crc <args...> — oc against the CONTROL-side ROSA cluster.
crc() {
  [ -n "$CRC_CTX" ] \
    || fail "no control-side ROSA cluster: no standing binding and no control record at $(control_record) — part B needs the control side (scripts/openshift/create.sh create mgmt)"
  oc --context "$CRC_CTX" "$@"
}

# part_a_applies — part A (and the cross-plane pilot) run when a
# control-plane target stands AND a member side exists that is not the
# control itself: mco-rosa-launch's part-A gate, mirrored so the verify
# and teardown verbs skip with a line instead of aiming at the wrong
# cluster.
part_a_applies() {
  control_target_resolved || return 1
  if [ "$ROSA_HYDRATE" = 0 ]; then return 0; fi
  [ "$MEMBER_FROM_RECORD" = 1 ] && return 0
  [ "$(control_field ROSA_CLUSTER_ID)" != "$ROSA_CLUSTER_ID" ]
}

# part_b_applies — part B runs when a control side stands: the standing
# binding's or the control record's.
part_b_applies() {
  if [ "$ROSA_HYDRATE" = 0 ]; then return 0; fi
  [ -n "$CRC_CTX" ]
}

# with_member_pointer <cmd...> — run a command with the hydration
# pointer at the MEMBER record, restoring it after. The member-side
# layer verbs (deploy.sh vip) read the ACTIVE record through rc, so a
# verify that inherited the pointer at the control record (launch
# Step 13's state) re-points for them — the same per-part rule
# mco-rosa-launch's CI-verb re-runs follow. A no-op in binding mode and
# on the single-created-cluster shape (the member side IS the active
# record there).
with_member_pointer() {
  if [ "$MEMBER_FROM_RECORD" != 1 ]; then
    "$@"
    return
  fi
  local saved=""
  [ -f "$ROSA_STATE/cluster.env" ] && saved="$(cat "$ROSA_STATE/cluster.env")"
  cp "$ROSA_STATE/cluster-dp.env" "$ROSA_STATE/cluster.env"
  local st=$?
  if [ "$st" = 0 ]; then
    "$@"
    st=$?
  fi
  if [ -n "$saved" ]; then printf '%s\n' "$saved" > "$ROSA_STATE/cluster.env"; fi
  return "$st"
}

# The control-plane VPC's CIDR — the node-SG opening's scope (which VPC
# plays control follows the binding and the records, never a literal):
# the EKS control member's VPC_CIDR entry when the shape HAS one
# (phase 1); on a mgmt-less shape, the created control cluster's
# machine CIDR (ROSA_MGMT_CIDR — the CIDR create.sh built its VPC from;
# params is the one definition the same way VPC_CIDR[mgmt] is the EKS
# shape's). The EKS row is gated on has_mgmt because the mgmt-less
# shape DELIBERATELY KEEPS the VPC_CIDR[mgmt] row (numbering stability,
# params.env) — picking it up unconditionally opened the node SG to
# 10.20.0.0/16, a CIDR with no VPC behind it, while the real control
# plane stood in the ROSA mgmt VPC (found live 2026-11-28: pilot A's
# probe timed out, VIPUnreachable dial tcp ...:2379 i/o timeout).
MGMT_CIDR=""
if has_mgmt; then
  MGMT_CIDR="${VPC_CIDR[mgmt]:-}"
fi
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

# Imagestream read-backs on the ACTIVE record's cluster (images.sh verify and
# verify.sh pilot A share them, #71).
# stream_main_digest <imagestream> — the digest the stream's main tag resolved to
stream_main_digest() {
  rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$1" \
    -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}' 2>/dev/null || true
}

# stream_main_archs <imagestream> — the arches the stream's main tag lists
# for a manifest list (status...dockerImageManifests), sorted, space-
# separated; EMPTY when the cluster records no list (the digest equality
# the callers also require is then the proof: a single-arch child has a
# different digest than the index).
stream_main_archs() {
  rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$1" -o json 2>/dev/null \
    | jq -r '[.status.tags[]? | select(.tag == "main") | .items[0].dockerImageManifests[]?.architecture] | unique | join(" ")' \
    || true # lint-ok: pipefail
}

# stream_serves_both <arch list> — the list covers every OCP_ARCHES arch
stream_serves_both() {
  local a
  for a in "${OCP_ARCHES[@]}"; do
    [[ " $1 " == *" $a "* ]] || return 1
  done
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

ensure_ns() { # ensure_ns <name> [client=rc] — namespace + the layer label, idempotent
  local ns="$1" cli="${2:-rc}"
  "$cli" create namespace "$ns" >/dev/null 2>&1 || true
  "$cli" label namespace "$ns" --overwrite "$OPENSHIFT_LABEL_KEY=$(rosa_plane)" >/dev/null
}

# puller_token [client=rc] — the puller SA's token for the cluster the
# client targets. images.sh caches ONE token per binding (the cluster it
# last ran against); with two records in one binding (the mixed fleet)
# that cache can name the OTHER cluster, so the token is verified
# against THAT cluster and re-minted (the same SA images.sh created,
# another 90d) when it does not authenticate there. Phase 1 (one
# cluster) the cached token verifies and is used verbatim. verify and
# teardown pass rmc so the member side's secrets verify against the
# MEMBER cluster whatever the pointer says.
puller_token() { # [client=rc]
  local cli="${1:-rc}"
  [ -f "$ROSA_STATE/puller-token" ] \
    || fail "no puller token — run scripts/openshift/images.sh up first"
  local token; token="$(cat "$ROSA_STATE/puller-token")"
  if "$cli" whoami --token="$token" >/dev/null 2>&1; then
    printf '%s\n' "$token"
  else
    log "the cached puller token does not authenticate on this cluster — minting a fresh one (one binding, two clusters: the other record's token was cached)"
    "$cli" -n "$OPENSHIFT_IMAGE_NS" create token "$OPENSHIFT_PULLER_SA" --duration=2160h
  fi
}

# link_pull_secret <namespace> [client=rc] — create the internal-registry
# docker-registry secret in <namespace> (from the puller SA's token) and
# link it to the namespace's default SA and the operator controller SA
# when present. The client defaults to rc (the ACTIVE record — the
# launch verbs run with the pointer at the member record); verify passes
# rmc for the member-side namespaces. The token is only read when a
# secret must be created — an existing secret carries its own (the
# verify-and-mint rule above).
link_pull_secret() {
  local ns="$1" cli="${2:-rc}" token
  if ! "$cli" -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
    token="$(puller_token "$cli")"
    "$cli" -n "$ns" create secret docker-registry rosa-registry-pull \
      --docker-server="$(rosa_registry)" \
      --docker-username="$OPENSHIFT_PULLER_SA" --docker-password="$token" >/dev/null
  fi
  local sa
  for sa in default \
            etcd-multicluster-member-operator-controller-manager \
            etcd-multicluster-operator-controller-manager; do
    if "$cli" -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
      "$cli" -n "$ns" patch serviceaccount "$sa" \
        -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    fi
  done
}

# cond_true helpers — passed to wait_for BY NAME (never as `bash -c`
# strings: child shells cannot see functions, and nested jsonpath filter
# quoting breaks; the skill's known wait_for pitfall).
# mgmt_cond_true reads through kcc — the CONTROL-PLANE TARGET (the
# fleet's EKS control member in phase 1, byte-identical to the old
# `kc mgmt`, or the external control cluster): part A's and the
# cross-plane pilot's Dataplane and EtcdCluster conditions live there.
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
# crc_cond_true — the CONTROL-SIDE ROSA cluster's conditions (part B's
# Dataplanes and EtcdClusters): rc's target in binding mode (phase 1,
# byte-identical to rosa_cond_true's invocation), the CONTROL record's
# in the mixed fleet — never the hydration pointer's.
crc_cond_true() { # <resource> <name> <condition> [namespace]
  local out
  if [ -n "${4:-}" ]; then out="$(crc -n "$4" get "$1" "$2" -o json 2>/dev/null)"
  else out="$(crc get "$1" "$2" -o json 2>/dev/null)"; fi
  echo "$out" | jq -e --arg c "$3" '.status.conditions[]? | select(.type==$c and .status=="True")' >/dev/null 2>&1
}

# quorum_wait <mgmt|rosa> <name> <condition> <timeout> — mgmt reads the
# CONTROL-PLANE TARGET (kcc), rosa the CONTROL-SIDE ROSA cluster (crc):
# where each part's reconciler runs, not where the pointer sits.
quorum_wait() {
  local cl="$1" name="$2" cond="$3" tmo="$4"
  case "$cl" in
    mgmt) wait_for "$name $cond" "$tmo" mgmt_cond_true etcdcluster "$name" "$cond" "$QUORUM_NAMESPACE" ;;
    rosa) wait_for "$name $cond" "$tmo" crc_cond_true etcdcluster "$name" "$cond" "$QUORUM_NAMESPACE" ;;
    *) fail "unknown cluster $cl" ;;
  esac
}

# vip_node / vip_ip — the VIP pod's node and that node's internal IP
# (the quorum's endpoint host; deploy.sh vip and the verify pilots share
# them). The VIP is the MEMBER side's object, so they read through rmc
# — never rc, whose target follows the hydration pointer (launch
# Step 13 leaves it at the control record).
vip_node() { rmc -n "$QUORUM_NAMESPACE" get pod -l app="$ROSA_VIP_NAME" -o jsonpath='{.items[0].spec.nodeName}'; }
vip_ip()   { rmc get node "$(vip_node)" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'; }

# wait_for predicates run as `bash -c` strings in CHILD shells, which cannot
# see this shell's functions (the known wait_for pitfall): export the
# wrappers and the variables they close over.
export ROSA_CONTEXT KCFG FLEET QUORUM_NAMESPACE MEMBER_CTX CRC_CTX CONTROL_CTX CONTROL_KCFG
export -f rc kc rmc kcc crc

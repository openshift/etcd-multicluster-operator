#!/usr/bin/env bash
# Shared library for the etcd-multicluster-operator harness (ADR-0013).
# Source this from every scripts/**/*.sh script, the suite libs under
# harness/ (e2e, aws/e2e) and harness/fips-check.sh.

# Safety net for callers that forget, not the enforcement mechanism:
# sourcing this turns pipefail (and friends) on for the caller's shell.
# The guarantee that a failing suite cannot report green is the
# meta-test plus the pipeline lint, not this line (#1).
set -euo pipefail

CLUSTERS=(mgmt dp1 dp2 dp3 dp4)
DATA_PLANES=(dp1 dp2 dp3 dp4)
KIND_NETWORK="kind"
KIND_NODE_SUFFIX="-control-plane"

REGISTRY_NAME="kind-registry"
REGISTRY_PUSH_HOST="localhost:5001"     # build/push path (service-side loopback)
REGISTRY_PULL_HOST="kind-registry:5000" # image-reference path (node-side name)

# registry_api — the registry's HTTP API as seen from INSIDE the
# devcontainer, where the suites and skopeo run (#42). The published host
# loopback (REGISTRY_PUSH_HOST) does not route there: `podman push` works
# from the container only because it goes through the host podman socket.
# Direct HTTP (skopeo copy/inspect, curl) must reach the registry the way
# the nodes do — over the kind network, where the registry listens on
# 5000 (5001 is the host-side published port only).
registry_api() {
  podman inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME"
}

QUORUM_NAME="cluster1"
QUORUM_NAMESPACE="${QUORUM_NAMESPACE:-etcd-multicluster}"  # operators + kubeconfig secrets on mgmt; overridable for a second hub (#54 W2)

# Operand image ladder (#16, re-based by #42 / ADR-0038; #44, ADR-0042):
# members run the OKD build of OpenShift's etcd, quay.io/openshift/
# origin-etcd, directly — digest-pinned. The operator MEASURES the etcd
# line by executing the image (the canary preflight and the pod-start
# stamp, ADR-0042); nothing declares it any more — spec.etcdVersion is
# retired. This map is the measurement truth the suites assert against
# (Member.status.etcdVersion, memberStatuses[*].serverVersion,
# status.measuredImage); the tag -> digest and tag -> delivered maps
# below remain the harness's operational control. Every rung's etcd
# version below was MEASURED with `etcd --version` inside the pinned
# image on 2026-11-14 (#42; the 5.0 rung's stale 3.6.13 declaration is
# corrected here):
#   4.20 -> etcd 3.5.26   4.22 -> etcd 3.6.5
#   5.0  -> etcd 3.6.16   5.1  -> etcd 3.6.16 (same operand)
# The ladder STOPS at 5.1 / etcd 3.6.16 (#27): 3.7.0 is too new for
# this project (it does not track the leading edge), and an in-place
# roll onto it panics on any member whose WAL crosses a version line
# while downgrades are denied at admission (ADR-0018/0025) — a quorum
# at the top rung has no rung left. Updates past 3.6.16 become
# replace-based so no member ever carries WAL across a version line.
# Do not add a higher rung.
# 4.20 (etcd 3.5.26) is the BOTTOM rung (#42, ADR-0038): it crosses the
# 3.5 -> 3.6 WAL line one minor lower, so the etcd-dimension
# classification rule is witnessed live on real images. 5.0 and 5.1 run
# the SAME etcd (3.6.16), so the V2 -> V3 rung moves the delivered
# dimension only.
ETCD_IMAGE_REPO="quay.io/openshift/origin-etcd"
ETCD_IMAGE_V0_DIGEST="sha256:3ecd805fb196c13db09f4c203101449bf632683ca037c8a293705eaedc150415" # tag 4.20, etcd 3.5.26 (measured 2026-11-14)
ETCD_IMAGE_V1_DIGEST="sha256:8e2ec5973ea5bec500b2652e69eeb3a6a94fe6fd2ef4ac9aadcacf562e887722" # tag 4.22, etcd 3.6.5 (measured 2026-11-14)
# tag 5.0 was repointed upstream on 2026-11-09: the previous digest
# (sha256:b8958953…) now 404s from quay and must not be pinned. 4.22 and
# 5.1 are unchanged.
ETCD_IMAGE_V2_DIGEST="sha256:330bdb7c6abfc7d9a06bf1f198ccffa7cb54e809f5b4fe095c7e66c66502e915" # tag 5.0, etcd 3.6.16 (measured 2026-11-14; the digest runs 3.6.16, not the 3.6.13 once declared — corrected by #42)
ETCD_IMAGE_V3_DIGEST="sha256:3cd40ceb6e0fada9ffafa7a254de5b09f2f8a284e012abea390fdf3d2171c016" # tag 5.1, etcd 3.6.16 (re-pinned 2026-12-04: upstream re-pointed the tag and removed 6209448d…, the same drift 5.0/5.1 hit on 2026-11-09 and 2026-11-26; new digest proven live to run etcd 3.6.16, RH go1.26.10 strictfips, amd64 — no ladder-semantics change; top rung, #27)
ETCD_IMAGE_V0="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V0_DIGEST"
ETCD_IMAGE_V1="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V1_DIGEST"
ETCD_IMAGE_V2="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V2_DIGEST"
ETCD_IMAGE_V3="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V3_DIGEST"
ETCD_VERSION_V0="3.5.26"  # origin-etcd:4.20 (measured 2026-11-14)
ETCD_VERSION_V1="3.6.5"   # origin-etcd:4.22 (measured 2026-11-14)
ETCD_VERSION_V2="3.6.16"  # origin-etcd:5.0  (measured 2026-11-14; was declared 3.6.13 — corrected by #42)
ETCD_VERSION_V3="3.6.16"  # origin-etcd:5.1  (measured 2026-11-14)
# Delivered rungs (#42, ADR-0038 D1; #44, ADR-0042 M6): the OpenShift/
# container version spec.deliveredVersion declares per image rung. The
# delivered dimension is admission-ordering only — it never triggers
# replacement (the measured etcd line does) — and the operator still
# validates shape and ordering only: it cannot verify a digest against a
# declaration, so this map remains the operational control.
ETCD_DELIVERED_V0="4.20.0" # origin-etcd:4.20 (measured 2026-11-14)
ETCD_DELIVERED_V1="4.22.0" # origin-etcd:4.22 (measured 2026-11-14)
ETCD_DELIVERED_V2="5.0.0"  # origin-etcd:5.0  (measured 2026-11-14)
ETCD_DELIVERED_V3="5.1.0"  # origin-etcd:5.1  (measured 2026-11-14)
# Synthetic patch rung (ADR-0038 ND7): no same-minor image pair exists
# upstream (4.22 and 4.22.0 are the same digest, likewise 5.0/5.1), so a
# live patch-level move is declared on a RESPIN reference — the same
# digest under a second repository name, published by
# `scripts/kind/registry.sh respin` (kind) and `scripts/aws/registry.sh
# respin` (ECR, where ETCD_RESPIN_REPO is re-pointed by the aws libs).
ETCD_DELIVERED_PATCH="4.20.19" # synthetic, declared on the 4.20 respin image
ETCD_RESPIN_REPO="$REGISTRY_PULL_HOST/etcd-operand-respin"
ETCD_IMAGE_V0_RESPIN="$ETCD_RESPIN_REPO@$ETCD_IMAGE_V0_DIGEST" # etcd 3.5.26, same digest as V0 (measured 2026-11-14)
ETCD_IMAGE_V1_RESPIN="$ETCD_RESPIN_REPO@$ETCD_IMAGE_V1_DIGEST" # etcd 3.6.5,  same digest as V1 (measured 2026-11-14)
CERT_MANAGER_VERSION="v1.21.3"

# VIP (ADR-0022/0030): ONE shared L4 endpoint fronting every quorum —
# the kind stand-in for an internal NLB with ip targets. The harness
# declares no port anywhere (#36, ADR-0043): the control operator picks
# each quorum's listener port from its --endpoint-port-range (22379-22428
# on kind, patch-manager-args.yaml; the kind node's own kubelet etcd owns
# 2379/2380, ADR-0016; production profiles use 2379-2428) and publishes
# it in status.endpoint, which the VIP (vip.sh), the consumer render and
# every suite read back. These two bounds mirror that flag for assertions.
VIP_PORT_FIRST=22379
VIP_PORT_LAST=22428

# The shared VIP's fleet-level object names (ADR-0030): ONE deployment
# and ConfigMap serve every quorum, one listener section per quorum.
VIP_NAME="etcd-vip"
VIP_CONFIGMAP="etcd-vip-haproxy"
VIP_NAMESPACE="${VIP_NAMESPACE:-$QUORUM_NAMESPACE}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$ROOT/e2e-artifacts}"
VIP_STATE="$ROOT/state/vip-configmap.yaml" # last applied VIP config
VIP_WATCH_PIDFILE="$ROOT/state/vip-watch.pid"
VIP_WATCH_LOG="$ROOT/state/vip-watch.log"

# Kubeconfig state lives in the workspace so it survives devcontainer
# recreation; the Makefile exports the same path.
export KUBECONFIG="${KUBECONFIG:-$ROOT/state/kubeconfig}"
mkdir -p "$(dirname "$KUBECONFIG")"

# log writes to stderr: any function whose stdout is captured (fleet_ns and
# quorum_ns below, resolve-by-command helpers) must not emit progress text into
# its value, or "$(quorum_ns)" yields "ready: … ns" instead of the namespace.
# Assertion output (PASS/FAIL) is printed by assert/rejected and stays on stdout.
log()  { printf '[%s] %s\n' "$(basename "$0")" "$*" >&2; }
fail() { printf '[%s] FAIL: %s\n' "$(basename "$0")" "$*" >&2; exit 1; }

# Pre-rename object names (#7). A cluster deployed before the namespace
# rename keeps a second, fully working operator under these names: leader
# election cannot stop it (the lease is namespaced) and its failurePolicy:
# Fail webhook rejects every EtcdCluster once its Service is gone. Both
# deploy scripts prune them; assert_single_operator then proves it.
LEGACY_OPERATOR_PATTERN='/(quorum-control-operator-|quorum-member-operator-)'

# prune_legacy_operators <kubectl...> — delete pre-rename operator
# namespaces and cluster-scoped objects; a no-op on a clean cluster.
prune_legacy_operators() {
  local objs
  objs="$("$@" get namespaces,validatingwebhookconfigurations,mutatingwebhookconfigurations,clusterroles,clusterrolebindings \
    -o name 2>/dev/null | grep -E "$LEGACY_OPERATOR_PATTERN" || true)"
  [ -z "$objs" ] && return 0
  log "pruning $(echo "$objs" | wc -l) pre-rename operator object(s)"
  # shellcheck disable=SC2086 # one object name per word
  "$@" delete $objs --ignore-not-found --wait=false >/dev/null
}

# assert_single_operator <name> <kubectl...> — exactly one Deployment of
# the named operator may run on a cluster. Two reconcilers on one
# EtcdCluster split its records across two logs and fight over status.
assert_single_operator() {
  local name="$1"; shift
  local found
  found="$("$@" get deployments -A --no-headers \
    -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null \
    | awk -v n="$name" '$2 ~ (n "-controller-manager$") || $2 ~ /^quorum-(control|member)-operator-controller-manager$/' || true)"
  [ "$(printf '%s\n' "$found" | grep -c .)" -eq 1 ] \
    || fail "expected exactly one $name Deployment, found: $(printf '%s' "$found" | tr '\n' ';')"
}

# node_ip <cluster> — the cluster's control-plane node IP on the kind network
node_ip() {
  podman inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
    "${1}${KIND_NODE_SUFFIX}"
}

# kctx <cluster> — kubectl context name for a kind cluster
kctx() { echo "kind-$1"; }

# vip_host — the VIP's address: the mgmt node IP, where the hostNetwork
# VIP pod binds
vip_host() { node_ip mgmt; }

# quorum_endpoint <namespace> <name> [timeout-seconds] — the quorum's
# published client URL (status.endpoint), the only place its port is read
# (#36). The operator publishes it in the pass that first reconciles the
# object, so this waits (default QUORUM_ENDPOINT_TIMEOUT=180s). It prints
# the URL, or reports on stderr and returns 1 on timeout: call it in a
# plain assignment (ep="$(quorum_endpoint ...)") so set -e carries the
# failure.
quorum_endpoint() {
  local ns="$1" name="$2" timeout="${3:-${QUORUM_ENDPOINT_TIMEOUT:-180}}" ep deadline
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    ep="$(kubectl --context "$(kctx mgmt)" -n "$ns" get etcdcluster "$name" \
      -o jsonpath='{.status.endpoint}' 2>/dev/null || true)"
    if [ -n "$ep" ]; then printf '%s\n' "$ep"; return 0; fi
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 2
  done
  printf '[%s] FAIL: %s/%s published no status.endpoint within %ss\n' \
    "$(basename "$0")" "$ns" "$name" "$timeout" >&2
  return 1
}

# url_host <url> / url_port <url> — the host and port of a published
# status.endpoint (https://<host>:<port>).
url_host() { local u="${1#*://}"; echo "${u%:*}"; }
url_port() { echo "${1##*:}"; }

# port_in_range <port> — is the port inside the kind operator's
# --endpoint-port-range (VIP_PORT_FIRST-VIP_PORT_LAST)?
port_in_range() { [ "$1" -ge "$VIP_PORT_FIRST" ] && [ "$1" -le "$VIP_PORT_LAST" ]; }

# live_quorum_ports — the status.endpoint port of every live quorum on the
# mgmt cluster, one per line (a quorum that has not published one yet is
# absent).
live_quorum_ports() {
  kubectl --context "$(kctx mgmt)" get etcdclusters -A -o json \
    | jq -r '.items[] | select((.metadata.deletionTimestamp // null) == null)
             | (.status.endpoint // "") | select(. != "") | sub("^.*:"; "")'
}

# endpoint_port_ok <namespace> <name> — the quorum's published port lies
# in the operator's range AND no other live quorum holds it (the
# allocator's invariant, which replaces the old index formula).
endpoint_port_ok() {
  local port
  port="$(url_port "$(quorum_endpoint "$1" "$2" 30)")"
  port_in_range "$port" || return 1
  [ "$(live_quorum_ports | grep -cx "$port" || true)" = 1 ]
}

# vip_watch_stop — stop the VIP retarget watch loop if it is running
# (pidfile plus /proc cmdline guard against stale or reused pids)
vip_watch_stop() {
  [ -f "$VIP_WATCH_PIDFILE" ] || return 0
  local pid
  pid="$(cat "$VIP_WATCH_PIDFILE" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null \
     && grep -q "vip.sh" "/proc/$pid/cmdline" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    log "VIP watch loop stopped (pid $pid)"
  fi
  rm -f "$VIP_WATCH_PIDFILE"
}

# wait_for <description> <timeout-seconds> <command...>
# Re-runs the command until it exits 0; fails the script on timeout.
wait_for() {
  local desc="$1" timeout="$2"; shift 2
  local deadline=$(( $(date +%s) + timeout ))
  until "$@" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "timed out after ${timeout}s waiting for: $desc"
    fi
    sleep 2
  done
  log "ready: $desc"
}

# Member data root on the nodes: derived from the member API's
# DefaultDataRoot so the default has a single definition (#7).
MEMBER_DATA_ROOT="$(sed -n 's/^const DefaultDataRoot = "\(.*\)"$/\1/p' \
  "$ROOT/member-operator/api/v1alpha1/member_types.go" 2>/dev/null || true)"

# clean_member_data <quorum> — remove hostPath member data from every dp
# node. <quorum> is the quorum's fleet identity (its plane namespace, #54),
# which keys the data root. No operator deletes hostPath data when a Member
# goes: the deletion cleaner pod was retired (ADR-0050, #4), and the next
# member pod at that path wipes stale data at start (wipe-stale-data). This
# is the harness backstop for a clean slate, so a dev node does not keep a
# deleted quorum's data. Run after the quorum is deleted.
clean_member_data() {
  local quorum="$1"
  # An empty quorum would wipe the whole member data root on every node.
  [ -n "$quorum" ] || fail "clean_member_data: no quorum given"
  [ -n "$MEMBER_DATA_ROOT" ] || fail "cannot derive the member data root from member-operator/api (DefaultDataRoot)"
  for c in "${DATA_PLANES[@]}"; do
    podman exec "${c}${KIND_NODE_SUFFIX}" rm -rf "$MEMBER_DATA_ROOT/$quorum" 2>/dev/null || true
  done
  log "member data dirs removed for $quorum"
}

# dump_artifacts — collect cluster state for debugging a failed suite
dump_artifacts() {
  mkdir -p "$ARTIFACTS_DIR"
  for c in "${CLUSTERS[@]}"; do
    local ctx; ctx="$(kctx "$c")"
    { echo "### cluster $c ###"
      kubectl --context "$ctx" get pods -A -o wide 2>&1
      kubectl --context "$ctx" get members -A 2>&1
      kubectl --context "$ctx" get etcdclusters -A 2>&1
    } > "$ARTIFACTS_DIR/$c.txt" 2>&1
  done
  log "artifacts written to $ARTIFACTS_DIR"
}

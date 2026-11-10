#!/usr/bin/env bash
# Shared library for the etcd-multicluster-operator harness (ADR-0013).
# Source this from every harness/*.sh and harness/e2e/*.sh script.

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

QUORUM_NAME="cluster1"
QUORUM_NAMESPACE="etcd-multicluster"        # operators + kubeconfig secrets on mgmt

# Operand image ladder (#16): members run the OKD build of OpenShift's
# etcd, quay.io/openshift/origin-etcd, directly — digest-pinned. The
# tag -> digest and tag -> etcd version map lives HERE and nowhere else
# (the operand submodule is gone; this is the single source). The
# rungs, all verified 2026-11-08:
#   4.22 -> etcd 3.6.5   5.0 -> etcd 3.6.13   5.1 -> etcd 3.6.16
# The ladder STOPS at 5.1 / etcd 3.6.16 (#27): 3.7.0 is too new for
# this project (it does not track the leading edge), and an in-place
# roll onto it panics on any member whose WAL crosses a version line
# while downgrades are denied at admission (ADR-0018/0025) — a quorum
# at the top rung has no rung left. Updates past 3.6.16 become
# replace-based so no member ever carries WAL across a version line.
# Do not add a higher rung.
ETCD_IMAGE_REPO="quay.io/openshift/origin-etcd"
ETCD_IMAGE_V1_DIGEST="sha256:8e2ec5973ea5bec500b2652e69eeb3a6a94fe6fd2ef4ac9aadcacf562e887722" # tag 4.22
# tag 5.0 was repointed upstream on 2026-11-09: the previous digest
# (sha256:b8958953…) now 404s from quay and must not be pinned. 4.22 and
# 5.1 are unchanged.
# KNOWN BAD, deferred to #33: this digest runs etcd 3.6.16 (`etcd
# --version`), not ETCD_VERSION_V2 below. The upgrade suites that use it
# (update.sh, consumer act A) are out of the make e2e chain until #33
# finds a real middle rung or reshapes the ladder.
ETCD_IMAGE_V2_DIGEST="sha256:330bdb7c6abfc7d9a06bf1f198ccffa7cb54e809f5b4fe095c7e66c66502e915" # tag 5.0
ETCD_IMAGE_V3_DIGEST="sha256:b525b63b604620a2b6c851917f220c12d3dfe46f35fe8d98ed86e89d2abbf8e5" # tag 5.1 (top, #27)
ETCD_IMAGE_V1="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V1_DIGEST"
ETCD_IMAGE_V2="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V2_DIGEST"
ETCD_IMAGE_V3="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V3_DIGEST"
ETCD_VERSION_V1="3.6.5"   # origin-etcd:4.22
ETCD_VERSION_V2="3.6.13"  # origin-etcd:5.0
ETCD_VERSION_V3="3.6.16"  # origin-etcd:5.1
CERT_MANAGER_VERSION="v1.21.3"

# VIP (ADR-0022/0030): ONE shared L4 endpoint fronting every quorum —
# the kind stand-in for an internal NLB with ip targets. Each quorum
# declares its own listener port in spec.endpoint.port; the first keeps
# the base port and later quorums step by 2. 22379, not 2379, because
# the kind node's own kubelet etcd owns 2379/2380 (ADR-0016);
# production profiles use 2379.
VIP_BASE_PORT=22379

# The shared VIP's fleet-level object names (ADR-0030): ONE deployment
# and ConfigMap serve every quorum, one listener section per quorum.
VIP_NAME="etcd-vip"
VIP_CONFIGMAP="etcd-vip-haproxy"
VIP_NAMESPACE="${VIP_NAMESPACE:-$QUORUM_NAMESPACE}"

# quorum_endpoint_port <index> — the VIP port a quorum declares:
# VIP_BASE_PORT + 2*index (index 0 keeps the base port).
quorum_endpoint_port() { echo $(( VIP_BASE_PORT + 2 * ${1:-0} )); }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$ROOT/e2e-artifacts}"
VIP_STATE="$ROOT/harness/state/vip-configmap.yaml" # last applied VIP config
VIP_WATCH_PIDFILE="$ROOT/harness/state/vip-watch.pid"
VIP_WATCH_LOG="$ROOT/harness/state/vip-watch.log"

# Kubeconfig state lives in the workspace so it survives devcontainer
# recreation; the Makefile exports the same path.
export KUBECONFIG="${KUBECONFIG:-$ROOT/harness/state/kubeconfig}"
mkdir -p "$(dirname "$KUBECONFIG")"

log()  { printf '[%s] %s\n' "$(basename "$0")" "$*"; }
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

# vip_url [port] — a quorum's stable client URL (status.endpoint). The
# default port is the first quorum's (VIP_BASE_PORT); every quorum has
# its own listener on the shared VIP (ADR-0030).
vip_url() { echo "https://$(vip_host):${1:-$VIP_BASE_PORT}"; }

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
# node. The member operator wipes a member's data when its Member is
# deleted (#7); this is the harness backstop for a clean slate (stale data
# poisons re-creation: etcd refuses to downgrade onto newer-format data)
# and covers a deletion that left data behind. Run after the quorum is
# deleted.
clean_member_data() {
  local quorum="$1"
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

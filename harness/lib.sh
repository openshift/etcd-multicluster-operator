#!/usr/bin/env bash
# Shared library for the etcd-quorum-operator harness (ADR-0013).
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

QUORUM_NAME="quorum1"
QUORUM_NAMESPACE="quorum-system"        # operators + kubeconfig secrets on mgmt
ETCD_IMAGE_V1="v3.5.35"
ETCD_IMAGE_V2="v3.6.16"
# The image ladder stops at V2. An in-place roll onto 3.7.0 panics on
# any member whose WAL crosses a version line (v1-era entries fail to
# unmarshal under 3.7.0), and downgrades are denied at admission
# (ADR-0018) — a quorum at V2 has no rung left. Updates become
# replace-based, so no member ever carries WAL across a version line:
# #27. Until that lands, the consumer suite skips its rolling-update
# act when the quorum is already at V2.
CERT_MANAGER_VERSION="v1.21.3"

# VIP (ADR-0022): the single stable L4 endpoint fronting the quorum —
# the kind stand-in for an internal NLB with ip targets. 22379, not
# 2379, because the kind node's own kubelet etcd owns 2379/2380
# (ADR-0016); production profiles use 2379.
VIP_PORT=22379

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

# vip_url — the single stable client URL consumers point at
# (status.endpoint)
vip_url() { echo "https://$(vip_host):$VIP_PORT"; }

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

# clean_member_data <quorum> — remove hostPath member data from every dp
# node. Dev-harness stand-in for PVC deletion (ADR-0016): hostPath data
# outlives the CRs, and stale data poisons re-creation (etcd refuses to
# downgrade onto newer-format data). Run after the quorum is deleted.
clean_member_data() {
  local quorum="$1"
  for c in "${DATA_PLANES[@]}"; do
    podman exec "${c}${KIND_NODE_SUFFIX}" rm -rf "/var/lib/etcd-quorum/$quorum" 2>/dev/null || true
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
      kubectl --context "$ctx" get quorummembers -A 2>&1
      kubectl --context "$ctx" get etcdquorums -A 2>&1
    } > "$ARTIFACTS_DIR/$c.txt" 2>&1
  done
  log "artifacts written to $ARTIFACTS_DIR"
}

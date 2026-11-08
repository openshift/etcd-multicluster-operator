#!/usr/bin/env bash
# Shared library for the etcd-quorum-operator harness (ADR-0013).
# Source this from every harness/*.sh and harness/e2e/*.sh script.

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
CERT_MANAGER_VERSION="v1.21.3"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$ROOT/e2e-artifacts}"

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

#!/usr/bin/env bash
# Create/destroy the four kind clusters on the shared podman network
# (ADR-0013). Run INSIDE the devcontainer so kubeconfigs land in its ~/.kube
# and the apiserver addresses are rewritten to node IPs reachable from it.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 create|destroy|status" >&2; exit 2; }
[ $# -eq 1 ] || usage

# Rewrite a cluster's kubeconfig server to its node IP. kind writes
# 127.0.0.1:<host-port> which only works on the host loopback; the node IP
# is reachable from the devcontainer (once attached to the kind network)
# and from pods in other clusters. The apiserver cert covers the node IP.
fixup_kubeconfig() { # fixup_kubeconfig <cluster>
  local cluster="$1" ctx cluster_entry ip
  ctx="$(kctx "$cluster")"
  cluster_entry="$(kubectl config view -o jsonpath="{.contexts[?(@.name=='$ctx')].context.cluster}")"
  [ -n "$cluster_entry" ] || fail "no kubeconfig context '$ctx' — was the cluster created?"
  ip="$(node_ip "$cluster")"
  [ -n "$ip" ] || fail "could not find node IP for $cluster"
  kubectl config set-cluster "$cluster_entry" --server="https://$ip:6443" >/dev/null
  log "$cluster apiserver -> https://$ip:6443"
}

attach_self_to_kind_network() {
  # Attach this devcontainer to the kind network so it can reach node IPs.
  # A RECREATED devcontainer starts unattached again; until this runs, every
  # cluster call times out with "dial tcp <kind-ip>:6443: i/o timeout" and
  # looks like a dead cluster (see the CAUTION above `define in-dev` in the
  # Makefile, which also covers the stale-mount case).
  [ -n "${DEV_CONTAINER_NAME:-}" ] || { log "DEV_CONTAINER_NAME unset — skipping self-attach (run on host?)"; return 0; }
  if podman inspect "$DEV_CONTAINER_NAME" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' \
      | grep -qw "$KIND_NETWORK"; then
    log "devcontainer already on $KIND_NETWORK"
  else
    podman network connect "$KIND_NETWORK" "$DEV_CONTAINER_NAME"
    log "devcontainer attached to $KIND_NETWORK"
  fi
}

# Ensure a cluster's context exists in $KUBECONFIG (recovers contexts for
# clusters created before the current kubeconfig state file existed).
ensure_context() { # ensure_context <cluster>
  local cluster="$1" tmp merged
  if kubectl config get-contexts -o name 2>/dev/null | grep -qx "kind-$cluster"; then
    return 0
  fi
  tmp="$(mktemp)"; merged="$(mktemp)"
  kind get kubeconfig --name "$cluster" > "$tmp"
  KUBECONFIG="$KUBECONFIG:$tmp" kubectl config view --flatten > "$merged"
  mv "$merged" "$KUBECONFIG"; rm -f "$tmp"
  log "$cluster: context recovered into $KUBECONFIG"
}

create() {
  for c in "${CLUSTERS[@]}"; do
    if kind get clusters 2>/dev/null | grep -qx "$c"; then
      log "cluster $c already exists"
    else
      local cfg; cfg="$(mktemp /tmp/kind-${c}-XXXXXX.yaml)"
      sed "s/__NAME__/$c/" "$ROOT/harness/kind/cluster.yaml.tpl" > "$cfg"
      kind create cluster --config "$cfg" --wait 180s
      rm -f "$cfg"
    fi
    ensure_context "$c"
    fixup_kubeconfig "$c"
  done
  attach_self_to_kind_network
  kubectl config use-context "$(kctx mgmt)" >/dev/null
  log "all clusters ready: ${CLUSTERS[*]}"
}

destroy() {
  # Stop the VIP retarget watch loop (started by deploy.sh) before the
  # clusters it watches go away, and drop its state.
  vip_watch_stop
  rm -f "$VIP_STATE"
  for c in "${CLUSTERS[@]}"; do
    kind delete cluster --name "$c" 2>/dev/null || true
  done
  if [ -n "${DEV_CONTAINER_NAME:-}" ]; then
    podman network disconnect "$KIND_NETWORK" "$DEV_CONTAINER_NAME" 2>/dev/null || true
  fi
  podman rm -f "$REGISTRY_NAME" >/dev/null 2>&1 || true
  podman network rm "$KIND_NETWORK" >/dev/null 2>&1 || true
  log "clusters, registry and network removed"
}

status() {
  kind get clusters 2>/dev/null || true
  for c in "${CLUSTERS[@]}"; do
    if kubectl --context "$(kctx "$c")" get --raw /readyz >/dev/null 2>&1; then
      log "$c: healthy (apiserver $(node_ip "$c"):6443)"
    else
      log "$c: NOT reachable"
    fi
  done
}

case "$1" in
  create)  create ;;
  destroy) destroy ;;
  status)  status ;;
  *) usage ;;
esac

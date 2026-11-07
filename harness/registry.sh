#!/usr/bin/env bash
# Local image registry for the harness (ADR-0013): a registry:3 container
# published on host loopback :5001 (build/push path) and attached to the
# kind network (pull path, referenced by nodes as kind-registry:5000).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 up|down" >&2; exit 2; }
[ $# -eq 1 ] || usage

up() {
  if podman inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
    log "registry already exists"
  else
    podman run -d --restart=always -p 127.0.0.1:5001:5000 \
      --name "$REGISTRY_NAME" docker.io/library/registry:3 >/dev/null
    log "registry started (${REGISTRY_PUSH_HOST} on host, ${REGISTRY_PULL_HOST} on kind network)"
  fi

  # The kind network exists only once a cluster has been created.
  if ! podman network inspect "$KIND_NETWORK" >/dev/null 2>&1; then
    fail "kind network '$KIND_NETWORK' does not exist yet — run 'harness/clusters.sh create' first (or at least one cluster)"
  fi
  podman network connect "$KIND_NETWORK" "$REGISTRY_NAME" 2>/dev/null || true

  # If aardvark-dns fails to resolve the registry name from nodes (known
  # regressions), pin it via /etc/hosts on each node.
  local reg_ip
  reg_ip="$(podman inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME")"
  for c in "${CLUSTERS[@]}"; do
    local node="${c}${KIND_NODE_SUFFIX}"
    podman exec "$node" getent hosts "$REGISTRY_NAME" >/dev/null 2>&1 \
      || podman exec "$node" sh -c "echo '$reg_ip $REGISTRY_NAME' >> /etc/hosts"

    # Point containerd at the plain-HTTP registry. kindest/node v1.37 has
    # certs.d config_path enabled by default; hosts.toml is re-read per pull.
    local certdir="/etc/containerd/certs.d/${REGISTRY_PULL_HOST}"
    podman exec "$node" mkdir -p "$certdir"
    printf '[host."http://%s"]\n' "$REGISTRY_PULL_HOST" \
      | podman exec -i "$node" sh -c "cat > '$certdir/hosts.toml'"
    log "$node: containerd configured for ${REGISTRY_PULL_HOST}"
  done
}

down() {
  podman rm -f "$REGISTRY_NAME" >/dev/null 2>&1 || true
  log "registry removed"
}

case "$1" in
  up)   up ;;
  down) down ;;
  *) usage ;;
esac

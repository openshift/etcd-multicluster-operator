#!/usr/bin/env bash
# Local image registry for the harness (ADR-0013): a registry:3 container
# on the kind network (pull path, referenced by nodes as kind-registry:5000)
# with the host loopback port 5001 published (build/push path).
#
# NB: the registry MUST be created attached to the kind network — rootless
# podman's pasta default cannot join bridge networks. It is (re)created if
# it exists without a kind-network attachment; registry storage is
# ephemeral, so re-run `harness/images.sh` after recreation.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 up|down" >&2; exit 2; }
[ $# -eq 1 ] || usage

registry_networks() {
  podman container inspect "$REGISTRY_NAME" \
    --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' 2>/dev/null || true
}

up() {
  # The kind network exists only once a cluster has been created.
  podman network inspect "$KIND_NETWORK" >/dev/null 2>&1 \
    || fail "kind network '$KIND_NETWORK' does not exist yet — run 'harness/clusters.sh create' first"

  if podman container inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
    if ! registry_networks | grep -qw "$KIND_NETWORK"; then
      podman rm -f "$REGISTRY_NAME" >/dev/null
      log "removed stale registry (not on $KIND_NETWORK — pasta default)"
    fi
  fi
  if ! podman container inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
    podman run -d --restart=always --network "$KIND_NETWORK" \
      -p 127.0.0.1:5001:5000 --name "$REGISTRY_NAME" \
      docker.io/library/registry:3 >/dev/null
    log "registry started on $KIND_NETWORK (${REGISTRY_PUSH_HOST} on host)"
  fi

  local reg_ip
  reg_ip="$(podman inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME")"
  [ -n "$reg_ip" ] || fail "registry has no IP on $KIND_NETWORK"

  for c in "${CLUSTERS[@]}"; do
    local node="${c}${KIND_NODE_SUFFIX}"
    # Deterministic name resolution: aardvark-dns is unreliable for
    # containers that joined the network late — pin the registry in
    # /etc/hosts. The file is bind-mounted, so rewrite in place (sed -i
    # fails with EBUSY): filter to a temp file, cat it back, append.
    podman exec "$node" sh -c \
      "grep -v '${REGISTRY_NAME}' /etc/hosts > /tmp/hosts.new \
       && cat /tmp/hosts.new > /etc/hosts \
       && echo '${reg_ip} ${REGISTRY_NAME}' >> /etc/hosts"

    # Point containerd at the plain-HTTP registry. kindest/node v1.37 has
    # certs.d config_path enabled by default; hosts.toml is re-read per pull.
    local certdir="/etc/containerd/certs.d/${REGISTRY_PULL_HOST}"
    podman exec "$node" mkdir -p "$certdir"
    printf '[host."http://%s"]\n' "$REGISTRY_PULL_HOST" \
      | podman exec -i "$node" sh -c "cat > '$certdir/hosts.toml'"
    log "$node: containerd + hosts pinned for ${REGISTRY_PULL_HOST} (${reg_ip})"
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

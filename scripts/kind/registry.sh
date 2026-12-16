#!/usr/bin/env bash
# Local image registry for the harness (ADR-0013): a registry:3 container
# on the kind network (pull path, referenced by nodes as kind-registry:5000)
# with the host loopback port 5001 published (build/push path).
#
# NB: the registry MUST be created attached to the kind network — rootless
# podman's pasta default cannot join bridge networks. It is (re)created if
# it exists without a kind-network attachment; registry storage is
# ephemeral, so re-run `scripts/kind/images.sh` after recreation.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"
source "$(dirname "$0")/../act-pairs.sh"

usage() { echo "usage: $0 up|down|respin" >&2; exit 2; }
[ $# -eq 1 ] || usage

registry_networks() {
  podman container inspect "$REGISTRY_NAME" \
    --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' 2>/dev/null || true
}

up() {
  # The kind network exists only once a cluster has been created.
  podman network inspect "$KIND_NETWORK" >/dev/null 2>&1 \
    || fail "kind network '$KIND_NETWORK' does not exist yet — run 'scripts/kind/clusters.sh create' first"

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

# Respin publishing (#42, ADR-0038 ND7): no same-minor image pair exists
# in the cache (one release per channel), so a
# live patch-level move is declared on a RESPIN reference — the same
# operand digest under a second repository name in the local registry.
# The digest MUST be preserved: a respin is a new reference, never new
# content, and the ladder pins the operand by digest. The update suite
# (harness/e2e/update.sh) labels the rung synthetic in its own log.
# The source is the composed index in the harness's own registry (#71:
# $OPERAND_REPO_NAME, published by `scripts/kind/images.sh ladder` /
# `operand-pin.sh publish --target kind-registry`); the destination is the
# same registry, so the image gate stays green. The copy is `--all`
# (the index lands whole, both arch children) and is READ BACK per arch
# (index_verify): a respin that kept one arch would break a mixed-arch
# member at pull time.
respin() {
  command -v skopeo >/dev/null 2>&1 \
    || fail "skopeo not found — rebuild the devcontainer first (make dev-down dev-up)"
  # skopeo runs inside the devcontainer, where REGISTRY_PUSH_HOST (the
  # host loopback) does not route — reach the registry over the kind
  # network instead (lib.sh registry_read_host, #42).
  local host
  host="$(registry_read_host)" \
    || fail "registry $REGISTRY_NAME has no kind-network IP — run 'scripts/kind/registry.sh up' first (REGISTRY_READ_HOST overrides)"
  local repo d tag
  repo="$host/${ETCD_RESPIN_REPO#*/}"
  # The respin set: the resolved chain's V0/V1 (state/operand-pairs.env,
  # `make update-pairs`) and the cache's (act-pairs.sh respin_digests).
  for d in $(respin_digests); do
    if index_verify "$repo" "$d" --tls-verify=false 2>/dev/null; then
      log "respin $d already published (both arches read back)"
      continue
    fi
    # Tag with the digest's first 12 hex characters so the image has a
    # tag the registry cannot treat as untagged (same convention as the
    # ECR mirror); the suite references the respin by digest.
    tag="${d:7:12}"
    index_verify "$host/$OPERAND_REPO_NAME" "$d" --tls-verify=false \
      || fail "the composed index $d is not in $OPERAND_REPO_NAME (both arches) — run 'scripts/kind/images.sh ladder' first"
    skopeo copy --all --preserve-digests --dest-tls-verify=false \
      --src-tls-verify=false \
      "docker://$host/$OPERAND_REPO_NAME@$d" "docker://$repo:$tag"
    index_verify "$repo" "$d" --tls-verify=false \
      || fail "respin of $d is not the whole composed index (digest or an arch child changed in transit)"
    log "respinned $d (digest preserved, both arches read back)"
  done
}

case "$1" in
  up)     up ;;
  down)   down ;;
  respin) respin ;;
  *) usage ;;
esac

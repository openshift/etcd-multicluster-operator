#!/usr/bin/env bash
# Build and push all component images to the local registry (ADR-0013).
# The operand is NOT built here: members run the digest-pinned OKD
# origin-etcd image directly (#16; the pin map lives in lib.sh). Its
# respin references — the same rung digests under a second repository
# name — ARE published here (#42, ADR-0038 ND7): `all` fills the local
# registry with everything the update suite references.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

usage() { echo "usage: $0 all|operators|vip|oracle|respin|warm-ladder" >&2; exit 2; }
[ $# -eq 1 ] || usage

push_image() { # push_image <local-tag> — tag for both registry names and push
  local name="$1"
  podman tag  "$name" "${REGISTRY_PUSH_HOST}/${name#*/}" 2>/dev/null || true
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${name#*/}" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${name#*/}"
}

build_operators() {
  [ -d "$ROOT/member-operator" ]  || fail "member-operator/ submodule not checked out (M2)"
  [ -d "$ROOT/control-operator" ] || fail "control-operator/ submodule not checked out (M3)"
  for repo in member-operator control-operator; do
    local image
    case "$repo" in
      member-operator)  image="etcd-multicluster-member-operator" ;;
      control-operator) image="etcd-multicluster-control-operator" ;;
    esac
    (cd "$ROOT/$repo" \
      && make docker-build CONTAINER_TOOL=podman IMG="$REGISTRY_PULL_HOST/$image:dev" \
      && podman tag "$REGISTRY_PULL_HOST/$image:dev" "$REGISTRY_PUSH_HOST/$image:dev" \
      && podman push --tls-verify=false "$REGISTRY_PUSH_HOST/$image:dev" >/dev/null)
    log "pushed $REGISTRY_PULL_HOST/$image:dev"
  done
}

build_vip() {
  # The kind-harness VIP image (ADR-0022): HAProxy L4 passthrough on a
  # digest-pinned UBI9 base — built in-harness because Red Hat publishes
  # no standalone UBI HAProxy container (kind/vip/README.md).
  local image="etcd-quorum-vip"
  podman build -t "${REGISTRY_PULL_HOST}/${image}:dev" "$ROOT/kind/vip"
  podman tag "${REGISTRY_PULL_HOST}/${image}:dev" "${REGISTRY_PUSH_HOST}/${image}:dev"
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${image}:dev" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${image}:dev"
}

build_oracle() {
  # The #17 consumer oracle (ADR-0022): writes, watch continuity and
  # readiness against the consumer apiserver. Built with the
  # devcontainer's pinned Go toolchain and packaged onto the
  # digest-pinned UBI9 base — no build stage, so the image carries no
  # toolchain.
  local dir="$ROOT/harness/e2e/consumer/oracle"
  local image="etcd-quorum-oracle"
  (cd "$dir" && CGO_ENABLED=0 go build -o oracle .)
  podman build -t "${REGISTRY_PULL_HOST}/${image}:dev" "$dir"
  podman tag "${REGISTRY_PULL_HOST}/${image}:dev" "${REGISTRY_PUSH_HOST}/${image}:dev"
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${image}:dev" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${image}:dev"
}

# Respin: delegate to the registry script (it owns the local registry
# and the skopeo copy with the digest-preservation check).
respin() { "$(dirname "$0")/registry.sh" respin; }

# warm_pull <cluster> <image-by-digest> — crictl-pull one image into the
# cluster's node (the kind node is the cluster's podman container)
warm_pull() {
  local node="$1$KIND_NODE_SUFFIX"
  podman container inspect "$node" >/dev/null 2>&1 \
    || fail "kind node $node is not running (make clusters-up first)"
  log "pulling ${2##*@} onto $node"
  podman exec "$node" crictl pull "$2" >/dev/null
}

# warm-ladder (#49): pre-pull the update ladder rungs the update suite
# lands on its planes — V1 on dp3, V2 on dp1..dp4 — so a cold registry pull
# never eats the suite's canary budget (CanaryTimedOut). Sequential: the
# nodes share one uplink, and a parallel burst is what times out. The pins
# are lib.sh's digests; a re-pinned rung needs no edit here.
warm_ladder() {
  local c
  warm_pull dp3 "$ETCD_IMAGE_V1"
  for c in "${DATA_PLANES[@]}"; do
    warm_pull "$c" "$ETCD_IMAGE_V2"
  done
}

case "$1" in
  all)       build_operators; build_vip; build_oracle; respin ;;
  operators) build_operators ;;
  vip)      build_vip ;;
  oracle)   build_oracle ;;
  respin)   respin ;;
  warm-ladder) warm_ladder ;;
  *) usage ;;
esac

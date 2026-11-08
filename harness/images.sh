#!/usr/bin/env bash
# Build and push all component images to the local registry (ADR-0013).
# Filled in as milestones land: operand (M1), operators (M2/M3).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 all|operand|operators|vip|oracle" >&2; exit 2; }
[ $# -eq 1 ] || usage

push_image() { # push_image <local-tag> — tag for both registry names and push
  local name="$1"
  podman tag  "$name" "${REGISTRY_PUSH_HOST}/${name#*/}" 2>/dev/null || true
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${name#*/}" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${name#*/}"
}

build_operand() {
  [ -d "$ROOT/operand" ] || fail "operand/ submodule not checked out (M1)"
  for v in "$ETCD_IMAGE_V1" "$ETCD_IMAGE_V2" "$ETCD_IMAGE_V3"; do
    (cd "$ROOT/operand" && make build ETCD_VERSION="$v" && make push ETCD_VERSION="$v")
  done
}

build_operators() {
  [ -d "$ROOT/operator" ] || fail "operator/ submodule not checked out (M2)"
  [ -d "$ROOT/control" ]  || fail "control/ submodule not checked out (M3)"
  for repo in operator control; do
    local image
    case "$repo" in
      operator) image="etcd-member-operator" ;;
      control)  image="etcd-quorum-control" ;;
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
  # no standalone UBI HAProxy container (harness/vip/README.md).
  local image="etcd-quorum-vip"
  podman build -t "${REGISTRY_PULL_HOST}/${image}:dev" "$ROOT/harness/vip"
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

case "$1" in
  all)      build_operand; build_operators; build_vip; build_oracle ;;
  operand)  build_operand ;;
  operators) build_operators ;;
  vip)      build_vip ;;
  oracle)   build_oracle ;;
  *) usage ;;
esac

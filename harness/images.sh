#!/usr/bin/env bash
# Build and push all component images to the local registry (ADR-0013).
# Filled in as milestones land: operand (M1), operators (M2/M3).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 all|operand|operators" >&2; exit 2; }
[ $# -eq 1 ] || usage

push_image() { # push_image <local-tag> — tag for both registry names and push
  local name="$1"
  podman tag  "$name" "${REGISTRY_PUSH_HOST}/${name#*/}" 2>/dev/null || true
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${name#*/}" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${name#*/}"
}

build_operand() {
  [ -d "$ROOT/operand" ] || fail "operand/ submodule not checked out (M1)"
  for v in "$ETCD_IMAGE_V1" "$ETCD_IMAGE_V2"; do
    (cd "$ROOT/operand" && make build ETCD_VERSION="$v" && make push ETCD_VERSION="$v")
  done
}

build_operators() {
  [ -d "$ROOT/operator" ] || fail "operator/ submodule not checked out (M2)"
  [ -d "$ROOT/control" ]  || fail "control/ submodule not checked out (M3)"
  (cd "$ROOT/operator" && make docker-build CONTAINER_TOOL=podman IMG="$REGISTRY_PULL_HOST/etcd-member-operator:dev" \
                          && podman push --tls-verify=false "$REGISTRY_PUSH_HOST/etcd-member-operator:dev")
  (cd "$ROOT/control"  && make docker-build CONTAINER_TOOL=podman IMG="$REGISTRY_PULL_HOST/etcd-quorum-control:dev" \
                         && podman push --tls-verify=false "$REGISTRY_PUSH_HOST/etcd-quorum-control:dev")
  log "operator images pushed"
}

case "$1" in
  all)      build_operand; build_operators ;;
  operand)  build_operand ;;
  operators) build_operators ;;
  *) usage ;;
esac

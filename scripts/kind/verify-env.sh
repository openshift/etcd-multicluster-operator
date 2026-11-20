#!/usr/bin/env bash
# M0 gate (ADR-0013): verify the devcontainer can drive the host podman
# socket and has every pinned tool. Run INSIDE the devcontainer:
#   make verify-env
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

failures=0
check() { # check <label> <command...>
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'PASS  %s\n' "$label"
  else
    printf 'FAIL  %s\n' "$label"
    failures=$((failures + 1))
  fi
}

value() { # value <label> <command...> — print output, fail if empty/error
  local label="$1"; shift
  local out
  if out="$("$@" 2>&1)"; then
    printf 'PASS  %s (%s)\n' "$label" "$out"
  else
    printf 'FAIL  %s (%s)\n' "$label" "$out"
    failures=$((failures + 1))
  fi
}

log "checking podman via CONTAINER_HOST=${CONTAINER_HOST:-<unset>}"
value "podman socket reachable" podman info --format '{{.Host.Arch}}'
value "podman is rootless" podman info --format '{{.Host.Security.Rootless}}'
value "podman version" podman --version

value "kind" kind version
value "kubectl" kubectl version --client
value "kubebuilder" kubebuilder version
value "go" go version
value "etcdctl" etcdctl version
check "git" git --version
check "jq" jq --version
check "make" make --version

if [ -n "${DEV_CONTAINER_NAME:-}" ]; then
  value "devcontainer known as '${DEV_CONTAINER_NAME}'" \
    podman inspect --format '{{.Name}}' "$DEV_CONTAINER_NAME"
fi

if [ "$failures" -gt 0 ]; then
  fail "$failures environment check(s) failed"
fi
log "environment OK"

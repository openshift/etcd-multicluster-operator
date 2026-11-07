#!/usr/bin/env bash
# Shared helpers for the e2e suites (create/update/destroy). Suites run
# inside the devcontainer against the kind fleet (ADR-0013).
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

# assert <description> <command...> — print PASS/FAIL, count failures
E2E_FAILURES=0
assert() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'PASS  %s\n' "$desc"
  else
    printf 'FAIL  %s\n' "$desc"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}

finish() { # finish — exit nonzero if any assertion failed, dump artifacts
  if [ "$E2E_FAILURES" -gt 0 ]; then
    dump_artifacts
    fail "$E2E_FAILURES assertion(s) failed"
  fi
  log "all assertions passed"
}

# wait_namespaces_gone — after deleting the EtcdQuorum, its finalizer
# removes the per-quorum namespace from every data plane; recreation
# must wait out that (asynchronous) termination or projection races it.
wait_namespaces_gone() {
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $QUORUM_NAME gone on $dp" 180 \
      bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
  done
}

# cert material: extract client cert for $QUORUM_NAME from mgmt into a tmpdir
client_cert_dir() {
  local dir; dir="$(mktemp -d /tmp/quorum-client-XXXXXX)"
  kubectl --context "$(kctx mgmt)" -n "$QUORUM_NAMESPACE" get secret \
    "${QUORUM_NAME}-client-tls" -o jsonpath='{.data.ca\.crt}'   | base64 -d > "$dir/ca.crt"
  kubectl --context "$(kctx mgmt)" -n "$QUORUM_NAMESPACE" get secret \
    "${QUORUM_NAME}-client-tls" -o jsonpath='{.data.tls\.crt}'  | base64 -d > "$dir/tls.crt"
  kubectl --context "$(kctx mgmt)" -n "$QUORUM_NAMESPACE" get secret \
    "${QUORUM_NAME}-client-tls" -o jsonpath='{.data.tls\.key}'  | base64 -d > "$dir/tls.key"
  echo "$dir"
}

# etcd_client <certdir> <endpoints> <command...> — run etcdctl with client
# mTLS; <endpoints> is a single comma- or space-separated string.
etcd_client() {
  local dir="$1" eps="$2"; shift 2
  local endpoints="${eps// /,}"
  ETCDCTL_API=3 etcdctl \
    --cacert="$dir/ca.crt" --cert="$dir/tls.crt" --key="$dir/tls.key" \
    --endpoints="$endpoints" "$@"
}

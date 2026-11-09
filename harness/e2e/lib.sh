#!/usr/bin/env bash
# Shared helpers for the e2e suites (create/update/destroy). Suites run
# inside the devcontainer against the kind fleet (ADR-0013).
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

# Safety net for callers that forget, not the enforcement mechanism
# (#1); the meta-test plus the pipeline lint are the guarantee.
set -euo pipefail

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

# wait_namespaces_gone — after deleting the EtcdCluster, its finalizer
# removes the per-quorum namespace from every data plane; recreation
# must wait out that (asynchronous) termination or projection races it.
# A member delete waits on the member operator's data cleaner, whose own
# budget is cleanupTimeout = 5m (member-operator/internal/controller/
# cleanup.go). Any wait that gates on that deletion must exceed 5m, or a
# slow image pull turns into a harness timeout that looks like a hang.
CLEANUP_BUDGET_S=420

wait_namespaces_gone() {
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $QUORUM_NAME gone on $dp" "$CLEANUP_BUDGET_S" \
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

# --- consumer (#17, ADR-0022) ---------------------------------------------
# The consumer is a second kube-apiserver static pod on the mgmt node
# whose only storage is the quorum VIP. Constants are shared with
# harness/e2e/consumer/consumer.sh (the bring-up script); suites use the
# helpers below to check on it and to run its oracle.
CONSUMER_NAME="kube-apiserver-quorum17"
# Must match --secure-port in harness/e2e/consumer/kube-apiserver.yaml.tpl;
# the node's own apiserver owns 6443.
CONSUMER_PORT=6444
CONSUMER_MANIFEST_DIR="/etc/kubernetes/manifests"         # on the mgmt node
CONSUMER_CERT_DIR="/etc/quorum-client"                    # on the mgmt node
CONSUMER_RENDERED="$ROOT/harness/state/$CONSUMER_NAME.yaml" # gitignored
MGMT_NODE="mgmt${KIND_NODE_SUFFIX}"
ORACLE_BIN="$ROOT/harness/e2e/consumer/oracle/oracle"
# Safety bound for one oracle run (an act is churn + waits + soak); the
# bound only exists so a forgotten stop cannot hang a suite.
ORACLE_BOUND_SECONDS=1800

# consumer_admin_certs — mgmt admin client cert/key/CA for the consumer's
# authenticated endpoints: the consumer trusts the mgmt CA
# (--client-ca-file) and AlwaysAllow authorizes the admin identity.
consumer_admin_certs() {
  local dir; dir="$(mktemp -d /tmp/consumer-admin-XXXXXX)"
  kubectl config view --raw --minify --flatten --context "$(kctx mgmt)" \
    -o jsonpath='{.users[0].user.client-certificate-data}' | base64 -d > "$dir/admin.crt"
  kubectl config view --raw --minify --flatten --context "$(kctx mgmt)" \
    -o jsonpath='{.users[0].user.client-key-data}'         | base64 -d > "$dir/admin.key"
  kubectl config view --raw --minify --flatten --context "$(kctx mgmt)" \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$dir/ca.crt"
  echo "$dir"
}

# consumer_readyz <admindir> — exit 0 iff the consumer's authenticated
# /readyz answers 200 (every check, including etcd, passes). Anonymous
# polling cannot work: AlwaysAllow disables anonymous auth.
consumer_readyz() {
  local dir="$1"
  curl -sf -o /dev/null -m 5 --cacert "$dir/ca.crt" --cert "$dir/admin.crt" --key "$dir/admin.key" \
    "https://$(vip_host):$CONSUMER_PORT/readyz"
}

# consumer_down — remove the consumer's static pod and certs from the
# mgmt node. Best-effort by design (safe in an EXIT trap): the kubelet
# removes the mirror pod once the manifest file is gone.
consumer_down() {
  podman exec "$MGMT_NODE" rm -f "$CONSUMER_MANIFEST_DIR/$CONSUMER_NAME.yaml" \
    >/dev/null 2>&1 || true
  local deadline=$(( $(date +%s) + 180 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    kubectl --context "$(kctx mgmt)" -n kube-system get pod "$CONSUMER_NAME-$MGMT_NODE" \
      >/dev/null 2>&1 || break
    sleep 2
  done
  podman exec "$MGMT_NODE" rm -rf "$CONSUMER_CERT_DIR" >/dev/null 2>&1 || true
  if kubectl --context "$(kctx mgmt)" -n kube-system get pod "$CONSUMER_NAME-$MGMT_NODE" \
      >/dev/null 2>&1; then
    log "WARN: consumer pod still present after manifest removal"
  else
    log "consumer removed (manifest, pod, certs)"
  fi
}

# oracle_start <tag> — run the consumer oracle in the background for one
# churn act. --preserve-status matters when the bound fires: the TERM it
# delivers is the same signal a normal stop uses, and the oracle's own
# exit status (0) must not become timeout's 124.
oracle_start() {
  local tag="$1"
  ORACLE_TAG="$tag"
  ORACLE_SUMMARY="$ARTIFACTS_DIR/oracle-$tag.json"
  ORACLE_LOG="$ARTIFACTS_DIR/oracle-$tag.log"
  rm -f "$ORACLE_SUMMARY"
  timeout --preserve-status --signal=TERM "$ORACLE_BOUND_SECONDS" \
    "$ORACLE_BIN" -server "https://$(vip_host):$CONSUMER_PORT" -output "$ORACLE_SUMMARY" \
    > "$ORACLE_LOG" 2>&1 &
  ORACLE_PID=$!
  log "oracle [$tag] started (pid $ORACLE_PID, bound ${ORACLE_BOUND_SECONDS}s)"
}

# oracle_stop — SIGTERM the oracle (timeout forwards it) and require the
# JSON summary; sets ORACLE_SUMMARY_LINE for logs and findings.
oracle_stop() {
  [ -n "${ORACLE_PID:-}" ] || fail "oracle not started"
  kill -TERM "$ORACLE_PID" 2>/dev/null || true
  local i
  for i in $(seq 1 30); do
    kill -0 "$ORACLE_PID" 2>/dev/null || break
    sleep 1
  done
  kill -KILL "$ORACLE_PID" 2>/dev/null || true
  wait "$ORACLE_PID" 2>/dev/null || true
  [ -f "$ORACLE_SUMMARY" ] || fail "oracle [$ORACLE_TAG] produced no summary (log: $ORACLE_LOG)"
  ORACLE_SUMMARY_LINE="$(tr -d '\n ' < "$ORACLE_SUMMARY")"
  log "oracle [$ORACLE_TAG] stopped: $ORACLE_SUMMARY_LINE"
}

# oracle_field <name> — one number out of the last oracle summary
oracle_field() { jq -r ".$1" "$ORACLE_SUMMARY"; }

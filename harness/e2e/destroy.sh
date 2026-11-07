#!/usr/bin/env bash
# E2E suite: destroy — delete the EtcdQuorum and assert full cleanup
# across the data planes (M6 gate). Requires a healthy quorum1 (run
# create.sh first).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"

# Preconditions + evidence captured BEFORE deletion (the client secret
# is garbage-collected with the quorum).
wait_for "quorum1 present and healthy" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdquorum $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
CERTDIR="$(client_cert_dir)"
NODE1="$(node_ip dp1)"

log "deleting EtcdQuorum $QUORUM_NAME"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdquorum "$QUORUM_NAME" >/dev/null
wait_for "EtcdQuorum removed (finalizer cleared)" 180 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdquorum '$QUORUM_NAME'"

# Data-plane cleanup: namespaces (projected CRs, pods, copied Secrets).
for dp in dp1 dp2 dp3; do
  wait_for "namespace $QUORUM_NAME gone on $dp" 180 \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME'"
done

# Local PKI garbage-collected via ownerRefs.
wait_for "certificates garbage-collected on mgmt" 120 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get certificates -o name 2>/dev/null | grep -q '$QUORUM_NAME'"

# --- assertions -----------------------------------------------------------
for dp in dp1 dp2 dp3; do
  assert "namespace $QUORUM_NAME gone on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
  assert "no QuorumMembers left on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get quorummembers -A 2>/dev/null | grep -q '$QUORUM_NAME'"
done

assert "certificates gone (ownerRef GC)" \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get certificates 2>/dev/null | grep -q '$QUORUM_NAME'"
assert "issuers gone (ownerRef GC)" \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get issuers 2>/dev/null | grep -q '$QUORUM_NAME'"
assert "CA secret gone (ownerRef GC)" \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get secret '$QUORUM_NAME-ca-tls' 2>/dev/null"

assert "former member endpoint unreachable" \
  bash -c "! ETCDCTL_API=3 etcdctl --endpoints=https://$NODE1:12379 \
             --cacert='$CERTDIR/ca.crt' --cert='$CERTDIR/tls.crt' --key='$CERTDIR/tls.key' \
             get counter >/dev/null 2>&1"

# hostPath data outlives CRs in the dev harness (ADR-0016) — clean it.
clean_member_data "$QUORUM_NAME"

finish

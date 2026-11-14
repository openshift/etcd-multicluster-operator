#!/usr/bin/env bash
# E2E suite: destroy — delete the EtcdCluster and assert full cleanup
# across the data planes (M6 gate). Requires a healthy cluster1 (run
# create.sh first).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"

# Preconditions + evidence captured BEFORE deletion (the client secret
# is garbage-collected with the quorum).
wait_for "cluster1 present and healthy" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
CERTDIR="$(client_cert_dir)"
# The member's port is dynamically assigned; capture its endpoint before
# the quorum (and with it status.endpoints) is deleted.
FORMER_EP="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[0]}')"

log "deleting EtcdCluster $QUORUM_NAME"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
wait_for "EtcdCluster removed (finalizer cleared)" 180 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$QUORUM_NAME'"

# Data-plane cleanup: namespaces (projected CRs, pods, copied Secrets).
# Every fleet plane, not the create-time set: the update suite (#42)
# rotates cluster1's planes through replacements, and this suite runs
# right after it in the chain.
for dp in "${DATA_PLANES[@]}"; do
  wait_for "namespace $QUORUM_NAME gone on $dp" 180 \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME'"
done

# Local PKI garbage-collected via ownerRefs.
wait_for "certificates garbage-collected on mgmt" 120 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get certificates -o name 2>/dev/null | grep -q '$QUORUM_NAME'"

# --- assertions -----------------------------------------------------------
for dp in "${DATA_PLANES[@]}"; do
  assert "namespace $QUORUM_NAME gone on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
  assert "no Members left on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get members -A 2>/dev/null | grep -q '$QUORUM_NAME'"
done

assert "certificates gone (ownerRef GC)" \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get certificates 2>/dev/null | grep -q '$QUORUM_NAME'"
assert "issuers gone (ownerRef GC)" \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get issuers 2>/dev/null | grep -q '$QUORUM_NAME'"
assert "CA secret gone (ownerRef GC)" \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get secret '$QUORUM_NAME-ca-tls' 2>/dev/null"

assert "former member endpoint unreachable" \
  bash -c "! ETCDCTL_API=3 etcdctl --endpoints='$FORMER_EP' \
             --cacert='$CERTDIR/ca.crt' --cert='$CERTDIR/tls.crt' --key='$CERTDIR/tls.key' \
             get counter >/dev/null 2>&1"

# The member operator wipes data on Member deletion (#7); this is the backstop.
clean_member_data "$QUORUM_NAME"

finish

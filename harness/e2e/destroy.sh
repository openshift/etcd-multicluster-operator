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

# The planes to check for residue are read from the quorum itself — the
# placement it runs on plus its history (#42, ADR-0039: placement is
# control's, so the set is whatever the selector converged on, not a
# create-time list). Captured before the delete takes the status with it.
CHECK_PLANES=($(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o json \
  | jq -r '([.status.placement.current[]?.name] + [.status.placement.target[]?.name]
            + [.status.knownDataplanes[]?.name]) | unique | .[]'))
[ "${#CHECK_PLANES[@]}" -gt 0 ] || CHECK_PLANES=("${DATA_PLANES[@]}")
log "checking cleanup on the quorum's planes (placement + history): ${CHECK_PLANES[*]}"

log "deleting EtcdCluster $QUORUM_NAME"
# The plane namespace is about to become unreadable off the CR; hold it first.
remember_quorum_ns
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
wait_for "EtcdCluster removed (finalizer cleared)" 180 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$QUORUM_NAME'"

# Data-plane cleanup: namespaces (projected CRs, pods, copied Secrets).
for dp in "${CHECK_PLANES[@]}"; do
  wait_for "namespace $QUORUM_NS gone on $dp" 180 \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NS'"
done

# Local PKI garbage-collected via ownerRefs.
wait_for "certificates garbage-collected on mgmt" 120 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get certificates -o name 2>/dev/null | grep -q '$QUORUM_NAME'"

# --- assertions -----------------------------------------------------------
for dp in "${CHECK_PLANES[@]}"; do
  assert "namespace $QUORUM_NS gone on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NS' 2>/dev/null"
  assert "no Members left on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get members -A 2>/dev/null | grep -q '$QUORUM_NAME'"
  # The etcd-version canary (#44, ADR-0042) carries no owner reference —
  # one cannot cross clusters — so its cleanup is the controller's own:
  # delete on read, the sweep, and this namespace deletion as the last
  # resort. Nothing may outlive the quorum.
  assert "no etcd-version canary pod left on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get pods -A \
        -l etcd-multicluster.managed.openshift.io/canary=etcd-version --no-headers 2>/dev/null | grep -q ."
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
clean_member_data "$(quorum_ns)"

finish

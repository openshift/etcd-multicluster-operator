#!/usr/bin/env bash
# E2E suite: create — apply an EtcdQuorum from scratch and assert a
# healthy 3-member mTLS quorum forms across the data planes (M4 gate).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# The rendered quorum CR (deploy.sh templates the mgmt node IP into
# spec.endpoint; the checked-in sample cannot carry a dynamic address).
RENDERED="$ROOT/harness/state/quorum1.yaml"
[ -f "$RENDERED" ] || fail "quorum template not rendered — run 'make deploy' first"

# Start from a clean slate (also exercises the destroy path).
if kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdquorum "$QUORUM_NAME" >/dev/null 2>&1; then
  log "deleting existing $QUORUM_NAME for a fresh run"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdquorum "$QUORUM_NAME" >/dev/null
  wait_for "old EtcdQuorum removed" 180 \
    bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdquorum '$QUORUM_NAME'"
  wait_namespaces_gone
  clean_member_data "$QUORUM_NAME"
fi

log "applying EtcdQuorum $QUORUM_NAME"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f "$RENDERED" >/dev/null

wait_for "QuorumHealthy=True" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdquorum $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# --- assertions -----------------------------------------------------------
CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdquorum "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"
NODE1="$(node_ip dp1)"; NODE2="$(node_ip dp2)"; NODE3="$(node_ip dp3)"

for dp in dp1 dp2 dp3; do
  assert "QuorumMember $QUORUM_NAME-$dp exists on $dp" \
    kubectl --context "$(kctx "$dp")" -n "$QUORUM_NAME" get quorummember "$QUORUM_NAME-$dp"
done
assert "3 member pods Running/Ready on their nodes" bash -c "
  [ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get pod $QUORUM_NAME-dp1 -o jsonpath='{.status.phase}')\" = Running ] &&
  [ \"\$(kubectl --context $(kctx dp2) -n $QUORUM_NAME get pod $QUORUM_NAME-dp2 -o jsonpath='{.status.phase}')\" = Running ] &&
  [ \"\$(kubectl --context $(kctx dp3) -n $QUORUM_NAME get pod $QUORUM_NAME-dp3 -o jsonpath='{.status.phase}')\" = Running ]"
assert "dp1 member pod is hostNetwork on dp1-control-plane" \
  bash -c "[ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get pod $QUORUM_NAME-dp1 -o jsonpath='{.spec.hostNetwork}')\" = true ] &&
           [ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get pod $QUORUM_NAME-dp1 -o jsonpath='{.spec.nodeName}')\" = dp1-control-plane ]"

# Members run the digest-pinned OKD origin-etcd image directly, straight
# from the ladder in lib.sh — no local operand build (#16).
for dp in dp1 dp2 dp3; do
  assert "member pod on $dp runs the digest-pinned origin-etcd image" \
    bash -c "[ \"\$(kubectl --context $(kctx $dp) -n $QUORUM_NAME get pod $QUORUM_NAME-$dp \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].image}')\" = '$ETCD_IMAGE_V1' ]"
done

MEMBERS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json)"
assert "member list has exactly 3 voters" \
  bash -c "[ \"\$(echo '$MEMBERS' | jq '.members | length')\" = 3 ] &&
           [ \"\$(echo '$MEMBERS' | jq '[.members[] | select(.isLearner)] | length')\" = 0 ]"

healthy_count="$(etcd_client "$CERTDIR" "https://$NODE1:12379" endpoint health --cluster 2>/dev/null | grep -c 'is healthy' || true)"
assert "all 3 endpoints healthy (got $healthy_count)" test "$healthy_count" -eq 3

STATUS_JSON="$(etcd_client "$CERTDIR" "https://$NODE1:12379" endpoint status --cluster -w json)"
assert "endpoint status lists 3 members with a leader" \
  bash -c "echo '$STATUS_JSON' | jq -e 'length == 3 and any(.[]; .Status.leader != 0)' >/dev/null"

etcd_client "$CERTDIR" "$ENDPOINTS" put e2e-create "ok-$$" >/dev/null
roundtrip="$(etcd_client "$CERTDIR" "$ENDPOINTS" get e2e-create --print-value-only)"
assert "put/get roundtrip over mTLS (got '$roundtrip')" test "$roundtrip" = "ok-$$"

# Negative TLS assertions (ADR-0003 enforced end to end).
assert "client without cert is rejected" \
  bash -c "! ETCDCTL_API=3 etcdctl --endpoints=https://$NODE1:12379 \
             --cacert='$CERTDIR/ca.crt' get e2e-create >/dev/null 2>&1"
assert "plain HTTP is rejected" \
  bash -c "! curl -sf -m 5 http://$NODE1:12379/health"

finish

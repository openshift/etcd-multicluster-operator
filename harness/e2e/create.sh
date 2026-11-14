#!/usr/bin/env bash
# E2E suite: create — apply an EtcdCluster from scratch and assert a
# healthy 3-member mTLS quorum forms across the data planes (M4 gate).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# The rendered quorum CR (deploy.sh templates the mgmt node IP into
# spec.endpoint; the checked-in sample cannot carry a dynamic address).
RENDERED="$ROOT/harness/state/cluster1.yaml"
[ -f "$RENDERED" ] || fail "quorum template not rendered — run 'make deploy' first"

# Start from a clean slate (also exercises the destroy path).
if kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" >/dev/null 2>&1; then
  log "deleting existing $QUORUM_NAME for a fresh run"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
  wait_for "old EtcdCluster removed" 180 \
    bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$QUORUM_NAME'"
  wait_namespaces_gone
  clean_member_data "$QUORUM_NAME"
fi

log "applying EtcdCluster $QUORUM_NAME"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f "$RENDERED" >/dev/null

wait_for "QuorumHealthy=True" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# --- assertions -----------------------------------------------------------
assert_placement "launch"
assert "spec.failureDomain is stated explicitly as cluster" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.spec.failureDomain}')\" = cluster ]"
CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"
EP1="${ENDPOINTS%% *}" # per-member ports are assigned dynamically now
# The suite's quorum is index 0 of the fleet's quorum list, so its VIP
# listener port follows the same rule multi.sh uses for later quorums.
EXPECTED_PORT="$(quorum_endpoint_port 0)"
assert "spec.endpoint.port follows the suite's quorum index ($EXPECTED_PORT)" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.spec.endpoint.port}')\" = '$EXPECTED_PORT' ]"

for dp in dp1 dp2 dp3; do
  assert "Member $QUORUM_NAME-$dp exists on $dp" \
    kubectl --context "$(kctx "$dp")" -n "$QUORUM_NAME" get member "$QUORUM_NAME-$dp"
done
assert "3 member pods Running/Ready on their nodes" bash -c "
  [ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get pod $QUORUM_NAME-dp1 -o jsonpath='{.status.phase}')\" = Running ] &&
  [ \"\$(kubectl --context $(kctx dp2) -n $QUORUM_NAME get pod $QUORUM_NAME-dp2 -o jsonpath='{.status.phase}')\" = Running ] &&
  [ \"\$(kubectl --context $(kctx dp3) -n $QUORUM_NAME get pod $QUORUM_NAME-dp3 -o jsonpath='{.status.phase}')\" = Running ]"
# The pod was scheduled before any address existed, so its first incarnation
# carries no node selector: the node it landed on was adopted (create-time
# assertion above: spec.advertisement.nodeName/address == the pod's node and IP).
# A hostPath member's pods created after adoption are required-pinned to it.
assert "dp1 member pod is pod-network and bound to dp1-control-plane (the node its address was adopted from)" \
  bash -c "[ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get pod $QUORUM_NAME-dp1 -o jsonpath='{.spec.hostNetwork}')\" != true ] &&
           [ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get pod $QUORUM_NAME-dp1 -o jsonpath='{.spec.nodeName}')\" = dp1-control-plane ] &&
           [ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get member $QUORUM_NAME-dp1 -o jsonpath='{.spec.advertisement.nodeName}')\" = dp1-control-plane ]"
assert "no member pod carries the peer SAN-verification skip and every member Service is Local" \
  addresses_ok "$QUORUM_NAMESPACE" "$QUORUM_NAME"

# The member's reachable port is the NodePort the plane's API server
# assigned to its Service, published in Member status and
# EtcdCluster status.endpoints — not a fixed literal.
DP1_CLIENT_NODEPORT="$(kubectl --context "$(kctx dp1)" -n "$QUORUM_NAME" get member "$QUORUM_NAME-dp1" \
  -o jsonpath='{.status.clientNodePort}')"
DP1_PEER_NODEPORT="$(kubectl --context "$(kctx dp1)" -n "$QUORUM_NAME" get member "$QUORUM_NAME-dp1" \
  -o jsonpath='{.status.peerNodePort}')"
assert "dp1 Service assigned NodePorts ($DP1_CLIENT_NODEPORT/$DP1_PEER_NODEPORT)" bash -c "
  [ -n '$DP1_CLIENT_NODEPORT' ] && [ -n '$DP1_PEER_NODEPORT' ] &&
  [ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get service $QUORUM_NAME-dp1 \
      -o jsonpath='{.spec.ports[?(@.name==\"client\")].nodePort}')\" = '$DP1_CLIENT_NODEPORT' ] &&
  [ \"\$(kubectl --context $(kctx dp1) -n $QUORUM_NAME get service $QUORUM_NAME-dp1 \
      -o jsonpath='{.spec.ports[?(@.name==\"peer\")].nodePort}')\" = '$DP1_PEER_NODEPORT' ]"
assert "status.endpoints carries the assigned client NodePort ($EP1)" \
  bash -c "echo '$EP1' | grep -q ':${DP1_CLIENT_NODEPORT}\$'"

# Members run the digest-pinned OKD origin-etcd image directly, straight
# from the ladder in lib.sh — no local operand build (#16). The template
# now creates at the ladder's bottom rung V0 (#42, ADR-0038); the update
# suite rolls up from here.
for dp in dp1 dp2 dp3; do
  assert "member pod on $dp runs the digest-pinned origin-etcd image" \
    bash -c "[ \"\$(kubectl --context $(kctx $dp) -n $QUORUM_NAME get pod $QUORUM_NAME-$dp \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].image}')\" = '$ETCD_IMAGE_V0' ]"
done

MEMBERS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json)"
assert "member list has exactly 3 voters" \
  bash -c "[ \"\$(echo '$MEMBERS' | jq '.members | length')\" = 3 ] &&
           [ \"\$(echo '$MEMBERS' | jq '[.members[] | select(.isLearner)] | length')\" = 0 ]"

healthy_count="$(etcd_client "$CERTDIR" "$ENDPOINTS" endpoint health --cluster 2>/dev/null | grep -c 'is healthy' || true)"
assert "all 3 endpoints healthy (got $healthy_count)" test "$healthy_count" -eq 3

STATUS_JSON="$(etcd_client "$CERTDIR" "$ENDPOINTS" endpoint status --cluster -w json)"
assert "endpoint status lists 3 members with a leader" \
  bash -c "echo '$STATUS_JSON' | jq -e 'length == 3 and any(.[]; .Status.leader != 0)' >/dev/null"

etcd_client "$CERTDIR" "$ENDPOINTS" put e2e-create "ok-$$" >/dev/null
roundtrip="$(etcd_client "$CERTDIR" "$ENDPOINTS" get e2e-create --print-value-only)"
assert "put/get roundtrip over mTLS (got '$roundtrip')" test "$roundtrip" = "ok-$$"

# Negative TLS assertions (ADR-0003 enforced end to end).
assert "client without cert is rejected" \
  bash -c "! ETCDCTL_API=3 etcdctl --endpoints=$EP1 \
             --cacert='$CERTDIR/ca.crt' get e2e-create >/dev/null 2>&1"
assert "plain HTTP is rejected" \
  bash -c "! curl -sf -m 5 http://${EP1#https://}/health"

finish

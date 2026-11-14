#!/usr/bin/env bash
# E2E suite: scale — a single-member quorum grows to three via learner
# joins and shrinks back to one via member removal (M8, ADR-0019), under
# a continuous writer. Durability and availability are asserted across
# both directions. Leaves a healthy 1-member cluster1 for destroy.sh.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"

# Start from a clean slate.
if kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" >/dev/null 2>&1; then
  log "deleting existing $QUORUM_NAME for a fresh run"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
  wait_for "old EtcdCluster removed" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$QUORUM_NAME'"
  wait_namespaces_gone
fi
# Always clear member data, not only after a delete: a previous run that
# already lost its EtcdCluster can still leave a WAL behind (an abandoned
# cleanup releases the finalizer by design), and a stale WAL poisons the
# fresh single-member quorum so it campaigns for peers that no longer
# exist. The wipe is a no-op when there is nothing to remove.
clean_member_data "$QUORUM_NAME"

log "creating $QUORUM_NAME with a single member on dp1"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_NAME
spec:
  members: 1
  image: ${ETCD_IMAGE_V1}
  etcdVersion: "${ETCD_VERSION_V1}"
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
    port: $(quorum_endpoint_port 0)
  dataplanes:
    - name: dp1
EOF

wait_for "single-member quorum healthy" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

assert_placement "single-member launch"

CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"

members_json() { etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json; }
assert "starts as exactly 1 voter" \
  bash -c "[ \"\$(echo '$(members_json)' | jq '.members | length')\" = 1 ] && [ \"\$(echo '$(members_json)' | jq '[.members[] | select(.isLearner)] | length')\" = 0 ]"

etcd_client "$CERTDIR" "$ENDPOINTS" put counter "seed-$$" >/dev/null
log "seeded counter=seed-$$"

# Continuous writer across both scale operations.
RESULTS="$(mktemp /tmp/quorum-scale-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$ENDPOINTS" "$RESULTS" &
WRITER_PID=$!
trap 'kill -TERM $WRITER_PID 2>/dev/null || true' EXIT
log "writer started (pid $WRITER_PID)"

# --- grow 1 -> 3 ----------------------------------------------------------
log "growing to 3 members"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge -p '{
  "spec": {"members": 3, "dataplanes": [
    {"name": "dp1"}, {"name": "dp2"}, {"name": "dp3"}
  ]}}' >/dev/null

wait_for "grown quorum healthy on 3 members" 600 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.memberStatuses[*].health}')\" = 'Healthy Healthy Healthy' ]"

assert_placement "after growth"
GROW_JSON="$(members_json)"
assert "grown to exactly 3 voters, no learners" \
  bash -c "echo '$GROW_JSON' | jq -e '(.members | length) == 3 and ([.members[] | select(.isLearner == true)] | length) == 0' >/dev/null"

# --- shrink 3 -> 1 --------------------------------------------------------
log "shrinking back to 1 member (dp1 survives)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge -p '{
  "spec": {"members": 1, "dataplanes": [
    {"name": "dp1"}
  ]}}' >/dev/null

wait_for "shrunk quorum healthy on 1 member" 600 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.memberStatuses[*].dataPlane}')\" = dp1 ]"

assert_placement "after shrink"
SHRINK_JSON="$(members_json)"
assert "shrunk to exactly 1 voter (the survivor, cluster1-dp1)" \
  bash -c "echo '$SHRINK_JSON' | jq -e '(.members | length) == 1 and .members[0].name == \"cluster1-dp1\" and ([.members[] | select(.isLearner == true)] | length) == 0' >/dev/null"

# Namespace deletion on the removed planes is asynchronous — wait it out.
for dp in dp2 dp3; do
  wait_for "removed data plane $dp projection gone" 120 \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
  assert "removed data plane $dp projection is gone" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
done

# --- flip back mid-growth, then rejoin (ADR-0019 hardening) ---------------
log "growing again to 3, then flipping back mid-growth"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge -p '{
  "spec": {"members": 3, "dataplanes": [
    {"name": "dp1"}, {"name": "dp2"}, {"name": "dp3"}
  ]}}' >/dev/null
# Land mid-growth: the reconcile starts within ~1s, and each member's
# learner add + projection takes several seconds.
sleep 3
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge -p '{
  "spec": {"members": 1, "dataplanes": [
    {"name": "dp1"}
  ]}}' >/dev/null
FLIPBACK_GEN="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath='{.metadata.generation}')"

# The regrow is deliberately left un-observed, so the object still
# carries the healthy-on-1 status of the first shrink — matching this
# wait's target. Gate on the controller having observed the flip-back
# generation before trusting the condition, or the membership sample
# below races the still-running grow reconcile.
wait_for "flipped-back quorum healthy on 1 member" 600 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.observedGeneration}')\" -ge '$FLIPBACK_GEN' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.memberStatuses[*].dataPlane}')\" = dp1 ]"

assert_placement "after flip-back"
FLIP_JSON="$(members_json)"
assert "flip-back converged to exactly 1 voter" \
  bash -c "echo '$FLIP_JSON' | jq -e '(.members | length) == 1 and .members[0].name == \"cluster1-dp1\"' >/dev/null"

for dp in dp2 dp3; do
  wait_for "flip-back left no orphaned projection on $dp" 300 \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
  assert "flip-back left no orphaned projection on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
done

log "rejoining removed data planes (stale data auto-cleaned)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge -p '{
  "spec": {"members": 3, "dataplanes": [
    {"name": "dp1"}, {"name": "dp2"}, {"name": "dp3"}
  ]}}' >/dev/null

wait_for "rejoined quorum healthy on 3 members" 600 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.memberStatuses[*].health}')\" = 'Healthy Healthy Healthy' ]"

assert_placement "after rejoin"
REJOIN_JSON="$(members_json)"
assert "rejoined to exactly 3 voters, no learners" \
  bash -c "echo '$REJOIN_JSON' | jq -e '(.members | length) == 3 and ([.members[] | select(.isLearner == true)] | length) == 0' >/dev/null"

# --- writer results -------------------------------------------------------
kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2)"
FAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2)"
LAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2)"
log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"

assert "writer made progress through both operations (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 20
assert "write failures bounded across scale up and down (got ${FAILURES:-unknown})" \
  bash -c "[ '${FAILURES:-99}' -le 3 ]"

FINAL="$(etcd_client "$CERTDIR" "$ENDPOINTS" get counter --print-value-only)"
assert "data durable across growth and shrink (got '$FINAL', >= '${LAST:-?}')" \
  test "$FINAL" -ge "${LAST:-0}"

finish

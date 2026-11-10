#!/usr/bin/env bash
# AWS fleet e2e: launch — create an EtcdCluster from a clean slate and
# assert its members come up Running on ordinary workers and the etcd
# cluster is healthy (#7). Usage: launch.sh one|three
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"
profile "${1:-}"

assert "all data planes registered Ready" bash -c "
  for dp in dp1 dp2 dp3 dp4; do
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt get dataplane \$dp \
        -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ] || exit 1
  done"

# Clean slate: a previous run's cluster, namespaces and node data.
if cluster_exists; then
  log "removing existing $NAME for a fresh run"
  teardown_cluster
fi
for dp in "${PLANES[@]}"; do wipe_data_dir "$dp"; done

# The client endpoint declared on the cluster: ONE listener port on the
# fleet-shared internal NLB (harness/aws/nlb.sh, ADR-0010/0030), created
# before the cluster so its DNS name is in spec.endpoint from the start
# and lands on every member serving certificate as a SAN — a later host
# change would re-issue them all. Ports are sequential from 2379; the
# first quorum keeps 2379. The NLB is harness-owned (provider: external);
# targets are synced from status.endpoints once the members exist.
# LAUNCH_NLB=0 falls back to the first member's node IP and patches its
# assigned NodePort into spec.endpoint.port after launch (cert SANs are
# host-based; the port change re-issues nothing).
NLB="$(dirname "$0")/../nlb.sh"
ENDPOINT_PORT="${ENDPOINT_PORT:-2379}"
if [ "${LAUNCH_NLB:-1}" = 1 ]; then
  "$NLB" up >/dev/null
  ENDPOINT_HOST="$("$NLB" dns)"
  [ -n "$ENDPOINT_HOST" ] || fail "fleet NLB has no DNS name"
else
  ENDPOINT_HOST="$(dp_node_ip dp1)"
fi
log "endpoint: $ENDPOINT_HOST:$ENDPOINT_PORT"
dataplanes=""
for dp in "${PLANES[@]}"; do dataplanes="$dataplanes
    - name: $dp"; done

log "creating EtcdCluster $NAME (${#PLANES[@]} member(s): ${PLANES[*]})"
START="$(date +%s)"
kc mgmt -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $NAME
  namespace: $QUORUM_NAMESPACE
spec:
  members: ${#PLANES[@]}
  image: $OPERAND
  etcdVersion: "$OPERAND_VERSION"
  endpoint:
    host: $ENDPOINT_HOST
    port: $ENDPOINT_PORT
  dataplanes:$dataplanes
YAML

wait_for "QuorumHealthy=True" 900 bash -c "
  [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
log "healthy $(( $(date +%s) - START ))s after apply"
if [ "${LAUNCH_NLB:-1}" = 1 ]; then
  "$NLB" attach "$NAME" >/dev/null
  "$NLB" sync "$NAME" >/dev/null
  "$NLB" wait "$NAME" >/dev/null
  log "NLB listener :$ENDPOINT_PORT healthy $(( $(date +%s) - START ))s after apply"
else
  # No NLB: the member's client NodePort is only known now. Endpoint ports
  # are not in certificate SANs, so patching it re-issues nothing.
  actual_port="$(url_port "$(member_client_endpoint dp1)")"
  [ -n "$actual_port" ] || fail "dp1 member publishes no client endpoint"
  kc mgmt -n "$QUORUM_NAMESPACE" patch etcdcluster "$NAME" --type=merge \
    -p "{\"spec\":{\"endpoint\":{\"port\":$actual_port}}}" >/dev/null
  ENDPOINT_PORT="$actual_port"
  log "endpoint patched to the dp1 member's assigned NodePort $ENDPOINT_PORT"
fi
wait_for "EndpointReady=True" 300 bash -c "
  [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"EndpointReady\")].status}')\" = True ]"

# --- assertions -----------------------------------------------------------
N="${#PLANES[@]}"
for dp in "${PLANES[@]}"; do
  pod="$(member_pod "$dp")"
  node="$(kc "$dp" get nodes -o jsonpath='{.items[0].metadata.name}')"
  assert "$dp: Member $pod exists" kc "$dp" -n "$NAME" get member "$pod"
  assert "$dp: pod $pod Running and Ready" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get pod $pod \
        -o jsonpath='{.status.phase}/{.status.conditions[?(@.type==\"Ready\")].status}')\" = Running/True ]"
  assert "$dp: pod is pod-network on worker $node" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get pod $pod \
        -o jsonpath='{.spec.hostNetwork}')\" != true ] &&
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get pod $pod \
        -o jsonpath='{.spec.nodeName}')\" = $node ]"
  assert "$dp: node is an ordinary worker (no control-plane label)" bash -c "
    [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get node $node \
        -o jsonpath='{.metadata.labels.node-role\\.kubernetes\\.io/control-plane}')\" ]"
  assert "$dp: pod has no control-plane toleration" bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get pod $pod \
        -o jsonpath='{.spec.tolerations[*].key}' | grep -q control-plane"
  assert "$dp: pod runs the ECR-mirrored operand by digest" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get pod $pod \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].image}')\" = '$OPERAND' ]"
  assert "$dp: data hostPath is the default under /var/lib/kubelet" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get pod $pod \
        -o jsonpath='{.spec.volumes[?(@.name==\"data\")].hostPath.path}')\" = '$DATA_ROOT/$NAME/$pod' ]"
  assert "$dp: member data dir exists on the node" test "$(data_dir_state "$dp")" = present
  CLIENT_NP="$(url_port "$(member_client_endpoint "$dp")")"
  PEER_NP="$(url_port "$(member_peer_endpoint "$dp")")"
  assert "$dp: Service $pod publishes the advertised NodePorts ($CLIENT_NP/$PEER_NP)" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get service $pod \
        -o jsonpath='{.spec.ports[?(@.name==\"client\")].nodePort}')\" = '$CLIENT_NP' ] &&
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get service $pod \
        -o jsonpath='{.spec.ports[?(@.name==\"peer\")].nodePort}')\" = '$PEER_NP' ]"
  assert "$dp: kube-proxy has a ready endpoint for $pod" bash -c "
    [ -n \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $NAME get endpointslice \
        -l 'kubernetes.io/service-name=$pod' -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null)\" ]"
done

MEMBERS="$(etcdctl_in dp1 member list -w json)"
assert "member list has exactly $N voter(s), no learners" bash -c "
  echo '$MEMBERS' | jq -e '(.members | length) == $N and ([.members[] | select(.isLearner)] | length) == 0'"

healthy="$(etcdctl_in dp1 endpoint health --cluster 2>&1 | grep -c 'is healthy' || true)"
assert "all $N endpoint(s) healthy (got $healthy)" test "$healthy" -eq "$N"

STATUS="$(etcdctl_in dp1 endpoint status --cluster -w json)"
assert "endpoint status: $N member(s), one leader, same raft term" bash -c "
  echo '$STATUS' | jq -e 'length == $N and ([.[].Status.leader] | unique | length) == 1
      and (.[0].Status.leader != 0) and ([.[].Status.raftTerm] | unique | length) == 1'"

assert "status.endpoints lists $N client URL(s)" bash -c "
  [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.status.endpoints[*]}' | wc -w)\" = $N ]"
assert "status.endpoints ports are all in the NodePort range ($NODEPORT_RANGE_START-$NODEPORT_RANGE_END)" bash -c "
  for ep in \$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.status.endpoints[*]}'); do
    p=\${ep##*:}
    [ \"\$p\" -ge $NODEPORT_RANGE_START ] && [ \"\$p\" -le $NODEPORT_RANGE_END ] || exit 1
  done"
assert "EndpointReady=True" test "$(condition_status EndpointReady)" = True

echo "-- member list:";  etcdctl_in dp1 member list -w table
echo "-- endpoint status:"; etcdctl_in dp1 endpoint status --cluster -w table
finish

#!/usr/bin/env bash
# AWS fleet e2e: launch — create an EtcdCluster from a clean slate and
# assert its members come up Running on ordinary workers and the etcd
# cluster is healthy (#7). Usage: launch.sh one|three [cluster|clusterZone]
#
# The failure-domain policy (#8, ADR-0036) is the optional second argument,
# or FAILURE_DOMAIN in the environment; the default is cluster, so existing
# callers are unchanged. The policy is immutable, so each launch deletes and
# recreates the profile's cluster; run the suite chain once per policy.
# Under clusterZone the launch is validated zone by zone: each member's
# assigned zone, its advertised node's zone and its pod's zone are one zone,
# distinct across members (assert_placement in lib.sh). Under either policy
# every member must advertise the IP of the node its pod runs on, its Service
# must be Local and no pod may carry the peer SAN skip (ADR-0036): the
# address is adopted after the pod is scheduled, and with no node kept warm a
# launch includes up to one Karpenter node launch per member.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"
profile "${1:-}"
FAILURE_DOMAIN="$(policy_arg "${2:-${FAILURE_DOMAIN:-cluster}}")"

assert "all data planes registered Ready" bash -c "
  for dp in ${DATA_PLANES[*]}; do
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt get dataplane \$dp \
        -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ] || exit 1
  done"

# Clean slate (#39): every harness-owned standing quorum goes, with the
# operators live so their finalizers retire the NLB listeners/target
# groups, the per-quorum namespaces and the member PVCs (this profile's
# own previous cluster included); foreign quorums are never touched.
# This suite's quorum SURVIVES the suite (interactive use: operate.sh
# and stop.sh expect it standing); the chain runner owns its teardown.
# The wipe covers the planes the PREVIOUS run's cluster actually placed
# on — snapshotted before the clean slate deletes the status that names
# them (load-aware placement, #53: any Ready plane, never a fixed set).
WIPE_PLANES=()
if cluster_exists; then
  # shellcheck disable=SC2207 # one plane name per word from the status
  WIPE_PLANES=($(placement_planes "$NAME"))
fi
[ "${#WIPE_PLANES[@]}" -gt 0 ] || WIPE_PLANES=("${DATA_PLANES[@]}")
clear_harness_quorums
for dp in "${WIPE_PLANES[@]}"; do wipe_data_dir "$dp"; done

# The client endpoint is the operator's, never the harness's. With
# provider aws-nlb the control operator owns the fleet's NLB pool, this
# quorum's target group and listener, and renders one TargetGroupBinding
# per member; each plane's AWS Load Balancer Controller reconciles those
# into pod-IP registrations (ADR-0031 D1-D3). Neither spec.endpoint.host nor
# a port is declared (#36, ADR-0043): the operator picks the slot (lowest
# free port on the lowest NLB with room) and publishes the consumer URL in
# status.endpoint, and that DNS name lands on every member serving
# certificate as a SAN. `launch one` and `launch three` coexist: they no
# longer fight over 2379.
NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"
log "endpoint: provider aws-nlb, port assigned by the operator"

# No planes are named in the spec: placement is the control operator's,
# selected from the Ready Dataplanes and reported in
# status.placement.current (#42, ADR-0039). Selection is load-aware
# (#53, ADR-0048): the least-loaded eligible (plane, zone) slots, so the
# founding set is whatever the fleet's live load says — read back below
# into PLACED and asserted there, never assumed by name.
log "creating EtcdCluster $NAME (${#PLANES[@]} member(s), placement load-aware and control-selected; failureDomain $FAILURE_DOMAIN)"
START="$(date +%s)"
kc mgmt -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $NAME
  namespace: $QUORUM_NAMESPACE
  labels:
    # Harness-owned (#18 steer): lets fleet-wide listings ignore foreign
    # quorums on the shared fleet.
    harness-quorum: "true"
spec:
  members: ${#PLANES[@]}
  image: $OPERAND
  deliveredVersion: "$OPERAND_DELIVERED_VERSION"
  failureDomain: $FAILURE_DOMAIN
  endpoint:
    provider: aws-nlb
YAML

# Every member pod is created pending: each plane launches its node on
# demand (about NODE_LAUNCH_S, in parallel across planes), then the pod is
# scheduled, its address adopted, a certificate issued and etcd started —
# and a hostPath/PVC pod also waits for the kubelet to project the
# bootstrap file. The budget leaves room for a slow launch and a retry.
wait_for "QuorumHealthy=True" "$((5 * NODE_LAUNCH_S))" bash -c "
  [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
log "healthy $(( $(date +%s) - START ))s after apply"
# EndpointReady carries the listener + target health; the wait below is
# the read-only AWS confirmation the harness asserts on (nlb.sh never
# mutates the fleet).
wait_endpoint_ready 600
"$NLB" wait "$NAME" >/dev/null
ENDPOINT="$(quorum_endpoint "$NAME")"
log "endpoint $ENDPOINT healthy $(( $(date +%s) - START ))s after apply"

# --- assertions -----------------------------------------------------------
N="${#PLANES[@]}"
assert "spec.failureDomain is $FAILURE_DOMAIN as declared" bash -c "
  [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.spec.failureDomain}')\" = '$FAILURE_DOMAIN' ]"
assert "status.placement.current counts spec.members and equals target (settled)" \
  placement_settled "$NAME"
assert_placement "launch"
# The placed planes are read from the quorum's own status (load-aware
# selection, #53): every per-plane assertion below runs against them,
# never the profile's names.
# shellcheck disable=SC2207 # one plane name per word from the status
mapfile -t PLACED < <(placement_planes "$NAME")
[ "${#PLACED[@]}" -eq "$N" ] \
  || fail "$NAME placed ${#PLACED[@]} member(s), expected $N (status.placement.current: ${PLACED[*]:-none})"
log "$NAME placed on: ${PLACED[*]}"
for dp in "${PLACED[@]}"; do
  pod="$(member_pod "$dp")"
  # A plane runs whatever nodes Karpenter launched: the member's own node,
  # not the plane's first one.
  node="$(member_pod_node "$dp")"
  assert "$dp: Member $pod exists" kc "$dp" -n "$(fleet_ns_of)" get member "$pod"
  assert "$dp: pod $pod Running and Ready" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
        -o jsonpath='{.status.phase}/{.status.conditions[?(@.type==\"Ready\")].status}')\" = Running/True ]"
  assert "$dp: pod is pod-network on worker $node" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
        -o jsonpath='{.spec.hostNetwork}')\" != true ] &&
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
        -o jsonpath='{.spec.nodeName}')\" = $node ]"
  assert "$dp: node is an ordinary worker (no control-plane label)" bash -c "
    [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get node $node \
        -o jsonpath='{.metadata.labels.node-role\\.kubernetes\\.io/control-plane}')\" ]"
  if [ "$FAILURE_DOMAIN" = clusterZone ]; then
    zone="$(member_spec "$dp" zone)"
    assert "$dp: Member.spec.zone is set ($zone) and the pod's zone nodeSelector matches it" bash -c "
      [ -n '$zone' ] &&
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
          -o jsonpath='{.spec.nodeSelector.topology\\.kubernetes\\.io/zone}')\" = '$zone' ]"
    assert "$dp: advertised node $(member_spec "$dp" advertisement.nodeName) is the pod's node, in the member's zone" bash -c "
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get node $(member_spec "$dp" advertisement.nodeName) \
          -o jsonpath='{.metadata.labels.topology\\.kubernetes\\.io/zone}')\" = '$zone' ]"
  fi
  assert "$dp: advertisement.address == the pod's node IP ($(member_spec "$dp" advertisement.address))" member_address_ok "$dp"
  assert "$dp: Service $pod is Local and no pod flag skips the peer SAN check" member_posture_ok "$dp"
  assert "$dp: pod has no control-plane toleration" bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
        -o jsonpath='{.spec.tolerations[*].key}' | grep -q control-plane"
  assert "$dp: pod runs the ECR-mirrored operand by digest" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].image}')\" = '$OPERAND' ]"
  # Storage follows the Dataplane's backing (#13, ADR-0032): a plane with a
  # data claim template places PVC-backed, unpinned members; a plane
  # without one places hostPath members pinned to their node.
  if [ -n "$(kc mgmt get dataplane "$dp" -o jsonpath='{.spec.volumeClaimTemplates[*].name}' 2>/dev/null)" ]; then
    assert "$dp: data claim $pod-data is Bound on $MEMBER_STORAGE_CLASS" bash -c "
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pvc $pod-data \
          -o jsonpath='{.status.phase}/{.spec.storageClassName}')\" = 'Bound/$MEMBER_STORAGE_CLASS' ]"
    assert "$dp: pod mounts claim $pod-data as its data volume (no hostPath)" bash -c "
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
          -o jsonpath='{.spec.volumes[?(@.name==\"data\")].persistentVolumeClaim.claimName}')\" = '$pod-data' ] &&
      [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
          -o jsonpath='{.spec.volumes[?(@.name==\"data\")].hostPath.path}')\" ]"
    assert "$dp: PVC-backed pod is unpinned (no hostname nodeSelector)" bash -c "
      [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
          -o jsonpath='{.spec.nodeSelector.kubernetes\.io/hostname}')\" ]"
  else
    assert "$dp: data hostPath is the default under /var/lib/kubelet" bash -c "
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
          -o jsonpath='{.spec.volumes[?(@.name==\"data\")].hostPath.path}')\" = '$DATA_ROOT/$(fleet_ns_of)/$pod' ]"
    assert "$dp: member data dir exists on the node" test "$(data_dir_state "$dp")" = present
  fi
  CLIENT_NP="$(url_port "$(member_client_endpoint "$dp")")"
  PEER_NP="$(url_port "$(member_peer_endpoint "$dp")")"
  assert "$dp: Service $pod publishes the advertised NodePorts ($CLIENT_NP/$PEER_NP)" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get service $pod \
        -o jsonpath='{.spec.ports[?(@.name==\"client\")].nodePort}')\" = '$CLIENT_NP' ] &&
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get service $pod \
        -o jsonpath='{.spec.ports[?(@.name==\"peer\")].nodePort}')\" = '$PEER_NP' ]"
  assert "$dp: kube-proxy has a ready endpoint for $pod" bash -c "
    [ -n \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get endpointslice \
        -l 'kubernetes.io/service-name=$pod' -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null)\" ]"
done

MEMBERS="$(etcdctl_in "${PLACED[0]}" member list -w json)"
assert "member list has exactly $N voter(s), no learners" bash -c "
  echo '$MEMBERS' | jq -e '(.members | length) == $N and ([.members[] | select(.isLearner)] | length) == 0'"

healthy="$(etcdctl_in "${PLACED[0]}" endpoint health --cluster 2>&1 | grep -c 'is healthy' || true)"
assert "all $N endpoint(s) healthy (got $healthy)" test "$healthy" -eq "$N"

STATUS="$(etcdctl_in "${PLACED[0]}" endpoint status --cluster -w json)"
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
assert "status.endpoint is the pool slot AWS holds for $NAME, port in $ENDPOINT_PORT_RANGE (got $ENDPOINT)" \
  endpoint_is_pool_slot "$NAME"
assert "spec.endpoint.host is empty for provider aws-nlb (resolved in status only)" bash -c "
  [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.spec.endpoint.host}')\" ]"
assert "target group targets are the member pod IPs on :2379 (got $(nlb_targets "$NAME" | paste -sd, -))" \
  tg_tracks_pods "$NAME"

echo "-- member list:";  etcdctl_in "${PLACED[0]}" member list -w table
echo "-- endpoint status:"; etcdctl_in "${PLACED[0]}" endpoint status --cluster -w table
finish

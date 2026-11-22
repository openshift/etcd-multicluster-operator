#!/usr/bin/env bash
# AWS fleet e2e: readvertise — a PVC-backed member whose node is destroyed
# re-advertises on its replacement node's new IP, in the SAME zone, without
# being replaced and without losing data (#8, ADR-0036 I4). CODE ONLY until
# the supervisor runs it at the cue point.
#
# Shape: members=3 on dp1,dp2,dp3 under clusterZone (FAILURE_DOMAIN can pick
# cluster instead), spare plane dp4 hosting the client. The act:
#   1. note the victim member's zone, node, node IP, data volume, etcd member
#      ID and the Member's UID;
#   2. delete the NodeClaim that hosts its pod (Karpenter drains and
#      terminates the node — the scheduled-expiry / consolidation event);
#   3. the member operator recreates the pod; the Member's zone selector and
#      the bound EBS volume's topology keep it in the same zone, so Karpenter
#      launches a replacement node THERE (about NODE_LAUNCH_S);
#   4. nothing edits the EtcdCluster: the control operator sees the pod's node
#      IP differ from the adopted address, re-issues the certificate,
#      MemberUpdates the peer URL through the healthy quorum and projects the
#      new address; the pod's gate starts etcd on it.
# Asserted: the new IP was adopted (spec, status and pod agree), same zone
# (every placement invariant, assert_placement), the SAN check ON (Local, no
# skip flag), the same volume, Member and etcd member ID (re-advertised, not
# replaced), peer URL updated in etcd's own member list, quorum healthy, the
# NLB targets follow the pod, and zero data loss under a continuous writer.
# Write failures are RECORDED and bounded, not zero: the victim is hard-down
# until its replacement node is Ready and the NLB needs its health-check
# floor to stop sending new connections to it (ADR-0029); data integrity is
# the gate.
#
# AWS is untouched except the NodeClaim delete, which is a Kubernetes object
# of the plane's own Karpenter.
#
# Usage: readvertise.sh        (FAILURE_DOMAIN=cluster|clusterZone, default
#                               clusterZone; builds and removes its own quorum)
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

NAME=eqo-readv
PLANES=(dp1 dp2 dp3)
SPARE=dp4
FAILURE_DOMAIN="$(policy_arg "${FAILURE_DOMAIN:-clusterZone}")"
NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"
# Drain + node termination + launch + kubelet join + the bootstrap file
# reaching the pod + etcd starting and catching up.
REJOIN_BUDGET_S=$((6 * NODE_LAUNCH_S))
MAX_WRITE_FAILURES="${MAX_WRITE_FAILURES:-40}"

plane_ready() { [ "$(kc mgmt get dataplane "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
healthy() { [ "$(condition_status QuorumHealthy)" = True ]; }

for dp in "${DATA_PLANES[@]}"; do
  assert "dataplane $dp registered Ready" plane_ready "$dp"
done

# --- clean slate ------------------------------------------------------------
# Every harness-owned standing quorum goes, with the operators live so
# their finalizers do the cleaning (#39); foreign quorums are never
# touched. The namespace deletes and data wipes below are the belt and
# braces for this suite's own name.
clear_harness_quorums
for dp in "${DATA_PLANES[@]}"; do
  kc "$dp" delete namespace "$NAME" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  wipe_data_dir "$dp"
done

# --- launch --------------------------------------------------------------------
# No planes are named: placement is the control operator's (#42,
# ADR-0039); the founding set is the first eligible planes in name order
# — PLANES on this fleet.
log "creating $NAME, ${#PLANES[@]} members (failureDomain $FAILURE_DOMAIN, port assigned by the operator)"
kc mgmt -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $NAME
  namespace: $QUORUM_NAMESPACE
  labels:
    harness-quorum: "true"
spec:
  members: ${#PLANES[@]}
  image: $OPERAND
  deliveredVersion: "$OPERAND_DELIVERED_VERSION"
  failureDomain: $FAILURE_DOMAIN
  endpoint:
    provider: aws-nlb
YAML
wait_for "$NAME QuorumHealthy=True" "$((5 * NODE_LAUNCH_S))" healthy
wait_endpoint_ready 600
"$NLB" wait "$NAME" >/dev/null
assert_placement "launch ($FAILURE_DOMAIN)"

# --- client + writer on dp4 -----------------------------------------------------
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; kc "$SPARE" delete namespace "$CLIENT_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT
for k in ca.crt tls.crt tls.key; do
  kc mgmt -n "$QUORUM_NAMESPACE" get secret "$NAME-client-tls" -o jsonpath="{.data.${k//./\\.}}" | base64 -d > "$TMP/$k"
  [ -s "$TMP/$k" ] || fail "client secret lacks $k"
done
kc "$SPARE" delete namespace "$CLIENT_NS" --ignore-not-found --wait >/dev/null
kc "$SPARE" create namespace "$CLIENT_NS" >/dev/null
kc "$SPARE" -n "$CLIENT_NS" create secret generic client-tls \
  --from-file="$TMP/ca.crt" --from-file="$TMP/tls.crt" --from-file="$TMP/tls.key" >/dev/null
kc "$SPARE" -n "$CLIENT_NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: etcd-client, namespace: $CLIENT_NS}
spec:
  terminationGracePeriodSeconds: 0
  containers:
  - name: etcdctl
    image: $OPERAND
    command: ["/bin/sh", "-c", "sleep 3600"]
    volumeMounts:
    - {name: certs, mountPath: /certs, readOnly: true}
  volumes:
  - name: certs
    secret: {secretName: client-tls}
YAML
# dp4 keeps no warm node (ADR-0036): the pending client pod makes Karpenter
# launch one.
kc "$SPARE" -n "$CLIENT_NS" wait --for=condition=Ready pod/etcd-client --timeout="$((2 * NODE_LAUNCH_S))s" >/dev/null

VIP="$(quorum_endpoint "$NAME")"
etcdc() { # etcdc <endpoints> <etcdctl args...> — in the client pod, client mTLS
  local eps="$1"; shift
  kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- /usr/bin/etcdctl \
    --endpoints="$eps" --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key --command-timeout=10s "$@"
}
cur_eps() { kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o jsonpath='{.status.endpoints[*]}'; }
members_json() { etcdc "$(cur_eps | tr ' ' ',')" member list -w json; }

cat > "$TMP/writer.sh" <<'WSH'
i=0
while :; do
  i=$((i + 1))
  if /usr/bin/etcdctl --endpoints="$VIP" --cacert=/certs/ca.crt --cert=/certs/tls.crt \
      --key=/certs/tls.key --command-timeout=5s put "/eqo/readv/$i" "$i" >/dev/null 2>&1; then
    echo "ok $i"
  else
    echo "fail $i"
  fi
  sleep 0.5
done
WSH
kc "$SPARE" -n "$CLIENT_NS" exec -i etcd-client -- sh -c 'cat > /tmp/writer.sh' < "$TMP/writer.sh"
kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- sh -c \
  "VIP='$VIP' nohup sh /tmp/writer.sh >/tmp/writer.log 2>&1 & sleep 1; echo started"
sleep 10
etcdc "$VIP" put readvertise-marker "before-$$" >/dev/null

# --- baseline of the victim --------------------------------------------------------
VICTIM="${PLANES[1]}"
# The member's name is not its plane (ND11): read it from placement.
MEMBER="$(member_pod "$VICTIM")"
[ -n "$MEMBER" ] || fail "no member placed on $VICTIM (status.placement.current)"
[ -n "$(kc mgmt get dataplane "$VICTIM" -o jsonpath='{.spec.volumeClaimTemplates[*].name}')" ] \
  || fail "precondition: $VICTIM carries no data claim template, so its member is hostPath (a node loss is a replacement, not a re-advertise)"
OLD_NODE="$(member_pod_node "$VICTIM")"
OLD_IP="$(member_spec "$VICTIM" advertisement.address)"
OLD_ZONE="$(node_zone_of "$VICTIM" "$OLD_NODE")"
POLICY_ZONE="$(member_spec "$VICTIM" zone)"
MEMBER_UID="$(kc "$VICTIM" -n "$NAME" get member "$MEMBER" -o jsonpath='{.metadata.uid}')"
PV="$(kc "$VICTIM" -n "$NAME" get pvc "$MEMBER-data" -o jsonpath='{.spec.volumeName}')"
PEER_PORT="$(kc "$VICTIM" -n "$NAME" get member "$MEMBER" -o jsonpath='{.status.peerNodePort}')"
OLD_ETCD_ID="$(members_json | jq -r --arg n "$MEMBER" '.members[] | select(.name == $n) | .ID')"
[ -n "$PV" ] && [ -n "$OLD_ETCD_ID" ] && [ -n "$OLD_IP" ] || fail "no baseline for $MEMBER (pv '$PV', etcd ID '$OLD_ETCD_ID', ip '$OLD_IP')"
if [ "$FAILURE_DOMAIN" = clusterZone ]; then
  assert "baseline: $MEMBER's zone ($POLICY_ZONE) is its node's zone ($OLD_ZONE)" test "$POLICY_ZONE" = "$OLD_ZONE"
fi
NODECLAIM="$(kc "$VICTIM" get nodeclaims -o json | jq -r --arg n "$OLD_NODE" '.items[] | select(.status.nodeName == $n) | .metadata.name' | head -1 || true)"
[ -n "$NODECLAIM" ] || fail "no NodeClaim hosts node $OLD_NODE on $VICTIM"
others="$(kc "$VICTIM" get pods -A --field-selector "spec.nodeName=$OLD_NODE" \
  -l 'app.kubernetes.io/name=etcd-member' -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {end}' || true)"
log "victim $MEMBER: node $OLD_NODE ($OLD_IP, $OLD_ZONE), volume $PV, etcd ID $OLD_ETCD_ID, NodeClaim $NODECLAIM; member pods on the node: ${others:-none}"

# --- the act: the node is destroyed ------------------------------------------------
kc "$VICTIM" delete nodeclaim "$NODECLAIM" --wait=false >/dev/null
log "deleted NodeClaim $NODECLAIM; waiting for the replacement node and the re-advertise"

new_address() { [ -n "$(member_spec "$VICTIM" advertisement.address)" ] && [ "$(member_spec "$VICTIM" advertisement.address)" != "$OLD_IP" ]; }
wait_for "$MEMBER adopted a new address (spec.advertisement.address != $OLD_IP)" "$REJOIN_BUDGET_S" new_address
wait_for "$NAME QuorumHealthy=True after the re-advertise" "$REJOIN_BUDGET_S" healthy
NEW_IP="$(member_spec "$VICTIM" advertisement.address)"
NEW_NODE="$(member_pod_node "$VICTIM")"
wait_endpoint_ready 600
"$NLB" wait "$NAME" >/dev/null

# --- assertions ------------------------------------------------------------------------
assert "the member runs on a new node ($OLD_NODE -> $NEW_NODE)" test "$NEW_NODE" != "$OLD_NODE"
assert "the address moved ($OLD_IP -> $NEW_IP)" test "$NEW_IP" != "$OLD_IP"
assert "advertisement.address == the pod's new node IP ($NEW_IP)" member_address_ok "$VICTIM"
assert "Service is Local and no pod flag skips the peer SAN check" member_posture_ok "$VICTIM"
assert "the replacement node is in the SAME zone ($OLD_ZONE)" test "$(node_zone_of "$VICTIM" "$NEW_NODE")" = "$OLD_ZONE"
assert "Member.spec.zone is unchanged ($POLICY_ZONE)" test "$(member_spec "$VICTIM" zone)" = "$POLICY_ZONE"
# Every invariant at once, after the move: distinct planes, and under
# clusterZone distinct zones with spec.zone == advertised node zone == pod
# node zone for every member, plus address == node IP and Local everywhere.
assert_placement "after the re-advertise"
assert "same data volume ($PV): the claim followed the pod, nothing was recreated" \
  test "$(kc "$VICTIM" -n "$NAME" get pvc "$MEMBER-data" -o jsonpath='{.spec.volumeName}')" = "$PV"
assert "same Member object (re-advertised, not replaced)" \
  test "$(kc "$VICTIM" -n "$NAME" get member "$MEMBER" -o jsonpath='{.metadata.uid}')" = "$MEMBER_UID"

AFTER="$(members_json)"
assert "same etcd member ID ($OLD_ETCD_ID): not removed and re-added" \
  test "$(echo "$AFTER" | jq -r --arg n "$MEMBER" '.members[] | select(.name == $n) | .ID')" = "$OLD_ETCD_ID"
assert "etcd's own member list has the new peer URL https://$NEW_IP:$PEER_PORT (MemberUpdate through the quorum)" \
  bash -c "echo '$AFTER' | jq -e --arg n '$MEMBER' --arg u 'https://$NEW_IP:$PEER_PORT' '.members[] | select(.name == \$n) | .peerURLs | index(\$u) != null' >/dev/null"
assert "3 voters, no learners" \
  bash -c "echo '$AFTER' | jq -e '(.members | length) == 3 and ([.members[] | select(.isLearner)] | length) == 0' >/dev/null"
cert_covers_new_ip() {
  kc "$VICTIM" -n "$NAME" get secret "$MEMBER-tls" -o jsonpath='{.data.tls\.crt}' | base64 -d \
    | openssl x509 -noout -ext subjectAltName | grep -q "IP Address:$NEW_IP"
}
assert "the serving certificate the pod mounts covers $NEW_IP (re-issued)" cert_covers_new_ip
assert "the NLB targets are the member pod IPs on :2379 (the LBC followed the pod)" tg_tracks_pods "$NAME"
assert "EndpointReady=True" test "$(condition_status EndpointReady)" = True

assert "the marker written before the node loss is readable" \
  test "$(etcdc "$VIP" get readvertise-marker --print-value-only)" = "before-$$"
etcdc "$VIP" put readvertise-marker "after-$$" >/dev/null
VICTIM_EP="https://$NEW_IP:$(kc "$VICTIM" -n "$NAME" get member "$MEMBER" -o jsonpath='{.status.clientNodePort}')"
assert "a write after the move reads back from the re-advertised member itself" \
  test "$(etcdc "$VICTIM_EP" get readvertise-marker --print-value-only)" = "after-$$"

# --- writer verdict: zero data loss ----------------------------------------------------------
kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- pkill -f /tmp/writer.sh >/dev/null 2>&1 || true
WLOG="$(kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- cat /tmp/writer.log 2>/dev/null || true)"
OK="$(printf '%s\n' "$WLOG" | grep -c '^ok ' || true)"
BAD="$(printf '%s\n' "$WLOG" | grep -c '^fail ' || true)"
KEYS="$(etcdc "$VIP" get /eqo/readv/ --prefix --keys-only | grep -c . || true)"
log "writer: ok=$OK fail=$BAD keys=$KEYS (failures recorded across the member's outage; bound $MAX_WRITE_FAILURES)"
assert "writer ran across the act (>= 40 acknowledged writes, got ${OK:-0})" test "${OK:-0}" -ge 40
assert "ZERO DATA LOSS: every acknowledged write is present (keys=$KEYS >= ok=$OK)" test "$KEYS" -ge "$OK"
assert "write failures bounded across the outage (got ${BAD:-0} <= $MAX_WRITE_FAILURES)" test "${BAD:-0}" -le "$MAX_WRITE_FAILURES"

# --- teardown ------------------------------------------------------------------------------------
log "tearing down $NAME"
kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$NAME" --wait=false >/dev/null
wait_for "EtcdCluster $NAME removed" 300 bash -c \
  "! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "namespace $NAME gone on $dp" 420 bash -c \
    "! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace $NAME 2>/dev/null"
  wipe_data_dir "$dp"
done

finish

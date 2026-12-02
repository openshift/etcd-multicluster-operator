#!/usr/bin/env bash
# E2E suite: readvertise — a member whose node comes back with a NEW IP
# re-advertises on its new address WITHOUT being replaced (#8, ADR-0036 I4).
#
# A member advertises the IP of the node its pod runs on. This act restarts
# one member plane's node container under a continuous writer; the node keeps
# its NAME and its hostPath data but returns with a new IP (forced, if the
# network would hand back the old one). Nothing edits the EtcdCluster: the
# control operator must notice the pod's node IP differs from the member's
# adopted address and re-adopt it through the same path as the first
# adoption — new serving certificate, MemberUpdate of the peer URL through
# the healthy quorum, new address projected — and the member starts on it.
# Asserted with the peer SAN check ON (no skip flag; every member Service
# Local), the member's etcd ID unchanged (re-advertised, not replaced), its
# data kept, the quorum healthy and writes continuing.
#
# Requires the 3-member quorum left by scale.sh on dp1/dp2/dp3.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# Budget for a plane to come back after its node restarted: container
# start, kubelet, apiserver, the member pod's containers, then the member
# operator rewriting the bootstrap file and the kubelet projecting it.
REJOIN_BUDGET_S=900

eps() { kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}'; }
member_json() { etcd_client "$CERTDIR" "$(eps)" member list -w json; }

read -ra CURRENT <<< "$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
[ "${#CURRENT[@]}" -eq 3 ] || { echo "precondition: $QUORUM_NAME must have 3 members (has ${#CURRENT[@]})" >&2; exit 2; }
VICTIM="${CURRENT[1]}"
# A member's name is not its plane (ND11): read it from placement.
MEMBER="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath="{.status.placement.current[?(@.name==\"$VICTIM\")].member}")"
[ -n "$MEMBER" ] || fail "no member placed on $VICTIM (status.placement.current)"
VCTX="$(kctx "$VICTIM")"
NODE="${VICTIM}${KIND_NODE_SUFFIX}"
log "re-advertise target: member $MEMBER on plane $VICTIM (node $NODE)"

CERTDIR="$(client_cert_dir)"
assert_placement "before the node restarts"

# --- baseline ---------------------------------------------------------------
OLD_IP="$(kubectl --context "$VCTX" -n "$(quorum_ns)" get member "$MEMBER" -o jsonpath='{.spec.advertisement.address}')"
OLD_NODE_NAME="$(kubectl --context "$VCTX" -n "$(quorum_ns)" get member "$MEMBER" -o jsonpath='{.spec.advertisement.nodeName}')"
MEMBER_UID="$(kubectl --context "$VCTX" -n "$(quorum_ns)" get member "$MEMBER" -o jsonpath='{.metadata.uid}')"
PEER_PORT="$(kubectl --context "$VCTX" -n "$(quorum_ns)" get member "$MEMBER" -o jsonpath='{.status.peerNodePort}')"
OLD_ETCD_ID="$(member_json | jq -r --arg n "$MEMBER" '.members[] | select(.name == $n) | .ID')"
PLANES_BEFORE="$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME" | tr ' ' '\n' | sort | paste -sd, -)"
[ -n "$OLD_IP" ] && [ -n "$OLD_ETCD_ID" ] || fail "no baseline for $MEMBER (address '$OLD_IP', etcd ID '$OLD_ETCD_ID')"
assert "baseline: $MEMBER advertises its node IP $OLD_IP" member_address_ok "$VICTIM" "$(quorum_ns)" "$MEMBER"
etcd_client "$CERTDIR" "$(eps)" put readvertise-marker "before-$$" >/dev/null

cert_sans() { # <secret-source> — the member serving certificate's IP SANs, one per line
  kubectl --context "$1" -n "$2" get secret "$3" -o jsonpath='{.data.tls\.crt}' | base64 -d \
    | openssl x509 -noout -ext subjectAltName | tr ',' '\n' | sed -nE 's/.*IP Address:([0-9.]+).*/\1/p'
}
assert "baseline: the serving certificate covers $OLD_IP" \
  bash -c "$(declare -f cert_sans); cert_sans '$MGMT' '$QUORUM_NAMESPACE' '$MEMBER-tls' | grep -qx '$OLD_IP'"

RESULTS="$(mktemp /tmp/quorum-readvertise-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$(eps)" "$RESULTS" &
WRITER_PID=$!
trap 'kill -TERM $WRITER_PID 2>/dev/null || true' EXIT
log "writer started (pid $WRITER_PID)"

# --- the node returns with a new IP -----------------------------------------
# A free address on the kind network, for forcing a different IP when a plain
# restart would hand the node its old one back.
free_ip() {
  local subnet used ip i
  subnet="$(podman network inspect "$KIND_NETWORK" --format '{{range .Subnets}}{{.Subnet}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9.]+/' | head -1 || true)"
  used="$(podman ps -aq | xargs -r podman inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' | tr ' ' '\n')"
  for i in $(seq 250 -1 100); do
    ip="${subnet%.*/*}.$i"
    printf '%s\n' "$used" | grep -qx "$ip" || { echo "$ip"; return 0; }
  done
  return 1
}

log "restarting $NODE (member $MEMBER is down until it re-advertises)"
podman stop "$NODE" >/dev/null
podman start "$NODE" >/dev/null
NEW_IP="$(node_ip "$VICTIM")"
if [ "$NEW_IP" = "$OLD_IP" ]; then
  FORCED="$(free_ip)" || fail "no free address on $KIND_NETWORK to force a new node IP"
  log "node came back on the same IP $OLD_IP; forcing $FORCED"
  podman stop "$NODE" >/dev/null
  podman network disconnect "$KIND_NETWORK" "$NODE"
  podman network connect --ip "$FORCED" "$KIND_NETWORK" "$NODE"
  podman start "$NODE" >/dev/null
  NEW_IP="$(node_ip "$VICTIM")"
fi
[ "$NEW_IP" != "$OLD_IP" ] || fail "could not give $NODE a new IP (still $OLD_IP)"
log "$NODE: $OLD_IP -> $NEW_IP (same node name, same hostPath data)"

# Rewire the plane for its new address the way an operator would (the same
# wiring the replace suite does for a revived plane): the kubeconfig, then
# the kubeconfig Secret the control operator reads.
wait_for "$VICTIM kubeconfig rewritten" 120 "$(dirname "$0")/../../scripts/kind/clusters.sh" create
wait_for "$VICTIM apiserver back (new address)" 300 kubectl --context "$VCTX" get --raw /readyz
"$(dirname "$0")/../../scripts/kind/deploy.sh" rbac >/dev/null 2>&1

# --- the member re-advertises ------------------------------------------------
wait_for "$MEMBER re-adopted $NEW_IP (spec.advertisement.address)" "$REJOIN_BUDGET_S" bash -c "
  [ \"\$(kubectl --context $VCTX -n $(quorum_ns) get member $MEMBER -o jsonpath='{.spec.advertisement.address}')\" = '$NEW_IP' ]"
wait_for "$MEMBER pod Running and Ready on the new address" "$REJOIN_BUDGET_S" bash -c "
  [ \"\$(kubectl --context $VCTX -n $(quorum_ns) get member $MEMBER \
      -o jsonpath='{.status.conditions[?(@.type==\"PodRunning\")].status}')\" = True ]"
wait_for "QuorumHealthy=True after the re-advertise" "$REJOIN_BUDGET_S" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
  kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME -o jsonpath='{.status.endpoints[*]}' | grep -q '$NEW_IP'"

# --- assertions ---------------------------------------------------------------
assert_placement "after the re-advertise"
assert "$MEMBER advertises the node's new IP $NEW_IP (spec, status and pod agree)" \
  member_address_ok "$VICTIM" "$(quorum_ns)" "$MEMBER"
assert "the node kept its name ($OLD_NODE_NAME): this is a move of the address, not of the member" \
  bash -c "[ \"\$(kubectl --context $VCTX -n $(quorum_ns) get member $MEMBER -o jsonpath='{.spec.advertisement.nodeName}')\" = '$OLD_NODE_NAME' ]"
assert "the Member is the same object (not replaced)" \
  bash -c "[ \"\$(kubectl --context $VCTX -n $(quorum_ns) get member $MEMBER -o jsonpath='{.metadata.uid}')\" = '$MEMBER_UID' ]"
assert "EtcdCluster placement untouched by the re-advertise ($PLANES_BEFORE)" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.placement.current[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" = '$PLANES_BEFORE' ]"

MEMBERS_AFTER="$(member_json)"
assert "same etcd member ID ($OLD_ETCD_ID): re-advertised in place, not removed and re-added" \
  bash -c "[ \"\$(echo '$MEMBERS_AFTER' | jq -r --arg n '$MEMBER' '.members[] | select(.name == \$n) | .ID')\" = '$OLD_ETCD_ID' ]"
assert "the quorum's peer URL for $MEMBER is the new address (MemberUpdate through the quorum)" \
  bash -c "echo '$MEMBERS_AFTER' | jq -e --arg n '$MEMBER' --arg u 'https://$NEW_IP:$PEER_PORT' \
    '.members[] | select(.name == \$n) | .peerURLs | index(\$u) != null' >/dev/null"
assert "3 voters, no learners" \
  bash -c "echo '$MEMBERS_AFTER' | jq -e '(.members | length) == 3 and ([.members[] | select(.isLearner)] | length) == 0' >/dev/null"
assert "the serving certificate now covers $NEW_IP (re-issued, hub copy)" \
  bash -c "$(declare -f cert_sans); cert_sans '$MGMT' '$QUORUM_NAMESPACE' '$MEMBER-tls' | grep -qx '$NEW_IP'"
assert "the plane's projected certificate covers $NEW_IP (what the pod mounts)" \
  bash -c "$(declare -f cert_sans); cert_sans '$VCTX' '$(quorum_ns)' '$MEMBER-tls' | grep -qx '$NEW_IP'"
assert "a MemberReadvertised record exists for $MEMBER" bash -c "
  kubectl --context $MGMT -n $QUORUM_NAMESPACE get events -o jsonpath='{range .items[?(@.reason==\"MemberReadvertised\")]}{.message}{\"\\n\"}{end}' | grep -q '$MEMBER' ||
  kubectl --context $MGMT -n etcd-multicluster-operator logs deployment/etcd-multicluster-operator-controller-manager 2>/dev/null | grep -q 're-advertised.*$MEMBER\|$MEMBER re-advertised'"

# --- the member really serves, and no data was lost -------------------------------
healthy_count="$(etcd_client "$CERTDIR" "$(eps)" endpoint health --cluster 2>/dev/null | grep -c 'is healthy' || true)"
assert "all 3 endpoints healthy (got $healthy_count)" test "$healthy_count" -eq 3
NEW_EP="https://$NEW_IP:$(kubectl --context "$VCTX" -n "$(quorum_ns)" get member "$MEMBER" -o jsonpath='{.status.clientNodePort}')"
assert "the re-advertised member answers a linearizable read at $NEW_EP" \
  bash -c "$(declare -f etcd_client); etcd_client '$CERTDIR' '$NEW_EP' get readvertise-marker --print-value-only | grep -q 'before-$$'"
etcd_client "$CERTDIR" "$(eps)" put readvertise-marker "after-$$" >/dev/null
assert "a write after the move reads back from the re-advertised member" \
  bash -c "$(declare -f etcd_client); etcd_client '$CERTDIR' '$NEW_EP' get readvertise-marker --print-value-only | grep -q 'after-$$'"

kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2 || true)"
FAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2 || true)"
LAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2 || true)"
log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"
assert "writer made progress through the move (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 20
assert "write failures bounded across the member's outage (${FAILURES:-unknown})" bash -c "[ '${FAILURES:-99}' -le 3 ]"
FINAL="$(etcd_client "$CERTDIR" "$(eps)" get counter --print-value-only)"
assert "no acknowledged write lost (counter '$FINAL' >= last acknowledged '${LAST:-?}')" test "$FINAL" -ge "${LAST:-0}"

# --- Act 2: single-voter offline re-adoption + lag peer-URL repair (#36, ADR-0036 D11) ---
# When a single-voter member's node IP changes, its lone pod stops at
# AwaitingReadvertise before starting etcd, so MemberList cannot answer.
# Control must adopt the new IP offline first so the pod starts, then repair
# the lagging peer URL in raft on the next pass.
SOLO="readv-solo"
cleanup_solo() {
  kill -TERM "$WRITER_PID" 2>/dev/null || true
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$SOLO" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup_solo EXIT
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$SOLO" --ignore-not-found >/dev/null 2>&1 || true
wait_for "no prior $SOLO" 120 bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$SOLO' 2>/dev/null"

log "Act 2: creating single-voter quorum $SOLO"
sed "s/name: $QUORUM_NAME/name: $SOLO/; s/members: 3/members: 1/" "$ROOT/state/cluster1.yaml" \
  | kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null
wait_for "$SOLO QuorumHealthy=True" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $SOLO \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

SOLO_PLANE="$(placement_planes "$QUORUM_NAMESPACE" "$SOLO")"
# The solo quorum's plane namespace is its own fleet identity — not the suite
# quorum's cached one, and not its name (#54).
SOLO_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$SOLO")"
SOLO_MEMBER="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$SOLO" \
  -o jsonpath="{.status.placement.current[?(@.name==\"$SOLO_PLANE\")].member}")"
SCTX="$(kctx "$SOLO_PLANE")"
SNODE="${SOLO_PLANE}${KIND_NODE_SUFFIX}"
SOLO_CERT="$(QUORUM_NAME="$SOLO" client_cert_dir)"
solo_eps() { kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$SOLO" -o jsonpath='{.status.endpoints[*]}'; }
SOLO_OLD_IP="$(kubectl --context "$SCTX" -n "$SOLO_NS" get member "$SOLO_MEMBER" -o jsonpath='{.spec.advertisement.address}')"
SOLO_PEER_PORT="$(kubectl --context "$SCTX" -n "$SOLO_NS" get member "$SOLO_MEMBER" -o jsonpath='{.status.peerNodePort}')"
SOLO_OLD_ID="$(etcd_client "$SOLO_CERT" "$(solo_eps)" member list -w json | jq -r --arg n "$SOLO_MEMBER" '.members[] | select(.name == $n) | .ID')"
etcd_client "$SOLO_CERT" "$(solo_eps)" put solo-marker "solo-before-$$" >/dev/null

log "Act 2: restarting $SNODE onto a new IP ($SOLO_MEMBER is the lone voter — MemberList cannot answer while down)"
podman stop "$SNODE" >/dev/null
podman start "$SNODE" >/dev/null
SOLO_NEW_IP="$(node_ip "$SOLO_PLANE")"
if [ "$SOLO_NEW_IP" = "$SOLO_OLD_IP" ]; then
  FORCED_SOLO="$(free_ip)" || fail "no free address on $KIND_NETWORK for $SNODE"
  podman stop "$SNODE" >/dev/null
  podman network disconnect "$KIND_NETWORK" "$SNODE"
  podman network connect --ip "$FORCED_SOLO" "$KIND_NETWORK" "$SNODE"
  podman start "$SNODE" >/dev/null
  SOLO_NEW_IP="$(node_ip "$SOLO_PLANE")"
fi
[ "$SOLO_NEW_IP" != "$SOLO_OLD_IP" ] || fail "could not give $SNODE a new IP (still $SOLO_OLD_IP)"
log "Act 2: $SNODE $SOLO_OLD_IP -> $SOLO_NEW_IP"

wait_for "$SOLO_PLANE kubeconfig rewritten" 120 "$(dirname "$0")/../../scripts/kind/clusters.sh" create
wait_for "$SOLO_PLANE apiserver back" 300 kubectl --context "$SCTX" get --raw /readyz
"$(dirname "$0")/../../scripts/kind/deploy.sh" rbac >/dev/null 2>&1

solo_adopted() {
  [ "$(kubectl --context "$SCTX" -n "$SOLO_NS" get member "$SOLO_MEMBER" -o jsonpath='{.spec.advertisement.address}' 2>/dev/null)" = "$SOLO_NEW_IP" ]
}
solo_pod_ready() {
  [ "$(kubectl --context "$SCTX" -n "$SOLO_NS" get member "$SOLO_MEMBER" -o jsonpath='{.status.conditions[?(@.type=="PodRunning")].status}' 2>/dev/null)" = True ]
}
solo_healthy() {
  [ "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$SOLO" -o jsonpath='{.status.conditions[?(@.type=="QuorumHealthy")].status}' 2>/dev/null)" = True ] &&
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$SOLO" -o jsonpath='{.status.endpoints[*]}' 2>/dev/null | grep -q "$SOLO_NEW_IP"
}
solo_peer_url_repaired() {
  etcd_client "$SOLO_CERT" "$(solo_eps)" member list -w json 2>/dev/null \
    | jq -e --arg n "$SOLO_MEMBER" --arg u "https://$SOLO_NEW_IP:$SOLO_PEER_PORT" \
        '.members[] | select(.name == $n) | .peerURLs | index($u) != null' >/dev/null
}
solo_same_id() {
  [ "$(printf '%s\n' "$SOLO_AFTER" | jq -r --arg n "$SOLO_MEMBER" '.members[] | select(.name == $n) | .ID')" = "$SOLO_OLD_ID" ]
}
solo_cert_ok() {
  cert_sans "$SCTX" "$SOLO_NS" "$SOLO_MEMBER-tls" | grep -qx "$SOLO_NEW_IP"
}
solo_data_ok() {
  etcd_client "$SOLO_CERT" "$(solo_eps)" get solo-marker --print-value-only | grep -q "solo-before-$$"
}

wait_for "[solo] $SOLO_MEMBER adopted $SOLO_NEW_IP offline (without MemberList)" "$REJOIN_BUDGET_S" solo_adopted
wait_for "[solo] $SOLO_MEMBER pod Running and Ready on $SOLO_NEW_IP" "$REJOIN_BUDGET_S" solo_pod_ready
wait_for "[solo] $SOLO QuorumHealthy=True on $SOLO_NEW_IP" "$REJOIN_BUDGET_S" solo_healthy
wait_for "[solo] lagging raft peer URL repaired to https://$SOLO_NEW_IP:$SOLO_PEER_PORT" 120 solo_peer_url_repaired

SOLO_AFTER="$(etcd_client "$SOLO_CERT" "$(solo_eps)" member list -w json)"
assert "[solo] $SOLO_MEMBER advertises $SOLO_NEW_IP (spec, status and pod agree)" \
  member_address_ok "$SOLO_PLANE" "$SOLO_NS" "$SOLO_MEMBER"
assert "[solo] same etcd member ID ($SOLO_OLD_ID)" solo_same_id
assert "[solo] serving certificate covers $SOLO_NEW_IP" solo_cert_ok
assert "[solo] data preserved across offline re-adoption" solo_data_ok

kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$SOLO" >/dev/null
wait_for "$SOLO removed" 180 bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$SOLO' 2>/dev/null"
# If $SOLO shared a plane with $QUORUM_NAME, wait for $QUORUM_NAME to settle back on $SOLO_NEW_IP too.
wait_for "$QUORUM_NAME QuorumHealthy=True after Act 2" "$REJOIN_BUDGET_S" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

finish

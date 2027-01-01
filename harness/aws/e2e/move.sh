#!/usr/bin/env bash
# AWS fleet e2e: move — replace a member onto a 4th data plane, end to end
# (#10), with no operator code change and no spec edit: the capability is
# ADR-0027 (Dataplane finalizer + evacuation) driving the ADR-0005/0021
# add-then-remove membership engine, and the trigger is always a Dataplane
# deletion (#42, ADR-0039 — the EtcdCluster spec names no plane).
#
# Shape: members=3, placement control-selected on dp1,dp2,dp3 (the founding
# set in name order). dp4 is the 4th data plane, the spare.
# Every plane registers all three AZs and keeps no node warm, so the zone a
# member lands in is the control operator's decision (#8, ADR-0036), not a
# property of the plane, and a swapped-in member's node is launched by
# Karpenter for its pending pod (budgets here allow for it). The failure-domain policy is
# FAILURE_DOMAIN (cluster by default, or clusterZone); under clusterZone
# the move onto dp4 must give the new member a zone unused by the
# survivors, and every step is validated (assert_placement).
# The NoZoneCompatibleSpare blocked path cannot be produced on this fleet
# (every plane offers every zone): it is covered by unit and envtest specs.
#
#   Act A: delete dp1's Dataplane; the finalizer evacuates its member onto
#     dp4 (re-selection into status.placement.target, join-first
#     replacement, finalizer released once the member is gone), then dp1
#     is re-registered in the fleet's AWS shape.
#   Act B: delete dp4's Dataplane; the member evacuates back onto the
#     re-registered dp1, and dp4 is restored the same way. On a shared
#     fleet (#18 steer) that delete would evacuate foreign members too,
#     so when dp4 hosts another quorum Act B is SKIPPED with a report —
#     under control-owned placement there is no per-quorum declaration to
#     move only this suite's member back.
# A continuous writer runs across both acts: no write failures, no lost
# writes. AWS is untouched — Kubernetes objects only.
#
# Usage: move.sh        (run launch-independent; it builds its own cluster)
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

NAME=eqo-move
PLANES=(dp1 dp2 dp3)
SPARE=dp4
MOVER=dp1        # leaves in Act A
FAILURE_DOMAIN="$(policy_arg "${FAILURE_DOMAIN:-cluster}")"
# The fleet NLB fronts every quorum and the control operator owns it
# (ADR-0031): this suite declares provider aws-nlb, takes whatever listener
# port the operator assigns (#36: it declares none), and never creates,
# syncs or detaches AWS resources. Each plane's LBC reconciles TargetGroupBindings into pod-IP
# registrations as members move; the finalizer removes the listener and
# target group at teardown.
NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"

plane_ready() { # plane_ready <dp>
  [ "$(kc mgmt get dataplane "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]
}

healthy_on() { # healthy_on <plane...> — QuorumHealthy at the current generation, exact set
  local expected gen
  expected="$(printf '%s\n' "$@" | sort | tr '\n' ' ' | sed 's/ $//')"
  gen="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o jsonpath='{.metadata.generation}')"
  [ "$(condition_status QuorumHealthy)" = True ] &&
    [ "$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o jsonpath='{.status.conditions[?(@.type=="QuorumHealthy")].observedGeneration}')" = "$gen" ] &&
    [ "$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" \
        -o jsonpath='{.status.memberStatuses[*].dataPlane}' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')" = "$expected" ]
}

# A plane runs whatever nodes Karpenter launched, so a member's address and
# zone come from the member itself, never from the plane's first node:
# advertised_ip is its advertised address (its pod's node IP, adopted after
# scheduling), member_zone the zone of the node its pod runs on.
advertised_ip() { member_spec "$1" advertisement.address "$NAME"; }
member_zone() { node_zone_of "$1" "$(member_pod_node "$1" "$NAME")"; }

# --- preflight ------------------------------------------------------------
for dp in "${DATA_PLANES[@]}"; do
  assert "dataplane $dp registered Ready" plane_ready "$dp"
done
finish_ok=$E2E_FAILURES

# --- clean slate ----------------------------------------------------------
# Every harness-owned standing quorum goes, with the operators live so
# their finalizers do the cleaning (#39); foreign quorums are never
# touched. The namespace deletes and data wipes below are the belt and
# braces for this suite's own name.
clear_harness_quorums
for dp in "${DATA_PLANES[@]}"; do
  kc "$dp" delete namespace "$(fleet_ns_of)" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  wipe_data_dir "$dp"
done

log "endpoint: provider aws-nlb, port assigned by the operator (pool NLB); failureDomain $FAILURE_DOMAIN"

# --- launch a 3-member quorum (placement control-selected) -----------------
# No planes are named: placement is the control operator's (#42,
# ADR-0039); the founding set is the first eligible planes in name order
# — dp1,dp2,dp3 on this fleet, which PLANES records as the expected set.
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
wait_for "$NAME healthy on ${PLANES[*]}" "$((5 * NODE_LAUNCH_S))" healthy_on "${PLANES[@]}"
assert "launched healthy on ${PLANES[*]}" healthy_on "${PLANES[@]}"
assert_placement "launch"
# The members' advertised addresses, read while they exist: the mover's
# leaves with its member in Act A, the spare's joins in Act A.
MOVER_IP="$(advertised_ip "$MOVER")"
log "quorum AZs: dp1=$(member_zone dp1) dp2=$(member_zone dp2) dp3=$(member_zone dp3)"
# The operator's listener and the LBC-maintained target membership are
# ready when EndpointReady reports listener + target health (ADR-0031 D1).
wait_endpoint_ready 600
"$NLB" wait "$NAME" >/dev/null
ENDPOINT_AT_LAUNCH="$(quorum_endpoint "$NAME")"
assert "status.endpoint is the pool slot AWS holds for $NAME, port in $ENDPOINT_PORT_RANGE (got $ENDPOINT_AT_LAUNCH)" \
  endpoint_is_pool_slot "$NAME"
assert "TG targets are the member pod IPs on :2379" tg_tracks_pods "$NAME"

# --- client + continuous writer on dp4 (hosts no member yet) --------------
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; kc "$SPARE" delete namespace "$CLIENT_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

for k in ca.crt tls.crt tls.key; do
  kc mgmt -n "$QUORUM_NAMESPACE" get secret "$NAME-client-tls" -o jsonpath="{.data.${k//./\\.}}" | base64 -d > "$TMP/$k"
  [ -s "$TMP/$k" ] || fail "client secret lacks $k"
done
recreate_client_ns "$SPARE" "$CLIENT_NS"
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
# dp4 keeps no warm node: the pending client pod makes Karpenter launch one.
kc "$SPARE" -n "$CLIENT_NS" wait --for=condition=Ready pod/etcd-client --timeout="$((2 * NODE_LAUNCH_S))s" >/dev/null

EPS="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o jsonpath='{.status.endpoints[*]}')"
EP_CSV="${EPS// /,}"
log "writer endpoints: $EP_CSV"

# The writer keeps the SAME endpoint list across both acts: an endpoint
# whose member is removed is retried away in favour of the live ones.
cat > "$TMP/writer.sh" <<'WSH'
i=0
while :; do
  i=$((i + 1))
  if /usr/bin/etcdctl --endpoints="$EPS" --cacert=/certs/ca.crt --cert=/certs/tls.crt \
      --key=/certs/tls.key --command-timeout=5s put /eqo/move/counter "$i" >/dev/null 2>&1; then
    echo "ok $i"
  else
    echo "fail $i"
  fi
  sleep 0.5
done
WSH
kc "$SPARE" -n "$CLIENT_NS" exec -i etcd-client -- sh -c 'cat > /tmp/writer.sh' < "$TMP/writer.sh"
kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- sh -c \
  "EPS='$EP_CSV' nohup sh /tmp/writer.sh >/tmp/writer.log 2>&1 & sleep 1; echo started"
sleep 5

# --- etcd-level helpers, run in THIS shell (kc is a function) --------------
cur_endpoints() { kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o jsonpath='{.status.endpoints[*]}'; }
etcdc() { # etcdc <etcdctl args...> over the cluster's live endpoint list
  local eps; eps="$(cur_endpoints)"
  kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- /usr/bin/etcdctl \
    --endpoints="${eps// /,}" --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key "$@"
}
voter_count()  { etcdc member list -w json | jq '.members | length'; }
member_urls()  { etcdc member list -w json | jq -r '.members[].clientURLs[]'; }
has_member_ip(){ member_urls | grep -q "$1"; }

# --- Act A: delete dp1's Dataplane — the member evacuates onto dp4 --------
log "Act A: deleting Dataplane $MOVER (operator-driven evacuation onto $SPARE)"
kc mgmt delete dataplane "$MOVER" --wait=false >/dev/null
wait_for "$NAME healthy on dp2 dp3 dp4" "$((5 * NODE_LAUNCH_S))" healthy_on dp2 dp3 dp4
# Target membership follows the member pods: the LBC deregisters the dp1
# pod and registers the dp4 pod, and EndpointReady reflects both.
wait_endpoint_ready 900
"$NLB" wait "$NAME" >/dev/null
assert "Act A: quorum healthy on dp2,dp3,dp4" healthy_on dp2 dp3 dp4
assert "Act A: status.placement.current equals target (settled)" placement_settled "$NAME"
assert "Act A: TG targets are the new member pod IPs on :2379" tg_tracks_pods "$NAME"
SPARE_IP="$(advertised_ip "$SPARE")"
z_spare="$(member_zone "$SPARE")"; z_dp2="$(member_zone dp2)"; z_dp3="$(member_zone dp3)"
log "Act A zones: dp2=$z_dp2 dp3=$z_dp3 dp4=$z_spare"
# The policy is validated after the swap, whichever it is: the new member
# on dp4 must satisfy it. Under clusterZone that includes a zone unused by
# the survivors, advertised and run in that zone; under cluster only distinct
# planes are promised, so the zone spread is not asserted. Either way the new
# member advertises its pod's node IP with the SAN check on.
assert_placement "Act A (after the move to $SPARE)"
assert "Act A: the member on $SPARE advertises its pod's node IP ($SPARE_IP)" member_address_ok "$SPARE" "$NAME"
if [ "$FAILURE_DOMAIN" = clusterZone ]; then
  assert "Act A: member set spans three distinct AZs after the move (${z_dp2}, ${z_dp3}, ${z_spare})" \
    test "$(printf '%s\n' "$z_dp2" "$z_dp3" "$z_spare" | sort -u | wc -l)" -eq 3
fi
assert "Act A: dp4 node IP ($SPARE_IP) is a member endpoint in etcd's own member list" \
  has_member_ip "$SPARE_IP"
dp1_gone_from_endpoints() { ! printf '%s\n' "$(cur_endpoints)" | grep -q "$MOVER_IP"; }
assert "Act A: dp1 node IP ($MOVER_IP) is no longer a member endpoint" dp1_gone_from_endpoints
assert "Act A: exactly three voters in etcd's member list (got $(voter_count))" \
  test "$(voter_count)" -eq 3
dp_gone() { ! kc mgmt get dataplane "$1" >/dev/null 2>&1; }
wait_for "Act A: Dataplane $MOVER gone after the finalizer" 300 dp_gone "$MOVER"
assert "Act A: Dataplane $MOVER object released and gone" dp_gone "$MOVER"

# Restore dp1 for act B and later suites, with the fleet's gp3 claim
# template (#13, ADR-0032) and the STS auth profile (#18, ADR-0035).
# Re-applying the shared registry (the kind kubeconfig shape) onto
# sts-flipped planes trips the exactly-one-of Dataplane webhook, so the
# plane is recreated directly in the fleet's AWS shape: sts auth + gp3
# claim template.
restore_plane() { # restore_plane <dp>
  cat > "$TMP/dp-restore.yaml" <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Dataplane
metadata:
  name: $1
  labels:
    harness-dataplane: $1
spec:
  volumeClaimTemplates:
    - name: data
      spec:
        accessModes:
          - ReadWriteOnce
        storageClassName: $MEMBER_STORAGE_CLASS
        resources:
          requests:
            storage: 8Gi
  sts:
    clusterName: $FLEET-$1
YAML
  kc mgmt apply -f "$TMP/dp-restore.yaml" >/dev/null
  wait_for "Dataplane $1 Ready again" 300 plane_ready "$1"
  assert "Dataplane $1 re-registered and Ready" plane_ready "$1"
}
restore_plane "$MOVER"

# --- Act B: delete dp4's Dataplane — the member evacuates back onto dp1 ---
# Deleting the spare Dataplane evacuates EVERY member on the plane,
# including foreign quorums' members on a shared fleet (#18 steer). Take
# the destructive path only when dp4 hosts no quorum but this suite's
# own; otherwise skip the act with a report — under control-owned
# placement there is no per-quorum declaration that would move only this
# suite's member back.
spare_other_quorums() {
  local ns
  ns="$(fleet_ns_of)"
  [ -n "$ns" ] || fail "Act B: $NAME has no published fleet namespace"
  kc "$SPARE" get members -A -o json 2>/dev/null \
    | jq -r --arg ns "$ns" '.items[]
        | select(.metadata.namespace != $ns) | .metadata.namespace' \
    | sort -u
}
others="$(spare_other_quorums)" || fail "Act B: cannot verify which quorums $SPARE hosts"
if [ -n "$others" ]; then
  log "Act B: dp4 hosts other quorums (${others//$'\n'/ }) — shared fleet; act B SKIPPED (a Dataplane deletion would evacuate them too, and placement is control-owned)"
  assert "Act B (shared): TG targets are the member pod IPs on :2379" tg_tracks_pods "$NAME"
  assert "Act B (shared): dp4 Dataplane left in place" kc mgmt get dataplane "$SPARE"
else
  ACT_B_RAN=1
  log "Act B: deleting Dataplane dp4 (operator-driven evacuation to $MOVER)"
  kc mgmt delete dataplane "$SPARE" --wait=false >/dev/null
  wait_for "$NAME healthy on dp1 dp2 dp3 after evacuation" 900 healthy_on dp1 dp2 dp3
  wait_endpoint_ready 900
  "$NLB" wait "$NAME" >/dev/null
  assert "Act B: evacuated member is back on dp1,dp2,dp3" healthy_on dp1 dp2 dp3
  assert "Act B: status.placement.current equals target (settled)" placement_settled "$NAME"
  # The evacuation went through the operator's own spare selection and
  # placement: the replacement member must satisfy the policy too.
  assert_placement "Act B (after evacuating $SPARE)"
  assert "Act B: TG targets are the member pod IPs on :2379 after evacuation" tg_tracks_pods "$NAME"
  assert "Act B: dp4 node IP is no longer a member endpoint in etcd's member list" \
    bash -c "! printf '%s\n' \"\$(cur_endpoints)\" | grep -q '$SPARE_IP'"
  wait_for "Dataplane dp4 gone after the finalizer" 300 dp_gone "$SPARE"
  assert "Act B: dp4 Dataplane object released and gone" dp_gone "$SPARE"
  restore_plane "$SPARE"
fi

# The consumer URL is the quorum's identity: moving and evacuating members
# must not move the endpoint (the allocator is sticky, ADR-0043).
assert "status.endpoint is unchanged across both acts ($ENDPOINT_AT_LAUNCH)" \
  test "$(status_endpoint "$NAME")" = "$ENDPOINT_AT_LAUNCH"

# --- writer verdict -------------------------------------------------------
kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- pkill -f /tmp/writer.sh >/dev/null 2>&1 || true
WLOG="$(kc "$SPARE" -n "$CLIENT_NS" exec etcd-client -- cat /tmp/writer.log 2>/dev/null || true)"
OK="$(printf '%s\n' "$WLOG" | grep -c '^ok ' || true)"
BAD="$(printf '%s\n' "$WLOG" | grep -c '^fail ' || true)"
LAST="$(printf '%s\n' "$WLOG" | awk '/^ok /{v=$2} END{print v}' || true)"
log "writer: ok=$OK fail=$BAD last=$LAST"
assert "writer ran throughout both acts (>= 40 acknowledged writes, got ${OK:-0})" test "${OK:-0}" -ge 40
assert "writer had no failed writes across both acts (got ${BAD:-0})" test "${BAD:-0}" -eq 0
GOT="$(etcdc get /eqo/move/counter --print-value-only)"
# >=, never equality: the writer is pkilled between its etcd ack and
# the log line, and a put killed mid-flight (or whose ack was lost in
# the move churn) may still have committed server-side — so the store
# can legitimately read ONE OR MORE past the last logged ack. Lost
# data reads LOW (a committed write gone missing); that is the failure
# this row guards. Found live: two consecutive merge-batch runs failed
# equality on got=last+1 with zero write failures.
assert "last acknowledged value is readable after both acts (got '$GOT', expected >= '$LAST')" \
  test "$GOT" -ge "${LAST:-0}"
assert "exactly three members after the round trip (got $(voter_count))" test "$(voter_count)" -eq 3

# --- residue --------------------------------------------------------------
dp1_pods() { kc dp1 -n "$(fleet_ns_of)" get pod -o name 2>/dev/null | grep -c . || true; }
dp_pods()  { kc "$1" -n "$(fleet_ns_of)" get pod -o name 2>/dev/null | grep -c . || true; }
if [ "${ACT_B_RAN:-0}" = 1 ]; then
  assert "dp1 hosts the returned member pod (found $(dp1_pods))" test "$(dp1_pods)" -ge 1
  assert "dp4 hosts no member pod (found $(dp_pods "$SPARE"))" test "$(dp_pods "$SPARE")" -eq 0
  assert "dp4 member namespace is gone" bash -c "! kubectl --kubeconfig '$KCFG' --context $FLEET-$SPARE get namespace '$(fleet_ns_of)'"
  # A PVC-backed spare holds the member's data on its claim (deleted with the
  # member, below), so a hostPath data dir there is leakage. A hostPath
  # spare keeps the departed member's dir: no deletion cleaner runs since
  # ADR-0050 (#4) — the teardown's wipe_data_dir backstop clears it.
  if plane_pvc_backed "$SPARE"; then
    assert "dp4 (PVC-backed) holds no hostPath member data dir (no hostPath leakage)" \
      test "$(data_dir_state "$SPARE")" = absent
  else
    log "dp4 is hostPath-backed: the departed member's data dir is $(data_dir_state "$SPARE") (cleared by the teardown backstop, ADR-0050)"
  fi
  # A PVC-backed member's data is a claim, deleted with the member (#13).
  assert "dp4 holds no member data claim" bash -c \
    "[ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$SPARE get pvc -A -o name 2>/dev/null | grep \"/$NAME-\")\" ]"
else
  # Act B skipped on the shared fleet: the member stays where act A moved it.
  assert "dp4 hosts the moved member pod (found $(dp_pods "$SPARE"))" test "$(dp_pods "$SPARE")" -ge 1
  assert "dp1 hosts no member pod (found $(dp1_pods))" test "$(dp1_pods)" -eq 0
  assert "dp1 member namespace is gone" bash -c "! kubectl --kubeconfig '$KCFG' --context $FLEET-dp1 get namespace '$(fleet_ns_of)'"
fi

# --- teardown -------------------------------------------------------------
log "tearing down $NAME"
kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$NAME" --wait=false >/dev/null
wait_for "EtcdCluster $NAME removed" 300 bash -c \
  "! kc mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "namespace $NAME gone on $dp" 300 bash -c "! kc $dp get namespace '$(fleet_ns_of)'"
  wipe_data_dir "$dp"
done
# The operator's aws-nlb finalizer removed this quorum's listener and
# target group with the EtcdCluster; the fleet NLB stays up for any other
# quorum. Nothing for the harness to detach (ADR-0031 D2/D7).

[ "$E2E_FAILURES" -eq "$finish_ok" ] || true
finish

#!/usr/bin/env bash
# AWS fleet e2e: multi — K independent quorums through the ONE shared
# internal NLB (#5 / ADR-0030). CODE ONLY in the Chunk 3 code drop: this
# suite is NOT run until Steve's cue point rebuilds the fleet.
#
# Shape (2-3 quorums spread across the fleet's planes, load-aware #53):
#   1. K quorums created sequentially, each with its own endpoint listener
#      slot on the operator-owned NLB pool (the operator picks the lowest
#      free port; the suite declares none), its own CA/namespace/NodePorts. Every member port is
#      distinct on every plane — the plane's API server is the allocator.
#      Placement is load-aware (#53, ADR-0048): the quorums spread across
#      every Ready plane — no designated spare, no name-ordered founding.
#   2. Lifecycle isolation: writers on the other quorums while q1's
#      member pod is killed and heals in place, then q1 is deleted; zero
#      failed writes and zero data gaps, no residue, then q1's listener
#      removed by the operator's finalizer. (Per-quorum churn is a
#      version move or a pod kill now — a Dataplane deletion moves every
#      quorum's member on the plane, which is act 3.) The victim member
#      is read from q1's own status.placement.current, never hardcoded.
#   3. Shared evacuation (#42, ADR-0039 ND10): dp2's Dataplane is
#      deleted, so EVERY quorum's member on dp2 — this suite's and any
#      harness quorum sharing the fleet — re-selects onto its own
#      missing plane through one finalizer-gated evacuation (which
#      quorums hold a dp2 member is identified dynamically from the live
#      placement; any quorum not on dp2 stays put, undisturbed); the LBC
#      retargets the target groups from member EndpointSlices, so each
#      TG must equal the union of its member pod IPs on 2379. dp2 is
#      restored afterwards.
#   4. Failover on q1 ONLY: its follower's etcd is held down; q1 recovers
#      through its own listener while q2's writer through the shared NLB
#      is unaffected (shared blast domain measured, not hidden). The
#      victim plane is read from q1's own placement, never hardcoded.
#   5. Teardown: delete every suite quorum and wipe node data. The
#      operator's aws-nlb finalizer removes each listener/TG; the fleet
#      NLB itself stays up for other quorums.
#
# The harness never creates, syncs or detaches AWS resources (ADR-0031):
# nlb.sh is read-only here and AWS state is the truth the assertions read.
#
# Every quorum is created with FAILURE_DOMAIN (cluster by default, or
# clusterZone; #8, ADR-0036) and validated after creation and after each
# replacement, move and failover (assert_placement), which also asserts that
# every member advertises its pod's node IP with the Local / SAN-check-on
# posture (ADR-0036). Quorums on the same planes are zoned independently:
# each decides its zones from its own members. The dynamic member pool
# (MEMBER_DYNAMIC_MAX_NODES) is sized for K quorums per plane.
#
# Usage: multi.sh        (QUORUM_COUNT=2|3, FAILURE_DOMAIN=cluster|clusterZone)
# No port is set anywhere (#36, ADR-0043): the operator assigns each quorum
# a slot on the NLB pool and the suite reads it back from status.endpoint.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"
FAILURE_DOMAIN="$(policy_arg "${FAILURE_DOMAIN:-cluster}")"

NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"
QUORUM_COUNT="${QUORUM_COUNT:-3}"
QUORUM_PREFIX="${QUORUM_PREFIX:-awsq}"
# PLANES is the MEMBER COUNT vehicle only (the manifest's spec.members):
# which planes host them is the control operator's load-aware pick (#53),
# read back from status.placement.current. SPARE is the client side of
# the operation checks (the writer pod's plane), not a placement spare.
PLANES=(dp1 dp2 dp3)
SPARE=dp4
WRITER_NS="eqo-multi-client"
OUT="$ROOT/state/aws-deploy/multi"
mkdir -p "$OUT"
TMP="$(mktemp -d)"

QUORUMS=()
for i in $(seq 0 $((QUORUM_COUNT - 1))); do
  QUORUMS+=("$QUORUM_PREFIX$((i + 1))")
done

cleanup() {
  local q
  rm -rf "$TMP"
  for q in "${QUORUMS[@]:-}"; do
    kc "$SPARE" -n "$WRITER_NS" exec etcd-client -- pkill -f "/tmp/w-$q.sh" >/dev/null 2>&1 || true
  done
  kc "$SPARE" delete namespace "$WRITER_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

quorum_json()  { kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o json 2>/dev/null; }
endpoints_of() { kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath='{.status.endpoints[*]}'; }
healthy()      { [ "$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
                    -o jsonpath='{.status.conditions[?(@.type=="QuorumHealthy")].status}' 2>/dev/null)" = True ]; }

wait_healthy() { # q timeout
  wait_for "$1 QuorumHealthy=True" "$2" healthy "$1"
}

# tagged_listener_count — how many of THIS suite's quorums hold a listener
# AWS has tagged with them, anywhere in the NLB pool (nlb.sh slot reads the
# tags, the allocator's store). eqo-three legitimately shares the pool when
# the multi suite runs at the cue point, so only the suite's own quorums are
# counted, never the raw listener total.
tagged_listener_count() {
  local q n=0
  for q in "${QUORUMS[@]}"; do
    if [ -n "$("$NLB" slot "$q")" ]; then n=$((n + 1)); fi
  done
  echo "$n"
}

# distinct_endpoint_count — distinct status.endpoint values across the
# suite's quorums: one (NLB, port) slot each, so it must equal QUORUM_COUNT.
distinct_endpoint_count() {
  local q
  for q in "${QUORUMS[@]}"; do status_endpoint "$q"; echo; done | grep -v '^$' | sort -u | wc -l
}

# wait_planes <q> <planes...> — converge on the requested member placement
# before syncing the NLB. QuorumHealthy stays True through an add-then-remove
# dataplane transition, so wait_healthy alone returns before the move lands
# and a sync captures the pre-move endpoints (found at the #5 AWS cue point:
# act 2 synced a stale dp3 target that later deadlocked act 4's health wait).
# Set-wise: placement order is the control operator's (current order, kept
# planes first), never the caller's (#42, ADR-0039).
wait_planes() {
  local q="$1" want; shift
  want="$(printf '%s\n' "$@" | sort | paste -sd, -)"
  wait_for "$q members on {$want}" 900 bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE \
        get etcdcluster $q -o jsonpath='{.status.placement.current[*].name}' \
        | tr ' ' '\n' | sort | paste -sd, -)\" = '$want' ]"
}

# wait_writer <q> — the writer loop has actually made successful writes
# before an act starts churning the fleet (a just-started writer otherwise
# records its own startup as the act's result; found at the #5 AWS cue point).
# NB: wait_for runs the predicate via a function name, not bash -c — a bash
# -c subprocess has no access to this script's kc() helper.
writer_producing() { [ "$(writer_field "$1" ok)" -ge 5 ]; }
wait_writer() {
  wait_for "$1 writer producing" 300 writer_producing "$1"
}

create_quorum() { # q
  local q="$1"
  # The aws e2e lib's single-quorum helpers (wipe_data_dir et al.) key off
  # the global NAME; set it so the fresh-run wipe path works (found at the
  # #5 AWS cue point: "NAME: unbound variable" rerunning over leftovers).
  # shellcheck disable=SC2034 # read by the sourced lib's helpers
  NAME="$q"
  if kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" >/dev/null 2>&1; then
    # Hold the identity before the CR goes (#54): the plane namespace is its
    # report, and wipe_data_dir keys on the same cache — resolving either
    # after the delete would silently do nothing.
    local fn=""
    fn="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" -o jsonpath='{.status.fleet.id}' 2>/dev/null || true)"
    [ -n "$fn" ] && FLEET_NS_BY_QUORUM["$q"]="$fn"
    kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$q" --wait=false >/dev/null
    wait_for "$q removed for a fresh run" 300 bash -c \
      "! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $q"
    for dp in "${DATA_PLANES[@]}"; do
      if [ -n "$fn" ]; then
        wait_for "namespace $fn gone on $dp" 300 bash -c \
          "! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace $fn 2>/dev/null"
      fi
      wipe_data_dir "$dp"
    done
  fi
  # No planes are named: placement is the control operator's (#42,
  # ADR-0039), load-aware over (plane, zone) slots (#53, ADR-0048) — the
  # founding set is whatever the fleet's live load says, read back from
  # status.placement.current, never PLANES' names (the member count).
  kc mgmt -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $q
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
  # Each member pod is scheduled pending: the plane launches a node on demand
  # (about NODE_LAUNCH_S, in parallel across planes) before the quorum forms.
  wait_healthy "$q" "$((5 * NODE_LAUNCH_S))"
  # EndpointReady gates on the listener plus every target of the quorum's
  # target group being healthy (ADR-0031 D1); the LBC owns the targets.
  wait_endpoint_ready 600 "$q"
  "$NLB" wait "$q" >/dev/null
  log "$q healthy; endpoint $(quorum_endpoint "$q") ready and targets healthy"
}

delete_quorum() { # q
  local q="$1" dp
  kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$q" --ignore-not-found --wait=false >/dev/null
  wait_for "$q EtcdCluster removed" 420 bash -c \
    "! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $q"
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $q gone on $dp" 420 bash -c \
      "! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace $q 2>/dev/null"
    wipe_data_dir "$dp"
  done
  # The operator's aws-nlb finalizer removed the listener and target group
  # with the EtcdCluster; there is nothing for the harness to detach.
}

# --- client pod on dp4 (hosts a member only during the move acts) ---------
client_setup() {
  local q k
  recreate_client_ns "$SPARE" "$WRITER_NS"
  for q in "${QUORUMS[@]}"; do
    local dir="$TMP/$q"; mkdir -p "$dir"
    for k in ca.crt tls.crt tls.key; do
      kc mgmt -n "$QUORUM_NAMESPACE" get secret "$q-client-tls" \
        -o jsonpath="{.data.${k//./\\.}}" | base64 -d > "$dir/$k"
      [ -s "$dir/$k" ] || fail "client secret $q-client-tls lacks $k"
    done
    kc "$SPARE" -n "$WRITER_NS" create secret generic "client-tls-$q" \
      --from-file="$dir/ca.crt" --from-file="$dir/tls.crt" --from-file="$dir/tls.key" >/dev/null
  done
  local mounts="" volumes=""
  for q in "${QUORUMS[@]}"; do
    mounts+="    - {name: certs-$q, mountPath: /certs/$q, readOnly: true}"$'\n'
    volumes+="  - {name: certs-$q, secret: {secretName: client-tls-$q}}"$'\n'
  done
  kc "$SPARE" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: etcd-client, namespace: $WRITER_NS}
spec:
  terminationGracePeriodSeconds: 0
  containers:
  - name: etcdctl
    image: $OPERAND
    command: ["/bin/sh", "-c", "sleep 3600"]
    volumeMounts:
$mounts
  volumes:
$volumes
YAML
  # dp4 keeps no warm node (ADR-0036): the pending client pod makes Karpenter
  # launch one.
  wait_for "client pod Ready on $SPARE" "$((2 * NODE_LAUNCH_S))" \
    kc "$SPARE" -n "$WRITER_NS" wait --for=condition=Ready pod/etcd-client --timeout=5s
}

vip_of() { # q — the consumer URL the operator resolved
  status_endpoint "$1"
}

start_writer() { # q prefix
  local q="$1" prefix="$2"
  local vip; vip="$(vip_of "$q")"
  # shellcheck disable=SC2016 # expanded inside the client pod
  kc "$SPARE" -n "$WRITER_NS" exec -i etcd-client -- sh -c "cat > /tmp/w-$q.sh" <<WSH
i=0
while :; do
  i=\$((i + 1))
  ok=0
  # Per-op retry budget (~10s), the family writer's semantics (update.sh,
  # readvertise, consumer): a put counts as failed only after it. Without
  # it, every transient connection failure inside the NLB's dead-target
  # window (ADR-0029's recorded-not-gated floor — a replaced member's
  # target stays routable for the LBC's deregistration latency, measured
  # ~5s on this fleet) counted as a failed write, so "zero failed writes"
  # through an evacuation was a flow-hashing coin flip, not a property
  # the endpoint tier promises (found live at #42's CP2: two runs, 4 and
  # 5 failures, both with zero data gaps and join-first ordering intact).
  for _ in 1 2 3 4 5; do
    if /usr/bin/etcdctl --endpoints="$vip" --cacert=/certs/$q/ca.crt \
        --cert=/certs/$q/tls.crt --key=/certs/$q/tls.key --command-timeout=5s \
        put "$prefix/\$i" "\$i" >/dev/null 2>&1; then
      ok=1; break
    fi
    sleep 2
  done
  if [ "\$ok" -eq 1 ]; then
    echo "ok \$i"
  else
    echo "fail \$i"
  fi
  sleep 0.2
done
WSH
  kc "$SPARE" -n "$WRITER_NS" exec etcd-client -- sh -c \
    "nohup sh /tmp/w-$q.sh >/tmp/w-$q.log 2>&1 & sleep 1; echo started"
  log "[$q] writer started through $vip"
}

stop_writer() { # q
  kc "$SPARE" -n "$WRITER_NS" exec etcd-client -- pkill -f "/tmp/w-$1.sh" >/dev/null 2>&1 || true
}

writer_field() { # q field
  local v
  v="$(kc "$SPARE" -n "$WRITER_NS" exec etcd-client -- \
        sh -c "grep -c '^$2 ' /tmp/w-$1.log 2>/dev/null || true" | tr -d '\r')"
  printf '%s' "${v:-0}"
}

keys_count() { # q prefix
  kc "$SPARE" -n "$WRITER_NS" exec etcd-client -- /usr/bin/etcdctl \
    --endpoints="$(vip_of "$1")" --cacert="/certs/$1/ca.crt" \
    --cert="/certs/$1/tls.crt" --key="/certs/$1/tls.key" \
    get "$2/" --prefix --keys-only 2>/dev/null | grep -c . || true
}

# assert_writer <label> <q> <prefix> [windows] — zero lost writes always;
# failed writes are zero for acts that do not touch this quorum's members,
# and budgeted at 3 per member-restart window (the single-window budget the
# single-event suites established) for acts that replace one — the
# dead-target window is recorded, not gated (ADR-0029).
assert_writer() {
  local label="$1" q="$2" prefix="$3" windows="${4:-0}" ok fail keys gaps
  ok="$(writer_field "$q" ok)"
  fail="$(writer_field "$q" fail)"
  keys="$(keys_count "$q" "$prefix")"
  gaps=$(( ok - keys ))
  assert "[$label] writer made progress ($ok writes)" test "${ok:-0}" -gt 10
  if [ "$windows" -gt 0 ]; then
    assert "[$label] hard write failures bounded (got ${fail:-0}, budget 3 per member-restart window, $windows window(s))" \
      test "${fail:-0}" -le $((3 * windows))
  else
    assert "[$label] zero failed writes (got ${fail:-0})" test "${fail:-0}" -eq 0
  fi
  assert "[$label] zero data gaps (keys=$keys, writes=$ok)" test "$gaps" -le 0
}

# nodeports_distinct <plane> — no two members OF THIS SUITE's quorums on
# the plane share a NodePort. Scoped to the suite's own quorums (#18
# steer): a shared fleet's foreign Members never enter the assertion.
nodeports_distinct() {
  local dp="$1" q ports dups
  ports=""
  for q in "${QUORUMS[@]}"; do
    ports="$ports$(kc "$dp" -n "$(fleet_ns_of "$q")" get members \
      -o jsonpath='{range .items[*]}{.status.clientNodePort}{"\n"}{.status.peerNodePort}{"\n"}{end}' \
      2>/dev/null || true)"$'\n'
  done
  dups="$(printf '%s\n' "$ports" | grep -v '^$' | sort | uniq -d || true)"
  assert "no NodePort collisions on $dp across quorums (dups: ${dups:-none})" test -z "$dups"
}

# --- Act 1: create K quorums through the shared NLB -----------------------
act_create() {
  local i q dp
  # nlb.sh only reads. The control operator creates pool NLB #0 for the
  # first aws-nlb quorum and deletes each pool NLB with its last listener
  # (ADR-0031, ADR-0043), so on a fleet with no standing quorum the pool
  # exists only after create_quorum.
  log "quorums: ${QUORUMS[*]} (ports assigned by the operator)"
  for q in "${QUORUMS[@]}"; do
    create_quorum "$q"
  done
  wait_for "the control operator created a pool NLB" 600 \
    bash -c "[ -n \"\$('$NLB' pool 2>/dev/null)\" ]"
  log "NLB pool: $("$NLB" pool | paste -sd';' -)"
  for q in "${QUORUMS[@]}"; do
    assert "$q status.endpoint is the pool slot AWS holds for it, port in $ENDPOINT_PORT_RANGE (got $(status_endpoint "$q"))" \
      endpoint_is_pool_slot "$q"
    assert "$q is healthy with 3 members" bash -c "
      [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $q \
          -o jsonpath='{.status.memberStatuses[*].dataPlane}' | wc -w)\" = 3 ]"
    assert "$q TG targets are its member pod IPs on :2379" tg_tracks_pods "$q"
    assert_placement "launch ($FAILURE_DOMAIN)" "$q"
  done
  for dp in "${DATA_PLANES[@]}"; do nodeports_distinct "$dp"; done
  assert "the pool holds a tagged listener for each of the $QUORUM_COUNT quorums (got $(tagged_listener_count))" \
    test "$(tagged_listener_count)" = "$QUORUM_COUNT"
  assert "the $QUORUM_COUNT quorums publish $QUORUM_COUNT distinct endpoints (got $(distinct_endpoint_count))" \
    test "$(distinct_endpoint_count)" = "$QUORUM_COUNT"
  # Bounded load-spread threshold across DATA_PLANES (#53, ADR-0048): 3x3=9
  # suite members over 4 planes must populate every plane (>=1; dp4 active,
  # never starved) with max-min <= 2 (1..3 suite members per plane).
  local spread_counts
  spread_counts="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdclusters -o json \
    | jq -r --argjson qs "$(printf '%s\n' "${QUORUMS[@]}" | jq -R . | jq -s .)" \
            --argjson dps "$(printf '%s\n' "${DATA_PLANES[@]}" | jq -R . | jq -s .)" '
      ([.items[] | select(.metadata.name as $n | ($qs | index($n)) != null) | .status.placement.current[]?.name]) as $p
      | [ $dps[] as $dp | "\($dp)=\([ $p[] | select(. == $dp) ] | length)" ] | join(",")')"
  assert "multi-quorum members spread across all ${#DATA_PLANES[@]} planes within threshold (each >=1, max-min<=2; got $spread_counts)" \
    bash -c "
      kubectl --kubeconfig '$KCFG' --context '$FLEET-mgmt' -n '$QUORUM_NAMESPACE' get etcdclusters -o json \
        | jq -e --argjson qs '$(printf '%s\n' "${QUORUMS[@]}" | jq -R . | jq -s .)' \
                --argjson dps '$(printf '%s\n' "${DATA_PLANES[@]}" | jq -R . | jq -s .)' '
          ([.items[] | select(.metadata.name as \$n | (\$qs | index(\$n)) != null) | .status.placement.current[]?.name]) as \$p
          | ([ \$dps[] as \$dp | ([ \$p[] | select(. == \$dp) ] | length) ]) as \$c
          | (all(\$c[]; . >= 1 and . <= 3)) and (((\$c | max) - (\$c | min)) <= 2)' >/dev/null"
  client_setup
}

# --- Act 2: lifecycle isolation -------------------------------------------
act_isolation() {
  local i q prefix victim member old_uid
  for i in $(seq 1 $((QUORUM_COUNT - 1))); do
    q="${QUORUMS[$i]}"; prefix="multi/$q/iso"
    start_writer "$q" "$prefix"
    wait_writer "$q"
  done
  # Per-quorum churn with no spec edit and no fleet-wide move: one of
  # q1's member pods is killed and heals in place on its own plane. The
  # victim is q1's first settled member — plane and name read from its
  # own status.placement.current (load-aware placement, #53: never a
  # hardcoded plane).
  victim="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "${QUORUMS[0]}" \
    -o jsonpath='{.status.placement.current[0].name}')"
  member="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "${QUORUMS[0]}" \
    -o jsonpath='{.status.placement.current[0].member}')"
  [ -n "$member" ] || fail "act 2: no member of ${QUORUMS[0]} in status.placement.current"
  q_ns="$(fleet_ns_of "${QUORUMS[0]}")"
  [ -n "$q_ns" ] || fail "act 2: no fleet identity for ${QUORUMS[0]}"
  log "act 2: killing ${QUORUMS[0]}'s member pod $member on $victim while the others serve"
  old_uid="$(kc "$victim" -n "$q_ns" get pod "$member" -o jsonpath='{.metadata.uid}')"
  kc "$victim" -n "$q_ns" delete pod "$member" --wait=false >/dev/null
  wait_for "$member restarted with a new identity" 300 bash -c "
    uid=\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$victim -n $q_ns get pod $member \
        -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    [ -n \"\$uid\" ] && [ \"\$uid\" != '$old_uid' ]"
  wait_healthy "${QUORUMS[0]}" 900
  wait_endpoint_ready 900 "${QUORUMS[0]}"
  "$NLB" wait "${QUORUMS[0]}" >/dev/null
  assert "${QUORUMS[0]} TG targets follow the member pods after the pod kill" \
    tg_tracks_pods "${QUORUMS[0]}"
  assert_placement "after ${QUORUMS[0]}'s pod kill" "${QUORUMS[0]}"
  for i in $(seq 1 $((QUORUM_COUNT - 1))); do
    q="${QUORUMS[$i]}"
    stop_writer "$q"
    assert_writer "$q during ${QUORUMS[0]} pod kill" "$q" "multi/$q/iso"
  done
}

# --- Act 3: shared evacuation — one Dataplane deletion moves every quorum --
# quorum_holds <quorum> <plane> — the quorum has a settled member on the
# plane (status.placement.current, set-wise; load-aware placement, #53).
quorum_holds() {
  # shellcheck disable=SC2086,SC2046 # intentional: one plane name per word
  printf '%s\n' $(placement_planes "$1") | grep -qx "$2"
}

act_shared_evacuation() {
  local q observer="" cand prefix evac=dp2 dp
  local on_evac=() untouched=() remaining=()
  local -A before=()
  # Which quorums hold a dp2 member is read from the LIVE placement —
  # the load-aware founding spreads the suite's quorums over every plane,
  # so the on/off split is fleet state, never a hardcoded list. The
  # writer rides a quorum that DOES lose a member (the restart window it
  # budgets is the evacuation's own), preferring one that is not act 4's
  # failover subject.
  for q in "${QUORUMS[@]}"; do
    if quorum_holds "$q" "$evac"; then
      on_evac+=("$q")
      [ -z "$observer" ] && [ "$q" != "${QUORUMS[0]}" ] && observer="$q"
    else
      untouched+=("$q")
      before[$q]="$(placement_planes "$q" | paste -sd, -)"
    fi
  done
  [ -z "$observer" ] && [ "${#on_evac[@]}" -gt 0 ] && observer="${on_evac[0]}"
  [ "${#on_evac[@]}" -gt 0 ] || fail "act 3: no suite quorum holds a member on $evac (placement: $(for q in "${QUORUMS[@]}"; do printf '%s=%s ' "$q" "$(placement_planes "$q" | paste -sd, -)"; done))"
  if [ -n "$observer" ]; then
    prefix="multi/$observer/evac"
    start_writer "$observer" "$prefix"
    wait_writer "$observer"
  fi
  # Each evacuated 3-member quorum re-selects onto its own missing
  # plane: over a four-plane fleet the replacement is the one plane it
  # did not hold, so every moved quorum converges on the remaining set.
  for dp in "${DATA_PLANES[@]}"; do
    [ "$dp" != "$evac" ] && remaining+=("$dp")
  done
  log "act 3: deleting Dataplane $evac — quorums $(paste -sd' ' <<< "${on_evac[*]}") re-select off it (shared hosting, ND10); $(paste -sd' ' <<< "${untouched[*]:-none}") stay put"
  kc mgmt delete dataplane "$evac" --wait=false >/dev/null
  for q in "${on_evac[@]}"; do
    wait_planes "$q" "${remaining[@]}"
    wait_healthy "$q" 900
    wait_endpoint_ready 900 "$q"
    "$NLB" wait "$q" >/dev/null
    assert "act 3: TG targets equal the member pod IPs on :2379 for $q" tg_tracks_pods "$q"
    assert_placement "after $q's evacuation off $evac" "$q"
    assert "act 3: $q still publishes three member endpoints" \
      test "$(endpoints_of "$q" | wc -w)" -eq 3
  done
  for q in "${untouched[@]}"; do
    wait_healthy "$q" 900
    # A quorum with no member on the evacuated plane keeps its settled
    # set — the deletion must not disturb it (snapshotted before the
    # delete; its TG is re-asserted too, same as the movers').
    assert "act 3: $q (no member on $evac) kept its settled planes (${before[$q]})" \
      test "$(placement_planes "$q" | paste -sd, -)" = "${before[$q]}"
    assert "act 3: TG targets equal the member pod IPs on :2379 for $q" tg_tracks_pods "$q"
  done
  dp_gone() { ! kc mgmt get dataplane dp2 >/dev/null 2>&1; }
  wait_for "Dataplane dp2 gone after the finalizer" 420 dp_gone
  assert "act 3: Dataplane dp2 released and gone" dp_gone
  # Restore dp2 for later suites in the fleet's AWS shape (sts auth +
  # gp3 claim template); re-applying the kind-shaped registry onto
  # sts-flipped planes trips the exactly-one-of Dataplane webhook.
  cat > "$TMP/dp-restore.yaml" <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Dataplane
metadata:
  name: dp2
  labels:
    harness-dataplane: dp2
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
    clusterName: $FLEET-dp2
YAML
  kc mgmt apply -f "$TMP/dp-restore.yaml" >/dev/null
  wait_for "Dataplane dp2 Ready again" 300 plane_ready_dp2
  assert "act 3: Dataplane dp2 re-registered and Ready" plane_ready_dp2
  if [ -n "$observer" ]; then
    stop_writer "$observer"
    # One member of the observer's quorum is replaced join-first through
    # the shared evacuation: one restart window, the family budget.
    assert_writer "$observer through the shared evacuation" "$observer" "$prefix" 1
  fi
}
plane_ready_dp2() { [ "$(kc mgmt get dataplane dp2 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }

# --- Act 4: failover on one quorum only -----------------------------------
act_failover() {
  local q="${QUORUMS[0]}" other="" cand prefix victim="" ep
  for cand in "${QUORUMS[@]}"; do [ "$cand" != "$q" ] && other="$cand"; done
  [ -n "$other" ] || fail "act 4 needs at least two quorums"
  prefix="multi/$other/failover"
  start_writer "$other" "$prefix"
  wait_writer "$other"
  # The victim is q1's first settled member, read from its own
  # status.placement.current (load-aware placement, #53: never a
  # hardcoded plane preference).
  victim="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
    -o jsonpath='{.status.placement.current[0].name}')"
  ep="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
    -o jsonpath="{.status.memberStatuses[?(@.dataPlane==\"$victim\")].clientEndpoint}" 2>/dev/null || true)"
  [ -n "$victim" ] || fail "act 4: no victim member for $q (status.placement.current)"
  [ -n "$ep" ] || fail "act 4: no client endpoint for $q-$victim"
  # The killer shares the victim pod's node (hostPID reaches its etcd); a
  # plane runs whatever nodes Karpenter launched, so it is pinned, never left
  # to the scheduler.
  victim_node="$(member_pod_node "$victim" "$q")"
  [ -n "$victim_node" ] || fail "act 4: no node for $q-$victim's pod"
  log "act 4: holding $q-$victim's etcd down for 20s on $victim_node (the other quorums keep serving)"
  kc "$victim" -n default delete pod eqo-multi-killer --ignore-not-found --wait >/dev/null 2>&1 || true
  kc "$victim" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: eqo-multi-killer, namespace: default}
spec:
  nodeName: $victim_node
  restartPolicy: Never
  hostPID: true
  terminationGracePeriodSeconds: 0
  containers:
  - name: killer
    image: $OPERAND
    securityContext: {privileged: true, runAsUser: 0}
    command: ["/bin/sh", "-c", "pat='[/]usr/bin/etcd --name=$q-$victim'; pgrep -f \"\$pat\" >/dev/null || exit 1; end=\$(( \$(date +%s) + 20 )); while [ \"\$(date +%s)\" -lt \"\$end\" ]; do pkill -9 -f \"\$pat\" || true; sleep 0.2; done"]
YAML
  wait_for "killer finished on $victim" 200 bash -c "
    p=\"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$victim -n default get pod eqo-multi-killer \
        -o jsonpath='{.status.phase}')\"; [ \"\$p\" = Succeeded ] || [ \"\$p\" = Failed ]"
  wait_healthy "$q" 300
  # The victim may have been replaced in place (new pod, new IP); the LBC
  # deregisters/registers from the EndpointSlice, so waiting on
  # EndpointReady and the target group re-confirms live membership
  # (found at the #5 AWS cue point when this was a harness sync).
  wait_endpoint_ready 300 "$q"
  "$NLB" wait "$q" >/dev/null
  assert "act 4: TG targets are the surviving member pod IPs on :2379 for $q" \
    tg_tracks_pods "$q"
  stop_writer "$other"
  assert_writer "$other through the shared NLB during $q failover" "$other" "$prefix"
  assert "act 4: $q recovered with 3 voters" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $q \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
  assert_placement "after $q's failover" "$q"
}

log "AWS multi-quorum suite: K=$QUORUM_COUNT 3-member quorums, load-aware spread across ${DATA_PLANES[*]}, through $FLEET-vip"
log "NOTE: code-only drop; run only after the Chunk 3 cue point rebuilds the fleet"
# Clean slate (#39): every harness-owned standing quorum goes, with the
# operators live so their finalizers do the cleaning; foreign quorums are
# never touched. create_quorum's own leftover branch stays as the
# rerun-over-leftovers backstop.
clear_harness_quorums
act_create
act_isolation
act_shared_evacuation
act_failover

for q in "${QUORUMS[@]}"; do delete_quorum "$q"; done
finish

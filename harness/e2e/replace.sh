#!/usr/bin/env bash
# E2E suite: replace — move members by DELETING Dataplanes (#42,
# ADR-0039): the EtcdCluster spec names no plane, so a member is retired
# by removing the Dataplane that hosts it, and a plane's node loss heals
# in place with no edit at all. Four acts under continuous writers:
#
#   1. retire a healthy member: `kubectl delete dataplane dpN`; the
#      finalizer evacuates (re-selection into status.placement.target,
#      join-first replacement — MemberPromoted before MemberRemoved —
#      finalizer released only once the member is out of raft and its
#      projection is gone), then the plane is re-registered so the fleet
#      stays whole.
#   2. outage recovery: stop a member plane's node container; the plane
#      reports not Ready — a placement GAP — and the selector admits the
#      free plane into status.placement.target while it is down (the
#      ND9/ADR-0039 gap path, live). An unreachable plane is not a move
#      trigger for current: the member keeps its entry, the quorum
#      serves on 2/3, and when the node returns (with a NEW IP) the
#      admission is withdrawn — placement does not churn on an outage —
#      and the member re-advertises on its new address, in place.
#   3. evacuation: deleting another member's Dataplane evacuates it onto
#      the registered spare (the same join-first replacement, finalizer
#      held until the member is gone).
#   4. no spare: deleting yet another member's Dataplane holds
#      (EvacuationBlocked/NoSpareDataplane, the member keeps serving),
#      and registering a plane again lets the evacuation complete by
#      itself.
#
# Requires the 3-member quorum left by scale.sh (placement
# control-selected; read from status.placement.current, never hardcoded).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"

# Read helpers: values are captured first, then compared (no quoting
# games). current_planes/target_planes are the sorted comma-joined sets.
current_planes() { placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME" | tr ' ' '\n' | sort | paste -sd, -; }
target_planes()  { placement_target_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME" | tr ' ' '\n' | sort | paste -sd, -; }
planes_csv()     { printf '%s\n' "$@" | sort | paste -sd, -; }
# target_planes_are <sorted-csv> — exit 0 iff placement.target is exactly
# this plane set. Invoked by wait_for IN THIS SHELL: a bash -c child
# cannot see the suite's functions, so a wait must never reference one
# through an escaped \$() — the child resolves it as "command not found"
# and the wait can never pass (observed live: act 1 timed out on an
# admission that had landed 25s in).
target_planes_are() { [ "$(target_planes)" = "$1" ]; }

# wait_healthy_set <timeout> <plane...> — QuorumHealthy for the current
# generation with exactly these member planes (any order: an evacuation
# swaps in place), status.placement.current carrying that set and target
# equal to it (a settled quorum, ADR-0039's stability rule).
wait_healthy_set() {
  local timeout="$1" expected; shift
  expected="$(planes_csv "$@")"
  wait_for "quorum healthy on {$expected}, placement settled" "$timeout" bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].observedGeneration}')\" = \
      \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.metadata.generation}')\" ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.placement.current[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" = '$expected' ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.placement.target[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" = '$expected' ]"
}

# target_member/current_member <plane> — the member name target/current
# carries for a plane (the in-flight admission names the successor
# before it exists; a member's name is not its plane, ND11).
target_member() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath="{.status.placement.target[?(@.name==\"$1\")].member}"
}
current_member() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath="{.status.placement.current[?(@.name==\"$1\")].member}"
}

live_endpoints() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}'
}
voters_json() { etcd_client "$CERTDIR" "$(live_endpoints)" member list -w json; }

# voter_present <member> — the live etcd membership counts <member> as a
# voter. A convergence predicate (wait_for runs it in THIS shell, the #42
# lesson), because the etcd-side membership of a healed member settles
# AFTER the Kubernetes-side signals do: two full runs snapshot the member
# list the instant QuorumHealthy, the placement and the re-advertised
# address had settled, read a membership without the healed member, and
# every LATER assertion (and the next act's preconditions) showed it back
# as a voter with zero write failures — the snapshot raced the heal, the
# end state was always correct.
voter_present() {
  local json
  json="$(voters_json)"
  printf '%s\n' "$json" | jq -e --arg m "$1" '[.members[].name] | contains([$m])' >/dev/null
}

# free_plane <current...> — the first fleet plane hosting no member.
free_plane() {
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    printf '%s\n' "$@" | grep -qx "$dp" || { echo "$dp"; return 0; }
  done
  return 1
}

# oplog_since <since> — the control operator's log since <since>: it
# carries every event record (the client-go correlator spam-filters a
# source to 25 events per object per 5 minutes), and comparing line
# positions is exact where second-resolution timestamps cannot order two
# records in one second.
oplog_since() {
  kubectl --context "$MGMT" -n etcd-multicluster-operator \
    logs deployment/etcd-multicluster-operator-controller-manager --since-time="$1" 2>/dev/null || true
}
first_line() { # <text> <pattern> — line number of the last match
  printf '%s\n' "$1" | grep -nF "$2" | tail -1 | cut -d: -f1 || true
}

# --- writers ----------------------------------------------------------------
# start_writer <label> — a fresh writer on the live member endpoints;
# stop_writer collects its numbers into WRITES / FAILURES / LAST.
ACT_WRITER_PID=""
start_writer() {
  ACT_RESULTS="$(mktemp "/tmp/quorum-replace-$1-XXXXXX.results")"
  "$(dirname "$0")/writer.sh" "$CERTDIR" "$(live_endpoints)" "$ACT_RESULTS" &
  ACT_WRITER_PID=$!
  trap 'kill -TERM ${ACT_WRITER_PID:-} 2>/dev/null || true' EXIT
  log "writer for $1 started (pid $ACT_WRITER_PID)"
}
stop_writer() {
  kill -TERM "$ACT_WRITER_PID" 2>/dev/null || true
  wait "$ACT_WRITER_PID" 2>/dev/null || true
  ACT_WRITER_PID=""
  WRITES="$(grep -o 'writes=[0-9]*' "$ACT_RESULTS" | cut -d= -f2 || true)"
  FAILURES="$(grep -o 'failures=[0-9]*' "$ACT_RESULTS" | cut -d= -f2 || true)"
  LAST="$(grep -o 'last=[0-9]*' "$ACT_RESULTS" | cut -d= -f2 || true)"
  log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"
}
writer_asserts() { # <label> <failure-bound>
  local final
  assert "$1: writer made progress (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 20
  assert "$1: write failures within bound $2 (got ${FAILURES:-unknown})" \
    bash -c "[ '${FAILURES:-99}' -le '$2' ]"
  final="$(etcd_client "$CERTDIR" "$(live_endpoints)" get counter --print-value-only)"
  assert "$1: data durable (got '$final', >= '${LAST:-?}')" test "$final" -ge "${LAST:-0}"
}

# --- preconditions ------------------------------------------------------------
CERTDIR="$(client_cert_dir)"
# Current members come from status.placement.current, not a hardcoded
# list — the suite runs after scale.sh, whose rejoin leaves the founding
# set, but stays correct after any prior move.
CURRENT=($(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME"))
[ "${#CURRENT[@]}" -eq 3 ] || { echo "precondition: cluster1 must have 3 members (has ${#CURRENT[@]})" >&2; exit 2; }
SPARE="$(free_plane "${CURRENT[@]}")" \
  || { echo "precondition: a free data plane must exist" >&2; exit 2; }
assert "precondition: placement settled before the acts (current=$(current_planes), target=$(target_planes))" \
  placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"

# --- Act 1: retire a healthy member by deleting its Dataplane -----------------
# The retiree cannot be the replacement target or the evacuation is a
# no-op; dp1 is spared for determinism (the scale survivor).
CANDIDATES=()
for dp in "${CURRENT[@]}"; do [ "$dp" != "$SPARE" ] && [ "$dp" != dp1 ] && CANDIDATES+=("$dp"); done
[ "${#CANDIDATES[@]}" -gt 0 ] || CANDIDATES=(dp1)
RETIREE="${CANDIDATES[$((RANDOM % ${#CANDIDATES[@]}))]}"
RETIREE_MEMBER="$(current_member "$RETIREE")"
AFTER1=()
for dp in "${CURRENT[@]}"; do [ "$dp" != "$RETIREE" ] && AFTER1+=("$dp"); done
AFTER1+=("$SPARE")
log "act 1: retiring $RETIREE_MEMBER on $RETIREE by deleting its Dataplane (spare is $SPARE)"

start_writer retire
ACT1_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
kubectl --context "$MGMT" delete dataplane "$RETIREE" --wait=false >/dev/null

wait_for "Dataplane $RETIREE Evacuating" 60 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$RETIREE' \
      -o jsonpath='{.status.conditions[?(@.type==\"Evacuating\")].status}')\" = True ]"
assert "Dataplane $RETIREE is held by its finalizer while Evacuating" \
  bash -c "[ -n \"\$(kubectl --context $MGMT get dataplane '$RETIREE' -o jsonpath='{.metadata.deletionTimestamp}')\" ] &&
           kubectl --context $MGMT get dataplane '$RETIREE' -o jsonpath='{.metadata.finalizers[*]}' | grep -q 'dataplane-evacuation'"

# The re-selection is published before anything acts on it: target admits
# the spare, carrying the successor's minted member name.
wait_for "placement.target admits $SPARE for the retiring $RETIREE" 120 \
  target_planes_are "$(planes_csv "${AFTER1[@]}")"
NEW_MEMBER="$(target_member "$SPARE")"
[ -n "$NEW_MEMBER" ] || fail "no member name in target for $SPARE"
assert "the successor's name is minted on the spare ($NEW_MEMBER), distinct from the retiree's ($RETIREE_MEMBER)" \
  test "$NEW_MEMBER" != "$RETIREE_MEMBER"

wait_healthy_set 900 "${AFTER1[@]}"
assert_placement "act 1 (after evacuating $RETIREE onto $SPARE)"
ACT1_JSON="$(voters_json)"
assert "replacement $NEW_MEMBER joined as voter on $SPARE, retiree $RETIREE_MEMBER gone, 3 voters" \
  bash -c "echo '$ACT1_JSON' | jq -e '(.members | length) == 3 and ([.members[].name] | contains([\"$NEW_MEMBER\"])) and ([.members[].name | contains(\"$RETIREE_MEMBER\")] | any) | not' >/dev/null"
assert "no learners remain" \
  bash -c "echo '$ACT1_JSON' | jq -e '[.members[] | select(.isLearner == true)] | length == 0' >/dev/null"

OPLOG="$(oplog_since "$ACT1_START")"
PROMOTED="$(first_line "$OPLOG" "$NEW_MEMBER promoted to voter")"
REMOVED="$(first_line "$OPLOG" "$RETIREE_MEMBER removed from the quorum")"
assert "replacement promoted before retiree removed (join-first ordering)" \
  test -n "$PROMOTED" -a -n "$REMOVED" -a "$PROMOTED" -lt "$REMOVED"

# The finalizer held through all of that and is released only now.
wait_for "Dataplane $RETIREE deleted (finalizer released)" 300 \
  bash -c "! kubectl --context $MGMT get dataplane '$RETIREE' 2>/dev/null"
assert "Dataplane $RETIREE is gone after its finalizer released" \
  bash -c "! kubectl --context $MGMT get dataplane '$RETIREE' 2>/dev/null"
wait_for "evacuated plane $RETIREE projection gone" 300 \
  bash -c "! kubectl --context $(kctx "$RETIREE") get namespace '$(quorum_ns)' 2>/dev/null"
assert "evacuated plane $RETIREE holds no projection" \
  bash -c "! kubectl --context $(kctx "$RETIREE") get namespace '$(quorum_ns)' 2>/dev/null"
stop_writer
writer_asserts "retire" 3

# Re-register the retired plane so the fleet stays whole and act 2 has a
# free plane for its gap admission (the same registry deploy.sh applied).
"$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$RETIREE" >/dev/null
wait_for "re-registered Dataplane $RETIREE Ready" 180 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$RETIREE' \
      -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"

# --- Act 2: outage recovery — dead node, healing in place ---------------------
# Stop a member plane's node (not dp1, not the act-1 replacement, to keep
# determinism): the plane goes not Ready — a placement GAP — and the
# selector admits the free plane into target while it is down. current
# never changes (an unreachable plane is not a move trigger), the quorum
# serves on 2/3, and once the node is back the admission is withdrawn:
# placement does not churn on an outage, the member heals in place on
# its new address.
CURRENT2=($(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME"))
DEAD=""
for dp in "${CURRENT2[@]}"; do
  if [ "$dp" != dp1 ] && [ "$dp" != "$SPARE" ]; then DEAD="$dp"; break; fi
done
[ -n "$DEAD" ] || DEAD=dp1
DEAD_MEMBER="$(current_member "$DEAD")"
FREE2="$RETIREE" # re-registered in act 1; the only plane hosting no member
GAP_TARGET=()
for dp in "${CURRENT2[@]}"; do [ "$dp" != "$DEAD" ] && GAP_TARGET+=("$dp"); done
GAP_TARGET+=("$FREE2")
BEFORE2_CURRENT="$(current_planes)"
log "act 2: stopping $DEAD node container (member $DEAD_MEMBER down, apiserver gone — plane not Ready)"

start_writer outage
OLD_DEAD_IP="$(node_ip "$DEAD")"
podman stop "${DEAD}-control-plane" >/dev/null
sleep 5
wait_for "Dataplane $DEAD not Ready (node down)" 120 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$DEAD' \
      -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" != True ]"

# The gap path, live: the selector admits the free plane into target
# while the member's plane is down — the only trigger that ever moves a
# settled placement (ADR-0039).
wait_for "gap: placement.target admits $FREE2 while $DEAD is not Ready" 300 \
  target_planes_are "$(planes_csv "${GAP_TARGET[@]}")"
assert "outage: placement.current keeps the unreachable member (no churn from an outage)" \
  test "$(current_planes)" = "$BEFORE2_CURRENT"

# The quorum serves on 2/3 through the outage (writer's retry budget).
log "act 2: reviving $DEAD (expect a new IP); the admission must be withdrawn once the gap heals"
podman start "${DEAD}-control-plane" >/dev/null
# Rewrite the kubeconfig first (local only), then wait for the apiserver
# at its new address, and only then refresh the Secrets on mgmt
# (deploy.sh rbac contacts the apiserver).
# (retried: right after podman start the node may not have its new address
# yet, and a single immediate attempt aborted the suite)
wait_for "$DEAD kubeconfig rewritten" 120 "$(dirname "$0")/../../scripts/kind/clusters.sh" create
wait_for "$DEAD apiserver back (new address)" 300 \
  kubectl --context "$(kctx "$DEAD")" get --raw /readyz
"$(dirname "$0")/../../scripts/kind/deploy.sh" rbac >/dev/null 2>&1

# The gap healed: the in-flight admission is withdrawn, the member heals
# in place on its plane (re-advertised on the new node IP), and the
# quorum returns to 3/3 on the ORIGINAL set.
wait_for "gap healed: placement.target back to current (admission withdrawn)" 300 \
  target_planes_are "$BEFORE2_CURRENT"
wait_healthy_set 600 "${CURRENT2[@]}"
assert_placement "act 2 (after the outage healed in place)"
assert "outage: placement.current never moved across the outage" \
  test "$(current_planes)" = "$BEFORE2_CURRENT"
NEW_DEAD_IP="$(kubectl --context "$(kctx "$DEAD")" -n "$(quorum_ns)" get member "$DEAD_MEMBER" \
  -o jsonpath='{.spec.advertisement.address}')"
assert "outage: member $DEAD_MEMBER healed in place and re-advertised ($OLD_DEAD_IP -> $NEW_DEAD_IP)" \
  member_address_ok "$DEAD" "$(quorum_ns)" "$DEAD_MEMBER"
# A WAIT, not a snapshot (see voter_present): the membership converges
# after the signals above — same predicate, bounded, failing the suite
# outright if the heal never completes.
wait_for "the quorum still counts $DEAD_MEMBER as a voter (etcd-side heal converged)" 120 \
  voter_present "$DEAD_MEMBER"
stop_writer
writer_asserts "outage" 3

# --- Act 3: evacuation onto the registered spare ------------------------------
# The act-1 retiree's plane is re-registered and hosts nothing: deleting
# another member's Dataplane must evacuate onto it (the ADR-0021
# add-then-remove replacement driven by re-selection), hold the finalizer
# until the member is gone, and only then let the object disappear.
CURRENT3=($(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME"))
[ "${#CURRENT3[@]}" -eq 3 ] || { echo "precondition: cluster1 must have 3 members for the evacuation acts (has ${#CURRENT3[@]})" >&2; exit 2; }
BLOCK="${CURRENT3[0]}"
for dp in "${CURRENT3[@]}"; do [ "$dp" = dp1 ] && BLOCK=dp1; done
EVAC_SPARE="$(free_plane "${CURRENT3[@]}")" \
  || { echo "precondition: a free data plane must exist to act as the spare" >&2; exit 2; }
[ "$EVAC_SPARE" != "$BLOCK" ] || fail "act 3: spare equals the evacuee"

# evacuation_asserts <label> <since> <evacuee> <spare> <member-plane...>
# — what every completed evacuation must show; <since> is the RFC3339
# time the act began and the trailing planes are the members expected
# afterwards.
evacuation_asserts() {
  local label="$1" since="$2" evacuee="$3" spare="$4"; shift 4
  local voters new_member old_member oplog promoted removed
  new_member="$(target_member "$spare")"
  old_member="$(current_member "$evacuee")"
  wait_healthy_set 900 "$@"
  assert_placement "$label"
  voters="$(voters_json)"
  assert "$label: member $new_member joined as voter on $spare, $evacuee's member is gone, 3 voters" \
    bash -c "echo '$voters' | jq -e '(.members | length) == 3 and ([.members[].name] | contains([\"$new_member\"])) and ([.members[].name | contains(\"$old_member\")] | any | not)' >/dev/null"
  assert "$label: no learners remain" \
    bash -c "echo '$voters' | jq -e '[.members[] | select(.isLearner == true)] | length == 0' >/dev/null"

  oplog="$(oplog_since "$since")"
  promoted="$(first_line "$oplog" "$new_member promoted to voter")"
  removed="$(first_line "$oplog" "$old_member removed from the quorum")"
  assert "$label: replacement promoted before the evacuee was removed (join-first ordering)" \
    test -n "$promoted" -a -n "$removed" -a "${promoted:-0}" -lt "${removed:-0}"

  # The finalizer held through all of that and is released only now.
  wait_for "$label: Dataplane $evacuee deleted (finalizer released)" 300 \
    bash -c "! kubectl --context $MGMT get dataplane '$evacuee' 2>/dev/null"
  assert "$label: Dataplane $evacuee is gone after its finalizer released" \
    bash -c "! kubectl --context $MGMT get dataplane '$evacuee' 2>/dev/null"
  wait_for "$label: evacuated plane $evacuee projection gone" 300 \
    bash -c "! kubectl --context $(kctx "$evacuee") get namespace '$(quorum_ns)' 2>/dev/null"
  assert "$label: evacuated plane $evacuee holds no projection" \
    bash -c "! kubectl --context $(kctx "$evacuee") get namespace '$(quorum_ns)' 2>/dev/null"
}

AFTER3=()
for dp in "${CURRENT3[@]}"; do [ "$dp" != "$BLOCK" ] && AFTER3+=("$dp"); done
AFTER3+=("$EVAC_SPARE")

assert "EtcdCluster $QUORUM_NAME has no ownerReference to any Dataplane (deleting one must never cascade)" \
  bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME -o jsonpath='{.metadata.ownerReferences}')\" ]"
assert "Dataplane $BLOCK carries the evacuation finalizer while live" \
  bash -c "kubectl --context $MGMT get dataplane '$BLOCK' -o jsonpath='{.metadata.finalizers[*]}' | grep -q 'etcd-multicluster.managed.openshift.io/dataplane-evacuation'"

log "act 3: deleting Dataplane $BLOCK (members ${CURRENT3[*]}); spare is $EVAC_SPARE"
ACT3_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_writer evacuation
kubectl --context "$MGMT" delete dataplane "$BLOCK" --wait=false >/dev/null

wait_for "Dataplane $BLOCK Evacuating" 60 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$BLOCK' \
      -o jsonpath='{.status.conditions[?(@.type==\"Evacuating\")].status}')\" = True ]"
assert "Dataplane $BLOCK is held by its finalizer while Evacuating" \
  bash -c "[ -n \"\$(kubectl --context $MGMT get dataplane '$BLOCK' -o jsonpath='{.metadata.deletionTimestamp}')\" ] &&
           kubectl --context $MGMT get dataplane '$BLOCK' -o jsonpath='{.metadata.finalizers[*]}' | grep -q 'dataplane-evacuation'"
wait_for "placement.target swapped $BLOCK for $EVAC_SPARE" 120 \
  target_planes_are "$(planes_csv "${AFTER3[@]}")"

evacuation_asserts "evacuation" "$ACT3_START" "$BLOCK" "$EVAC_SPARE" "${AFTER3[@]}"
stop_writer
writer_asserts "evacuation" 0

# --- Act 4: no spare — the deletion blocks, then proceeds when one appears ----
# After act 3 every remaining plane hosts a member and the evacuee's
# Dataplane is gone: nothing can take over. Deleting another member's
# Dataplane must hold, not drop a member; registering a plane again gives
# the evacuation its spare and it completes by itself.
CURRENT4=($(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME"))
BLOCK2="${CURRENT4[0]}"
for dp in "${CURRENT4[@]}"; do [ "$dp" = dp1 ] && BLOCK2=dp1; done
[ "$BLOCK2" != "$BLOCK" ] || BLOCK2="${CURRENT4[$(( ${#CURRENT4[@]} - 1 ))]}"
AFTER4=()
for dp in "${CURRENT4[@]}"; do [ "$dp" != "$BLOCK2" ] && AFTER4+=("$dp"); done
AFTER4+=("$BLOCK") # re-registered below: the spare the blocked evacuation uses

log "act 4: deleting Dataplane $BLOCK2 with no spare registered"
ACT4_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_writer blocked-evacuation
kubectl --context "$MGMT" delete dataplane "$BLOCK2" --wait=false >/dev/null
wait_for "Dataplane $BLOCK2 EvacuationBlocked" 90 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$BLOCK2' \
      -o jsonpath='{.status.conditions[?(@.type==\"EvacuationBlocked\")].reason}')\" = NoSpareDataplane ]"
sleep 15 # several evacuation passes: it must still be holding
assert "no spare: Dataplane $BLOCK2 reports EvacuationBlocked=True (NoSpareDataplane)" \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$BLOCK2' \
      -o jsonpath='{.status.conditions[?(@.type==\"EvacuationBlocked\")].status}')\" = True ]"
assert "no spare: Dataplane $BLOCK2 is still held by its finalizer" \
  bash -c "kubectl --context $MGMT get dataplane '$BLOCK2' -o jsonpath='{.metadata.finalizers[*]}' | grep -q 'dataplane-evacuation'"
assert "no spare: placement.current still lists $BLOCK2 and the quorum still has 3 members" \
  bash -c "printf '%s\n' $(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME") | grep -qx '$BLOCK2' &&
           [ \"\$(echo '$(voters_json)' | jq '.members | length')\" = 3 ]"

log "registering $BLOCK again so $BLOCK2 has a spare to evacuate to"
"$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$BLOCK" >/dev/null
evacuation_asserts "blocked-evacuation" "$ACT4_START" "$BLOCK2" "$BLOCK" "${AFTER4[@]}"
stop_writer
writer_asserts "blocked-evacuation" 0

# Leave the harness whole: every fleet Dataplane registered, so the
# destroy suite (and a rerun) finds the fleet as deploy.sh left it.
"$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$BLOCK2" >/dev/null
for dp in "${DATA_PLANES[@]}"; do
  assert "Dataplane $dp is registered and Ready again" \
    bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$dp' -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
done
assert "placement settled at the end (current=$(current_planes))" \
  placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"

finish

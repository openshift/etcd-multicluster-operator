#!/usr/bin/env bash
# E2E suite: availability — the #59/#24/#31 failure-response surface
# (ADR-0052). Self-contained: creates and removes its own quorums.
#
#   Act A (#59): scale one FREE plane's member-operator deployment to 0.
#     The operational probes must report Dataplane Available=False/
#     MemberOperatorUnavailable immediately, while Ready stays True through
#     the gap debounce (no planeGapped churn); a NEW 1-member quorum lands
#     only on an Available plane (never the impaired one); a settled
#     quorum on other planes does not move; scaling the operator back
#     restores Available=True.
#   Act B (#24): freeze one member's etcd (SIGSTOP — endpoint unreachable,
#     plane healthy). Under spec.autoReplace=SuggestOnly the operator
#     reports AutoReplacement=True/Suggested and mutates NOTHING; flipped
#     to Enabled it replaces the member ON THE SAME PLANE (OD-2), the
#     quorum returns to 3 healthy voters under a continuous writer, and
#     the writer's data stays durable.
#   Act C (#31): the control operator's log over the whole run carries no
#     unhealthy-cluster tight loop — the per-quorum backoff bounds the
#     retry pacing (the rate proof itself is the unit test; this is the
#     live witness).
#
# Kind planes report no zones (kubeconfig profile), so the clusterZone half
# of #59's zone-impairment probing cannot be driven here; its witness is
# the unit table test in control-operator (ADR-0052 D1).
set -euo pipefail
# shellcheck source=lib.sh disable=SC1091
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# The member-operator deployment on each data plane (scripts/kind/
# deploy.sh names both).
MEMBER_OP_NS="etcd-multicluster-member-operator"
MEMBER_OP_DEPLOY="etcd-multicluster-member-operator-controller-manager"
SUITE_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# A second, 1-member quorum for the Act A placement check: its own name,
# so its own fleet identity and plane namespace — never cluster1's cached
# quorum_ns (#54).
PROBE="$QUORUM_NAME-probe"

# --- read helpers ------------------------------------------------------------
# All placement reads are dynamic (status.placement.current, never a
# hardcoded plane). Predicates are functions so wait_for re-runs them in
# THIS shell on every poll (a bash -c child cannot see suite functions —
# the #42 lesson recorded in replace.sh).

# dp_status/dp_reason <plane> <condition> — the Dataplane condition's
# status/reason, or "" when absent (a condition not yet populated is an
# observation, not an error)
dp_status() {
  kubectl --context "$MGMT" get dataplane "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].status}' 2>/dev/null || true
}
dp_reason() {
  kubectl --context "$MGMT" get dataplane "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].reason}' 2>/dev/null || true
}
# q_status/q_reason <quorum> <condition> — same for an EtcdCluster
q_status() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].status}' 2>/dev/null || true
}
q_reason() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].reason}' 2>/dev/null || true
}
# member_on <plane> — the member name placement.current carries for <plane>
member_on() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.placement.current[?(@.name=="'"$1"'")].member}' 2>/dev/null || true
}
planes_csv() {
  # shellcheck disable=SC2046 # one plane per word is the contract (lib.sh)
  sorted_csv $(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME")
}
members_health() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.memberStatuses[*].health}' 2>/dev/null || true
}

# --- wait predicates (each one reads live state per poll) ---------------------
dp_status_is()  { [ "$(dp_status "$1" "$2")" = "$3" ]; }
dp_reason_is()  { [ "$(dp_reason "$1" "$2")" = "$3" ]; }
q_status_is()   { [ "$(q_status "$1" "$2")" = "$3" ]; }
q_reason_is()   { [ "$(q_reason "$1" "$2")" = "$3" ]; }
q_healthy()     { q_status_is "$1" QuorumHealthy True; }
member_on_is()  { [ "$(member_on "$1")" = "$2" ]; }
member_on_differs() { # <plane> <predecessor> — current carries a NEW name
  local cur
  cur="$(member_on "$1")"
  [ -n "$cur" ] && [ "$cur" != "$2" ]
}
member_health_is() { # <member> <health>
  [ "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
      -o jsonpath='{.status.memberStatuses[?(@.name=="'"$1"'")].health}' 2>/dev/null || true)" = "$2" ]
}
all_members_healthy() { [ "$(members_health)" = 'Healthy Healthy Healthy' ]; }
no_etcdclusters() {
  [ -z "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)" ]
}
quorum_gone() { # <quorum>
  [ -z "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o name 2>/dev/null || true)" ]
}
namespace_gone() { # <plane> <namespace>
  ! kubectl --context "$(kctx "$1")" get namespace "$2" >/dev/null 2>&1
}

wait_healthy() { wait_for "quorum $1 healthy" "$2" q_healthy "$1"; }

apply_quorum() { # <name> <members> — the suite's quorum shape (endpoint
  # host, ladder rung V1; the operator owns placement and ports)
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $1
spec:
  members: $2
  image: ${ETCD_IMAGE_V1}
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
EOF
}

# free_plane_of <plane...> — the first fleet plane hosting no member of the
# founding quorum
free_plane_of() {
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    printf '%s\n' "$@" | grep -qx "$dp" || { echo "$dp"; return 0; }
  done
  return 1
}

oplog_since() { # <since> — the control operator's log since <since>
  kubectl --context "$MGMT" -n etcd-multicluster-operator \
    logs deployment/etcd-multicluster-operator-controller-manager --since-time="$1" 2>/dev/null || true
}

# --- clean slate (self-contained) ------------------------------------------
# Every standing EtcdCluster is deleted with its fleet identity resolved
# FIRST (the wait reads the cache — resolving after the delete would pass
# vacuously, #54's rule), then its data backstop runs.
SWEEP_NS=()
sweep_standing_quorums() {
  local standing q ns n dp
  standing="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)"
  [ -n "$standing" ] || return 0
  log "deleting standing EtcdClusters: $(echo "$standing" | tr '\n' ' ')"
  for q in $standing; do
    q="${q#etcdcluster/}"
    ns="$(fleet_ns "$QUORUM_NAMESPACE" "$q")"
    [ -n "$ns" ] && SWEEP_NS+=("$ns")
    kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$q" --wait=false >/dev/null
  done
  wait_for "standing EtcdClusters removed" 180 no_etcdclusters
  for n in "${SWEEP_NS[@]}"; do
    clean_member_data "$n"
    for dp in "${DATA_PLANES[@]}"; do
      wait_for "swept namespace $n gone on $dp" "$CLEANUP_BUDGET_S" namespace_gone "$dp" "$n"
    done
  done
}

# --- best-effort fleet restore (safe in an EXIT trap) -----------------------
# The acts' mutable state is tracked here so a failed run leaves the fleet
# runnable: the frozen member thawed, the impaired plane's member-operator
# back at one replica, the writer stopped.
FROZEN=""
IMPAIRED=""
WRITER_PID=""
writer_results=""
restore_fleet() {
  local plane member
  if [ -n "${WRITER_PID:-}" ]; then
    kill -TERM "$WRITER_PID" 2>/dev/null || true
    wait "$WRITER_PID" 2>/dev/null || true
    WRITER_PID=""
  fi
  if [ -n "${FROZEN:-}" ]; then
    read -r plane member <<< "$FROZEN"
    kubectl --context "$(kctx "$plane")" -n "$(quorum_ns 2>/dev/null || true)" \
      annotate member "$member" etcd-multicluster.managed.openshift.io/paused- >/dev/null 2>&1 || true
    FROZEN=""
  fi
  if [ -n "${IMPAIRED:-}" ]; then
    kubectl --context "$(kctx "$IMPAIRED")" -n "$MEMBER_OP_NS" \
      scale "deployment/$MEMBER_OP_DEPLOY" --replicas=1 >/dev/null 2>&1 || true
    IMPAIRED=""
  fi
}
trap restore_fleet EXIT

# --- writers (the replace.sh shape) -----------------------------------------
live_endpoints() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}'
}
start_writer() { # <label>
  writer_results="$(mktemp "/tmp/quorum-avail-$1-XXXXXX.results")"
  "$(dirname "$0")/writer.sh" "$CERTDIR" "$(live_endpoints)" "$writer_results" &
  WRITER_PID=$!
  log "writer for $1 started (pid $WRITER_PID)"
}
stop_writer() {
  kill -TERM "$WRITER_PID" 2>/dev/null || true
  wait "$WRITER_PID" 2>/dev/null || true
  WRITER_PID=""
  WRITES="$(grep -o 'writes=[0-9]*' "$writer_results" | cut -d= -f2 || true)"
  FAILURES="$(grep -o 'failures=[0-9]*' "$writer_results" | cut -d= -f2 || true)"
  LAST="$(grep -o 'last=[0-9]*' "$writer_results" | cut -d= -f2 || true)"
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
for dp in "${DATA_PLANES[@]}"; do
  wait_for "Dataplane $dp Ready (fleet standing)" 180 dp_status_is "$dp" Ready True
  wait_for "Dataplane $dp Available (probes green, #59)" 180 dp_status_is "$dp" Available True
done
sweep_standing_quorums

# --- founding: a 3-member hostPath quorum -------------------------------------
log "founding $QUORUM_NAME with 3 members (placement is control's, ADR-0039)"
apply_quorum "$QUORUM_NAME" 3
wait_healthy "$QUORUM_NAME" 420
assert_placement "founding"
read -r -a CURRENT <<< "$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
[ "${#CURRENT[@]}" -eq 3 ] || { echo "precondition: $QUORUM_NAME must have 3 members (has ${#CURRENT[@]})" >&2; exit 2; }
IMPAIRED="$(free_plane_of "${CURRENT[@]}")" \
  || { echo "precondition: a free data plane must exist" >&2; exit 2; }
SETTLED_CSV="$(sorted_csv "${CURRENT[@]}")"
CERTDIR="$(client_cert_dir)"
assert "founding: all members healthy ($(members_health))" all_members_healthy
assert "founding: auto-replacement is armed and idle (mode inheriting the operator flag)" \
  q_status_is "$QUORUM_NAME" AutoReplacement False

# --- Act A (#59): the probes see a down member operator -----------------------
# The impaired plane is the FREE one (hosts no member), so even if it stays
# impaired past the debounce and its Ready flips False, no settled member is
# affected — the act isolates the probe verdict from quorum churn.
log "act A: scaling $MEMBER_OP_DEPLOY on $IMPAIRED to 0 (MemberOperatorUnavailable)"
kubectl --context "$(kctx "$IMPAIRED")" -n "$MEMBER_OP_NS" \
  scale "deployment/$MEMBER_OP_DEPLOY" --replicas=0 >/dev/null

# The dataplane reconciler probes on its 30s steady pass; the gap debounce
# counts from the FIRST failing pass. Available flips False immediately;
# Ready must still be True when the verdict lands — well inside the window.
wait_for "act A: Dataplane $IMPAIRED Available=False within the debounce" 60 \
  dp_status_is "$IMPAIRED" Available False
assert "act A: the probe failure is named (reason $(dp_reason "$IMPAIRED" Available))" \
  dp_reason_is "$IMPAIRED" Available MemberOperatorUnavailable
assert "act A: Ready stays True through the gap debounce (no planeGapped from one probe failure)" \
  dp_status_is "$IMPAIRED" Ready True
assert "act A: settled quorum still healthy while the plane is impaired" q_healthy "$QUORUM_NAME"

# A NEW quorum may only use Available planes: with $IMPAIRED out, the
# 1-member $PROBE must land on one of the founding planes, never $IMPAIRED
# (placement is read from status, never assumed).
log "act A: creating the 1-member quorum $PROBE while $IMPAIRED is not Available"
apply_quorum "$PROBE" 1
wait_healthy "$PROBE" 420
PROBE_PLANE="$(placement_planes "$QUORUM_NAMESPACE" "$PROBE")"
assert "act A: $PROBE landed on an Available plane ($PROBE_PLANE), never the impaired $IMPAIRED" \
  test -n "$PROBE_PLANE" -a "$PROBE_PLANE" != "$IMPAIRED"
assert_placement "act A (the probe quorum)" "$QUORUM_NAMESPACE" "$PROBE"

# The settled quorum never churned: same planes, still settled, still
# healthy — the debounce holds placement decisions, the probe only gates
# NEW placements.
assert "act A: the settled quorum's planes did not move (still $(planes_csv))" \
  test "$(planes_csv)" = "$SETTLED_CSV"
assert "act A: the settled quorum is still settled" \
  placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"
assert "act A: the settled quorum is still healthy" q_healthy "$QUORUM_NAME"

# Restore the plane: the operator comes back and the probes go green again
# (still inside the act, so the teardown asserts a whole fleet).
kubectl --context "$(kctx "$IMPAIRED")" -n "$MEMBER_OP_NS" \
  scale "deployment/$MEMBER_OP_DEPLOY" --replicas=1 >/dev/null
kubectl --context "$(kctx "$IMPAIRED")" -n "$MEMBER_OP_NS" \
  rollout status "deployment/$MEMBER_OP_DEPLOY" --timeout=180s >/dev/null
wait_for "act A: $IMPAIRED Available=True again (probes green)" 180 \
  dp_status_is "$IMPAIRED" Available True
assert "act A: Available=True restored on $IMPAIRED" dp_status_is "$IMPAIRED" Available True
IMPAIRED=""

# Remove the probe quorum before the next act (#54: the identity is
# resolved before the delete and kept for the waits).
PROBE_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$PROBE")"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$PROBE" >/dev/null
wait_for "act A: $PROBE removed" 180 quorum_gone "$PROBE"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "act A: $PROBE namespace gone on $dp" "$CLEANUP_BUDGET_S" namespace_gone "$dp" "$PROBE_NS"
done
clean_member_data "$PROBE_NS"
assert "act A: the founding quorum is untouched after the act (still $(planes_csv))" \
  test "$(planes_csv)" = "$SETTLED_CSV"

# --- Act B (#24): suggest, then replace, a dead member ------------------------
# Pause the victim Member and delete its pod: member-operator honors the
# pause annotation and does not recreate the pod, so the endpoint stops
# answering (connection refused) while the plane stays Available=True and
# Ready=True — a deterministic sustained single-member failure with zero
# plane impairment. (Container PID 1 ignores SIGSTOP in Linux PID namespaces.)
log "act B: killing one member pod while paused (SuggestOnly first)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
  -p '{"spec":{"autoReplace":"SuggestOnly"}}' >/dev/null
VICTIM="${CURRENT[0]}"
VICTIM_MEMBER="$(member_on "$VICTIM")"
[ -n "$VICTIM_MEMBER" ] || fail "act B: no member on $VICTIM in placement.current"
kubectl --context "$(kctx "$VICTIM")" -n "$(quorum_ns)" annotate member "$VICTIM_MEMBER" \
  etcd-multicluster.managed.openshift.io/paused=true >/dev/null
FROZEN="$VICTIM $VICTIM_MEMBER"
kubectl --context "$(kctx "$VICTIM")" -n "$(quorum_ns)" delete pod "$VICTIM_MEMBER" --wait=true >/dev/null
log "act B: $VICTIM_MEMBER on $VICTIM paused and pod deleted"

start_writer suggest
wait_for "act B: the frozen member reported Unhealthy" 180 \
  member_health_is "$VICTIM_MEMBER" Unhealthy
# The classification just started; the debounce cannot have elapsed yet, so
# nothing may be suggested at this instant.
assert "act B: no suggestion before the debounce elapses (reason: $(q_reason "$QUORUM_NAME" AutoReplacement))" \
  test "$(q_reason "$QUORUM_NAME" AutoReplacement)" != Suggested

wait_for "act B: replacement suggested after the debounce (SuggestOnly)" 240 \
  q_reason_is "$QUORUM_NAME" AutoReplacement Suggested
assert "act B: AutoReplacement=True/Suggested (SuggestOnly)" \
  q_status_is "$QUORUM_NAME" AutoReplacement True

# SuggestOnly mutates NOTHING: same members, same placement, the frozen
# member still a voter.
assert "act B: SuggestOnly never replaces — the frozen member is still current on $VICTIM" \
  member_on_is "$VICTIM" "$VICTIM_MEMBER"
SUGGEST_VOTERS="$(etcd_client "$CERTDIR" "$(live_endpoints)" member list -w json)"
assert "act B: the frozen member is still a voter (no membership mutation under SuggestOnly)" \
  bash -c "echo '$SUGGEST_VOTERS' | jq -e '(.members | length) == 3 and ([.members[].name] | contains([\"$VICTIM_MEMBER\"]))' >/dev/null"
assert "act B: the placement never moved under SuggestOnly (still $(planes_csv))" \
  test "$(planes_csv)" = "$SETTLED_CSV"

stop_writer
writer_asserts "act B (suggest)" 9

# Flip to Enabled: the replacement must complete on the SAME plane (OD-2),
# and the quorum must return to 3 healthy voters under the writer.
log "act B: switching to autoReplace=Enabled — same-plane replacement expected"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
  -p '{"spec":{"autoReplace":"Enabled"}}' >/dev/null
start_writer replace
wait_for "act B: a successor member replaces the frozen one on the SAME plane $VICTIM" 420 \
  member_on_differs "$VICTIM" "$VICTIM_MEMBER"
NEW_MEMBER="$(member_on "$VICTIM")"
assert "act B: the successor's name is freshly minted ($NEW_MEMBER), distinct from the frozen member's" \
  test -n "$NEW_MEMBER" -a "$NEW_MEMBER" != "$VICTIM_MEMBER"
FROZEN=""

wait_healthy "$QUORUM_NAME" 900
wait_for "act B: all members healthy again" 420 all_members_healthy
wait_for "act B: auto-replacement back to False/Idle" 300 \
  q_reason_is "$QUORUM_NAME" AutoReplacement Idle
assert_placement "act B (after the automatic replacement)"
assert "act B: the replacement stayed on the same plane set (still $(planes_csv))" \
  test "$(planes_csv)" = "$SETTLED_CSV"
assert "act B: AutoReplacement=False (idle)" q_status_is "$QUORUM_NAME" AutoReplacement False
REPLACED_VOTERS="$(etcd_client "$CERTDIR" "$(live_endpoints)" member list -w json)"
assert "act B: 3 voters, the successor present, the frozen member gone, no learners" \
  bash -c "echo '$REPLACED_VOTERS' | jq -e '(.members | length) == 3
           and ([.members[].name] | contains([\"$NEW_MEMBER\"]))
           and ([.members[].name | contains(\"$VICTIM_MEMBER\")] | any | not)
           and ([.members[] | select(.isLearner == true)] | length == 0)' >/dev/null"

stop_writer
writer_asserts "act B (replace)" 9

# --- Act C (#31): bounded retry pacing in the operator log --------------------
# A tight loop (every failing reconcile retrying the membership mutation)
# would print hundreds of unhealthy-cluster lines across this suite; the
# backoff tracker caps attempts at one per window per quorum. Bounded rate
# and Scaling stability are the unit proofs in control-operator; this is
# the live no-storm witness.
OPLOG="$(oplog_since "$SUITE_START")"
HEALTH_RETRIES="$(printf '%s\n' "$OPLOG" | grep -c 'unhealthy cluster' || true)"
SCALING_ERRORS="$(printf '%s\n' "$OPLOG" | grep -c 'MembershipError' || true)"
assert "act C: no unhealthy-cluster retry storm (got ${HEALTH_RETRIES} lines, bound 20)" \
  test "$HEALTH_RETRIES" -le 20
assert "act C: no Scaling error flapping (got ${SCALING_ERRORS} lines, bound 10)" \
  test "$SCALING_ERRORS" -le 10

# --- teardown: leave a clean, whole fleet --------------------------------------
log "teardown: deleting $QUORUM_NAME"
remember_quorum_ns
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
wait_for "teardown: $QUORUM_NAME removed" 180 quorum_gone "$QUORUM_NAME"
wait_namespaces_gone
clean_member_data "$(quorum_ns)"
for dp in "${DATA_PLANES[@]}"; do
  assert "teardown: Dataplane $dp Ready" dp_status_is "$dp" Ready True
  assert "teardown: Dataplane $dp Available" dp_status_is "$dp" Available True
  assert "teardown: member-operator back at one replica on $dp" \
    bash -c "[ \"\$(kubectl --context $(kctx "$dp") -n $MEMBER_OP_NS get deployment $MEMBER_OP_DEPLOY \
        -o jsonpath='{.spec.replicas}')\" = 1 ]"
done

rm -f "$writer_results"
rm -rf "$CERTDIR"
trap - EXIT
finish

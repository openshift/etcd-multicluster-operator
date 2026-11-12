#!/usr/bin/env bash
# E2E suite: replace — retire a healthy member onto the 4th data plane,
# then recover from a dead data plane by swapping in a replacement
# (ADR-0021, ADR-0005's replacement flow). Under a continuous writer:
# bounded write failures and durable data through both acts. Then
# Dataplane deletion (ADR-0027): deleting a Dataplane evacuates its
# member onto a spare through the same replacement flow, the finalizer
# holds until the member is gone, and with no spare the deletion blocks
# instead of dropping a member — each under its own writer with zero
# write failures. Requires the 3-member quorum left by scale.sh on
# dp1/dp2/dp3.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"

wait_healthy_planes() { # wait_healthy_planes <timeout> <plane1> <plane2> <plane3>
  local timeout="$1"; shift
  local expected
  expected="$(printf '%s ' "$@" | sed 's/ $//')"
  wait_for "quorum healthy on $expected" "$timeout" bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.memberStatuses[*].dataPlane}')\" = '$expected' ]"
}

voters_json() { etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json; }

# --- Act 1: retire a random healthy member onto dp4 ------------------------
CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"

# Current members come from live status, not a hardcoded list — the suite
# runs after scale.sh, which ends on dp1/dp2/dp3, but stays correct after
# any prior swap.
CURRENT=($(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME"   -o jsonpath='{.status.memberStatuses[*].dataPlane}'))
[ "${#CURRENT[@]}" -eq 3 ] || { echo "precondition: cluster1 must have 3 members (has ${#CURRENT[@]})" >&2; exit 2; }
# The replacement is the first plane that is not currently a member —
# dp4 in the canonical chain (scale ends on dp1/dp2/dp3), or a freed
# plane on standalone reruns. The retiree cannot be the replacement
# target or the swap is a no-op.
REPLACEMENT=""
for dp in "${DATA_PLANES[@]}"; do
  if ! printf '%s\n' "${CURRENT[@]}" | grep -qx "$dp"; then REPLACEMENT="$dp"; break; fi
done
[ -n "$REPLACEMENT" ] || { echo "precondition: a free data plane must exist" >&2; exit 2; }
CANDIDATES=()
for dp in "${CURRENT[@]}"; do [ "$dp" != "$REPLACEMENT" ] && CANDIDATES+=("$dp"); done
[ "${#CANDIDATES[@]}" -gt 0 ] || { echo "precondition: a member other than $REPLACEMENT must exist" >&2; exit 2; }
RETIREE="${CANDIDATES[$((RANDOM % ${#CANDIDATES[@]}))]}"
log "retiring $RETIREE onto $REPLACEMENT (one-for-one swap)"

RESULTS="$(mktemp /tmp/quorum-replace-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$ENDPOINTS" "$RESULTS" &
WRITER_PID=$!
trap 'kill -TERM $WRITER_PID 2>/dev/null || true' EXIT
log "writer started (pid $WRITER_PID)"

NEW_SET=()
for dp in "${CURRENT[@]}"; do
  [ "$dp" != "$RETIREE" ] && NEW_SET+=("$dp")
done
NEW_SET+=("$REPLACEMENT")
patch_data_planes() { # patch_data_planes <dp...>
  local planes="" dp
  for dp in "$@"; do
    planes+=", {\"name\": \"$dp\"}"
  done
  planes="${planes#, }"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"dataplanes\":[$planes]}}" >/dev/null
}
patch_data_planes "${NEW_SET[@]}"

wait_healthy_planes 600 "${NEW_SET[@]}"

assert_placement "after retiring $RETIREE onto $REPLACEMENT"
ACT1_JSON="$(voters_json)"
assert "replacement joined as voter on $REPLACEMENT, retiree $RETIREE gone" \
  bash -c "echo '$ACT1_JSON' | jq -e '(.members | length) == 3 and ([.members[].name] | contains([\"cluster1-$REPLACEMENT\"])) and ([.members[].name | contains(\"cluster1-$RETIREE\")] | any) | not' >/dev/null"
assert "no learners remain" \
  bash -c "echo '$ACT1_JSON' | jq -e '[.members[] | select(.isLearner == true)] | length == 0' >/dev/null"

# ADR-0005 ordering proof: the replacement was promoted BEFORE the
# retiree was removed — this replacement's promotion and this retiree's
# removal, specifically. Timestamps come from event records, falling
# back to the control operator's log when the record was dropped: the
# client-go event correlator spam-filters a source to 25 events per
# object per 5 minutes (no per-reason split), and #16's faster joins
# make the chain event-dense enough to cross that line — the operator's
# log carries every record, emitted ahead of the filter. Both
# assignments are guarded so a missing record fails the assertion below
# rather than the script.
member_record_at() { # member_record_at <reason> <message-match> — last matching record's timestamp
  local ts
  ts="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get events --sort-by=.lastTimestamp \
    -o jsonpath="{range .items[?(@.reason==\"$1\")]}{.message} {.lastTimestamp}{\"\\n\"}{end}" \
    | grep -F "$2" | tail -1 | awk '{print $NF}' || true)"
  if [ -z "$ts" ]; then
    ts="$(kubectl --context "$MGMT" -n etcd-multicluster-operator \
      logs deployment/etcd-multicluster-operator-controller-manager 2>/dev/null \
      | grep -F "$2" | tail -1 | cut -f1 || true)"
  fi
  echo "$ts"
}
PROMOTED_AT="$(member_record_at MemberPromoted "cluster1-$REPLACEMENT promoted to voter")"
REMOVED_AT="$(member_record_at MemberRemoved "cluster1-$RETIREE removed from the quorum")"
assert "replacement promoted before retiree removed (join-first ordering)" \
  test -n "$PROMOTED_AT" -a -n "$REMOVED_AT" -a ! "$PROMOTED_AT" '>' "$REMOVED_AT"

wait_for "retired plane $RETIREE projection gone" 300 \
  bash -c "! kubectl --context $(kctx "$RETIREE") get namespace '$QUORUM_NAME' 2>/dev/null"

# --- Act 2: outage recovery — dead plane swapped with a live one -----------
# Kill a current member's node (not the survivor set's first plane, to
# keep determinism): any current member other than dp1.
DEAD=""
for dp in "${NEW_SET[@]}"; do
  if [ "$dp" != "dp1" ] && [ "$dp" != "$REPLACEMENT" ]; then DEAD="$dp"; break; fi
done
[ -n "$DEAD" ] || DEAD="dp1"
log "outage: stopping $DEAD node container (member down, apiserver gone)"
podman stop "${DEAD}-control-plane" >/dev/null
sleep 5

# The quorum serves on 2/3: writes continue (writer's retry budget).
log "swapping dead plane $DEAD for $RETIREE (stale data auto-cleaned on rejoin)"
REVIVED_SET=()
for dp in "${NEW_SET[@]}"; do
  [ "$dp" != "$DEAD" ] && REVIVED_SET+=("$dp")
done
REVIVED_SET+=("$RETIREE")
patch_data_planes "${REVIVED_SET[@]}"

wait_healthy_planes 600 "${REVIVED_SET[@]}"

assert_placement "after replacing dead plane $DEAD"
ACT2_JSON="$(voters_json)"
assert "dead member $DEAD replaced by $RETIREE, 3 voters" \
  bash -c "echo '$ACT2_JSON' | jq -e '(.members | length) == 3 and ([.members[].name] | contains([\"cluster1-$RETIREE\"])) and ([.members[].name | contains(\"cluster1-$DEAD\")] | any) | not' >/dev/null"

# --- Writer results --------------------------------------------------------
kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2)"
FAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2)"
LAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2)"
log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"

assert "writer made progress through both acts (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 20
assert "write failures bounded across retire and outage (${FAILURES:-unknown})" \
  bash -c "[ '${FAILURES:-99}' -le 3 ]"

FINAL="$(etcd_client "$CERTDIR" "$ENDPOINTS" get counter --print-value-only)"
assert "data durable across both acts (got '$FINAL', >= '${LAST:-?}')" \
  test "$FINAL" -ge "${LAST:-0}"

# --- Revived plane stays quiesced ------------------------------------------
# The revived node typically returns with a NEW IP (podman reassigns
# DHCP leases on the kind bridge) — the real-world analogue of a rebuilt
# cluster. Refresh the kubeconfig and its Secret on mgmt, as an operator
# would, so the janitor can reach the plane again.
log "restarting $DEAD node (expect new IP); refreshing its kubeconfig wiring"
podman start "${DEAD}-control-plane" >/dev/null
# Rewrite the kubeconfig first (local only), then wait for the
# apiserver at its new address, and only then refresh the Secrets on
# mgmt (deploy.sh rbac contacts the apiserver).
# (retried: right after podman start the node may not have its new address
# yet, and a single immediate attempt aborted the suite)
wait_for "$DEAD kubeconfig rewritten" 120 "$(dirname "$0")/../clusters.sh" create
wait_for "$DEAD apiserver back (new address)" 300 \
  kubectl --context "$(kctx "$DEAD")" get --raw /readyz
"$(dirname "$0")/../deploy.sh" rbac >/dev/null 2>&1
wait_for "janitor removed $DEAD's stale projection" 300 \
  bash -c "! kubectl --context $(kctx "$DEAD") get namespace '$QUORUM_NAME' 2>/dev/null"
assert "revived plane $DEAD holds no membership" \
  bash -c "! echo '$(voters_json)' | jq -e '[.members[].name] | contains([\"cluster1-$DEAD\"])' >/dev/null"

# --- Act 3: deleting a Dataplane evacuates its member (ADR-0027) ------------
# Acts 1-2 end on three member planes plus one free plane (the revived
# one) — the spare. Deleting a member's Dataplane must make the control
# operator swap the spare in (the ADR-0021 add-then-remove replacement),
# hold the Dataplane's finalizer until the member is gone, and only then
# let the object disappear. The planes are chosen from live state: Act 1
# picks its retiree at random, so which plane is spare varies by run.

# wait_healthy_set <timeout> <plane...> — QuorumHealthy for the current
# generation with exactly these member planes, whatever their order (an
# evacuation swaps in place, so the order is not the caller's).
wait_healthy_set() {
  local timeout="$1"; shift
  local expected
  expected="$(printf '%s\n' "$@" | sort | tr '\n' ' ' | sed 's/ $//')"
  wait_for "quorum healthy on {$expected}" "$timeout" bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].observedGeneration}')\" = \
      \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.metadata.generation}')\" ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.memberStatuses[*].dataPlane}' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ \$//')\" = '$expected' ]"
}

# live_voters_json — member list over the CURRENT member endpoints: the
# ENDPOINTS captured at the top predate the replacements above.
live_voters_json() {
  etcd_client "$CERTDIR" \
    "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')" \
    member list -w json
}

# start_writer <label> — a fresh writer on the live member endpoints;
# stop_writer collects its numbers into WRITES / FAILURES / LAST.
ACT_WRITER_PID=""
start_writer() {
  local endpoints
  endpoints="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"
  ACT_RESULTS="$(mktemp "/tmp/quorum-replace-$1-XXXXXX.results")"
  "$(dirname "$0")/writer.sh" "$CERTDIR" "$endpoints" "$ACT_RESULTS" &
  ACT_WRITER_PID=$!
  trap 'kill -TERM $WRITER_PID ${ACT_WRITER_PID:-} 2>/dev/null || true' EXIT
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

# evacuation_asserts <label> <since> <evacuee> <spare> <member-plane...>
# — what every completed evacuation must show; <since> is the RFC3339
# time the act began and the trailing planes are the members expected
# afterwards.
evacuation_asserts() {
  local label="$1" since="$2" evacuee="$3" spare="$4"; shift 4
  local voters
  wait_healthy_set 900 "$@"
  assert_placement "$label"
  voters="$(live_voters_json)"
  assert "$label: member on $spare joined as voter, $evacuee's member is gone, 3 voters" \
    bash -c "echo '$voters' | jq -e '(.members | length) == 3 and ([.members[].name] | contains([\"cluster1-$spare\"])) and ([.members[].name | contains(\"cluster1-$evacuee\")] | any | not)' >/dev/null"
  assert "$label: no learners remain" \
    bash -c "echo '$voters' | jq -e '[.members[] | select(.isLearner == true)] | length == 0' >/dev/null"

  # Join-first ordering, proven from the control operator's log of THIS
  # act: it carries every record (events are spam-filtered, and a stale
  # event from an earlier act with the same member names would mask a
  # dropped fresh one), and comparing line positions is exact where
  # second-resolution timestamps cannot order two records in one second.
  local oplog promoted removed
  oplog="$(kubectl --context "$MGMT" -n etcd-multicluster-operator \
    logs deployment/etcd-multicluster-operator-controller-manager --since-time="$since" 2>/dev/null || true)"
  promoted="$(printf '%s\n' "$oplog" | grep -nF "cluster1-$spare promoted to voter" | tail -1 | cut -d: -f1 || true)"
  removed="$(printf '%s\n' "$oplog" | grep -nF "cluster1-$evacuee removed from the quorum" | tail -1 | cut -d: -f1 || true)"
  assert "$label: replacement promoted before the evacuee was removed (join-first ordering)" \
    test -n "$promoted" -a -n "$removed" -a "${promoted:-0}" -lt "${removed:-0}"

  # The finalizer held through all of that and is released only now.
  wait_for "$label: Dataplane $evacuee deleted (finalizer released)" 300 \
    bash -c "! kubectl --context $MGMT get dataplane '$evacuee' 2>/dev/null"
  assert "$label: Dataplane $evacuee is gone after its finalizer released" \
    bash -c "! kubectl --context $MGMT get dataplane '$evacuee' 2>/dev/null"
  wait_for "$label: evacuated plane $evacuee projection gone" 300 \
    bash -c "! kubectl --context $(kctx "$evacuee") get namespace '$QUORUM_NAME' 2>/dev/null"
  assert "$label: evacuated plane $evacuee holds no projection" \
    bash -c "! kubectl --context $(kctx "$evacuee") get namespace '$QUORUM_NAME' 2>/dev/null"
}

# writer_asserts <label> — zero failed writes and durable data.
writer_asserts() {
  local final
  assert "$1: writer made progress (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 20
  assert "$1: zero failed writes during the evacuation (${FAILURES:-unknown})" \
    bash -c "[ '${FAILURES:-99}' = 0 ]"
  final="$(etcd_client "$CERTDIR" "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')" get counter --print-value-only)"
  assert "$1: data durable (got '$final', >= '${LAST:-?}')" test "$final" -ge "${LAST:-0}"
}

CURRENT3=($(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.memberStatuses[*].dataPlane}'))
[ "${#CURRENT3[@]}" -eq 3 ] || { echo "precondition: cluster1 must have 3 members for the evacuation acts (has ${#CURRENT3[@]})" >&2; exit 2; }
SPARE=""
for dp in "${DATA_PLANES[@]}"; do
  if ! printf '%s\n' "${CURRENT3[@]}" | grep -qx "$dp"; then SPARE="$dp"; break; fi
done
[ -n "$SPARE" ] || { echo "precondition: a free data plane must exist to act as the spare" >&2; exit 2; }
EVAC="${CURRENT3[0]}"
for dp in "${CURRENT3[@]}"; do [ "$dp" = dp1 ] && EVAC=dp1; done
AFTER3=()
for dp in "${CURRENT3[@]}"; do [ "$dp" != "$EVAC" ] && AFTER3+=("$dp"); done
AFTER3+=("$SPARE")

# The revived plane's Dataplane must be Ready to qualify as a spare — its
# kubeconfig was just refreshed and the Dataplane controller re-probes it.
wait_for "spare Dataplane $SPARE Ready" 180 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$SPARE' -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"

assert "EtcdCluster $QUORUM_NAME has no ownerReference to any Dataplane (deleting one must never cascade)" \
  bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME -o jsonpath='{.metadata.ownerReferences}')\" ]"
assert "Dataplane $EVAC carries the evacuation finalizer while live" \
  bash -c "kubectl --context $MGMT get dataplane '$EVAC' -o jsonpath='{.metadata.finalizers[*]}' | grep -q 'etcd-multicluster.managed.openshift.io/dataplane-evacuation'"

log "act 3: deleting Dataplane $EVAC (members ${CURRENT3[*]}); spare is $SPARE"
ACT3_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_writer evacuation
kubectl --context "$MGMT" delete dataplane "$EVAC" --wait=false >/dev/null

wait_for "Dataplane $EVAC Evacuating" 60 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$EVAC' -o jsonpath='{.status.conditions[?(@.type==\"Evacuating\")].status}')\" = True ]"
assert "Dataplane $EVAC is held by its finalizer while Evacuating" \
  bash -c "[ -n \"\$(kubectl --context $MGMT get dataplane '$EVAC' -o jsonpath='{.metadata.deletionTimestamp}')\" ] &&
           kubectl --context $MGMT get dataplane '$EVAC' -o jsonpath='{.metadata.finalizers[*]}' | grep -q 'dataplane-evacuation'"

wait_for "EtcdCluster swapped $EVAC for $SPARE" 120 \
  bash -c "kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME -o jsonpath='{.spec.dataplanes[*].name}' | grep -qw '$SPARE'"
assert "EtcdCluster swapped $EVAC for $SPARE automatically (no one edited it)" \
  bash -c "planes=\"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME -o jsonpath='{.spec.dataplanes[*].name}')\";
           echo \" \$planes \" | grep -q ' $SPARE ' && ! echo \" \$planes \" | grep -q ' $EVAC '"

evacuation_asserts "evacuation" "$ACT3_START" "$EVAC" "$SPARE" "${AFTER3[@]}"
stop_writer
writer_asserts "evacuation"

# --- Act 4: no spare — the deletion blocks, then proceeds when one appears --
# After act 3 every remaining plane hosts a member and the evacuee's
# Dataplane is gone: nothing can take over. Deleting another member's
# Dataplane must hold, not drop a member; registering a plane again gives
# the evacuation its spare and it completes by itself.
BLOCK="${AFTER3[0]}"
AFTER4=()
for dp in "${AFTER3[@]}"; do [ "$dp" != "$BLOCK" ] && AFTER4+=("$dp"); done
AFTER4+=("$EVAC")

log "act 4: deleting Dataplane $BLOCK with no spare registered"
ACT4_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_writer blocked-evacuation
kubectl --context "$MGMT" delete dataplane "$BLOCK" --wait=false >/dev/null
wait_for "Dataplane $BLOCK EvacuationBlocked" 90 \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$BLOCK' -o jsonpath='{.status.conditions[?(@.type==\"EvacuationBlocked\")].reason}')\" = NoSpareDataplane ]"
sleep 15 # several evacuation passes: it must still be holding
assert "no spare: Dataplane $BLOCK reports EvacuationBlocked=True (NoSpareDataplane)" \
  bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$BLOCK' -o jsonpath='{.status.conditions[?(@.type==\"EvacuationBlocked\")].status}')\" = True ]"
assert "no spare: Dataplane $BLOCK is still held by its finalizer" \
  bash -c "kubectl --context $MGMT get dataplane '$BLOCK' -o jsonpath='{.metadata.finalizers[*]}' | grep -q 'dataplane-evacuation'"
assert "no spare: EtcdCluster still lists $BLOCK and still has 3 members" \
  bash -c "kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME -o jsonpath='{.spec.dataplanes[*].name}' | grep -qw '$BLOCK' &&
           [ \"\$(echo '$(live_voters_json)' | jq '.members | length')\" = 3 ]"

log "registering $EVAC again so $BLOCK has a spare to evacuate to"
"$(dirname "$0")/../deploy.sh" dataplanes "$EVAC" >/dev/null
evacuation_asserts "blocked-evacuation" "$ACT4_START" "$BLOCK" "$EVAC" "${AFTER4[@]}"
stop_writer
writer_asserts "blocked-evacuation"

# Leave the harness whole: all four Dataplanes registered, so the destroy
# suite (and a rerun) finds the fleet as deploy.sh left it.
"$(dirname "$0")/../deploy.sh" dataplanes "$BLOCK" >/dev/null
for dp in "${DATA_PLANES[@]}"; do
  assert "Dataplane $dp is registered and Ready again" \
    bash -c "[ \"\$(kubectl --context $MGMT get dataplane '$dp' -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
done

finish

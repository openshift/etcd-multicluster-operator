#!/usr/bin/env bash
# Density run (#36, #37; ADR-0043): one control operator fronts >50 aws-nlb
# quorums by packing 50 listeners per NLB across the pool, reuses freed
# slots, and stays inside the ELB account throttle at that density.
#
#   density.sh           create TARGET (110) one-member quorums, gate the
#                        pool shape at every boundary, the slot reuse and a
#                        10-minute steady state, then LEAVE THE FLEET
#                        STANDING for throughput.sh
#   density.sh --drain   delete every perf quorum; gate zero pool NLBs and
#                        zero available EBS volumes
#
# Steps and gates (every GATED line is an assert that can fail):
#  1. quorums are created in batches of BATCH (10) up to TARGET, each batch
#     waited EndpointReady + QuorumHealthy. The spill-over quorums #51 and
#     #101 are created ALONE so the gate is exact: after #50 the pool is
#     eqo-vip-0 with 50 listeners, after #51 eqo-vip-1 appears (50,1), after
#     #100 it is 50,50, after #101 eqo-vip-2 appears (50,50,1), after #110
#     it is 50,50,10. GATED at every boundary.
#  2. all 110 EndpointReady and QuorumHealthy; every (NLB, port) endpoint is
#     unique and every port lies in the operator's range. GATED. The
#     load-aware spread (#53, ADR-0048) is gated too: the TARGET members
#     spread within a ~10% threshold band across the Ready Dataplanes (24..31
#     for 110 over 4 planes), every Ready STS Dataplane reports non-null
#     per-zone counts summing to status.members, and the fleet-wide AZ totals
#     lie within their ~10% band (32..41 for 110 over 3 AZs) — the run that
#     once needed dp1's NodePool cap raised to 12 now proves the cap
#     unnecessary (MEMBER_DYNAMIC_MAX_NODES=8 stands).
#  3. reuse: 10 quorums holding eqo-vip-0 ports are deleted and 10 new ones
#     created: GATED that the new ones take exactly those ports on the same
#     NLB and that every other quorum keeps its endpoint (no rebalancing).
#  4. hold HOLD_S (600) steady: GATED zero AWSNLBError events and zero
#     throttled ELB outcomes; the steady ELB calls/s is RECORDED (expect about
#     quorums/30 = 3.7) with the reconcile p99.
#
# Needs the operator deployed with the default range (ENDPOINT_PORT_RANGE
# 2379-2428: 50 listeners per NLB). Run sample.sh beside it. Results land in
# $PERF_OUT/density.md.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

MODE="${1:-run}"
case "$MODE" in run|--drain) ;; *) echo "usage: $0 [--drain]" >&2; exit 2 ;; esac

TARGET="${TARGET:-110}"
BATCH="${BATCH:-10}"
HOLD_S="${HOLD_S:-600}"
RANGE_FIRST="${ENDPOINT_PORT_RANGE%-*}"
RANGE_LAST="${ENDPOINT_PORT_RANGE#*-}"
POOL_CAP=$((RANGE_LAST - RANGE_FIRST + 1)) # listeners per pool NLB
READY_BUDGET_S=$((20 * 60))                # a new NLB provisions for 2-5 min
RESULTS="$PERF_OUT/density.md"
res() { printf '%s\n' "$*" | tee -a "$RESULTS" >/dev/null; }

operator_has_arg() { # <arg> — the manager args carry it exactly
  kc mgmt -n "$OPERATOR_NS" get deployment "$OPERATOR_DEPLOY" \
    -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' \
    | grep -Fqx -- "$1"
}

# expected_shape <n> — the pool_shape after n quorums: full NLBs of POOL_CAP
# listeners, then the remainder on the next one
expected_shape() {
  local n="$1" i names="" counts="" full rem
  full=$((n / POOL_CAP)); rem=$((n % POOL_CAP))
  for ((i = 0; i < full; i++)); do names+="$FLEET-vip-$i,"; counts+="$POOL_CAP,"; done
  if [ "$rem" -gt 0 ]; then names+="$FLEET-vip-$full,"; counts+="$rem,"; fi
  printf '%s|%s' "${names%,}" "${counts%,}"
}

# endpoint_map — "<name>\t<status.endpoint>" per perf quorum, sorted
endpoint_map() {
  perf_json | jq -r '.items[] | [.metadata.name, (.status.endpoint // "")] | @tsv' | sort
}

wait_perf_gone() { # <timeout-s> <name...> — none of them exists any more
  local timeout="$1" deadline left; shift
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    left="$(comm -12 <(printf '%s\n' "$@" | sort) <(perf_names) | paste -sd' ' -)"
    [ -z "$left" ] && return 0
    [ "$(date +%s)" -lt "$deadline" ] || fail "timed out after ${timeout}s; still present: $left"
    sleep 10
  done
}

no_pool() { [ -z "$("$NLB_SH" pool)" ]; }
no_volumes() { [ "$(available_volumes)" = 0 ]; }

drain() {
  local errs0 names
  errs0="$(aws_nlb_error_events)"
  names="$(perf_names | paste -sd' ' -)"
  log "drain: deleting every perf quorum ($(printf '%s\n' "$names" | wc -w) object(s))"
  kc mgmt -n "$QUORUM_NAMESPACE" delete etcdclusters -l "$PERF_LABEL" --wait=false >/dev/null
  # shellcheck disable=SC2086 # one name per word
  [ -z "$names" ] || wait_perf_gone 3600 $names
  wait_for "every pool NLB is gone with its last listener" 600 no_pool
  wait_for "no available member EBS volumes" 1800 no_volumes
  assert "GATED: zero pool NLBs after the drain (got '$("$NLB_SH" pool | paste -sd';' -)')" no_pool
  assert "GATED: zero available EBS volumes after the drain (got $(available_volumes))" no_volumes
  assert "GATED: no perf EtcdCluster remains" test "$(perf_count)" = 0
  assert "GATED: zero AWSNLBError events during the drain (delta $(( $(aws_nlb_error_events) - errs0 )))" \
    test "$(aws_nlb_error_events)" -le "$errs0"
}

if [ "$MODE" = --drain ]; then
  drain
  finish
  exit 0
fi

# --- preflight ----------------------------------------------------------------
assert "the control operator runs with --endpoint-port-range=$ENDPOINT_PORT_RANGE (density expects $POOL_CAP listeners per NLB)" \
  operator_has_arg "--endpoint-port-range=$ENDPOINT_PORT_RANGE"
[ "$POOL_CAP" = 50 ] || fail "density gates assume the default 50-listener range (got $ENDPOINT_PORT_RANGE): unset ENDPOINT_PORT_RANGE and redeploy the operator step"
metrics_start || true
assert "the operator's metrics are readable (mode $METRICS_MODE): the throttle gate cannot pass unmeasured" \
  test "$METRICS_MODE" != none
trap 'metrics_stop' EXIT

[ "$(perf_count)" = 0 ] || fail "perf quorums already exist ($(perf_count)): run density.sh --drain first"
{
  echo "# Density run — #36/#37, $(date -Is)"
  echo ""
  echo "- target: $TARGET one-member quorums, $POOL_CAP listeners per NLB (range $ENDPOINT_PORT_RANGE), batches of $BATCH"
} > "$RESULTS"

# --- 1. create in batches, gating the pool shape at every boundary --------------
start=1
while [ "$start" -le "$TARGET" ]; do
  end=$((start + BATCH - 1))
  [ "$end" -le "$TARGET" ] || end="$TARGET"
  # never cross a pool boundary; the spill-over quorum (#51, #101) goes ALONE
  boundary=$(( (start - 1) / POOL_CAP * POOL_CAP + POOL_CAP ))
  [ "$end" -le "$boundary" ] || end="$boundary"
  if [ "$start" -gt 1 ] && [ $(( (start - 1) % POOL_CAP )) -eq 0 ]; then end="$start"; fi
  names=()
  for ((i = start; i <= end; i++)); do names+=("$(perf_name "$i")"); done
  log "creating quorums #$start-#$end"
  perf_apply 1 "${names[@]}"
  wait_perf_ready "$READY_BUDGET_S" "${names[@]}"
  want="$(expected_shape "$end")"
  assert "GATED: after quorum #$end the pool is ${want%|*} with listeners ${want#*|} (got $(pool_shape))" \
    test "$(pool_shape)" = "$want"
  res "- after #$end: pool $(pool_shape)"
  start=$((end + 1))
done

# --- 2. everything ready, every (NLB, port) unique and in range -------------------
mapfile -t ALL < <(perf_names)
assert "GATED: all $TARGET quorums exist (got ${#ALL[@]})" test "${#ALL[@]}" = "$TARGET"
assert "GATED: all $TARGET are EndpointReady and QuorumHealthy" test -z "$(perf_not_ready "${ALL[@]}")"
# The #36 CP-C findings, gated where they surfaced: one CA per quorum for
# its lifetime (the operator owns it; no cert-manager CA object, no leaf
# re-issued for a foreign CA), and Dataplane status keeps landing past 64
# quorums on one plane, counting every member it hosts.
assert "GATED: no cert-manager CA Certificate or self-signed Issuer for any perf quorum (got $(cm_ca_objects))" \
  test "$(cm_ca_objects)" = 0
assert "GATED: zero CertificateReissued events (a quorum's leaves all chain to its one CA; got $(cert_reissued_events))" \
  test "$(cert_reissued_events)" = 0
wait_for "every Ready Dataplane reports status.members" 120 every_dataplane_counted
wait_for "Dataplane status.members catches up to all $TARGET perf members" 90 \
  dataplane_total_reached "$TARGET"
assert "GATED: every Ready Dataplane's status lands (no count on: '$(dataplanes_without_count)')" \
  test -z "$(dataplanes_without_count)"
assert "GATED: the Dataplane member counts sum to at least the $TARGET perf members (got $(dataplane_member_total))" \
  test "$(dataplane_member_total)" -ge "$TARGET"
# --- the load-aware spread (#53, ADR-0048) --------------------------------
# Plane spread: every Ready Dataplane hosts a bounded share of the TARGET
# members (~10% threshold band around ideal; 24..31 for 110 over 4 planes).
READY_DPS="$(ready_dataplanes_json)"
N_DP="$(printf '%s' "$READY_DPS" | jq 'length')"
[ "$N_DP" -gt 0 ] || fail "no Ready Dataplane to gate the plane spread on"
read -r PLANE_LO PLANE_HI <<< "$(spread_bounds "$TARGET" "$N_DP" 2)"
assert "GATED: plane spread within threshold across the $N_DP Ready Dataplanes (status.members within $PLANE_LO..$PLANE_HI; offenders: '$(planes_out_of_bounds "$READY_DPS" "$PLANE_LO" "$PLANE_HI")')" \
  test -z "$(planes_out_of_bounds "$READY_DPS" "$PLANE_LO" "$PLANE_HI")"
# Per-zone integrity: a zoned (STS) plane reports one non-null count per
# zone, and they sum to the plane's own status.members.
assert "GATED: per-zone counts intact on every Ready STS Dataplane (non-null, summing to status.members; broken: '$(zones_broken "$READY_DPS")')" \
  test -z "$(zones_broken "$READY_DPS")"
# Fleet-wide AZ spread: each AZ's total across the Ready STS Dataplanes
# lies within its ~10% threshold band (32..41 for 110 over 3 AZs).
N_AZ="$(printf '%s' "$READY_DPS" | jq '[.[].status.zones[]?.name] | unique | length')"
if [ "$N_AZ" -gt 0 ]; then
  read -r AZ_LO AZ_HI <<< "$(spread_bounds "$TARGET" "$N_AZ" 2)"
  assert "GATED: fleet-wide AZ spread even across the $N_AZ AZs (per-AZ totals within $AZ_LO..$AZ_HI; offenders: '$(az_out_of_bounds "$READY_DPS" "$AZ_LO" "$AZ_HI")')" \
    test -z "$(az_out_of_bounds "$READY_DPS" "$AZ_LO" "$AZ_HI")"
  res "- spread (#53): planes $(printf '%s' "$READY_DPS" | jq -r '[.[] | "\(.metadata.name)=\(.status.members)"] | join(",")'); AZs $(printf '%s' "$READY_DPS" | jq -r '[ .[] | .status.zones[]? | select(.members != null) ] | group_by(.name) | map("\(.[0].name)=\([.[].members] | add)") | join(",")')"
else
  log "no zoned Ready Dataplane: the AZ-spread gate is skipped (unzoned fleet)"
fi
assert "GATED: all $TARGET (NLB, port) endpoints are distinct" \
  test "$(endpoint_map | awk -F'\t' '{print $2}' | sort -u | wc -l)" = "$TARGET"
assert "GATED: every published port lies in $ENDPOINT_PORT_RANGE" \
  test "$(endpoint_map | awk -F'\t' -v lo="$RANGE_FIRST" -v hi="$RANGE_LAST" \
        '{p = $2; sub(/^.*:/, "", p); if (p + 0 < lo || p + 0 > hi) bad++} END {print bad + 0}')" = 0

# --- 3. reuse: freed slots on eqo-vip-0 are taken by exactly the next quorums ------
HOST0="$(url_host "$(status_endpoint "$(perf_name 1)")")"
mapfile -t FREE_NAMES < <(perf_json | jq -r --arg h "$HOST0" \
  '.items[] | select((.status.endpoint // "") | startswith("https://" + $h + ":")) | .metadata.name' \
  | sort | sed -n '2,11p')
assert "reuse: found 10 quorums on $FLEET-vip-0 to delete (got ${#FREE_NAMES[@]})" test "${#FREE_NAMES[@]}" = 10
FREED="$(for n in "${FREE_NAMES[@]}"; do url_port "$(status_endpoint "$n")"; echo; done | grep . | sort -n | paste -sd' ' - || true)"
BEFORE_MAP="$(endpoint_map)"
log "reuse: deleting ${FREE_NAMES[*]} (freeing ports $FREED on $HOST0)"
kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "${FREE_NAMES[@]}" --wait=false >/dev/null
wait_perf_gone 1800 "${FREE_NAMES[@]}"
NEW_NAMES=()
for ((i = 1; i <= 10; i++)); do NEW_NAMES+=("$(perf_name $((TARGET + i)))"); done
perf_apply 1 "${NEW_NAMES[@]}"
wait_perf_ready "$READY_BUDGET_S" "${NEW_NAMES[@]}"
NEW_PORTS="$(for n in "${NEW_NAMES[@]}"; do url_port "$(status_endpoint "$n")"; echo; done | grep . | sort -n | paste -sd' ' - || true)"
NEW_HOSTS="$(for n in "${NEW_NAMES[@]}"; do url_host "$(status_endpoint "$n")"; echo; done | grep . | sort -u | paste -sd' ' - || true)"
assert "GATED: the 10 new quorums took exactly the freed ports ($FREED; got $NEW_PORTS)" test "$NEW_PORTS" = "$FREED"
assert "GATED: and all on $FLEET-vip-0's host ($HOST0; got $NEW_HOSTS)" test "$NEW_HOSTS" = "$HOST0"
# every quorum that was neither deleted nor created keeps its endpoint
KEEP_BEFORE="$(printf '%s\n' "$BEFORE_MAP" | grep -vFf <(printf '%s\t\n' "${FREE_NAMES[@]}") || true)"
KEEP_AFTER="$(endpoint_map | grep -vFf <(printf '%s\t\n' "${NEW_NAMES[@]}") || true)"
assert "GATED: no other quorum's endpoint moved (no rebalancing; eqo-vip-2 unchanged)" \
  test "$KEEP_BEFORE" = "$KEEP_AFTER"
assert "GATED: the pool shape is unchanged after the churn ($(expected_shape "$TARGET"); got $(pool_shape))" \
  test "$(pool_shape)" = "$(expected_shape "$TARGET")"

# --- 4. hold steady: zero AWSNLBError, zero throttled, record the call rate ----------
M0="$(metrics_scrape)"
E0="$(aws_nlb_error_events)"
T0="$(date +%s)"
log "holding steady for ${HOLD_S}s"
elapsed=0
while [ "$elapsed" -lt "$HOLD_S" ]; do sleep 60; elapsed=$((elapsed + 60)); log "hold ${elapsed}/${HOLD_S}s"; done
M1="$(metrics_scrape)"
T1="$(date +%s)"
CALLS=$(( $(elb_calls "$M1") - $(elb_calls "$M0") ))
THROTTLED=$(( $(elb_calls "$M1" throttled) - $(elb_calls "$M0" throttled) ))
ERRORS=$(( $(elb_calls "$M1" error) - $(elb_calls "$M0" error) ))
RATE="$(awk -v c="$CALLS" -v s=$((T1 - T0)) 'BEGIN {printf "%.2f", c / s}')"
EXPECTED="$(awk -v q="$TARGET" 'BEGIN {printf "%.2f", q / 30}')"
assert "GATED: zero AWSNLBError events during the hold (delta $(( $(aws_nlb_error_events) - E0 )))" \
  test "$(aws_nlb_error_events)" -le "$E0"
assert "GATED: zero throttled ELB outcomes during the hold (got $THROTTLED)" test "$THROTTLED" = 0
# The standing set after the reuse act: perf_names re-read, not ALL — the
# reuse act deleted 10 of ALL's names and created 10 new ones, so checking
# ALL named quorums that no longer exist (#36 CP-C first run: 10 "not
# ready" were exactly the deleted perf-002..011; all 110 live were healthy).
mapfile -t STANDING < <(perf_names)
assert "GATED: $TARGET quorums stand after the hold (got ${#STANDING[@]})" test "${#STANDING[@]}" = "$TARGET"
assert "GATED: all $TARGET quorums are still EndpointReady and QuorumHealthy after the hold" \
  test -z "$(perf_not_ready "${STANDING[@]}")"
res ""
res "## steady state ($HOLD_S s, $TARGET quorums)"
res "- ELB calls: $CALLS total = $RATE/s (expect about $EXPECTED/s = quorums/30), throttled $THROTTLED, errors $ERRORS"
res "- reconcile p50/p99 (controller_runtime_reconcile_time_seconds, whole run): $(bucket_quantile "$M1" controller_runtime_reconcile_time_seconds 'controller="etcdcluster"' 0.5) s / $(bucket_quantile "$M1" controller_runtime_reconcile_time_seconds 'controller="etcdcluster"' 0.99) s"
res "- workqueue queue-duration p99 (whole run): $(bucket_quantile "$M1" workqueue_queue_duration_seconds 'name="etcdcluster"' 0.99) s"
log "steady ELB rate $RATE/s (expected about $EXPECTED/s); results in $RESULTS"
res ""
res "The fleet is left standing for throughput.sh; \`density.sh --drain\` removes it."
finish

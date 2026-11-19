#!/usr/bin/env bash
# Throughput run (#43; ADR-0044): how fast the control operator rolls many
# quorums at once, now that an in-place roll acts on ONE member per reconcile
# pass and the reconcilers run concurrently (--max-concurrent-reconciles).
#
#   throughput.sh [--waves 10,25,50,110] [--label w8]   run waves
#   throughput.sh --ab <label-8-workers> <label-1-worker>   compare K=25
#
# Runs on the STANDING density fleet (density.sh leaves 110 one-member perf
# quorums up) exactly like update.sh's A1/A2: each wave is a patch-class move,
# every wave toggling each patched quorum between the 4.20 ECR reference and
# its RESPIN (same digest, delivered patch +1), so every roll is in place and
# nothing changes content. The next target is derived per quorum from its own
# spec, so waves and separate invocations compose with no state file.
#
# Waves: K = 10, 25, 50, 110 one-member quorums patched at once with ONE
# server-side apply; the K=25 wave ALSO patches THREE_MEMBER (6) three-member
# quorums (dp1-dp3; created here when absent) to exercise multi-member
# interleaving and peer-port lag repair.
#
# Per wave, GATED (each an assert that can fail):
#   - every patched quorum reaches appliedImage/appliedVersion == target
#     within WAVE_BUDGET_S (900 = 15 min): zero stuck;
#   - every roll was in place: each quorum's placement member names are
#     unchanged and no Updating=True/Replacing was ever sampled, and the etcd
#     member IDs of a sample (SAMPLE_IDS one-member quorums + the first
#     three-member one, read through their status.endpoint) are identical
#     before and after — a replacement would mint new IDs;
#   - the control operator did not restart (so no OOM kill);
#   - zero AWSNLBError events: ELB throttling must not surface to a quorum.
# RECORDED (not gated): per-roll time to applied (p50/p95/max), peak
# concurrent Updating=True, the lag from applied to EndpointReady (the LBC
# re-registering the new pod IP), the operator's CPU/memory peak and the
# reconcile / queue-duration percentiles. Results append to
# $PERF_OUT/throughput.md and $PERF_OUT/throughput-results.tsv.
#
# A/B (K=25, 8 workers vs 1): the supervisor redeploys the operator step with
# MAX_CONCURRENT_RECONCILES=1 between two invocations (labels w8 and w1);
# `--ab w8 w1` prints the wall-time ratio. The proposed gate — K=25 with 8
# workers takes at most one third of the 1-worker run — is the owner's to
# confirm at CP-C, so it is RECORDED here and only enforced with AB_GATE=1.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

WAVES="${WAVES:-10,25,50,110}"
LABEL="w${MAX_CONCURRENT_RECONCILES:-8}"
AB=""
while [ $# -gt 0 ]; do
  case "$1" in
    --waves) WAVES="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --ab)    AB="$2 $3"; shift 3 ;;
    *) echo "usage: $0 [--waves 10,25,50,110] [--label w8] | --ab <w8-label> <w1-label>" >&2; exit 2 ;;
  esac
done
THREE_MEMBER="${THREE_MEMBER:-6}"   # three-member quorums patched with the K=25 wave
THREE_WITH_K="${THREE_WITH_K:-25}"
SAMPLE_IDS="${SAMPLE_IDS:-3}"
WAVE_BUDGET_S="${WAVE_BUDGET_S:-900}"
POLL_S="${POLL_S:-5}"
RESULTS="$PERF_OUT/throughput.md"
TSV="$PERF_OUT/throughput-results.tsv"
res() { printf '%s\n' "$*" | tee -a "$RESULTS" >/dev/null; }

# --- A/B comparison ----------------------------------------------------------
if [ -n "$AB" ]; then
  read -r fast slow <<< "$AB"
  [ -s "$TSV" ] || fail "no results at $TSV: run the waves first"
  t8="$(awk -F'\t' -v l="$fast" '$1 == l && $2 == 25 {print $3}' "$TSV" | tail -1 || true)"
  t1="$(awk -F'\t' -v l="$slow" '$1 == l && $2 == 25 {print $3}' "$TSV" | tail -1 || true)"
  [ -n "$t8" ] && [ -n "$t1" ] || fail "need a K=25 row for both labels ($fast: '${t8:-}', $slow: '${t1:-}')"
  ratio="$(awk -v a="$t8" -v b="$t1" 'BEGIN {printf "%.3f", a / b}')"
  verdict="$(awk -v r="$ratio" 'BEGIN {print (r <= 1/3) ? "PASS" : "FAIL"}')"
  res "- A/B K=25: $fast ${t8}s vs $slow ${t1}s, ratio $ratio (proposed gate <= 0.333): $verdict (owner confirms at CP-C)"
  log "A/B K=25 ratio $ratio -> proposed gate $verdict"
  if [ "${AB_GATE:-0}" = 1 ] && [ "$verdict" != PASS ]; then fail "proposed A/B gate failed (ratio $ratio)"; fi
  exit 0
fi

# --- helpers -----------------------------------------------------------------
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; metrics_stop; kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

# one_member_names — the one-member perf quorums, in name order
one_member_names() {
  perf_json | jq -r '.items[] | select(.spec.members == 1) | .metadata.name' | sort || true
}
three_member_names() {
  local i
  for ((i = 1; i <= THREE_MEMBER; i++)); do printf 'perf-3m-%d\n' "$i"; done
}

bump_patch() { # <X.Y.Z> -> X.Y.(Z+1)
  local v="$1"
  printf '%s.%s.%s' "${v%%.*}" "$(cut -d. -f2 <<< "$v")" "$(( ${v##*.} + 1 ))"
}

operator_restarts() {
  kc mgmt -n "$OPERATOR_NS" get pods -o json \
    | jq --arg d "$OPERATOR_DEPLOY" '[.items[] | select(.metadata.name | startswith($d)) | .status.containerStatuses[0].restartCount] | add // 0'
}
# operator_top — "<cpu-millicores> <mem-Mi>" of the operator pod ("0 0" when
# metrics-server has no sample yet)
operator_top() {
  kc mgmt -n "$OPERATOR_NS" top pod --no-headers 2>/dev/null \
    | awk -v d="$OPERATOR_DEPLOY" '$1 ~ "^" d {c = $2; m = $3; sub(/m$/, "", c); sub(/Mi$/, "", m); print c + 0, m + 0; found = 1} END {if (!found) print "0 0"}' \
    | head -1 || true
}

# perf_client_up <quorums...> — operate.sh's client path (a pod on dp4 with
# each quorum's client mTLS material), for the member-ID sample
perf_client_up() {
  local q k mounts="" volumes=""
  kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait >/dev/null
  kc "$CLIENT_DP" create namespace "$CLIENT_NS" >/dev/null
  for q in "$@"; do
    mkdir -p "$TMP/$q"
    for k in ca.crt tls.crt tls.key; do
      kc mgmt -n "$QUORUM_NAMESPACE" get secret "$q-client-tls" -o jsonpath="{.data.${k//./\\.}}" \
        | base64 -d > "$TMP/$q/$k"
      [ -s "$TMP/$q/$k" ] || fail "client secret $q-client-tls lacks $k"
    done
    kc "$CLIENT_DP" -n "$CLIENT_NS" create secret generic "client-tls-$q" \
      --from-file="$TMP/$q/ca.crt" --from-file="$TMP/$q/tls.crt" --from-file="$TMP/$q/tls.key" >/dev/null
    mounts+="    - {name: certs-$q, mountPath: /certs/$q, readOnly: true}"$'\n'
    volumes+="  - {name: certs-$q, secret: {secretName: client-tls-$q}}"$'\n'
  done
  kc "$CLIENT_DP" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: etcd-client, namespace: $CLIENT_NS}
spec:
  terminationGracePeriodSeconds: 0
  containers:
  - name: etcdctl
    image: $OPERAND
    command: ["/bin/sh", "-c", "sleep 14400"]
    volumeMounts:
$mounts
  volumes:
$volumes
YAML
  kc "$CLIENT_DP" -n "$CLIENT_NS" wait --for=condition=Ready pod/etcd-client \
    --timeout="$((2 * NODE_LAUNCH_S))s" >/dev/null
}

# member_ids <quorum> — the sorted etcd member IDs, read through the
# quorum's status.endpoint (retried: the endpoint can flap right after a roll)
member_ids() {
  local q="$1" ids
  for _ in 1 2 3 4 5 6; do
    ids="$(kc "$CLIENT_DP" -n "$CLIENT_NS" exec etcd-client -- /usr/bin/etcdctl \
        --endpoints="$(status_endpoint "$q")" --cacert="/certs/$q/ca.crt" \
        --cert="/certs/$q/tls.crt" --key="/certs/$q/tls.key" --command-timeout=10s \
        member list -w json 2>/dev/null | jq -r '.members[].ID' | sort | paste -sd, - || true)"
    if [ -n "$ids" ]; then printf '%s' "$ids"; return 0; fi
    sleep 10
  done
  return 1
}
ids_snapshot() { local q; for q in "${SAMPLE[@]}"; do printf '%s %s\n' "$q" "$(member_ids "$q" || true)"; done; }
# ids_complete <snapshot> — every sampled quorum's IDs were actually read: an
# unreadable quorum leaves an empty ID column, and two empty snapshots must
# never compare equal as "unchanged"
ids_complete() { [ -n "$1" ] && ! grep -qE ' $' <<< "$1"; }

# placement_snapshot <names...> — "<name> <member names, comma-joined>"
placement_snapshot() {
  local want
  want="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
  perf_json | jq -r --argjson want "$want" '
    .items[] | select(.metadata.name as $n | $want | index($n) != null)
    | [.metadata.name, ([.status.placement.current[]?.member] | sort | join(","))] | join(" ")' | sort
}

pctl() { # <file-of-numbers> <p> — the p-th percentile (nearest rank)
  sort -n "$1" | awk -v p="$2" '{a[NR] = $1} END {if (NR == 0) {print "n/a"; exit} i = int(p * NR + 0.999999); if (i < 1) i = 1; print a[i]}'
}

# --- preflight ----------------------------------------------------------------
metrics_start || true
assert "the operator's metrics are readable (mode $METRICS_MODE): the throttle gate cannot pass unmeasured" \
  test "$METRICS_MODE" != none
if [ "$METRICS_MODE" = none ]; then
  # Every wave's throttle data would be unmeasured, and a measured rerun is
  # required anyway: stop here rather than spend an hour on waves that cannot
  # prove the property.
  log "metrics unreadable: stopping before the waves (the throttle gate must be measured)"
  finish
fi
mapfile -t ONE < <(one_member_names)
MAXK="$(tr ',' '\n' <<< "$WAVES" | sort -n | tail -1 || true)"
[ "${#ONE[@]}" -ge "$MAXK" ] || fail "need $MAXK one-member perf quorums, found ${#ONE[@]}: run density.sh first"

# three-member quorums for the multi-member interleaving (created once)
mapfile -t THREE < <(three_member_names)
MISSING=()
for q in "${THREE[@]}"; do
  if ! kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" >/dev/null 2>&1; then MISSING+=("$q"); fi
done
if [ "${#MISSING[@]}" -gt 0 ]; then
  log "creating ${#MISSING[@]} three-member perf quorum(s): ${MISSING[*]}"
  perf_apply 3 "${MISSING[@]}"
fi
wait_perf_ready $((30 * 60)) "${THREE[@]}"

SAMPLE=("${ONE[@]:0:$SAMPLE_IDS}" "${THREE[0]}")
perf_client_up "${SAMPLE[@]}"

{
  echo ""
  echo "## throughput $LABEL — $(date -Is)"
  echo "- operator: --max-concurrent-reconciles=${MAX_CONCURRENT_RECONCILES:-8} (label $LABEL), waves $WAVES"
} >> "$RESULTS"

# --- one wave -------------------------------------------------------------------
run_wave() {
  local k="$1" names=() n i
  names=("${ONE[@]:0:$k}")
  if [ "$k" = "$THREE_WITH_K" ]; then names+=("${THREE[@]}"); fi
  log "wave K=$k: ${#names[@]} quorum(s) patched at once"
  assert "wave K=$k: every quorum is EndpointReady and QuorumHealthy before the move" \
    test -z "$(perf_not_ready "${names[@]}")"

  # before-state and the per-quorum target (toggle image, delivered patch +1)
  local before_place before_ids restarts0 errs0 m0 targets="{}" yaml="" img del timg tdel
  before_place="$(placement_snapshot "${names[@]}")"
  before_ids="$(ids_snapshot)"
  restarts0="$(operator_restarts)"
  errs0="$(aws_nlb_error_events)"
  m0="$(metrics_scrape)"
  while IFS=$'\t' read -r n img del; do
    if [ "$img" = "$IMG_V0" ]; then timg="$IMG_V0_RESPIN"; else timg="$IMG_V0"; fi
    tdel="$(bump_patch "$del")"
    targets="$(jq -c --arg n "$n" --arg i "$timg" --arg d "$tdel" '. + {($n): {image: $i, delivered: $d}}' <<< "$targets")"
    yaml+="apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata: {name: $n, namespace: $QUORUM_NAMESPACE}
spec: {image: \"$timg\", deliveredVersion: \"$tdel\"}
---
"
  done < <(perf_json | jq -r --argjson want "$(printf '%s\n' "${names[@]}" | jq -R . | jq -s .)" \
      '.items[] | select(.metadata.name as $n | $want | index($n) != null)
       | [.metadata.name, .spec.image, .spec.deliveredVersion] | @tsv')

  # one server-side apply patches them all; the clock starts at the write
  local t0 now el upd peak=0 replacing=0 pending cpu mem cpu_peak=0 mem_peak=0
  declare -A APPLIED_AT=() READY_AT=()
  t0="$(date +%s)"
  printf '%s' "$yaml" | kc mgmt apply --server-side --force-conflicts --field-manager=eqo-perf -f - >/dev/null
  while :; do
    now="$(date +%s)"; el=$((now - t0)); upd=0; pending=0
    while IFS=$'\t' read -r n applied updating isreplacing ready; do
      [ -n "$n" ] || continue
      if [ "$updating" = true ]; then upd=$((upd + 1)); fi
      if [ "$isreplacing" = true ]; then replacing=$((replacing + 1)); fi
      if [ "$applied" = true ]; then
        if [ -z "${APPLIED_AT[$n]:-}" ]; then APPLIED_AT[$n]="$el"; fi
        if [ "$ready" = true ] && [ -z "${READY_AT[$n]:-}" ]; then READY_AT[$n]="$el"; fi
      else
        pending=$((pending + 1))
      fi
    done < <(perf_json | jq -r --argjson tgt "$targets" '
        .items[] | select(.metadata.name as $n | $tgt | has($n)) | .metadata.name as $n
        | [$n,
           ((.status.appliedImage == $tgt[$n].image) and (.status.appliedVersion == $tgt[$n].delivered)),
           ([.status.conditions[]? | select(.type == "Updating" and .status == "True")] | length > 0),
           ([.status.conditions[]? | select(.type == "Updating" and .status == "True" and .reason == "Replacing")] | length > 0),
           ([.status.conditions[]? | select(.type == "EndpointReady" and .status == "True")] | length > 0)] | @tsv')
    if [ "$upd" -gt "$peak" ]; then peak="$upd"; fi
    read -r cpu mem <<< "$(operator_top)"
    if [ "${cpu:-0}" -gt "$cpu_peak" ]; then cpu_peak="$cpu"; fi
    if [ "${mem:-0}" -gt "$mem_peak" ]; then mem_peak="$mem"; fi
    if [ "$pending" -eq 0 ]; then break; fi
    if [ "$el" -ge "$WAVE_BUDGET_S" ]; then break; fi
    sleep "$POLL_S"
  done
  local wall=$(( $(date +%s) - t0 ))

  # per-roll times
  : > "$TMP/applied.txt"; : > "$TMP/lag.txt"
  : > "$PERF_OUT/throughput-$LABEL-K$k.csv"
  echo 'quorum,applied_s,ready_after_applied_s' >> "$PERF_OUT/throughput-$LABEL-K$k.csv"
  local a r
  for n in "${names[@]}"; do
    a="${APPLIED_AT[$n]:-}"
    if [ -n "$a" ]; then
      r="${READY_AT[$n]:-$a}"
      echo "$a" >> "$TMP/applied.txt"
      if [ -n "${READY_AT[$n]:-}" ]; then echo $((r - a)) >> "$TMP/lag.txt"; fi
      echo "$n,$a,$((r - a))" >> "$PERF_OUT/throughput-$LABEL-K$k.csv"
    else
      echo "$n,STUCK," >> "$PERF_OUT/throughput-$LABEL-K$k.csv"
    fi
  done

  # the stuck gate first (a quorum that never rolled must not hide behind the
  # settle wait below), then settle and judge the roll itself
  assert "GATED K=$k: zero quorums stuck past ${WAVE_BUDGET_S}s (pending $pending of ${#names[@]})" test "$pending" = 0
  wait_perf_ready 900 "${names[@]}"
  local m1 after_place after_ids
  m1="$(metrics_scrape)"
  after_place="$(placement_snapshot "${names[@]}")"
  after_ids="$(ids_snapshot)"
  assert "GATED K=$k: every roll was in place — placement member names unchanged on all ${#names[@]} quorums" \
    test "$before_place" = "$after_place"
  assert "GATED K=$k: no Updating=True/Replacing was ever sampled (saw $replacing)" test "$replacing" = 0
  assert "GATED K=$k: the sampled etcd member IDs were readable before and after the roll" \
    test "$(ids_complete "$before_ids" && ids_complete "$after_ids" && echo ok)" = ok
  assert "GATED K=$k: sampled etcd member IDs are identical before and after (${SAMPLE[*]})" \
    test "$before_ids" = "$after_ids"
  assert "GATED K=$k: the control operator did not restart ($restarts0 -> $(operator_restarts))" \
    test "$(operator_restarts)" = "$restarts0"
  assert "GATED K=$k: zero AWSNLBError events (ELB throttling never surfaced; delta $(( $(aws_nlb_error_events) - errs0 )))" \
    test "$(aws_nlb_error_events)" -le "$errs0"

  local throttled=$(( $(elb_calls "$m1" throttled) - $(elb_calls "$m0" throttled) ))
  res "- K=$k (${#names[@]} quorums): wall ${wall}s; per-roll p50/p95/max $(pctl "$TMP/applied.txt" 0.5)/$(pctl "$TMP/applied.txt" 0.95)/$(pctl "$TMP/applied.txt" 1) s; peak concurrent Updating=True $peak; applied->EndpointReady p50/max $(pctl "$TMP/lag.txt" 0.5)/$(pctl "$TMP/lag.txt" 1) s; operator peak ${cpu_peak}m / ${mem_peak}Mi; throttled ELB outcomes $throttled"
  printf '%s\t%s\t%s\n' "$LABEL" "$k" "$wall" >> "$TSV"
}

IFS=',' read -r -a WAVE_LIST <<< "$WAVES"
for k in "${WAVE_LIST[@]}"; do run_wave "$k"; done

M_END="$(metrics_scrape)"
res "- whole-run reconcile p50/p99: $(bucket_quantile "$M_END" controller_runtime_reconcile_time_seconds 'controller="etcdcluster"' 0.5) s / $(bucket_quantile "$M_END" controller_runtime_reconcile_time_seconds 'controller="etcdcluster"' 0.99) s; canary (workqueue queue-duration) p99 $(bucket_quantile "$M_END" workqueue_queue_duration_seconds 'name="etcdcluster"' 0.99) s"
finish

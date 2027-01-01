#!/usr/bin/env bash
# Throughput smoke on kind (#43, #55; ADR-0044, ADR-0058). Run it with
# `make perf-smoke`.
#
# 8 one-member external quorums are created (the operator picks 8 distinct
# ports from its --endpoint-port-range; nothing is declared), then patched AT
# ONCE per wave with a single server-side apply. Two in-place waves toggle
# the cached V0 reference and its respin (same digest, delivered patch +1).
# A third wave moves from V0 to V1 across an etcd minor.
# Per wave, GATED:
#   - all 8 reach appliedImage/appliedVersion == target within the budget;
#   - in place: placement member names and sampled raft IDs stay the same,
#     and no Updating=True/Replacing is sampled;
#   - replacement: every placement member name and sampled raft ID changes;
#   - the control operator did not restart.
# RECORDED: wall time, per-roll p50/max and peak concurrent Updating conditions.
# Needs `make images` (cached V0/V1 and the V0 respin) and the harness deploy.
set -euo pipefail
# shellcheck source=../e2e/lib.sh disable=SC1091
source "$(dirname "$0")/../e2e/lib.sh"

MGMT="$(kctx mgmt)"
N="${SMOKE_QUORUMS:-8}"
PREFIX=smoke
LABEL=perf-smoke=true
WAVES="${SMOKE_WAVES:-2}"
SMOKE_REPLACE_WAVE="${SMOKE_REPLACE_WAVE:-1}"
BUDGET_S="${SMOKE_BUDGET_S:-900}"
POLL_S=3
OPERATOR_NS=etcd-multicluster-operator
OPERATOR_DEPLOY=etcd-multicluster-operator-controller-manager
NAMES=()
for ((i = 1; i <= N; i++)); do NAMES+=("$(printf '%s-%02d' "$PREFIX" "$i")"); done
TMP="$(mktemp -d)"
QUORUMS_CREATED=0
cleanup() {
  if [ "$QUORUMS_CREATED" = 1 ]; then
    delete_all || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

smoke_json() { kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -l "$LABEL" -o json; }
operator_snapshot() {
  kubectl --context "$MGMT" -n "$OPERATOR_NS" get pods -o json \
    | jq -ce --arg d "$OPERATOR_DEPLOY" '
      [.items[] | select(.metadata.name | startswith($d + "-"))
       | {uid: .metadata.uid, restarts: [.status.containerStatuses[]? | {name, restartCount}] | sort_by(.name)}]
      | sort_by(.uid) | select(length > 0 and all(.[]; (.restarts | length) > 0))'
}
pctl() { sort -n "$1" | awk -v p="$2" '{a[NR] = $1} END {if (NR == 0) {print "n/a"; exit} i = int(p * NR + 0.999999); if (i < 1) i = 1; print a[i]}'; }

# smoke_not_ready — the smoke quorums not yet both EndpointReady and QuorumHealthy
smoke_not_ready() {
  smoke_json | jq -r --argjson want "$(printf '%s\n' "${NAMES[@]}" | jq -R . | jq -s .)" '
    ([.items[]
      | select([.status.conditions[]?
                | select(.type == "EndpointReady" or .type == "QuorumHealthy")
                | select(.status == "True")] | length == 2)
      | .metadata.name]) as $ready
    | $want[] | select(. as $n | ($ready | index($n)) == null)'
}
smoke_ready() { [ -z "$(smoke_not_ready)" ]; }
smoke_ports() { smoke_json | jq -r '.items[] | .status.endpoint // empty | sub("^.*:"; "")'; }
ports_distinct_in_range() {
  local p n=0
  while read -r p; do
    [ -n "$p" ] || continue
    port_in_range "$p" || return 1
    n=$((n + 1))
  done < <(smoke_ports)
  [ "$n" = "$N" ] && [ "$(smoke_ports | sort -u | wc -l)" = "$N" ]
}
placement_snapshot() { # "<name> <member names>" per quorum
  smoke_json | jq -r '.items[] | [.metadata.name, ([.status.placement.current[]?.member] | sort | join(","))] | join(" ")' | sort
}

# Names alternate -a/-b per plane. A lone voter's successor starts on a
# spare plane, where it can use -a again under a different full name.
placements_replaced() {
  paste <(printf '%s\n' "$1") <(printf '%s\n' "$2") | awk -v n="$N" '
    NF != 4 || $1 != $3 || $2 !~ /^[^,]+-[ab]$/ || $4 !~ /^[^,]+-[ab]$/ || $2 == $4 { exit 1 }
    END { if (NR != n) exit 1 }'
}

# member_id <quorum> — the exact hex etcd member ID through its published
# endpoint (jq can round the 64-bit numeric ID in etcdctl's JSON output).
member_id() {
  local q="$1" dir id k
  dir="$(mktemp -d "$TMP/cert-XXXXXX")"
  for k in ca.crt tls.crt tls.key; do
    kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "$q-client-tls" \
      -o jsonpath="{.data.${k//./\\.}}" | base64 -d > "$dir/$k"
  done
  # Retried like harness/aws/perf/throughput.sh: right after a create or a
  # roll the VIP's 3s watch may not have reloaded yet, and a one-member
  # quorum is briefly unreachable across its own restart.
  for _ in 1 2 3 4 5 6; do
    if id="$(etcd_client "$dir" "$(quorum_endpoint "$QUORUM_NAMESPACE" "$q" 30)" --command-timeout=10s \
        member list -w simple 2>/dev/null | cut -d, -f1)" && [[ "$id" =~ ^[0-9a-f]+$ ]]; then
      printf '%s' "$id"
      return 0
    fi
    sleep 10
  done
  return 1
}
SAMPLE=("${NAMES[0]}")
if [ "$N" -gt 1 ]; then SAMPLE+=("${NAMES[$((N - 1))]}"); fi
ids_snapshot() { local q; for q in "${SAMPLE[@]}"; do printf '%s %s\n' "$q" "$(member_id "$q" || true)"; done; }
# ids_complete <snapshot> — every sampled quorum's IDs were actually read: an
# unreadable quorum leaves an empty ID column, and two empty snapshots must
# never compare equal as "unchanged"
ids_complete() { [ -n "$1" ] && ! grep -qE ' $' <<< "$1"; }
ids_replaced() {
  paste <(printf '%s\n' "$1") <(printf '%s\n' "$2") | awk -v n="${#SAMPLE[@]}" '
    NF != 4 || $1 != $3 || ("id:" $2) == ("id:" $4) { exit 1 }
    END { if (NR != n) exit 1 }'
}

delete_all() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdclusters -l "$LABEL" --wait=false >/dev/null 2>&1 || true
  wait_for "smoke quorums removed" "$CLEANUP_BUDGET_S" \
    bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -l $LABEL -o name 2>/dev/null)\" ]"
  local q
  for q in "${NAMES[@]}"; do clean_member_data "$q"; done
}

# --- preconditions ---------------------------------------------------------------
registry_has_manifest() {
  local ref="${1#*/}"
  curl -sf -o /dev/null \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json' \
    "http://$(registry_api):5000/v2/${ref%@*}/manifests/${ref##*@}"
}

registry_has_manifest "$ETCD_IMAGE_V0_RESPIN" \
  || fail "respin $ETCD_IMAGE_V0_DIGEST not published — run 'make images' first"
if [ "$SMOKE_REPLACE_WAVE" = 1 ]; then
  [ "${ETCD_VERSION_V0%.*}" != "${ETCD_VERSION_V1%.*}" ] \
    || fail "cached V0 and V1 must cross an etcd minor for the replace-class wave"
  registry_has_manifest "$ETCD_IMAGE_V1" \
    || fail "replace-class target $ETCD_IMAGE_V1 not published — run 'make images' first"
  log "replace-class wave uses cached V1 $ETCD_DELIVERED_V1 (etcd $ETCD_VERSION_V0 -> $ETCD_VERSION_V1)"
else
  log "replace-class wave disabled (SMOKE_REPLACE_WAVE=$SMOKE_REPLACE_WAVE)"
fi
if [ -n "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -l "$LABEL" -o name 2>/dev/null)" ]; then
  log "removing smoke quorums from a previous run"
  delete_all
fi

# --- create 8 quorums; the operator picks 8 distinct ports ------------------------
QUORUMS_CREATED=1
log "creating $N one-member quorums (no port declared)"
for n in "${NAMES[@]}"; do
  cat <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $n
  namespace: $QUORUM_NAMESPACE
  labels: {perf-smoke: "true"}
spec:
  members: 1
  image: ${ETCD_IMAGE_V0}
  deliveredVersion: "${ETCD_DELIVERED_V0}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
---
YAML
# Created by server-side apply under its OWN field manager: a client-side
# create followed by the waves' SSA (eqo-perf) makes kubectl migrate every
# field to eqo-perf, and the next partial wave patch then drops
# spec.endpoint/spec.members and is rejected.
done | kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply --server-side --field-manager=eqo-perf-create -f - >/dev/null
wait_for "all $N smoke quorums EndpointReady and QuorumHealthy" "$BUDGET_S" smoke_ready
assert "the operator assigned $N distinct ports, all in $VIP_PORT_FIRST-$VIP_PORT_LAST (got $(smoke_ports | sort -n | paste -sd' ' -))" \
  ports_distinct_in_range
# Batch-load spread threshold (#53, ADR-0048): all N quorums arrived in one
# SSA batch across concurrent reconciler workers; every plane in DATA_PLANES
# must host within [floor(N/N_DP)-1, ceil(N/N_DP)+1] (clamped >=1 when N>=N_DP)
# with max-min <= 2 (1..3 per plane for N=8 over 4 planes), and Dataplane
# status.members must catch up to >= N.
smoke_spread_summary() {
  smoke_json | jq -r --argjson dps "$(printf '%s\n' "${DATA_PLANES[@]}" | jq -R . | jq -s .)" '
    ([.items[].status.placement.current[]?.name]) as $placed
    | [ $dps[] as $dp | "\($dp)=\([ $placed[] | select(. == $dp) ] | length)" ] | join(",")'
}
smoke_spread_ok() {
  local n_dp="${#DATA_PLANES[@]}" lo hi
  lo=$(( N / n_dp - 1 ))
  if [ "$N" -ge "$n_dp" ] && [ "$lo" -lt 1 ]; then lo=1; fi
  hi=$(( (N + n_dp - 1) / n_dp + 1 ))
  smoke_json | jq -e --argjson dps "$(printf '%s\n' "${DATA_PLANES[@]}" | jq -R . | jq -s .)" \
    --argjson lo "$lo" --argjson hi "$hi" '
    ([.items[].status.placement.current[]?.name]) as $placed
    | ([ $dps[] as $dp | ([ $placed[] | select(. == $dp) ] | length) ]) as $counts
    | (all($counts[]; . >= $lo and . <= $hi)) and ((($counts | max) - ($counts | min)) <= 2)' >/dev/null
}
assert "simultaneous $N-quorum batch spread within threshold across ${DATA_PLANES[*]} (got $(smoke_spread_summary))" \
  smoke_spread_ok
wait_for "Dataplane status.members sum >= $N across ${DATA_PLANES[*]}" 90 bash -c "
  [ \"\$(kubectl --context '$MGMT' get dataplanes -o json | jq '[.items[].status.members // 0] | add // 0')\" -ge '$N' ]"
assert "Dataplane status.members reflects all $N batch members" bash -c "
  [ \"\$(kubectl --context '$MGMT' get dataplanes -o json | jq '[.items[].status.members // 0] | add // 0')\" -ge '$N' ]"

# --- waves: patch all at once ----------------------------------------------------
total_waves="$WAVES"
if [ "$SMOKE_REPLACE_WAVE" = 1 ]; then total_waves=$((WAVES + 1)); fi
for ((w = 1; w <= total_waves; w++)); do
  wave="wave $w (in place)"
  if [ "$w" -gt "$WAVES" ]; then wave="wave $w (replace class)"; fi
  log "$wave: patching all $N quorums at once"
  before_place="$(placement_snapshot)"
  before_ids="$(ids_snapshot)"
  operator_before="$(operator_snapshot)" || fail "could not read the control operator's pod and restart counts"
  targets="{}"; yaml=""
  wave_sources="$(smoke_json | jq -r '.items[] | [.metadata.name, .spec.image, .spec.deliveredVersion] | @tsv')"
  while IFS=$'\t' read -r n img del; do
    if [ "$w" -gt "$WAVES" ]; then
      timg="$ETCD_IMAGE_V1"
      tdel="$ETCD_DELIVERED_V1"
    else
      if [ "$img" = "$ETCD_IMAGE_V0" ]; then timg="$ETCD_IMAGE_V0_RESPIN"; else timg="$ETCD_IMAGE_V0"; fi
      tdel="$(bump_patch "$del" 1)"
    fi
    targets="$(jq -c --arg n "$n" --arg i "$timg" --arg d "$tdel" '. + {($n): {image: $i, delivered: $d}}' <<< "$targets")"
    yaml+="apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata: {name: $n, namespace: $QUORUM_NAMESPACE}
spec: {image: \"$timg\", deliveredVersion: \"$tdel\"}
---
"
  done <<< "$wave_sources"
  for n in "${NAMES[@]}"; do
    jq -e --arg n "$n" 'has($n)' <<< "$targets" >/dev/null || fail "$wave: missing smoke quorum $n"
  done
  [ "$(jq length <<< "$targets")" -eq "$N" ] || fail "$wave: expected exactly $N smoke quorums"

  declare -A APPLIED_AT=()
  peak=0; peak_replacing=0
  t0="$(date +%s)"
  printf '%s' "$yaml" | kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply --server-side --force-conflicts \
    --field-manager=eqo-perf -f - >/dev/null
  while :; do
    wave_status="$(smoke_json | jq -r --argjson tgt "$targets" '
        .items[] | .metadata.name as $n | select($tgt | has($n))
        | [$n,
           ((.status.appliedImage == $tgt[$n].image) and (.status.appliedVersion == $tgt[$n].delivered)),
           any(.status.conditions[]?; .type == "Updating" and .status == "True"),
           any(.status.conditions[]?; .type == "Updating" and .status == "True" and .reason == "Replacing")] | @tsv')"
    el=$(( $(date +%s) - t0 )); upd=0; replacing=0; pending="$N"
    while IFS=$'\t' read -r n applied updating isreplacing; do
      [ -n "$n" ] || continue
      if [ "$updating" = true ]; then upd=$((upd + 1)); fi
      if [ "$isreplacing" = true ]; then replacing=$((replacing + 1)); fi
      if [ "$applied" = true ]; then
        pending=$((pending - 1))
        if [ -z "${APPLIED_AT[$n]:-}" ]; then APPLIED_AT[$n]="$el"; fi
      fi
    done <<< "$wave_status"
    if [ "$upd" -gt "$peak" ]; then peak="$upd"; fi
    if [ "$replacing" -gt "$peak_replacing" ]; then peak_replacing="$replacing"; fi
    if [ "$pending" -eq 0 ] || [ "$el" -ge "$BUDGET_S" ]; then break; fi
    sleep "$POLL_S"
  done
  wall="$el"
  : > "$TMP/applied.txt"
  for n in "${NAMES[@]}"; do
    if [ -n "${APPLIED_AT[$n]:-}" ]; then echo "${APPLIED_AT[$n]}" >> "$TMP/applied.txt"; fi
  done

  assert "GATED $wave: all $N quorums reached the target within ${BUDGET_S}s (pending $pending, elapsed ${wall}s)" \
    test "$pending" -eq 0 -a "$wall" -le "$BUDGET_S"
  wait_for "$wave: all quorums settled (EndpointReady and QuorumHealthy)" "$BUDGET_S" smoke_ready
  after_place="$(placement_snapshot)"
  after_ids="$(ids_snapshot)"
  assert "GATED $wave: the sampled etcd member IDs were readable before and after" \
    ids_complete "$before_ids"$'\n'"$after_ids"
  if [ "$w" -gt "$WAVES" ]; then
    assert "GATED $wave: every quorum changed its placement member name" placements_replaced "$before_place" "$after_place"
    assert "GATED $wave: each sampled etcd member ID changed (${SAMPLE[*]})" ids_replaced "$before_ids" "$after_ids"
  else
    assert "GATED $wave: placement member names unchanged" test "$before_place" = "$after_place"
    assert "GATED $wave: no Updating=True/Replacing was sampled" test "$peak_replacing" = 0
    assert "GATED $wave: sampled etcd member IDs identical before and after (${SAMPLE[*]})" test "$before_ids" = "$after_ids"
  fi
  operator_after="$(operator_snapshot)" || fail "could not read the control operator's pod and restart counts"
  assert "GATED $wave: the control operator pod UIDs and container restart counts stayed the same" \
    test "$operator_before" = "$operator_after"
  log "$wave: wall ${wall}s, per-roll p50/max $(pctl "$TMP/applied.txt" 0.5)/$(pctl "$TMP/applied.txt" 1)s, peak concurrent Updating=True $peak, peak concurrent Updating=True/Replacing $peak_replacing"
  unset APPLIED_AT
done

# --- teardown ------------------------------------------------------------------------
delete_all
QUORUMS_CREATED=0
assert "no smoke quorum remains" bash -c "
  [ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -l $LABEL -o name 2>/dev/null)\" ]"
finish

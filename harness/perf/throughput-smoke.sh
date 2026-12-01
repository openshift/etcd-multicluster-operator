#!/usr/bin/env bash
# Throughput smoke on kind (#43; ADR-0044): the SHAPE of harness/aws/perf/
# throughput.sh at 8 quorums, so the wave mechanics are proven before the
# AWS run spends money. Not part of `make e2e`; run it with `make perf-smoke`.
#
# 8 one-member external quorums are created (the operator picks 8 distinct
# ports from its --endpoint-port-range; nothing is declared), then patched AT
# ONCE with a single server-side apply, exactly as the AWS script does, in two
# waves that toggle every quorum between the 4.20 reference and its respin
# (same digest, delivered patch +1). Per wave, GATED:
#   - all 8 reach appliedImage/appliedVersion == target within the budget;
#   - every roll is in place: placement member names unchanged, no
#     Updating=True/Replacing sampled, and the etcd member IDs of a sample
#     identical before and after;
#   - the control operator did not restart.
# RECORDED: wall time, per-roll p50/max and peak concurrent Updating=True.
# Self-contained: removes its own quorums. Needs `make images` (the respin
# reference) and the harness deploy. Runs inside the devcontainer.
set -euo pipefail
# shellcheck source=../e2e/lib.sh disable=SC1091
source "$(dirname "$0")/../e2e/lib.sh"

MGMT="$(kctx mgmt)"
N="${SMOKE_QUORUMS:-8}"
PREFIX=smoke
LABEL=perf-smoke=true
WAVES="${SMOKE_WAVES:-2}"
BUDGET_S="${SMOKE_BUDGET_S:-900}"
POLL_S=3
OPERATOR_NS=etcd-multicluster-operator
OPERATOR_DEPLOY=etcd-multicluster-operator-controller-manager
NAMES=()
for ((i = 1; i <= N; i++)); do NAMES+=("$(printf '%s-%02d' "$PREFIX" "$i")"); done
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

smoke_json() { kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -l "$LABEL" -o json; }
operator_restarts() {
  kubectl --context "$MGMT" -n "$OPERATOR_NS" get pods -o json \
    | jq --arg d "$OPERATOR_DEPLOY" '[.items[] | select(.metadata.name | startswith($d)) | .status.containerStatuses[0].restartCount] | add // 0'
}
bump_patch() { printf '%s.%s.%s' "${1%%.*}" "$(cut -d. -f2 <<< "$1")" "$(( ${1##*.} + 1 ))"; }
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

# member_ids <quorum> — sorted etcd member IDs through the quorum's published
# endpoint (the client cert material comes from its secret)
member_ids() {
  local q="$1" dir ids
  dir="$(mktemp -d "$TMP/cert-XXXXXX")"
  for k in ca.crt tls.crt tls.key; do
    kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "$q-client-tls" \
      -o jsonpath="{.data.${k//./\\.}}" | base64 -d > "$dir/$k"
  done
  # Retried like harness/aws/perf/throughput.sh: right after a create or a
  # roll the VIP's 3s watch may not have reloaded yet, and a one-member
  # quorum is briefly unreachable across its own restart.
  for _ in 1 2 3 4 5 6; do
    ids="$(etcd_client "$dir" "$(quorum_endpoint "$QUORUM_NAMESPACE" "$q" 30)" --command-timeout=10s \
        member list -w json 2>/dev/null | jq -r '.members[].ID' | sort | paste -sd, - || true)"
    if [ -n "$ids" ]; then printf '%s' "$ids"; return 0; fi
    sleep 10
  done
  return 1
}
SAMPLE=("${NAMES[0]}" "${NAMES[$((N - 1))]}")
ids_snapshot() { local q; for q in "${SAMPLE[@]}"; do printf '%s %s\n' "$q" "$(member_ids "$q" || true)"; done; }
# ids_complete <snapshot> — every sampled quorum's IDs were actually read: an
# unreadable quorum leaves an empty ID column, and two empty snapshots must
# never compare equal as "unchanged"
ids_complete() { [ -n "$1" ] && ! grep -qE ' $' <<< "$1"; }

delete_all() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdclusters -l "$LABEL" --wait=false >/dev/null 2>&1 || true
  wait_for "smoke quorums removed" "$CLEANUP_BUDGET_S" \
    bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -l $LABEL -o name 2>/dev/null)\" ]"
  local q
  for q in "${NAMES[@]}"; do clean_member_data "$q"; done
}

# --- preconditions ---------------------------------------------------------------
curl -sf -o /dev/null \
  -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json' \
  "http://$(registry_api):5000/v2/etcd-operand-respin/manifests/$ETCD_IMAGE_V0_DIGEST" \
  || fail "respin $ETCD_IMAGE_V0_DIGEST not published — run 'make images' first (scripts/kind/registry.sh respin)"
if [ -n "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -l "$LABEL" -o name 2>/dev/null)" ]; then
  log "removing smoke quorums from a previous run"
  delete_all
fi

# --- create 8 quorums; the operator picks 8 distinct ports ------------------------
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

# --- waves: patch all at once, in place ---------------------------------------------
for ((w = 1; w <= WAVES; w++)); do
  log "wave $w: patching all $N quorums at once"
  before_place="$(placement_snapshot)"
  before_ids="$(ids_snapshot)"
  restarts0="$(operator_restarts)"
  targets="{}"; yaml=""
  while IFS=$'\t' read -r n img del; do
    if [ "$img" = "$ETCD_IMAGE_V0" ]; then timg="$ETCD_IMAGE_V0_RESPIN"; else timg="$ETCD_IMAGE_V0"; fi
    tdel="$(bump_patch "$del")"
    targets="$(jq -c --arg n "$n" --arg i "$timg" --arg d "$tdel" '. + {($n): {image: $i, delivered: $d}}' <<< "$targets")"
    yaml+="apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata: {name: $n, namespace: $QUORUM_NAMESPACE}
spec: {image: \"$timg\", deliveredVersion: \"$tdel\"}
---
"
  done < <(smoke_json | jq -r '.items[] | [.metadata.name, .spec.image, .spec.deliveredVersion] | @tsv')

  declare -A APPLIED_AT=()
  peak=0; replacing=0
  t0="$(date +%s)"
  printf '%s' "$yaml" | kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply --server-side --force-conflicts \
    --field-manager=eqo-perf -f - >/dev/null
  while :; do
    el=$(( $(date +%s) - t0 )); upd=0; pending=0
    while IFS=$'\t' read -r n applied updating isreplacing; do
      [ -n "$n" ] || continue
      if [ "$updating" = true ]; then upd=$((upd + 1)); fi
      if [ "$isreplacing" = true ]; then replacing=$((replacing + 1)); fi
      if [ "$applied" = true ]; then
        if [ -z "${APPLIED_AT[$n]:-}" ]; then APPLIED_AT[$n]="$el"; fi
      else
        pending=$((pending + 1))
      fi
    done < <(smoke_json | jq -r --argjson tgt "$targets" '
        .items[] | .metadata.name as $n
        | [$n,
           ((.status.appliedImage == $tgt[$n].image) and (.status.appliedVersion == $tgt[$n].delivered)),
           ([.status.conditions[]? | select(.type == "Updating" and .status == "True")] | length > 0),
           ([.status.conditions[]? | select(.type == "Updating" and .status == "True" and .reason == "Replacing")] | length > 0)] | @tsv')
    if [ "$upd" -gt "$peak" ]; then peak="$upd"; fi
    if [ "$pending" -eq 0 ] || [ "$el" -ge "$BUDGET_S" ]; then break; fi
    sleep "$POLL_S"
  done
  wall=$(( $(date +%s) - t0 ))
  : > "$TMP/applied.txt"
  for n in "${NAMES[@]}"; do
    if [ -n "${APPLIED_AT[$n]:-}" ]; then echo "${APPLIED_AT[$n]}" >> "$TMP/applied.txt"; fi
  done

  assert "GATED wave $w: all $N quorums reached the target within ${BUDGET_S}s (pending $pending)" test "$pending" = 0
  wait_for "wave $w: all quorums settled (EndpointReady and QuorumHealthy)" "$BUDGET_S" smoke_ready
  assert "GATED wave $w: every roll was in place — placement member names unchanged" \
    test "$before_place" = "$(placement_snapshot)"
  assert "GATED wave $w: no Updating=True/Replacing was ever sampled (saw $replacing)" test "$replacing" = 0
  after_ids="$(ids_snapshot)"
  assert "GATED wave $w: the sampled etcd member IDs were readable before and after" \
    test "$(ids_complete "$before_ids" && ids_complete "$after_ids" && echo ok)" = ok
  assert "GATED wave $w: sampled etcd member IDs identical before and after (${SAMPLE[*]})" \
    test "$before_ids" = "$after_ids"
  assert "GATED wave $w: the control operator did not restart ($restarts0 -> $(operator_restarts))" \
    test "$(operator_restarts)" = "$restarts0"
  log "wave $w: wall ${wall}s, per-roll p50/max $(pctl "$TMP/applied.txt" 0.5)/$(pctl "$TMP/applied.txt" 1)s, peak concurrent Updating=True $peak"
  unset APPLIED_AT
done

# --- teardown ------------------------------------------------------------------------
delete_all
assert "no smoke quorum remains" bash -c "
  [ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -l $LABEL -o name 2>/dev/null)\" ]"
finish

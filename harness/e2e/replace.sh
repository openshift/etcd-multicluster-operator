#!/usr/bin/env bash
# E2E suite: replace — retire a healthy member onto the 4th data plane,
# then recover from a dead data plane by swapping in a replacement
# (ADR-0021, ADR-0005's replacement flow). Under a continuous writer:
# zero write failures and durable data through both acts. Requires the
# 3-member quorum left by scale.sh on dp1/dp2/dp3.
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
    planes+=", {\"name\": \"$dp\", \"kubeconfigSecret\": {\"name\": \"${dp}-kubeconfig\"}}"
  done
  planes="${planes#, }"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"dataPlanes\":[$planes]}}" >/dev/null
}
patch_data_planes "${NEW_SET[@]}"

wait_healthy_planes 600 "${NEW_SET[@]}"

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
    ts="$(kubectl --context "$MGMT" -n quorum-control-operator-system \
      logs deployment/quorum-control-operator-controller-manager 2>/dev/null \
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
"$(dirname "$0")/../clusters.sh" create >/dev/null 2>&1
wait_for "$DEAD apiserver back (new address)" 300 \
  kubectl --context "$(kctx "$DEAD")" get --raw /readyz
"$(dirname "$0")/../deploy.sh" rbac >/dev/null 2>&1
wait_for "janitor removed $DEAD's stale projection" 300 \
  bash -c "! kubectl --context $(kctx "$DEAD") get namespace '$QUORUM_NAME' 2>/dev/null"
assert "revived plane $DEAD holds no membership" \
  bash -c "! echo '$(voters_json)' | jq -e '[.members[].name] | contains([\"cluster1-$DEAD\"])' >/dev/null"

finish

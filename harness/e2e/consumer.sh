#!/usr/bin/env bash
# E2E suite: consumer — a kube-apiserver whose only storage is the
# quorum VIP, held under member churn (#17, ADR-0022). Four acts:
#   A rolling update (the update.sh image flip, one ladder rung up)
#   B healthy replace (the replace.sh act-1 retirement, now a Dataplane
#     deletion — the finalizer evacuates onto the free plane, #42/ADR-0039)
#   C dead member (surgical etcd kill) + evacuation of its plane
#   D VIP death (the only endpoint removed, then restored)
# The oracle measures failed writes, watch data gaps, unready stretches
# and watch-restart times through each act; the numbers are recorded in
# e2e-artifacts/consumer-findings.md — the point of #17 is the numbers,
# not the boolean. Runs after e2e-scale (needs the 3-member quorum it
# leaves) and before e2e-replace (which picks planes dynamically and
# consumes whatever 3-member set this suite leaves). Needs the oracle
# binary: run 'make images' first.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
FINDINGS="$ARTIFACTS_DIR/consumer-findings.md"

# Placement is the control operator's (#42, ADR-0039): the retiree set
# is read from status.placement.current and every move is a Dataplane
# deletion (the finalizer evacuates) — nothing edits the spec.
current_planes() { # current_planes — data planes holding members, one per word
  placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME"
}

current_member_on() { # current_member_on <plane> — the member name placed there
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath="{.status.placement.current[?(@.name==\"$1\")].member}"
}

free_plane() { # free_plane <current...> — first data plane holding no member
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    printf '%s\n' "$@" | grep -qx "$dp" || { echo "$dp"; return 0; }
  done
  return 1
}

wait_healthy_set() { # wait_healthy_set <timeout> <plane...> — any order
  local timeout="$1" expected; shift
  expected="$(printf '%s\n' "$@" | sort | paste -sd, -)"
  wait_for "quorum healthy on {$expected}" "$timeout" bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.placement.current[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" = '$expected' ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.placement.target[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" = '$expected' ]"
}

voters_json() { etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json; }

findings() { printf '%s\n' "$*" >> "$FINDINGS"; }

# assert_oracle <label> <mode: churn|outage> — the #17 assertions on one
# act's oracle summary. Bounds are pre-committed, not tuned to results:
#   failures <= 3, unready < 5000ms, restart < 5000ms   (plan #17)
#   p50 < 1000ms, p99 < 3000ms                          (measured VIP
#     baseline, 2026-11-08, with churn headroom)
# Outage mode (act D removes the endpoint on purpose for ~15s): a write
# issued at the start of the outage legitimately blocks until restore +
# reconnect, so p99 and unready are judged against the outage window
# (15s) plus the 30s recovery bound — 45000ms — not the steady-state
# budget; failures are the expected observation there, recorded and not
# bounded. p50/p99 arrive as decimals from the oracle JSON, so their
# comparisons go through awk (test -lt is integer-only).
assert_oracle() {
  local label="$1" mode="$2"
  local writes failures gaps unready restarts p50 p99
  writes="$(oracle_field writes)"
  failures="$(oracle_field failures)"
  gaps="$(oracle_field data_gaps)"
  unready="$(oracle_field max_unready_ms)"
  restarts="$(oracle_field max_restart_ms)"
  p50="$(oracle_field p50_ms)"
  p99="$(oracle_field p99_ms)"
  assert "[$label] oracle made progress ($writes writes)" test "$writes" -gt 10
  assert "[$label] no watch data gaps (got $gaps)" test "$gaps" -eq 0
  assert "[$label] p50 write latency bounded (got ${p50}ms)" \
    awk -v v="$p50" -v b=1000 'BEGIN { exit !(v < b) }'
  if [ "$mode" = churn ]; then
    assert "[$label] p99 write latency bounded (got ${p99}ms)" \
      awk -v v="$p99" -v b=3000 'BEGIN { exit !(v < b) }'
    assert "[$label] write failures bounded (got $failures)" test "$failures" -le 3
    assert "[$label] max unready bounded (got ${unready}ms)" test "$unready" -lt 5000
    assert "[$label] max watch restart bounded (got ${restarts}ms)" test "$restarts" -lt 5000
  else
    assert "[$label] p99 reflects the outage, not a hang (got ${p99}ms)" \
      awk -v v="$p99" -v b=45000 'BEGIN { exit !(v < b) }'
    assert "[$label] unready reflects the outage, not a hang (got ${unready}ms)" \
      awk -v v="$unready" -v b=45000 'BEGIN { exit !(v < b) }'
  fi
  findings "- oracle: $ORACLE_SUMMARY_LINE"
}

# probes_clean — delete the oracle's probe ConfigMaps through the
# consumer's own API so every act measures fresh creates, not updates
# of the previous act's objects.
probes_clean() {
  curl -sf -o /dev/null --cacert "$ADMINS/ca.crt" --cert "$ADMINS/admin.crt" \
    --key "$ADMINS/admin.key" -X DELETE \
    "https://$(vip_host):$CONSUMER_PORT/api/v1/namespaces/default/configmaps?labelSelector=etcd-multicluster.managed.openshift.io%2Foracle-probe"
  log "probe ConfigMaps cleaned for the next act"
}

# --- Act A: rolling update — the update.sh flip, one ladder rung up ------
# Downgrades are denied at admission (ADR-0018/0025), so the rung above
# the current one is the only direction (V1 -> V2 standalone; the chain
# re-creates the quorum at V1 in scale.sh before this suite runs).
act_rolling_update() {
  # Deferred to #33 with the update suite: the ladder's middle rung is not
  # a real rung any more (scripts/lib.sh, tag 5.0). The chain does not run
  # update.sh, so the quorum sits at V1 here; rolling it would exercise
  # the same broken rung. Set CONSUMER_ROLLING_UPDATE=1 to run it anyway.
  if [ "${CONSUMER_ROLLING_UPDATE:-0}" != 1 ]; then
    log "act A: rolling update deferred to #33 — skipped"
    findings ""
    findings "## act A — rolling update: deferred to #33 (ladder middle rung invalid; see scripts/lib.sh)"
    return 0
  fi
  local current target target_version before_ids after_ids
  current="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.appliedImage}')"
  case "$current" in
    *"$ETCD_IMAGE_V1")
      target="$ETCD_IMAGE_V2"; target_version="$ETCD_VERSION_V2"
      ;;
    *"$ETCD_IMAGE_V2")
      target="$ETCD_IMAGE_V3"; target_version="$ETCD_VERSION_V3"
      ;;
    *"$ETCD_IMAGE_V3")
      # The ladder stops at V3 (scripts/lib.sh, #27): 5.1 / etcd 3.6.16
      # is the top rung — 3.7.0 panics on members whose WAL crosses a
      # version line, and downgrades are denied at admission
      # (ADR-0018/0025), so no higher rung exists. Skip, not fail:
      # mid-chain, update.sh already proved the in-place rolls.
      log "act A: quorum already at ${ETCD_IMAGE_V3} (ladder top) — rolling update skipped (#27)"
      findings ""
      findings "## act A — rolling update: skipped (quorum already at the ladder top ${ETCD_IMAGE_V3}, etcd ${ETCD_VERSION_V3}; #27)"
      return 0
      ;;
    *) fail "act A: quorum image $current is not on the origin-etcd ladder (scripts/lib.sh)" ;;
  esac
  # The from-version is the operator's MEASUREMENT of the current image
  # (#44, ADR-0042): nothing declares the etcd line any more.
  from_version="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.measuredImage.etcdVersion}')"
  before_ids="$(voters_json | jq -r '.members[].ID' | sort | tr '\n' ',')"
  oracle_start A-rolling-update
  log "act A: patching spec.image -> ${target##*@} (the canary will measure it as etcd $target_version)"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" \
    --type merge -p "{\"spec\":{\"image\":\"$target\"}}" >/dev/null
  wait_for "rolled to ${target##*@}" 600 bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.appliedImage}')\" = '$target' ]"
  wait_for "QuorumHealthy=True on $target_version" 120 bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
  sleep 10 # post-healthy soak: recovery writes land in the measurement
  oracle_stop
  findings ""
  findings "## act A — rolling update (etcd $from_version -> $target_version)"
  assert_oracle A-rolling-update churn
  after_ids="$(voters_json | jq -r '.members[].ID' | sort | tr '\n' ',')"
  assert "[A] membership unchanged by the roll" test "$before_ids" = "$after_ids"
  probes_clean
}

# --- Act B: healthy replace — replace.sh act 1, retire onto the free plane
act_healthy_replace() {
  local current replacement retiree retiree_member new_member
  local new_set=()
  current=($(current_planes))
  [ "${#current[@]}" -eq 3 ] || fail "act B: expected 3 members, got ${#current[@]}"
  replacement="$(free_plane "${current[@]}")"
  REPLACEMENT_B="$replacement"
  # Retire the first member that is not dp1 (dp1 is the scale.sh
  # survivor; determinism over replace.sh's random pick so findings are
  # reproducible).
  retiree=""
  for dp in "${current[@]}"; do [ "$dp" != "dp1" ] && retiree="$dp" && break; done
  [ -n "$retiree" ] || retiree="dp1"
  # A member's name is not its plane (ND11): read it from placement.
  retiree_member="$(current_member_on "$retiree")"
  [ -n "$retiree_member" ] || fail "act B: no member placed on $retiree"
  for dp in "${current[@]}"; do [ "$dp" != "$retiree" ] && new_set+=("$dp"); done
  new_set+=("$replacement")
  oracle_start B-healthy-replace
  log "act B: retiring $retiree_member on $retiree by deleting its Dataplane (spare $replacement)"
  kubectl --context "$MGMT" delete dataplane "$retiree" --wait=false >/dev/null
  wait_healthy_set 600 "${new_set[@]}"
  ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.endpoints[*]}')" # membership moved; refresh
  new_member="$(current_member_on "$replacement")"
  sleep 10
  oracle_stop
  findings ""
  findings "## act B — healthy replace ($retiree -> $replacement)"
  assert_oracle B-healthy-replace churn
  wait_for "act B: Dataplane $retiree gone (finalizer released)" 300 \
    bash -c "! kubectl --context $MGMT get dataplane '$retiree' 2>/dev/null"
  # Assert the raft membership only after the finalizer released: the
  # release witnesses the retiree out of raft AND its projections gone,
  # while placement.current flips at the successor's promotion — between
  # the two the retiree is legitimately still a voter.
  assert "[B] replacement $new_member joined as voter on $replacement, retiree $retiree_member gone" \
    bash -c "echo '$(voters_json)' | jq -e '(.members | length) == 3 and
      ([.members[].name] | contains([\"$new_member\"])) and
      ([.members[].name | contains(\"$retiree_member\")] | any | not)' >/dev/null"
  # Re-register the retired plane so the fleet stays whole for act C.
  "$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$retiree" >/dev/null
  probes_clean
}

# --- Act C: dead member + dead-plane replace (ADR-0021) -------------------
act_dead_member() {
  local current free dead dead_member healthy ready_ok
  local revived=()
  current=($(current_planes))
  [ "${#current[@]}" -eq 3 ] || fail "act C: expected 3 members, got ${#current[@]}"
  free="$(free_plane "${current[@]}")"
  # Kill a member that is neither dp1 (determinism, like replace.sh
  # act 2) nor the act-B replacement target.
  dead=""
  for dp in "${current[@]}"; do
    if [ "$dp" != "dp1" ] && [ "$dp" != "$REPLACEMENT_B" ]; then dead="$dp"; break; fi
  done
  [ -n "$dead" ] || dead="dp1"
  # A member's name is not its plane (ND11): read it from placement.
  dead_member="$(current_member_on "$dead")"
  [ -n "$dead_member" ] || fail "act C: no member placed on $dead"
  oracle_start C-dead-member
  restarts_before="$(kubectl --context "$(kctx "$dead")" -n "$(quorum_ns)" get pod "$dead_member" \
    -o jsonpath='{.status.containerStatuses[0].restartCount}')"
  log "act C: killing member etcd $dead_member (kubelet will restart the container; the window is the churn)"
  # Surgical: the member runs as /usr/bin/etcd --name=<member> (OpenShift
  # etcd layout, #16; the name carries the ND11 -a/-b suffix); the node's
  # own control-plane etcd (bare 'etcd') must survive.
  podman exec "${dead}-control-plane" pkill -f "/usr/bin/etcd --name=$dead_member" \
    || fail "act C: member etcd process not found on $dead (pattern mismatch?)"
  sleep 5 # the dead window: the consumer must keep serving on the survivors
  # The restart is asynchronous (kubelet restart + status sync), so poll
  # for it rather than sampling once — the kill itself is already proven
  # by pkill's exit status above. pkill sends SIGTERM, and etcd stops
  # gracefully: a LEADER serving long-lived watches (the consumer's
  # apiserver holds them) takes about 40s to exit, measured on kind with one
  # watch on the leader, so the budget must outlast that or the assertion
  # depends on which member happened to be chosen.
  restarts_after="$restarts_before"
  for _ in $(seq 1 90); do
    restarts_after="$(kubectl --context "$(kctx "$dead")" -n "$(quorum_ns)" get pod "$dead_member" \
      -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo 0)"
    [ "${restarts_after:-0}" -gt "${restarts_before:-1}" ] && break
    sleep 1
  done
  assert "[C] member container restarted by the kill (restarts: ${restarts_before:-?} -> ${restarts_after:-?})" \
    test "${restarts_after:-0}" -gt "${restarts_before:-1}"
  ready_ok=1
  for _ in 1 2 3 4 5; do
    if consumer_readyz "$ADMINS"; then ready_ok=0; break; fi
    sleep 1
  done
  assert "[C] consumer readyz recovered within 5s of the kill" test "$ready_ok" -eq 0
  # Majority service, not an exact census: the killed member self-heals
  # in under 5s on this harness (kubelet restart + etcd rejoin), so an
  # exact-2 check races the recovery; the restart-count assertion above
  # is the evidence the kill happened, and the oracle's unready/restart
  # numbers measure whatever window the consumer actually saw.
  healthy="$(etcd_client "$CERTDIR" "$ENDPOINTS" endpoint health --cluster 2>/dev/null \
    | grep -c 'is healthy' || true)"
  assert "[C] quorum kept its majority through the kill (got $healthy of 3 healthy)" \
    test "$healthy" -ge 2
  log "act C: evacuating the dead member's plane $dead onto $free (dead-plane replace)"
  for dp in "${current[@]}"; do [ "$dp" != "$dead" ] && revived+=("$dp"); done
  revived+=("$free")
  kubectl --context "$MGMT" delete dataplane "$dead" --wait=false >/dev/null
  wait_healthy_set 600 "${revived[@]}"
  ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.endpoints[*]}')" # membership moved; refresh
  sleep 10
  oracle_stop
  findings ""
  findings "## act C — dead member ($dead killed) + dead-plane replace ($dead -> $free)"
  assert_oracle C-dead-member churn
  local free_member
  free_member="$(current_member_on "$free")"
  wait_for "act C: Dataplane $dead gone (finalizer released)" 300 \
    bash -c "! kubectl --context $MGMT get dataplane '$dead' 2>/dev/null"
  assert "[C] dead member $dead_member replaced by $free_member on $free, 3 voters" \
    bash -c "echo '$(voters_json)' | jq -e '(.members | length) == 3 and
      ([.members[].name] | contains([\"$free_member\"])) and
      ([.members[].name | contains(\"$dead_member\")] | any | not)' >/dev/null"
  "$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$dead" >/dev/null
  probes_clean
}

# --- Act D: VIP death — the only endpoint removed, then restored ----------
act_vip_death() {
  local scale_back_ms recovery count deadline
  oracle_start D-vip-death
  # Warm-up: writes only flow while the endpoint is up and the outage
  # blocks the in-flight one, so starting the outage in the same
  # instant as the oracle races the first write (one run measured a
  # single write all act). Poll the probe objects until a measurable
  # stream has landed — a fixed sleep would race the same way.
  deadline=$(( $(date +%s) + 60 ))
  while true; do
    count="$(curl -sf --cacert "$ADMINS/ca.crt" --cert "$ADMINS/admin.crt" --key "$ADMINS/admin.key" \
      "https://$(vip_host):$CONSUMER_PORT/api/v1/namespaces/default/configmaps?labelSelector=etcd-multicluster.managed.openshift.io%2Foracle-probe" \
      | jq -r '.items | length' || echo 0)"
    if [ "${count:-0}" -ge 5 ]; then break; fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "act D: oracle warm-up stalled (${count:-0} probes after 60s)"
    fi
    sleep 1
  done
  log "act D: oracle warmed up ($count writes before the outage)"
  log "act D: scaling the shared VIP to zero (every quorum's endpoint gone)"
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" scale "deployment/etcd-vip" \
    --replicas=0 >/dev/null
  sleep 15 # hold the endpoint dead
  scale_back_ms="$(date +%s%3N)"
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" scale "deployment/etcd-vip" \
    --replicas=1 >/dev/null
  wait_for "consumer readyz ok after VIP restore" 60 consumer_readyz "$ADMINS"
  recovery=$(( $(date +%s%3N) - scale_back_ms ))
  sleep 10 # post-recovery soak: resumed writes land in the measurement
  oracle_stop
  findings ""
  findings "## act D — VIP death (endpoint held down 15s)"
  findings "- restore -> consumer ready: ${recovery}ms"
  assert_oracle D-vip-death outage
  assert "[D] consumer recovered within 30s of VIP restore (took ${recovery}ms)" \
    test "$recovery" -le 30000
  probes_clean
}

cleanup() {
  [ -n "${ORACLE_PID:-}" ] && kill -TERM "$ORACLE_PID" 2>/dev/null || true
  consumer_down
}
trap cleanup EXIT

# --- preconditions ---------------------------------------------------------
[ -x "$ORACLE_BIN" ] || fail "oracle binary missing — run 'make images' first"
mkdir -p "$ARTIFACTS_DIR"

wait_for "cluster1 QuorumHealthy=True" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
assert "quorum has 3 members on the data planes" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.memberStatuses[*].dataPlane}' | wc -w)\" = 3 ]"
assert "EndpointReady=True (VIP reachable)" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"EndpointReady\")].status}')\" = True ]"
assert "VIP deployment ready" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $VIP_NAMESPACE get deployment $VIP_NAME \
      -o jsonpath='{.status.readyReplicas}')\" = 1 ]"

CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath='{.status.endpoints[*]}')"
VIP_URL="$(quorum_endpoint "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
ADMINS="$(consumer_admin_certs)"

{
  echo "# Consumer findings — #17: kube-apiserver through the quorum VIP (ADR-0022)"
  echo ""
  echo "- date: $(date -Is)"
  echo "- quorum: $QUORUM_NAME on [$(current_planes)], image $(kubectl --context "$MGMT" \
  -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.appliedImage}')"
  echo "- VIP: $VIP_URL — shared HAProxy L4 passthrough on the mgmt node"
  echo "- consumer: https://$(vip_host):$CONSUMER_PORT — static pod $CONSUMER_NAME, etcd-prefix /registry-quorum17, no kubelet probes"
  echo "- oracle: ConfigMap writes every 100ms with no retry, bookmarked watch, authenticated /readyz at 1Hz"
  echo "- bounds: failures<=3, data_gaps=0, max_unready_ms<5000, max_restart_ms<5000 (plan #17);"
  echo "  p50_ms<1000, p99_ms<3000 (measured baseline p50 ~200ms per create through the VIP, 2026-11-08)"
} > "$FINDINGS"
log "findings file: $FINDINGS"

# --- bring up the consumer and assert the endpoint surface ----------------
"$(dirname "$0")/consumer/consumer.sh"
assert "consumer static pod Running" \
  bash -c "[ \"\$(kubectl --context $MGMT -n kube-system get pod $CONSUMER_NAME-$MGMT_NODE \
      -o jsonpath='{.status.phase}')\" = Running ]"
assert "consumer readyz ok (authenticated)" consumer_readyz "$ADMINS"
assert "TLS through the VIP verifies against the quorum CA (VIP SAN present)" \
  bash -c "openssl s_client -connect $(vip_host):$(url_port "$VIP_URL") -CAfile '$CERTDIR/ca.crt' \
    -cert '$CERTDIR/tls.crt' -key '$CERTDIR/tls.key' </dev/null 2>/dev/null \
    | grep -q 'Verify return code: 0 (ok)'"
probes_clean # start every act on fresh creates, not updates of old probes

# --- the four churn acts ---------------------------------------------------
act_rolling_update
act_healthy_replace
act_dead_member
act_vip_death

# --- teardown: stop the consumer, keep the quorum for replace.sh ----------
consumer_down
assert "consumer static pod removed" \
  bash -c "! kubectl --context $MGMT -n kube-system get pod '$CONSUMER_NAME-$MGMT_NODE' >/dev/null 2>&1"
assert "quorum left healthy for replace.sh" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
findings ""
findings "teardown: consumer removed; quorum left on [$(current_planes)] for replace.sh"

rm -rf "$CERTDIR" "$ADMINS"
finish

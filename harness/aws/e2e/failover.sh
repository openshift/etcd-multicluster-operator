#!/usr/bin/env bash
# AWS fleet e2e: failover through the quorum's NLB (#7, ADR-0010) —
# measure what a consumer on the VIP sees when a member dies, against
# #17's 5000 ms bound. Usage: failover.sh   (after launch.sh three)
#
# Method. A client pod on dp4 (no member) issues sequential PUTs through
# the NLB, a fresh TLS connection each (prober.sh), so every request asks
# the NLB to pick a target. A privileged hostPID pod on the victim's node
# SIGKILLs the member's etcd in a loop for HOLD_S seconds — etcd is PID 1
# in its container, so it cannot be killed from inside, and the loop
# outlasts kubelet's restart so the outage is real, not a blip. The
# victim is a FOLLOWER, so no raft election mixes into the window: what
# is measured is the NLB health-check floor (TCP every 5s, unhealthy
# after 2 failures).
#
# Two numbers, both from timestamps on AWS nodes (chrony / Amazon Time
# Sync): the kill instant is the killer pod's clock, attempts are the
# client pod's.
#   exposure window  last failed attempt - kill. How long a NEW connection
#                    can still land on the dead member: the NLB's floor.
#                    Recorded, not asserted against 5000 ms (#2 decision:
#                    record the gap, do not move the bound).
#   client streak    longest run of consecutive failed attempts. What a
#                    consumer that retries on a fresh connection sees.
#                    Asserted < 5000 ms (#17's max_unready bound).
# Touches only Kubernetes objects; the operator's NLB, listener and target
# group must already be ready (launch.sh, ADR-0031). nlb.sh is read-only.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"
profile three

HOLD_S="${HOLD_S:-40}"            # how long the member is held down
BASELINE_S="${BASELINE_S:-15}"    # clean traffic before the kill
TAIL_S="${TAIL_S:-60}"            # traffic after the hold (recovery)
INTERVAL_MS="${INTERVAL_MS:-200}"
BOUND_MS=5000
NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"
OUT="$ROOT/state/aws-deploy/failover"
mkdir -p "$OUT"

[ "$(condition_status QuorumHealthy)" = True ] || fail "$NAME is not healthy — run launch.sh three first"
VIP="$(status_endpoint)"
[ -n "$VIP" ] || fail "$NAME publishes no status.endpoint — run launch.sh three first"
VIP_HOST="$(url_host "$VIP")"
VIP_PORT="$(url_port "$VIP")"
# The operator picked the port (#36): it is not declared anywhere, so the
# assertions compare the published URL with what AWS holds — the listener
# tagged with this quorum — and with the operator's configured range.
SLOT="$("$NLB" slot "$NAME")"
assert "status.endpoint host is the pool NLB holding the quorum's listener ($VIP_HOST)" \
  test "$(printf '%s' "$SLOT" | awk '{print $2}')" = "$VIP_HOST"
assert "status.endpoint port $VIP_PORT lies in the operator's range $ENDPOINT_PORT_RANGE" \
  port_in_range "$VIP_PORT"
assert "status.endpoint port is the port of the listener tagged with $NAME" \
  test "$(printf '%s' "$SLOT" | awk '{print $3}')" = "$VIP_PORT"
wait_endpoint_ready 300
"$NLB" wait "$NAME" >/dev/null

# --- client pod on dp4 ------------------------------------------------------
TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
  kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [ -n "${VICTIM:-}" ]; then
    kc "$VICTIM" -n default delete pod eqo-failover-killer --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
for k in ca.crt tls.crt tls.key; do
  kc mgmt -n "$QUORUM_NAMESPACE" get secret "$NAME-client-tls" -o jsonpath="{.data.${k//./\\.}}" \
    | base64 -d > "$TMP/$k"
done
kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait >/dev/null
kc "$CLIENT_DP" create namespace "$CLIENT_NS" >/dev/null
kc "$CLIENT_DP" -n "$CLIENT_NS" create secret generic client-tls \
  --from-file="$TMP/ca.crt" --from-file="$TMP/tls.crt" --from-file="$TMP/tls.key" >/dev/null
kc "$CLIENT_DP" -n "$CLIENT_NS" create configmap prober --from-file="$(dirname "$0")/prober.sh" >/dev/null
kc "$CLIENT_DP" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: prober, namespace: $CLIENT_NS}
spec:
  terminationGracePeriodSeconds: 0
  containers:
  - name: prober
    image: $OPERAND
    command: ["/bin/sh", "-c", "sleep 3600"]
    volumeMounts:
    - {name: certs, mountPath: /certs, readOnly: true}
    - {name: prober, mountPath: /prober, readOnly: true}
  volumes:
  - {name: certs, secret: {secretName: client-tls}}
  - {name: prober, configMap: {name: prober}}
YAML
# dp4 keeps no warm node (ADR-0036): the pending prober pod makes Karpenter
# launch one, so the wait includes a node launch.
wait_for "prober pod Ready on $CLIENT_DP" "$((2 * NODE_LAUNCH_S))" \
  kc "$CLIENT_DP" -n "$CLIENT_NS" wait --for=condition=Ready pod/prober --timeout=5s

# TLS through the VIP verifies against the NLB name: the SAN is on every
# member certificate because launch.sh declared it before issuance.
assert "a PUT through the NLB verifies TLS and succeeds" \
  kc "$CLIENT_DP" -n "$CLIENT_NS" exec prober -- sh /prober/prober.sh "$VIP" 1 200

# --- pick a follower ----------------------------------------------------------
STATUS="$(etcdctl_in dp1 endpoint status --cluster -w json)"
VICTIM=""
for dp in dp3 dp2 dp1; do
  # Match etcd's reported endpoint against the member's OWN advertised
  # client URL (nodeIP:assigned NodePort), never a fixed port.
  ep="$(member_client_endpoint "$dp")"
  [ -n "$ep" ] || continue
  leader="$(echo "$STATUS" | jq -r --arg ep "$ep" \
    '.[] | select(.Endpoint == $ep) | (.Status.leader == .Status.header.member_id)')"
  if [ "$leader" = false ]; then
    VICTIM="$dp"; VICTIM_EP="$ep"
    break
  fi
done
[ -n "$VICTIM" ] || fail "no follower found in: $STATUS"
# The member's name is not its plane (ND11): read it from placement.
VICTIM_MEMBER="$(member_pod "$VICTIM")"
[ -n "$VICTIM_MEMBER" ] || fail "no member placed on $VICTIM (status.placement.current)"
VICTIM_ID="$(echo "$STATUS" | jq -r --arg ep "$VICTIM_EP" \
  '.[] | select(.Endpoint == $ep) | .Status.header.member_id')"
# Targets are member pod IPs on the container port (ADR-0031 D3), not the
# advertised NodePorts: read the address from the member's EndpointSlice.
VICTIM_POD_IP="$(member_pod_ips "$NAME" "$VICTIM" | tr ' ' '\n' | head -1 || true)"
[ -n "$VICTIM_POD_IP" ] || fail "no pod IP in $VICTIM_MEMBER's EndpointSlice"
VICTIM_PORT=2379
# The killer must run on the node the victim's pod runs on (hostPID, to
# reach etcd). A plane runs whatever nodes Karpenter launched, so the killer
# is pinned to the victim's node, never left to the scheduler.
VICTIM_NODE="$(member_pod_node "$VICTIM")"
[ -n "$VICTIM_NODE" ] || fail "no node for $VICTIM_MEMBER's pod"
log "victim: $VICTIM ($VICTIM_POD_IP:$VICTIM_PORT on node $VICTIM_NODE, member $VICTIM_ID, follower)"
assert_placement "before the failure"

# --- run: prober + target-health poller + killer --------------------------------
DUR=$(( BASELINE_S + HOLD_S + TAIL_S ))
kc "$CLIENT_DP" -n "$CLIENT_NS" exec prober -- sh /prober/prober.sh "$VIP" "$DUR" "$INTERVAL_MS" \
  > "$OUT/attempts.txt" 2>/dev/null &
PROBER_PID=$!

TG="$("$NLB" tg "$NAME")"
# The NLB lives in the dedicated VIP VPC, so every member pod IP is a
# cross-VPC target: register with AvailabilityZone=all, as the LBC does.
( end=$(( $(date +%s) + DUR )); while [ "$(date +%s)" -lt "$end" ]; do
    s="$(awsx elbv2 describe-target-health --target-group-arn "$TG" \
      --targets "Id=$VICTIM_POD_IP,Port=$VICTIM_PORT,AvailabilityZone=all" \
      --query 'TargetHealthDescriptions[0].TargetHealth.State' --output text 2>/dev/null || echo error)"
    echo "$(date +%s%3N) $s"; sleep 1
  done ) > "$OUT/target-health.txt" &
POLLER_PID=$!

sleep "$BASELINE_S"
kc "$VICTIM" -n default delete pod eqo-failover-killer --ignore-not-found --wait >/dev/null
kc "$VICTIM" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: eqo-failover-killer, namespace: default}
spec:
  nodeName: $VICTIM_NODE
  restartPolicy: Never
  hostPID: true
  terminationGracePeriodSeconds: 0
  containers:
  - name: killer
    image: $OPERAND
    securityContext: {privileged: true, runAsUser: 0}
    command:
    - /bin/sh
    - -c
    - |
      # The bracket keeps the pattern from matching this script's own
      # command line (sh -c carries the script text in argv): a bare
      # '/usr/bin/etcd --name=...' made pkill -f kill the killer itself.
      pat='[/]usr/bin/etcd --name=$VICTIM_MEMBER'
      pgrep -f "\$pat" >/dev/null || { echo "no etcd matching \$pat"; exit 1; }
      echo "KILL_AT \$(date +%s%3N)"
      end=\$(( \$(date +%s) + $HOLD_S )); n=0
      while [ "\$(date +%s)" -lt "\$end" ]; do
        if pkill -9 -f "\$pat"; then n=\$((n + 1)); fi
        sleep 0.2
      done
      echo "RELEASED_AT \$(date +%s%3N) kills=\$n"
YAML
wait_for "killer finished on $VICTIM" $(( HOLD_S + 180 )) bash -c "
  p=\"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$VICTIM -n default get pod eqo-failover-killer \
      -o jsonpath='{.status.phase}')\"; [ \"\$p\" = Succeeded ] || [ \"\$p\" = Failed ]"
kc "$VICTIM" -n default logs eqo-failover-killer > "$OUT/killer.txt"
KILLER_PHASE="$(kc "$VICTIM" -n default get pod eqo-failover-killer -o jsonpath='{.status.phase}')"
wait "$PROBER_PID" || true
wait "$POLLER_PID" || true

KILL_AT="$(awk '/^KILL_AT/ {print $2}' "$OUT/killer.txt")"
RELEASED_AT="$(awk '/^RELEASED_AT/ {print $2}' "$OUT/killer.txt")"
KILLS="$(sed -n 's/.*kills=\([0-9]*\).*/\1/p' "$OUT/killer.txt")"
assert "killer completed its hold (phase $KILLER_PHASE)" test "$KILLER_PHASE" = Succeeded
assert "killer held $VICTIM's etcd down (kills=${KILLS:-0})" test "${KILLS:-0}" -ge 1
# Without a kill instant, a release and at least one kill there is
# nothing to measure: stop here rather than let the window assertions
# pass vacuously on an empty window.
if [ -z "$KILL_AT" ] || [ -z "$RELEASED_AT" ] || [ "${KILLS:-0}" -lt 1 ]; then
  log "killer output: $(tr '\n' ' ' < "$OUT/killer.txt")"
  finish
fi

# --- analysis -----------------------------------------------------------------
read -r BASE_N BASE_FAIL MEMBERS_SEEN VICTIM_SEEN WIN_FAIL WIN_N _FIRST_FAIL LAST_FAIL STREAK TAIL_FAIL VICTIM_HOLD LAST_VICTIM \
  < <(awk -v k="$KILL_AT" -v r="$RELEASED_AT" -v vid="$VICTIM_ID" '
    { t=$1; ok=($2=="ok") }
    t < k { bn++; if (!ok) bf++; if ($5 != "-") seen[$5]=1; if ($5==vid) vs++ }
    t >= k && t < r { wn++; if ($5==vid) { vh++; lv=t } }
    t >= k && !ok { if (!ff) ff=t; lf=t; if (t < r) wf++ }
    t >= r + 30000 && !ok { tf++ }
    t >= k { if (!ok) { if (!s) s=t; e=t+$4 } else if (s) { if (e-s > m) m=e-s; s=0 } }
    END { if (s && e-s > m) m=e-s; n=0; for (x in seen) n++
          printf "%d %d %d %d %d %d %d %d %d %d %d %d\n", bn, bf, n, vs, wf, wn, ff, lf, m, tf, vh, lv }' \
    "$OUT/attempts.txt")
# Exposure: the last moment after the kill that a new connection either
# failed or was still answered by the victim (a restart between kills).
# Zero when traffic left the victim at the kill instant.
LAST_BAD=$(( LAST_FAIL > LAST_VICTIM ? LAST_FAIL : LAST_VICTIM ))
EXPOSURE=$(( LAST_BAD > 0 ? LAST_BAD - KILL_AT : 0 ))
UNHEALTHY_AT="$(awk -v k="$KILL_AT" '$1 >= k && $2 != "healthy" {print $1; exit}' "$OUT/target-health.txt")"
UNHEALTHY_AFTER=$(( ${UNHEALTHY_AT:-0} > 0 ? UNHEALTHY_AT - KILL_AT : -1 ))

log "baseline: $BASE_N attempts, $BASE_FAIL failed, $MEMBERS_SEEN distinct members served (victim $VICTIM_SEEN times)"
log "hold: $WIN_N attempts, $WIN_FAIL failed, $VICTIM_HOLD served by the victim"
log "exposure window (for ADR-0029/0031, recorded not gated): +${EXPOSURE}ms"
log "NLB marked $VICTIM_POD_IP:$VICTIM_PORT not-healthy +${UNHEALTHY_AFTER}ms (host poll, 1s resolution)"
log "longest consecutive-failure streak: ${STREAK}ms (bound ${BOUND_MS}ms)"

assert "baseline: no failed attempt before the kill (got $BASE_FAIL of $BASE_N)" test "$BASE_FAIL" -eq 0
assert "baseline: the NLB spread fresh connections over all 3 members across VPCs (got $MEMBERS_SEEN)" \
  test "$MEMBERS_SEEN" -eq 3
# The kill is proven from the consumer's side: the victim answered before
# it and the measurement covers the hold. Failures are NOT required — a
# fresh connection to a dead member may never surface as one.
assert "the victim served traffic before the kill (got $VICTIM_SEEN)" test "$VICTIM_SEEN" -ge 1
assert "the hold was sampled (got $WIN_N attempts)" test "$WIN_N" -ge $(( HOLD_S * 1000 / INTERVAL_MS / 2 ))
assert "new connections left the dead member before the hold ended (exposure +${EXPOSURE}ms < ${HOLD_S}s)" \
  test "$EXPOSURE" -lt $(( HOLD_S * 1000 ))
assert "the NLB marked the victim target not-healthy (+${UNHEALTHY_AFTER}ms)" test "$UNHEALTHY_AFTER" -ge 0
assert "a retrying client never saw a failure streak >= ${BOUND_MS}ms (got ${STREAK}ms)" \
  test "$STREAK" -lt "$BOUND_MS"
assert "no failed attempts once recovered (from release+30s, got $TAIL_FAIL)" test "$TAIL_FAIL" -eq 0

# --- recovery -------------------------------------------------------------------
wait_for "$NAME QuorumHealthy again" 300 bash -c "
  [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
wait_endpoint_ready 300
"$NLB" wait "$NAME" >/dev/null
MEMBERS_JSON="$(etcdctl_in dp1 member list -w json)"
assert "$VICTIM's member is a voter again (3 voters, no learners)" bash -c "
  echo '$MEMBERS_JSON' | jq -e '(.members | length) == 3 and ([.members[] | select(.isLearner == true)] | length) == 0'"
# The restarted member must be back on the same node and address and in its
# own zone: assigned zone, advertised node and pod in it, still distinct from
# the survivors', and still advertising its pod's node IP with the SAN check on.
assert_placement "after $VICTIM's member restarted"
# status columns: id, port, zone, state, reason — state is the fourth.
assert "every NLB target healthy again" bash -c "! '$NLB' status '$NAME' | awk '{print \$4}' | grep -qv '^healthy\$'"

{
  echo "## NLB failover ($NAME, victim $VICTIM follower, hold ${HOLD_S}s, ${INTERVAL_MS}ms fresh-connection PUTs from $CLIENT_DP)"
  echo "- VIP: $VIP (status.endpoint; listener on the operator-owned fleet NLB in the dedicated VIP VPC)"
  echo "- exposure window (kill -> last failed new connection): ${EXPOSURE}ms"
  echo "- NLB target not-healthy after: ${UNHEALTHY_AFTER}ms (1s host poll)"
  echo "- during hold: $WIN_FAIL of $WIN_N attempts failed, $VICTIM_HOLD answered by the victim"
  echo "- longest consecutive-failure streak: ${STREAK}ms (bound ${BOUND_MS}ms)"
  echo "- baseline: $BASE_N attempts, $BASE_FAIL failed, $MEMBERS_SEEN members served"
} | tee "$OUT/summary.md"
finish

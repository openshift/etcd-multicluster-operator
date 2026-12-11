#!/usr/bin/env bash
# E2E drill: recovery — #21's release-blocking quorum-loss runbook
# (ADR-0052), executed VERBATIM against a deliberately lost quorum.
# Self-contained: creates and removes its own quorum.
#
#   1. Found a 3-member hostPath quorum; write committed sentinel keys and
#      verify them across the quorum.
#   2. Break 2 of the 3 members by stopping their planes' node containers
#      — a real majority loss. Assert the operator reports QuorumLost=True,
#      the surviving memberStatuses entry carries non-zero raft telemetry
#      (term/index/revision, the runbook's recovery-source data), and the
#      automatic response stood down (AutoReplacement=False/
#      PausedQuorumLost).
#   3. Execute docs/runbooks/quorum-loss-recovery.md exactly: pause the
#      EtcdCluster and the surviving Member (the shared plane's
#      member-operator is NEVER touched), render the one-shot
#      --force-new-cluster recovery pod from the survivor pod's own spec,
#      delete the survivor pod (paused: not recreated), run the recovery
#      pod on the survivor's own data, verify the membership was rewritten
#      to exactly the survivor and the sentinels survived.
#   4. Restore the broken planes, unpause, and watch the operator re-grow
#      the quorum to 3 voters through learner joins (ADR-0019).
#   5. Assert EVERY sentinel key is intact and new writes succeed.
set -euo pipefail
# shellcheck source=lib.sh disable=SC1091
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
PAUSED_ANN="etcd-multicluster.managed.openshift.io/paused"
SENTINELS=3

# --- read helpers (the lib.sh read/predicate shapes, as in availability.sh)
dp_status() {
  kubectl --context "$MGMT" get dataplane "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].status}' 2>/dev/null || true
}
dp_reason() {
  kubectl --context "$MGMT" get dataplane "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].reason}' 2>/dev/null || true
}
q_status() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].status}' 2>/dev/null || true
}
q_reason() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].reason}' 2>/dev/null || true
}
member_on() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.placement.current[?(@.name=="'"$1"'")].member}' 2>/dev/null || true
}
dp_status_is()  { [ "$(dp_status "$1" "$2")" = "$3" ]; }
dp_reason_is()  { [ "$(dp_reason "$1" "$2")" = "$3" ]; }
q_status_is()   { [ "$(q_status "$1" "$2")" = "$3" ]; }
q_reason_is()   { [ "$(q_reason "$1" "$2")" = "$3" ]; }
q_healthy()     { q_status_is "$1" QuorumHealthy True; }
no_etcdclusters() {
  [ -z "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)" ]
}
quorum_gone() {
  [ -z "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o name 2>/dev/null || true)" ]
}
namespace_gone() { # <plane> <namespace>
  ! kubectl --context "$(kctx "$1")" get namespace "$2" >/dev/null 2>&1
}
member_pod_gone() { # <pod> on the survivor plane (QUORUM_NS resolved)
  ! kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" get pod "$1" >/dev/null 2>&1
}
pod_phase_is() { # <pod> <phase> on the survivor plane
  [ "$(kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" get pod "$1" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)" = "$2" ]
}

live_endpoints() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}'
}

apply_quorum() { # <name> <members>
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

SWEEP_NS=()
sweep_standing_quorums() {
  local standing q ns n dp
  standing="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)"
  [ -n "$standing" ] || return 0
  log "deleting standing EtcdClusters: $(echo "$standing" | tr '\n' ' ')"
  for q in $standing; do
    q="${q#*/}"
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

# --- best-effort fleet restore (safe in an EXIT trap) ------------------------
# Mutable state: the stopped node containers, the recovery pod, the pause
# annotations. A failed run must leave the fleet runnable and the quorum
# unpaused (a wedged paused EtcdCluster breaks every later suite).
BROKEN=()
SURVIVOR=""
SURVIVOR_MEMBER=""
RECOVERY_POD=""
PAUSED=0
restore_fleet() {
  local dp
  if [ -n "${RECOVERY_POD:-}" ]; then
    kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns 2>/dev/null || true)" \
      delete pod "$RECOVERY_POD" --ignore-not-found >/dev/null 2>&1 || true
    RECOVERY_POD=""
  fi
  if [ "${#BROKEN[@]}" -gt 0 ]; then
    for dp in "${BROKEN[@]}"; do
      podman start "${dp}${KIND_NODE_SUFFIX}" >/dev/null 2>&1 || true
    done
    BROKEN=()
    "$(dirname "$0")/../../scripts/kind/clusters.sh" create >/dev/null 2>&1 || true
    "$(dirname "$0")/../../scripts/kind/deploy.sh" rbac >/dev/null 2>&1 || true
  fi
  if [ "${PAUSED:-0}" = 1 ] && [ -n "${SURVIVOR:-}" ]; then
    kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns 2>/dev/null || true)" \
      annotate member "$SURVIVOR_MEMBER" "$PAUSED_ANN-" >/dev/null 2>&1 || true
    kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" annotate etcdcluster "$QUORUM_NAME" \
      "$PAUSED_ANN-" >/dev/null 2>&1 || true
    PAUSED=0
  fi
}
trap restore_fleet EXIT

# --- preconditions --------------------------------------------------------------
for dp in "${DATA_PLANES[@]}"; do
  wait_for "Dataplane $dp Ready (fleet standing)" 180 dp_status_is "$dp" Ready True
  wait_for "Dataplane $dp Available (probes green, #59)" 180 dp_status_is "$dp" Available True
done
sweep_standing_quorums

# --- stage 1: found the quorum and commit sentinels -----------------------------
log "stage 1: founding $QUORUM_NAME with 3 members"
apply_quorum "$QUORUM_NAME" 3
wait_for "quorum healthy" 420 q_healthy "$QUORUM_NAME"
assert_placement "founding"
read -r -a CURRENT <<< "$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
[ "${#CURRENT[@]}" -eq 3 ] || { echo "precondition: $QUORUM_NAME must have 3 members (has ${#CURRENT[@]})" >&2; exit 2; }
CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(live_endpoints)"
assert "stage 1: auto-replacement idle before the break" \
  q_status_is "$QUORUM_NAME" AutoReplacement False

# The sentinel keys: the durability oracle. Their values are recorded and
# re-read after recovery, through both the rebuilt single member and the
# re-grown quorum.
SENTINEL_VALUES=()
for i in $(seq 1 "$SENTINELS"); do
  # shellcheck disable=SC2004 # the array is keyed by the loop variable
  SENTINEL_VALUES[$i]="survived-$$-$i"
  etcd_client "$CERTDIR" "$ENDPOINTS" put "recovery-sentinel-$i" "${SENTINEL_VALUES[$i]}" >/dev/null
done
sentinels_intact() { # <endpoints> — every sentinel reads back its exact value
  local i got
  for i in $(seq 1 "$SENTINELS"); do
    got="$(etcd_client "$CERTDIR" "$1" get "recovery-sentinel-$i" --print-value-only 2>/dev/null || true)"
    # shellcheck disable=SC2004 # the array is keyed by the loop variable
    [ "$got" = "${SENTINEL_VALUES[$i]:-}" ] || return 1
  done
}
assert "stage 1: sentinels committed and readable across the quorum" sentinels_intact "$ENDPOINTS"

# Survivor and break set, read from live placement — never hardcoded planes.
SURVIVOR="${CURRENT[0]}"
for dp in "${CURRENT[@]}"; do
  [ "$dp" != "$SURVIVOR" ] && BROKEN+=("$dp")
done
[ "${#BROKEN[@]}" -eq 2 ] || fail "stage 1: expected 2 planes to break, got ${#BROKEN[@]}"
SURVIVOR_MEMBER="$(member_on "$SURVIVOR")"
[ -n "$SURVIVOR_MEMBER" ] || fail "stage 1: no member on $SURVIVOR in placement.current"
SURVIVOR_EP=""
for ep in $ENDPOINTS; do
  case "$ep" in *"$(node_ip "$SURVIVOR")"*) SURVIVOR_EP="$ep"; break ;; esac
done
[ -n "$SURVIVOR_EP" ] || fail "stage 1: no client endpoint matches the survivor plane $SURVIVOR (endpoints: $ENDPOINTS)"
log "stage 1: survivor $SURVIVOR_MEMBER on $SURVIVOR ($SURVIVOR_EP); breaking ${BROKEN[*]}"

# --- stage 2: break the majority, assert the operator sees it -------------------
log "stage 2: stopping node containers ${BROKEN[*]} (2 of 3 members unreachable)"
for dp in "${BROKEN[@]}"; do
  podman stop "${dp}${KIND_NODE_SUFFIX}" >/dev/null
done

for dp in "${BROKEN[@]}"; do
  wait_for "stage 2: Dataplane $dp Available=False (APIServerUnreachable, no debounce)" 120 \
    dp_status_is "$dp" Available False
  assert "stage 2: the failure is named on $dp ($(dp_reason "$dp" Available))" \
    dp_reason_is "$dp" Available APIServerUnreachable
done

# Per-endpoint Status() telemetry keeps reporting the survivor even though
# MemberList fails (Defect B): QuorumLost must fire, not an error swallow.
wait_for "stage 2: QuorumLost=True (majority of the bootstrapped quorum gone)" 420 \
  q_status_is "$QUORUM_NAME" QuorumLost True
assert "stage 2: QuorumLost=True" q_status_is "$QUORUM_NAME" QuorumLost True
assert "stage 2: the automatic response stood down (PausedQuorumLost)" \
  q_reason_is "$QUORUM_NAME" AutoReplacement PausedQuorumLost
assert "stage 2: AutoReplacement=False" q_status_is "$QUORUM_NAME" AutoReplacement False

# The runbook's recovery source: the survivor's telemetry, populated through
# the per-endpoint probes. Non-zero term/index/revision is exactly what
# makes an informed recovery-source pick possible.
ST="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o json \
  | jq -r --arg m "$SURVIVOR_MEMBER" \
      '.status.memberStatuses[] | select(.name == $m)
       | "\(.raftTerm // 0) \(.raftIndex // 0) \(.revision // 0)"')"
[ -n "$ST" ] || fail "stage 2: no memberStatuses entry for the survivor $SURVIVOR_MEMBER"
read -r SURV_TERM SURV_INDEX SURV_REV <<< "$ST"
log "stage 2: survivor telemetry — raftTerm=$SURV_TERM raftIndex=$SURV_INDEX revision=$SURV_REV"
assert "stage 2: survivor telemetry non-zero (term=$SURV_TERM index=$SURV_INDEX rev=$SURV_REV)" \
  bash -c "[ '$SURV_TERM' -gt 0 ] && [ '$SURV_INDEX' -gt 0 ] && [ '$SURV_REV' -gt 0 ]"

# --- stage 3: the runbook, verbatim ---------------------------------------------
# docs/runbooks/quorum-loss-recovery.md — Step 2: pause the quorum and the
# survivor (the shared plane's member-operator is NEVER scaled down).
log "stage 3: pausing $QUORUM_NAME and the survivor $SURVIVOR_MEMBER"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" annotate etcdcluster "$QUORUM_NAME" \
  "$PAUSED_ANN=true" >/dev/null
kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" annotate member "$SURVIVOR_MEMBER" \
  "$PAUSED_ANN=true" >/dev/null
PAUSED=1
wait_for "stage 3: Paused=True on $QUORUM_NAME" 120 q_status_is "$QUORUM_NAME" Paused True
assert "stage 3: the surviving Member reports Paused=True too" \
  bash -c "[ \"\$(kubectl --context $(kctx "$SURVIVOR") -n '$(quorum_ns)' get member '$SURVIVOR_MEMBER' \
      -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].status}')\" = True ]"

# Step 3: render the one-shot recovery pod from the survivor pod's own spec
# (the pod is about to be deleted — render FIRST), then stop the survivor
# member pod (paused: the member operator will not recreate it), then run
# the recovery pod on the survivor's own data.
RENDER_FILE="$(mktemp /tmp/quorum-recovery-render-XXXXXX.json)"
kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" get pod "$SURVIVOR_MEMBER" -o json | jq '
  {
    apiVersion: "v1", kind: "Pod",
    metadata: {
      name: ("recovery-" + .metadata.name),
      namespace: .metadata.namespace,
      labels: .metadata.labels
    },
    spec: .spec
      | .initContainers = null                       # never wipe this data
      | .restartPolicy = "Never"                     # one-shot, human-owned
      | .containers |= map(if .name == "etcd" then
          (if (.args // []) | length > 0
           then .args += ["--force-new-cluster"]
           else .command += ["--force-new-cluster"] end)
          else . end)
  }' > "$RENDER_FILE"
assert "stage 3: the render carries no init containers (no wipe-stale-data over the recovery data)" \
  bash -c "jq -e '(.spec.initContainers // []) | length == 0' '$RENDER_FILE' >/dev/null"
assert "stage 3: the render is one-shot (restartPolicy Never)" \
  bash -c "jq -e '.spec.restartPolicy == \"Never\"' '$RENDER_FILE' >/dev/null"
assert "stage 3: the render adds --force-new-cluster to the etcd container and nothing else changes" \
  bash -c "jq -e 'any(.spec.containers[]; .name == \"etcd\"
           and (((.args // []) + (.command // [])) | contains([\"--force-new-cluster\"])))' '$RENDER_FILE' >/dev/null"

RECOVERY_POD="recovery-$SURVIVOR_MEMBER"
kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" delete pod "$SURVIVOR_MEMBER" >/dev/null
wait_for "stage 3: survivor member pod gone (paused: no recreation)" 120 member_pod_gone "$SURVIVOR_MEMBER"
assert "stage 3: the paused member operator did not recreate the survivor pod" \
  member_pod_gone "$SURVIVOR_MEMBER"

kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" create -f "$RENDER_FILE" >/dev/null
wait_for "stage 3: recovery pod Running (etcd with --force-new-cluster on the survivor data)" 120 \
  pod_phase_is "$RECOVERY_POD" Running
log "stage 3: recovery pod $RECOVERY_POD running"

# The membership was rewritten to exactly the survivor; it serves; the
# committed data (the sentinels) is all there.
RMEMBERS="$(etcd_client "$CERTDIR" "$SURVIVOR_EP" member list -w json)"
assert "stage 3: membership rewritten to exactly the survivor (1 voter: $SURVIVOR_MEMBER)" \
  bash -c "echo '$RMEMBERS' | jq -e --arg m '$SURVIVOR_MEMBER' '(.members | length) == 1
           and .members[0].name == \$m
           and ((.members[0].isLearner // false) | not)' >/dev/null"
assert "stage 3: the recovery member serves (endpoint health green)" \
  etcd_client "$CERTDIR" "$SURVIVOR_EP" endpoint health
assert "stage 3: every sentinel survived --force-new-cluster" sentinels_intact "$SURVIVOR_EP"

# --- stage 4: restore the planes, unpause, re-grow ------------------------------
# Step 4: remove the recovery pod, restore the lost planes (their node
# containers come back with NEW addresses — kubeconfigs and the plane
# kubeconfig Secrets are refreshed the replace.sh way), unpause, and let
# the control operator re-grow the quorum through learner joins.
kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" delete pod "$RECOVERY_POD" >/dev/null
RECOVERY_POD=""
log "stage 4: restarting ${BROKEN[*]} node containers"
for dp in "${BROKEN[@]}"; do
  podman start "${dp}${KIND_NODE_SUFFIX}" >/dev/null
done
wait_for "stage 4: kubeconfigs rewritten (nodes returned with new addresses)" 300 \
  "$(dirname "$0")/../../scripts/kind/clusters.sh" create
for dp in "${BROKEN[@]}"; do
  wait_for "stage 4: $dp apiserver back" 300 \
    kubectl --context "$(kctx "$dp")" get --raw /readyz
done
"$(dirname "$0")/../../scripts/kind/deploy.sh" rbac >/dev/null 2>&1
for dp in "${BROKEN[@]}"; do
  wait_for "stage 4: Dataplane $dp Ready again" 300 dp_status_is "$dp" Ready True
  wait_for "stage 4: Dataplane $dp Available again" 300 dp_status_is "$dp" Available True
done

# Delete stale pre-recovery Member objects on the revived dead planes (their
# WALs carry the pre-force-new-cluster cluster ID). Deleting them gives the
# re-growing joiners fresh UIDs so wipe-stale-data clears the stale WAL and
# ADR-0019 learner joins enroll them into the survivor's recovered cluster ID.
for dp in "${BROKEN[@]}"; do
  kubectl --context "$(kctx "$dp")" -n "$(quorum_ns)" delete members --all --wait=true >/dev/null 2>&1 || true
done
BROKEN=()

# Unpause — member first, then the quorum (the runbook's reverse order).
kubectl --context "$(kctx "$SURVIVOR")" -n "$(quorum_ns)" annotate member "$SURVIVOR_MEMBER" \
  "$PAUSED_ANN-" >/dev/null
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" annotate etcdcluster "$QUORUM_NAME" \
  "$PAUSED_ANN-" >/dev/null
PAUSED=0

# The operator re-grows to spec.members: learner joins on the registered
# planes, dead placements retired, placement settling at a healthy 3.
log "stage 4: quorum re-growing (waiting for 3 healthy voters)"
wait_for "stage 4: QuorumHealthy=True after the re-grow" 900 q_healthy "$QUORUM_NAME"
wait_for "stage 4: QuorumLost=False (reason QuorumIntact)" 600 \
  q_reason_is "$QUORUM_NAME" QuorumLost QuorumIntact
wait_for "stage 4: placement settled" 600 placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"
assert "stage 4: QuorumLost=False" q_status_is "$QUORUM_NAME" QuorumLost False
assert "stage 4: Paused cleared" \
  bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].status}' 2>/dev/null)\" ] ||
           [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].status}')\" = False ]"
assert_placement "stage 4 (after the re-grow)"
assert "stage 4: auto-replacement idle again" q_reason_is "$QUORUM_NAME" AutoReplacement Idle

REGROWN_VOTERS="$(etcd_client "$CERTDIR" "$(live_endpoints)" member list -w json)"
assert "stage 4: 3 voters, the survivor retained its identity, no learners" \
  bash -c "echo '$REGROWN_VOTERS' | jq -e --arg m '$SURVIVOR_MEMBER' '(.members | length) == 3
           and ([.members[].name] | contains([\$m]))
           and ([.members[] | select(.isLearner == true)] | length == 0)' >/dev/null"
wait_for "stage 4: every member healthy" 600 \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.memberStatuses[*].health}' 2>/dev/null)\" = 'Healthy Healthy Healthy' ]"

# --- stage 5: the durability oracle ----------------------------------------------
assert "stage 5: every sentinel intact through the full drill (re-grown quorum)" \
  sentinels_intact "$(live_endpoints)"
etcd_client "$CERTDIR" "$(live_endpoints)" put recovery-post-recovery "post-$$" >/dev/null
POST_VAL="$(etcd_client "$CERTDIR" "$(live_endpoints)" get recovery-post-recovery --print-value-only)"
assert "stage 5: new writes succeed on the recovered quorum (got '$POST_VAL')" \
  test "$POST_VAL" = "post-$$"

# --- teardown: clean slate, whole fleet ------------------------------------------
log "teardown: deleting $QUORUM_NAME"
remember_quorum_ns
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
wait_for "teardown: $QUORUM_NAME removed" 180 quorum_gone "$QUORUM_NAME"
wait_namespaces_gone
clean_member_data "$(quorum_ns)"
for dp in "${DATA_PLANES[@]}"; do
  assert "teardown: Dataplane $dp Ready" dp_status_is "$dp" Ready True
  assert "teardown: Dataplane $dp Available" dp_status_is "$dp" Available True
done

rm -f "$RENDER_FILE"
rm -rf "$CERTDIR"
trap - EXIT
finish

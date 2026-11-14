#!/usr/bin/env bash
# E2E suite: update — roll cluster1 up the origin-etcd ladder under the
# one version model (#42, ADR-0038), exercising BOTH update mechanics on
# real images, under one continuous writer:
#
#   A1  4.20@quay    -> 4.20@respin   delivered 4.20.0  -> 4.20.19  in place
#   A2  4.20@respin  -> 4.20@quay     delivered 4.20.19 -> 4.20.20  in place
#   A3  4.20@quay    -> 4.22@quay     delivered 4.20.20 -> 4.22.0   replace
#       (delivered minor AND etcd 3.5.26 -> 3.6.5: the real WAL line)
#   A4  4.22@quay    -> 4.22@respin   delivered 4.22.0  -> 4.22.19  in place
#   A5  4.22@respin  -> 5.0@quay      delivered 4.22.19 -> 5.0.0    replace
#   A6  5.0@quay     -> 5.1@quay      delivered 5.0.0   -> 5.1.0    replace
#       (delivered minor, operand unchanged: 5.0 and 5.1 both run 3.6.16)
#
# The patch-level rungs are SYNTHETIC (ADR-0038 ND7): no same-minor image
# pair exists upstream, so A1/A2/A4 move between the quay reference and
# the respin reference of the SAME digest — a new reference, never new
# content. In-place acts assert member IDs unchanged, the same planes,
# successor Member UIDs on the same claims, InPlaceRolling in flight and
# no snapshot transfer in the member logs; replacement acts assert
# member IDs changed, spec.dataplanes rotated one-for-one per swap, and
# MemberPromoted before MemberRemoved (the replace.sh technique).
#
#   S1  before A3: a blocker quorum holds the spare, the A3 write is
#       refused (Updating=False/SpareDataplaneRequired, nothing moved),
#       and deleting the blocker lets the same write proceed.
#   R1  conservative-wins witness on a second 1-member quorum at 4.20:
#       delivered patch-only + etcd 3.5 -> 3.6 crossing => REPLACE, proven
#       by a changed member ID and a non-in-place Updating reason.
#       NB: the witness quorum is created on a plane SHARED with
#       cluster1, not on the spare — a quorum ON the spare would leave no
#       plane unreferenced for its own replacement swap (spare selection
#       drops planes referenced by ANY quorum), and the witness would
#       refuse instead of replace.
#
# Plus the admission matrix (delivered backwards, pre-release shape,
# declaration-ahead-of-delivery, etcdVersion clear/re-set rules) and a
# verify-equivalent tail. Self-contained: re-creates cluster1 at the
# ladder's bottom rung (4.20 / etcd 3.5.26) and leaves it healthy at the
# top rung (5.1 / 3.6.16) for destroy.sh, which the chain runs next.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
MEMBER_COUNT=3
# Scratch quorums and their VIP listener indexes (cluster1 keeps 0).
BLOCKER="update-blocker"
BLOCKER_PORT_INDEX=2
R1="update-r1"
R1_PORT_INDEX=1
# Synthetic patch declarations (ADR-0038 ND7): each patch-level act
# declares the next patch number; the image content never changes.
PATCH_V0_A="$ETCD_DELIVERED_PATCH" # 4.20.19 — onto the 4.20 respin (A1)
PATCH_V0_B="4.20.20"               # back onto the quay reference (A2)
PATCH_V1_A="4.22.19"               # onto the 4.22 respin (A4)
PATCH_R1="4.20.21"                 # the R1 witness's conservative-wins write

# rejected <description> <expected-message-substring> <command...> — PASS
# iff the command fails AND its output names the substring: an admission
# denial is proven by both the failure and the webhook's message (the
# admission.sh helper, verbatim).
rejected() {
  local desc="$1" want="$2"; shift 2
  local out=""
  if out="$("$@" 2>&1)"; then
    printf 'FAIL  %s (unexpectedly accepted)\n' "$desc"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  elif printf '%s' "$out" | grep -q "$want"; then
    printf 'PASS  %s\n' "$desc"
  else
    printf 'FAIL  %s (denied without naming %q)\n' "$desc" "$want"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}

# --- read helpers (values captured first, then compared: no quoting games) --
q_field() { # <quorum> <jsonpath>
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath="$2"
}
applied_image()  { q_field "$QUORUM_NAME" '{.status.appliedImage}'; }
applied_version() { q_field "$QUORUM_NAME" '{.status.appliedVersion}'; }
current_endpoints() { q_field "$QUORUM_NAME" '{.status.endpoints[*]}'; }
status_planes() { q_field "$QUORUM_NAME" '{.status.memberStatuses[*].dataPlane}' | tr ' ' '\n' | sort | paste -sd, -; }
spec_planes()   { q_field "$QUORUM_NAME" '{.spec.dataplanes[*].name}' | tr ' ' '\n' | sort | paste -sd, -; }

voters_json() { etcd_client "$CERTDIR" "$(current_endpoints)" member list -w json; }
member_ids()  { voters_json | jq -r '.members[].id' | sort | tr '\n' ','; }

# cert_dir_for <quorum> — client cert material for any harness quorum
# (the lib's client_cert_dir is fixed to cluster1).
cert_dir_for() {
  local dir; dir="$(mktemp -d /tmp/quorum-client-XXXXXX)"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "$1-client-tls" -o jsonpath='{.data.ca\.crt}'  | base64 -d > "$dir/ca.crt"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "$1-client-tls" -o jsonpath='{.data.tls\.crt}'  | base64 -d > "$dir/tls.crt"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "$1-client-tls" -o jsonpath='{.data.tls\.key}'  | base64 -d > "$dir/tls.key"
  echo "$dir"
}

# member_snapshot — one "<name> <uid> <claims>" line per member, sorted.
# The uid witnesses the in-place successor (a NEW Member object); the
# claims witness the retention contract (a PVC-backed successor adopts
# its predecessor's claim — on the kind hostPath default the column is
# "-" and the check reduces to the uid).
member_snapshot() {
  local plane member uid claims
  while read -r plane member; do
    [ -n "$member" ] || continue
    uid="$(kubectl --context "$(kctx "$plane")" -n "$QUORUM_NAME" get member "$member" -o jsonpath='{.metadata.uid}')"
    claims="$(kubectl --context "$(kctx "$plane")" -n "$QUORUM_NAME" get pvc -o name 2>/dev/null | grep -F "/$member-" | sort | paste -sd, - || true)"
    printf '%s %s %s\n' "$member" "$uid" "${claims:--}"
  done < <(members_of "$QUORUM_NAMESPACE" "$QUORUM_NAME") | sort
}

# uid_succession <before-snapshot> <after-snapshot> — same member names,
# every uid different.
uid_succession() {
  local before="$1" after="$2" name buid auid
  [ "$(member_names_of "$before")" = "$(member_names_of "$after")" ] || return 1
  while read -r name buid _; do
    auid="$(awk -v n="$name" '$1 == n {print $2}' <<< "$after")"
    [ -n "$auid" ] && [ "$auid" != "$buid" ] || return 1
  done < <(printf '%s\n' "$before")
}
# claims_survived <before-snapshot> <after-snapshot> — same claim set per member.
claims_survived() {
  local before="$1" after="$2" name bclaims aclaims
  while read -r name _ bclaims; do
    aclaims="$(awk -v n="$name" '$1 == n {print $3}' <<< "$after")"
    [ "$aclaims" = "$bclaims" ] || return 1
  done < <(printf '%s\n' "$before")
}
member_names_of() { awk '{print $1}' <<< "$1"; }

# --- watchers ---------------------------------------------------------------

# start_reason_poller <quorum> — sample the Updating condition's
# status/reason every second; the in-flight reason (InPlaceRolling vs a
# replacement reason) is the mechanic witness, and it is only visible
# while the roll runs.
start_reason_poller() {
  REASONS_LOG="$(mktemp /tmp/quorum-update-reasons-XXXXXX)"
  : > "$REASONS_LOG"
  ( while :; do
      printf '%s\n' "$(q_field "$1" '{.status.conditions[?(@.type=="Updating")].status}/{.status.conditions[?(@.type=="Updating")].reason}')" >> "$REASONS_LOG"
      sleep 1
    done ) &
  REASON_PID=$!
}
stop_reason_poller() {
  kill "$REASON_PID" 2>/dev/null || true
  wait "$REASON_PID" 2>/dev/null || true
  REASON_PID=""
}

# start_plane_watcher — sample spec.dataplanes every 2s; a replacement
# act must rotate it by exactly one entry per swap, and the intermediate
# sets (each ~a join long) are only visible while it runs.
start_plane_watcher() {
  PLANES_LOG="$(mktemp /tmp/quorum-update-planes-XXXXXX)"
  : > "$PLANES_LOG"
  ( while :; do
      printf '%s\n' "$(spec_planes_raw)" >> "$PLANES_LOG"
      sleep 2
    done ) &
  PLANE_PID=$!
}
stop_plane_watcher() {
  kill "$PLANE_PID" 2>/dev/null || true
  wait "$PLANE_PID" 2>/dev/null || true
  PLANE_PID=""
}
spec_planes_raw() { q_field "$QUORUM_NAME" '{.spec.dataplanes[*].name}'; }
# watched_states — the distinct consecutive plane sets the watcher saw.
watched_states() { awk 'NF { if (n++ == 0 || $0 != prev) print; prev = $0 }' "$PLANES_LOG"; }
# swap_is_one_for_one <set-a> <set-b> — exactly one entry swapped.
swap_is_one_for_one() {
  local diff
  diff="$(printf '%s\n%s\n' $1 $2 | sort | uniq -u)"
  [ "$(printf '%s\n' $diff | grep -c . || true)" -eq 2 ]
}
# transitions_ok <states> — at least MEMBER_COUNT swaps, every one of
# them one-for-one (the ADR-0021 webhook admits exactly this shape).
transitions_ok() {
  local prev cur n=0
  [ "$(printf '%s\n' "$1" | grep -c . || true)" -ge $((MEMBER_COUNT + 1)) ] || return 1
  while read -r cur; do
    if [ -n "$prev" ]; then
      swap_is_one_for_one "$prev" "$cur" || return 1
      n=$((n + 1))
    fi
    prev="$cur"
  done < <(printf '%s\n' "$1")
  [ "$n" -ge "$MEMBER_COUNT" ]
}

# --- operator-log witnesses (the replace.sh technique) ----------------------

oplog_since() { # <since> — the control operator's log since <since>
  kubectl --context "$MGMT" -n etcd-multicluster-operator \
    logs deployment/etcd-multicluster-operator-controller-manager --since-time="$1" 2>/dev/null || true
}
first_line() { # <text> <pattern> — line number of the first match
  printf '%s\n' "$1" | grep -nF "$2" | head -1 | cut -d: -f1 || true
}
count_matches() { # <text> <pattern>
  printf '%s\n' "$1" | grep -cF "$2" || true
}

# assert_no_snapshot_apply <label> <since> — an in-place restart replays
# the member's OWN WAL; a member that joined as a learner received a
# snapshot from a peer. #42's plan names this check "no SnapshotApply on
# the member logs"; no such marker exists in the operand, so the grep
# covers etcd's own snapshot-receive phrasings (a negative witness: it
# can only fail the act, never flakily pass it).
assert_no_snapshot_apply() {
  local plane member hits
  while read -r plane member; do
    [ -n "$member" ] || continue
    hits="$(kubectl --context "$(kctx "$plane")" -n "$QUORUM_NAME" logs "$member" -c etcd --since-time="$2" 2>/dev/null \
      | grep -ciE 'fetching snapshot|recovering from snapshot|snapshot received' || true)"
    assert "[$1] member $member replayed its own WAL (no snapshot apply in its log)" test "$hits" = 0
  done < <(members_of "$QUORUM_NAMESPACE" "$QUORUM_NAME")
}

# assert_all_report <label> <expected-etcd-version> — live truth from
# etcdctl, not the operator's status.
assert_all_report() {
  local versions ok
  versions="$(etcd_client "$CERTDIR" "$(current_endpoints)" endpoint status --cluster -w json)"
  ok="$(printf '%s' "$versions" | jq -r --arg v "$2" '[.[] | .Status.version] | all(. == $v)')"
  assert "[$1] every member reports etcd $2 ($(printf '%s' "$versions" | jq -c '[.[] | .Status.version]'))" \
    test "$ok" = "true"
}

# --- the update writes ------------------------------------------------------

declare_update() { # <image> <delivered> [etcd-version]
  local patch="{\"spec\":{\"image\":\"$1\",\"deliveredVersion\":\"$2\""
  if [ $# -ge 3 ]; then patch="$patch,\"etcdVersion\":\"$3\""; fi
  patch="$patch}}"
  log "declaring image ${1##*@} / delivered $2${3:+ / etcd $3}"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" \
    --type merge -p "$patch" >/dev/null
}
wait_applied() { # <image> <delivered> <timeout>
  wait_for "appliedImage=${1##*@} and appliedVersion=$2" "$3" bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.appliedImage}')\" = '$1' ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.appliedVersion}')\" = '$2' ]"
}
wait_healthy() { # <timeout>
  wait_for "QuorumHealthy=True" "$1" bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
}

# --- act bodies -------------------------------------------------------------

act_in_place() { # <label> <image> <delivered> <expected-etcd> [etcd-to-declare]
  local label="$1" image="$2" delivered="$3" expected="$4"
  log "act $label: IN-PLACE move to ${image##*@} (delivered $delivered)"
  local since before_ids before_snap before_planes before_spec
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  before_ids="$(member_ids)"
  before_snap="$(member_snapshot)"
  before_planes="$(status_planes)"
  before_spec="$(spec_planes)"
  start_reason_poller "$QUORUM_NAME"
  if [ $# -ge 5 ]; then declare_update "$image" "$delivered" "$5"; else declare_update "$image" "$delivered"; fi
  wait_applied "$image" "$delivered" 600
  wait_healthy 180
  stop_reason_poller

  assert "[$label] member IDs unchanged (restart, not replacement)" \
    test "$before_ids" = "$(member_ids)"
  assert "[$label] member planes unchanged" test "$before_planes" = "$(status_planes)"
  assert "[$label] spec.dataplanes untouched by the in-place roll" \
    test "$before_spec" = "$(spec_planes)"
  assert "[$label] every Member was replaced by a successor (new UID, same names)" \
    uid_succession "$before_snap" "$(member_snapshot)"
  assert "[$label] every member kept its data claim (retention contract)" \
    claims_survived "$before_snap" "$(member_snapshot)"
  assert "[$label] appliedImage advanced to ${image##*@}" test "$(applied_image)" = "$image"
  assert "[$label] appliedVersion advanced to $delivered" test "$(applied_version)" = "$delivered"
  assert "[$label] Updating/InPlaceRolling observed in flight" \
    bash -c "grep -q 'True/InPlaceRolling' '$REASONS_LOG'"
  local oplog
  oplog="$(oplog_since "$since")"
  assert "[$label] no membership change during the act" \
    test "$(count_matches "$oplog" "promoted to voter")$(count_matches "$oplog" "removed from the quorum")" = "00"
  assert_no_snapshot_apply "$label" "$since"
  assert_all_report "$label" "$expected"
  assert_placement "after $label"
}

start_replace_act() { # capture the before-state and start the watchers
  ACT_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  BEFORE_IDS="$(member_ids)"
  BEFORE_PLANES="$(status_planes)"
  BEFORE_SPEC="$(spec_planes)"
  start_plane_watcher
  start_reason_poller "$QUORUM_NAME"
}

finish_replace_act() { # <label> <image> <delivered> <expected-etcd>
  local label="$1" image="$2" delivered="$3" expected="$4"
  wait_applied "$image" "$delivered" 900
  wait_healthy 180
  stop_plane_watcher
  stop_reason_poller

  local after_ids oplog prom rem nprom nrem
  after_ids="$(member_ids)"
  assert "[$label] member IDs changed (replacement, not restart)" \
    test "$before_ids" != "$after_ids" -a "$(voters_json | jq '.members | length')" = "$MEMBER_COUNT"
  assert "[$label] member planes rotated" test "$BEFORE_PLANES" != "$(status_planes)"
  assert "[$label] spec.dataplanes rotated by exactly one entry per swap" \
    transitions_ok "$(watched_states)"
  oplog="$(oplog_since "$ACT_SINCE")"
  prom="$(first_line "$oplog" "promoted to voter")"
  rem="$(first_line "$oplog" "removed from the quorum")"
  nprom="$(count_matches "$oplog" "promoted to voter")"
  nrem="$(count_matches "$oplog" "removed from the quorum")"
  assert "[$label] replacement promoted before retiree removed (join-first ordering)" \
    test -n "$prom" -a -n "$rem" -a "$prom" -lt "$rem"
  assert "[$label] $MEMBER_COUNT promotions and $MEMBER_COUNT removals (got $nprom/$nrem)" \
    test "$nprom" = "$MEMBER_COUNT" -a "$nrem" = "$MEMBER_COUNT"
  assert "[$label] appliedImage advanced to ${image##*@}" test "$(applied_image)" = "$image"
  assert "[$label] appliedVersion advanced to $delivered" test "$(applied_version)" = "$delivered"
  assert "[$label] Updating observed in flight with a replacement reason" \
    bash -c "grep -q '^True/' '$REASONS_LOG' && ! grep -q 'InPlaceRolling' '$REASONS_LOG'"
  assert_all_report "$label" "$expected"
  assert_placement "after $label"
}

# --- scratch quorums (S1 blocker, R1 witness) -------------------------------

create_scratch_quorum() { # <name> <plane> <vip-port-index>
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $1
spec:
  members: 1
  image: ${ETCD_IMAGE_V0}
  etcdVersion: "${ETCD_VERSION_V0}"
  deliveredVersion: "${ETCD_DELIVERED_V0}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
    port: $(quorum_endpoint_port "$3")
  dataplanes:
    - name: $2
EOF
  wait_for "$1 QuorumHealthy=True" 300 bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $1 \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
}

delete_scratch_quorum() { # <name>
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$1" \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
  wait_for "$1 EtcdCluster removed" "$CLEANUP_BUDGET_S" bash -c "
    ! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$1' 2>/dev/null"
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $1 gone on $dp" "$CLEANUP_BUDGET_S" bash -c "
      ! kubectl --context $(kctx "$dp") get namespace '$1' 2>/dev/null"
  done
  clean_member_data "$1"
}

# free_plane — the first fleet plane hosting no member of cluster1.
free_plane() {
  local dp current
  current="$(q_field "$QUORUM_NAME" '{.status.memberStatuses[*].dataPlane}')"
  for dp in "${DATA_PLANES[@]}"; do
    printf '%s\n' $current | grep -qx "$dp" || { echo "$dp"; return 0; }
  done
  return 1
}

# ============================================================================
# Preconditions: the respin references published, the fleet's planes Ready.
# ============================================================================
for d in "$ETCD_IMAGE_V0_DIGEST" "$ETCD_IMAGE_V1_DIGEST"; do
  curl -sf -o /dev/null \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json' \
    "http://$REGISTRY_PUSH_HOST/v2/etcd-operand-respin/manifests/$d" \
    || fail "respin $d not published — run 'make images' first (harness/registry.sh respin)"
done
log "respin references published in the local registry"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "Dataplane $dp Ready" 180 bash -c "
    [ \"\$(kubectl --context $MGMT get dataplane '$dp' \
        -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
done

# ============================================================================
# Clean slate: cluster1 at the ladder's bottom rung, 4.20 / etcd 3.5.26.
# ============================================================================
standing="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)"
if [ -n "$standing" ]; then
  log "deleting standing EtcdClusters: $(echo "$standing" | tr '\n' ' ')"
  # shellcheck disable=SC2086 # one object name per word
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete $standing --wait=false >/dev/null
  wait_for "standing EtcdClusters removed" "$CLEANUP_BUDGET_S" bash -c "
    [ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -o name 2>/dev/null)\" ]"
fi
wait_namespaces_gone
clean_member_data "$QUORUM_NAME"

log "creating $QUORUM_NAME at the ladder's bottom rung (4.20 / etcd $ETCD_VERSION_V0 / delivered $ETCD_DELIVERED_V0)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_NAME
spec:
  members: $MEMBER_COUNT
  image: ${ETCD_IMAGE_V0}
  etcdVersion: "${ETCD_VERSION_V0}"
  deliveredVersion: "${ETCD_DELIVERED_V0}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
    port: $(quorum_endpoint_port 0)
  dataplanes:
    - name: dp1
    - name: dp2
    - name: dp3
EOF
wait_healthy 300
wait_applied "$ETCD_IMAGE_V0" "$ETCD_DELIVERED_V0" 120

CERTDIR="$(cert_dir_for "$QUORUM_NAME")"
ENDPOINTS="$(current_endpoints)"
assert_placement "bottom-rung launch"
assert "[bottom] appliedImage is the 4.20 digest pin" test "$(applied_image)" = "$ETCD_IMAGE_V0"
assert "[bottom] appliedVersion is $ETCD_DELIVERED_V0" test "$(applied_version)" = "$ETCD_DELIVERED_V0"
assert_all_report "bottom" "$ETCD_VERSION_V0"

# One continuous writer across every act: puts a counter with retries;
# the no-lost-writes oracle is its last acknowledged value.
RESULTS="$(mktemp /tmp/quorum-update-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$ENDPOINTS" "$RESULTS" &
WRITER_PID=$!
cleanup() {
  kill -TERM "${WRITER_PID:-}" "${REASON_PID:-}" "${PLANE_PID:-}" 2>/dev/null || true
}
trap cleanup EXIT
log "writer started (pid $WRITER_PID)"

# ============================================================================
# A1: 4.20@quay -> 4.20@respin, delivered 4.20.0 -> 4.20.19 — in place.
# SYNTHETIC rung (ADR-0038 ND7): the respin is the same digest under a
# second repository name; only the reference and the declaration move.
# ============================================================================
log "act A1 rung note: SYNTHETIC — $ETCD_IMAGE_V0_RESPIN is the 4.20 digest under the respin repository"
act_in_place A1 "$ETCD_IMAGE_V0_RESPIN" "$PATCH_V0_A" "$ETCD_VERSION_V0"

# A2: 4.20@respin -> 4.20@quay, delivered 4.20.19 -> 4.20.20 — in place.
log "act A2 rung note: SYNTHETIC — back onto the quay reference of the same digest"
act_in_place A2 "$ETCD_IMAGE_V0" "$PATCH_V0_B" "$ETCD_VERSION_V0"

# ============================================================================
# S1 + A3: the spare-refused replacement, then the real WAL-line crossing.
# ============================================================================
start_replace_act
log "act S1: blocking the spare with the 1-member quorum $BLOCKER"
BLOCKED_FREE="$(free_plane)" || fail "precondition: a free data plane must exist"
create_scratch_quorum "$BLOCKER" "$BLOCKED_FREE" "$BLOCKER_PORT_INDEX"

log "act S1+A3: declaring the 4.22 replacement while the spare is blocked"
declare_update "$ETCD_IMAGE_V1" "$ETCD_DELIVERED_V1" "$ETCD_VERSION_V1"
wait_for "Updating=False/SpareDataplaneRequired" 180 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].status}')\" = False ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].reason}')\" = SpareDataplaneRequired ]"
sleep 10 # several reconcile passes: it must still be refusing
assert "[S1] Updating=False with reason SpareDataplaneRequired" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].status}')\" = False ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].reason}')\" = SpareDataplaneRequired ]"
assert "[S1] no member moved while the spare was blocked" \
  test "$BEFORE_IDS" = "$(member_ids)" -a "$BEFORE_PLANES" = "$(status_planes)" \
       -a "$BEFORE_SPEC" = "$(spec_planes)"
assert "[S1] appliedImage unchanged while refused" test "$(applied_image)" = "$ETCD_IMAGE_V0"

log "act S1: deleting the blocker — the same write must now proceed"
delete_scratch_quorum "$BLOCKER"
finish_replace_act A3 "$ETCD_IMAGE_V1" "$ETCD_DELIVERED_V1" "$ETCD_VERSION_V1"

# ============================================================================
# A4: 4.22@quay -> 4.22@respin, delivered 4.22.0 -> 4.22.19 — in place.
# ============================================================================
log "act A4 rung note: SYNTHETIC — $ETCD_IMAGE_V1_RESPIN is the 4.22 digest under the respin repository"
act_in_place A4 "$ETCD_IMAGE_V1_RESPIN" "$PATCH_V1_A" "$ETCD_VERSION_V1"

# A5: 4.22@respin -> 5.0@quay, delivered 4.22.19 -> 5.0.0 — replace
# (delivered minor; etcd 3.6.5 -> 3.6.16 is minor too).
start_replace_act
declare_update "$ETCD_IMAGE_V2" "$ETCD_DELIVERED_V2" "$ETCD_VERSION_V2"
finish_replace_act A5 "$ETCD_IMAGE_V2" "$ETCD_DELIVERED_V2" "$ETCD_VERSION_V2"

# A6: 5.0@quay -> 5.1@quay, delivered 5.0.0 -> 5.1.0 — replace with the
# operand UNCHANGED (both rungs run etcd 3.6.16; etcdVersion is not
# re-declared, so only the delivered dimension moves).
start_replace_act
declare_update "$ETCD_IMAGE_V3" "$ETCD_DELIVERED_V3"
finish_replace_act A6 "$ETCD_IMAGE_V3" "$ETCD_DELIVERED_V3" "$ETCD_VERSION_V3"

# ============================================================================
# Writer verdict: bounded failures, zero lost writes, across all six acts.
# ============================================================================
kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITER_PID=""
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2)"
FAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2)"
LAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2)"
log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"

assert "writer made progress across all six acts (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 30
assert "write failures bounded across both mechanics (got ${FAILURES:-unknown})" \
  bash -c "[ '${FAILURES:-99}' -le 3 ]"
FINAL="$(etcd_client "$CERTDIR" "$(current_endpoints)" get counter --print-value-only)"
assert "no lost writes: last acknowledged counter durable (got '$FINAL', >= '${LAST:-?}')" \
  test "$FINAL" -ge "${LAST:-0}"

# ============================================================================
# Admission matrix (ADR-0038 D3/D4; cluster1 sits at 5.1.0 / etcd 3.6.16).
# Every denied write is side-effect-free: admission rejects it.
# ============================================================================
rejected "delivered version moving backwards is denied" \
  "may never move backwards" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p '{"spec":{"deliveredVersion":"5.0.0"}}'
rejected "pre-release delivered string is denied by shape" \
  "three numeric components" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p '{"spec":{"deliveredVersion":"5.2.0-rc.1"}}'
rejected "raising deliveredVersion without a new image is denied (declaration ahead of delivery)" \
  "requires a new spec.image" \
  kubectl --context "$MGMT" -n $QUORUM_NAMESPACE patch etcdcluster "$QUORUM_NAME" --type merge \
    -p '{"spec":{"deliveredVersion":"5.2.0"}}'
assert "clearing spec.etcdVersion is admitted" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p '{"spec":{"etcdVersion":null}}'
rejected "re-setting etcdVersion below the observed version is denied" \
  "etcdVersion" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"etcdVersion\":\"$ETCD_VERSION_V1\"}}"
assert "re-setting etcdVersion at the observed version is admitted" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"etcdVersion\":\"$ETCD_VERSION_V2\"}}"
assert "spec.image unchanged after the denied writes" test "$(q_field "$QUORUM_NAME" '{.spec.image}')" = "$ETCD_IMAGE_V3"
assert "spec.deliveredVersion unchanged after the denied writes" \
  test "$(q_field "$QUORUM_NAME" '{.spec.deliveredVersion}')" = "$ETCD_DELIVERED_V3"
assert "spec.etcdVersion settled at the observed $ETCD_VERSION_V2" \
  test "$(q_field "$QUORUM_NAME" '{.spec.etcdVersion}')" = "$ETCD_VERSION_V2"
assert "the quorum is still healthy after the admission matrix" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# ============================================================================
# R1: conservative-wins witness on a second 1-member quorum.
# ============================================================================
read -r -a CURRENT_PLANES <<< "$(q_field "$QUORUM_NAME" '{.status.memberStatuses[*].dataPlane}')"
SHARED="${CURRENT_PLANES[0]}"
FREE="$(free_plane)" || fail "precondition: a free data plane must exist for the R1 witness"
log "act R1: 1-member quorum $R1 at 4.20 on $SHARED (shared with $QUORUM_NAME); spare is $FREE"
create_scratch_quorum "$R1" "$SHARED" "$R1_PORT_INDEX"
R1_CERT="$(cert_dir_for "$R1")"
R1_EPS="$(q_field "$R1" '{.status.endpoints[*]}')"
R1_BEFORE_ID="$(etcd_client "$R1_CERT" "$R1_EPS" member list -w json | jq -r '.members[0].id')"
assert "[R1] witness quorum runs the bottom rung" \
  test "$(q_field "$R1" '{.status.appliedImage}')" = "$ETCD_IMAGE_V0"

log "act R1: declaring the 4.22 image with a PATCH-ONLY delivered move ($PATCH_R1) — the etcd line crosses 3.5 -> 3.6, so the conservative verdict must be REPLACE"
start_reason_poller "$R1"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$R1" --type merge \
  -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V1\",\"deliveredVersion\":\"$PATCH_R1\",\"etcdVersion\":\"$ETCD_VERSION_V1\"}}" >/dev/null
wait_for "$R1 applied the 4.22 image" 600 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R1 \
      -o jsonpath='{.status.appliedImage}')\" = '$ETCD_IMAGE_V1' ]"
wait_for "$R1 healthy after the replacement" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R1 \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
stop_reason_poller
R1_AFTER_ID="$(etcd_client "$R1_CERT" "$(q_field "$R1" '{.status.endpoints[*]}')" member list -w json | jq -r '.members[0].id')"
assert "[R1] member ID changed (conservative verdict: replace, not in-place)" \
  test -n "$R1_AFTER_ID" -a "$R1_BEFORE_ID" != "$R1_AFTER_ID"
assert "[R1] Updating observed in flight with a non-in-place reason" \
  bash -c "grep -q '^True/' '$REASONS_LOG' && ! grep -q 'InPlaceRolling' '$REASONS_LOG'"
assert "[R1] the member replaced onto the spare $FREE" \
  test "$(q_field "$R1" '{.status.memberStatuses[*].dataPlane}')" = "$FREE"
wait_for "[R1] old projection gone on $SHARED" 300 \
  bash -c "! kubectl --context $(kctx "$SHARED") get namespace '$R1' 2>/dev/null"
assert "[R1] the witness quorum's old plane holds no projection" \
  bash -c "! kubectl --context $(kctx "$SHARED") get namespace '$R1' 2>/dev/null"
log "act R1: deleting the witness quorum"
delete_scratch_quorum "$R1"

# ============================================================================
# Verify-equivalent tail: the suite's scratch quorums are gone, no claim
# or volume residue anywhere, and cluster1 stays healthy at the ladder
# top for destroy.sh (the chain runs it right after this suite — so
# "zero quorums" here means zero quorums THIS SUITE created beyond
# cluster1).
# ============================================================================
assert "no scratch EtcdCluster remains besides $QUORUM_NAME" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -o name 2>/dev/null | grep -c . || true)\" = 1 ]"
for dp in "${DATA_PLANES[@]}"; do
  assert "no PVCs remain on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get pvc -A --no-headers 2>/dev/null | grep -q ."
  assert "no PVs remain on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get pv --no-headers 2>/dev/null | grep -q ."
done
assert "$QUORUM_NAME healthy at the ladder top for destroy.sh" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
assert "appliedImage is the 5.1 digest pin" test "$(applied_image)" = "$ETCD_IMAGE_V3"
assert "appliedVersion is $ETCD_DELIVERED_V3" test "$(applied_version)" = "$ETCD_DELIVERED_V3"
assert "member list ends at $MEMBER_COUNT voters, no learners" \
  bash -c "echo '$(voters_json)' | jq -e '(.members | length) == $MEMBER_COUNT and ([.members[] | select(.isLearner)] | length) == 0' >/dev/null"

finish

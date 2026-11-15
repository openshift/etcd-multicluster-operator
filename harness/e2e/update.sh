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
# content. In-place acts assert member IDs unchanged, the same placement
# and successor Member UIDs on the same claims, InPlaceRolling in flight
# and no snapshot transfer in the member logs; replacement acts assert
# member IDs changed, the -a/-b member-name suffix flipped, and
# status.placement UNCHANGED — same planes, same zones, a version update
# must not move placement (#42, ND8) — plus MemberPromoted before
# MemberRemoved (the replace.sh technique).
#
#   S1  the gap path (ADR-0039/ND9): a Dataplane hosting a member is
#       deleted; the selector re-selects onto the free plane, the
#       membership engine evacuates join-first, and the finalizer
#       releases only once the member is out of raft and its projection
#       is gone. There is no spare to exhaust any more — a routine
#       version update replaces members on their own planes and never
#       needs one.
#   R1  conservative-wins witness on a second 1-member quorum at 4.20:
#       delivered patch-only + etcd 3.5 -> 3.6 crossing => REPLACE, proven
#       by a changed member ID and Updating/Replacing. The successor lands
#       on ANOTHER plane: the quorum's only member and its replacement
#       must not share a failure domain for the duration of the roll, so
#       the 1-member replace is the one move ND8's in-plane snapshot
#       cannot serve (same-plane peers ARE reachable — their certificates
#       carry their pod IPs, #42 ND12 — this is a placement choice).
#   R3  the same move on a THIRD, 3-member quorum: the only live witness
#       that "conservative wins" holds AFTER the first replacement. Each
#       member is replaced on its own plane, never re-classified in place
#       between replacements (the trailing etcd edge, ADR-0040 F5.1), and
#       no predecessor Member is left behind by the last member's
#       post-flip pass (F5.2) — under its own writer, budgeted at 3
#       failures per replacement window.
#
# Plus the admission matrix (delivered backwards, pre-release shape,
# declaration-ahead-of-delivery, etcdVersion clear/re-set rules,
# dataplanes absent from the served CRD schema) and a verify-equivalent
# tail. Self-contained: re-creates cluster1 at the ladder's bottom rung
# (4.20 / etcd 3.5.26) and leaves it healthy at the top rung (5.1 /
# 3.6.16) for destroy.sh, which the chain runs next.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
MEMBER_COUNT=3
# Scratch quorums and their VIP listener indexes (cluster1 keeps 0).
R1="update-r1"
R1_PORT_INDEX=1
R3="update-r3"
R3_PORT_INDEX=2
# Synthetic patch declarations (ADR-0038 ND7): each patch-level act
# declares the next patch number; the image content never changes.
PATCH_V0_A="$ETCD_DELIVERED_PATCH" # 4.20.19 — onto the 4.20 respin (A1)
PATCH_V0_B="4.20.20"               # back onto the quay reference (A2)
PATCH_V1_A="4.22.19"               # onto the 4.22 respin (A4)
PATCH_R1="4.20.21"                 # the R1 witness's conservative-wins write
PATCH_R3="$PATCH_R1"               # R3: the same write on a 3-member quorum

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

# placement_snapshot [quorum] — "plane member zone" per settled member,
# sorted (cluster1 by default). The plane set and the zones witness ND8 (a
# version update must not move placement); the member names witness ND11
# (only the -a/-b suffix flips).
placement_snapshot() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "${1:-$QUORUM_NAME}" \
    -o jsonpath='{range .status.placement.current[*]}{.name} {.member} {.zone}{"\n"}{end}' | sort
}
# placement_planes_zones <snapshot> — the placement WITHOUT member names:
# what must not move across a version update.
placement_planes_zones() { awk '{print $1, $3}' <<< "$1"; }
# suffixes_flipped <before-snapshot> <after-snapshot> — same planes, and
# on every plane the member name's -a/-b suffix flipped (the successor is
# a distinct name on the same plane, ND11).
suffixes_flipped() {
  local before="$1" after="$2" plane bmember amember
  [ "$(placement_planes_zones "$before")" = "$(placement_planes_zones "$after")" ] || return 1
  while read -r plane bmember _; do
    amember="$(awk -v p="$plane" '$1 == p {print $2}' <<< "$after")"
    [ -n "$amember" ] || return 1
    [ "${bmember%-*}" = "${amember%-*}" ] || return 1
    [ "${bmember##*-}" != "${amember##*-}" ] || return 1
  done < <(printf '%s\n' "$before")
}

voters_json() { etcd_client "$CERTDIR" "$(current_endpoints)" member list -w json; }
member_ids()  { voters_json | jq -r '.members[].ID' | sort | tr '\n' ','; }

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
  done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME") | sort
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
# status/reason every second; the in-flight reason (InPlaceRolling vs
# Replacing) is the mechanic witness, and it is only visible while the
# roll runs.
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

# --- operator-log witnesses (the replace.sh technique) ----------------------

oplog_since() { # <since> — the control operator's log since <since>
  kubectl --context "$MGMT" -n etcd-multicluster-operator \
    logs deployment/etcd-multicluster-operator-controller-manager --since-time="$1" 2>/dev/null || true
}
first_line() { # <text> <pattern> — line number of the last match
  printf '%s\n' "$1" | grep -nF "$2" | tail -1 | cut -d: -f1 || true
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
  done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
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

# writer_failures — the writer's hard-failure count so far (a put that
# still failed after its ~10s retry budget).
writer_failures() {
  grep -c write-failure "$RESULTS" 2>/dev/null || true
}

# replacing_drove_the_move <reasons-log> — True/Replacing was observed,
# and it came no later than any True/InPlaceRolling sample: the
# replacement mechanic drove the move. A TRAILING in-place sample is
# legitimate operator behavior, not a mis-verdict: once a roll's work is
# done but the applied state has not advanced, the leftover distance
# (delivered-only patch, the etcd line already satisfied by the
# replacement itself) classifies in place and restarts nothing (observed
# live: R1's single-voter replacement logged one True/InPlaceRolling
# sample as its last in-flight observation, right before Completed).
replacing_drove_the_move() {
  grep -q 'True/Replacing' "$1" || return 1
  local first_replacing first_inplace
  first_replacing="$(grep -n -m1 'True/Replacing' "$1" | cut -d: -f1)"
  first_inplace="$(grep -n -m1 'True/InPlaceRolling' "$1" | cut -d: -f1)"
  [ -z "$first_inplace" ] || [ "$first_replacing" -le "$first_inplace" ]
}

# assert_writer_bounded <label> <before-count> <windows> — the writer's
# availability budget: at most 3 hard failures per controlled member
# restart window, the single-window budget the single-event suites
# (readvertise, consumer) established. Counted per act so a runaway act
# cannot hide inside a healthy total.
assert_writer_bounded() {
  local label="$1" before="$2" windows="$3" delta
  delta=$(( $(writer_failures) - before ))
  assert "[$label] writer failures bounded (got $delta over $windows restart window(s))" \
    test "$delta" -le $((3 * windows))
}

act_in_place() { # <label> <image> <delivered> <expected-etcd> [etcd-to-declare]
  local label="$1" image="$2" delivered="$3" expected="$4"
  log "act $label: IN-PLACE move to ${image##*@} (delivered $delivered)"
  local since before_ids before_snap before_placement before_wfail
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  before_ids="$(member_ids)"
  before_snap="$(member_snapshot)"
  before_placement="$(placement_snapshot)"
  before_wfail="$(writer_failures)"
  start_reason_poller "$QUORUM_NAME"
  if [ $# -ge 5 ]; then declare_update "$image" "$delivered" "$5"; else declare_update "$image" "$delivered"; fi
  wait_applied "$image" "$delivered" 600
  wait_healthy 180
  stop_reason_poller

  assert "[$label] member IDs unchanged (restart, not replacement)" \
    test "$before_ids" = "$(member_ids)"
  assert "[$label] status.placement.current unchanged (no move, no churn)" \
    test "$before_placement" = "$(placement_snapshot)"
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
  assert_writer_bounded "$label" "$before_wfail" "$MEMBER_COUNT"
  assert_all_report "$label" "$expected"
  assert_placement "after $label"
}

start_replace_act() { # capture the before-state and start the watchers
  ACT_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  BEFORE_IDS="$(member_ids)"
  BEFORE_PLACEMENT="$(placement_snapshot)"
  BEFORE_WFAIL="$(writer_failures)"
  start_reason_poller "$QUORUM_NAME"
}

finish_replace_act() { # <label> <image> <delivered> <expected-etcd>
  local label="$1" image="$2" delivered="$3" expected="$4"
  wait_applied "$image" "$delivered" 900
  wait_healthy 180
  stop_reason_poller

  local after_ids oplog prom rem nprom nrem
  after_ids="$(member_ids)"
  assert "[$label] member IDs changed (replacement, not restart)" \
    test "$BEFORE_IDS" != "$after_ids" -a "$(voters_json | jq '.members | length')" = "$MEMBER_COUNT"
  assert "[$label] status.placement unchanged (same planes, same zones — a version update must not move placement)" \
    test "$(placement_planes_zones "$BEFORE_PLACEMENT")" = "$(placement_planes_zones "$(placement_snapshot)")"
  assert "[$label] the -a/-b member-name suffix flipped on every plane (successors on their own planes)" \
    suffixes_flipped "$BEFORE_PLACEMENT" "$(placement_snapshot)"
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
  assert "[$label] Updating/Replacing observed in flight (never InPlaceRolling)" \
    bash -c "grep -q 'True/Replacing' '$REASONS_LOG' && ! grep -q 'InPlaceRolling' '$REASONS_LOG'"
  assert_writer_bounded "$label" "${BEFORE_WFAIL:-0}" "$MEMBER_COUNT"
  assert_all_report "$label" "$expected"
  assert_placement "after $label"
}

# --- scratch quorums (R1 witness) --------------------------------------------

create_scratch_quorum() { # <name> <vip-port-index> [members]
  # No planes are named (ADR-0039): a fresh 1-member quorum lands on the
  # first Ready plane in name order — dp1, shared with cluster1, which is
  # exactly what the R1 witness wants (the fleet's other planes stay
  # untouched; a same-plane replacement needs no spare, ND8/ND9). A
  # 3-member one (R3) shares three of the fleet's planes with cluster1
  # (ND10: planes are shared hosting).
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $1
spec:
  members: ${3:-1}
  image: ${ETCD_IMAGE_V0}
  etcdVersion: "${ETCD_VERSION_V0}"
  deliveredVersion: "${ETCD_DELIVERED_V0}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
    port: $(quorum_endpoint_port "$2")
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
  current="$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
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
    "http://$(registry_api):5000/v2/etcd-operand-respin/manifests/$d" \
    || fail "respin $d not published — run 'make images' first (harness/registry.sh respin)"
done
log "respin references published in the local registry"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "Dataplane $dp Ready" 180 bash -c "
    [ \"\$(kubectl --context $MGMT get dataplane '$dp' \
        -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
done

# ============================================================================
# ND12 posture guard (static): the peer client-cert SAN verification is
# never skipped — not in either operator, not in the harness. The flag
# name is assembled at runtime so this grep cannot match its own source
# line; docs/adr records the rejected option as prose and is not code.
# ============================================================================
san_skip_flag="--peer-skip"
san_skip_flag="${san_skip_flag}-client-san-verification"
if grep -rn --include='*.go' --include='*.sh' --include='*.yaml' --include='*.tpl' \
    -e "$san_skip_flag" control-operator member-operator harness 2>/dev/null; then
  printf 'FAIL  no first-party code or harness skips the peer SAN verification (matches above)\n'
  E2E_FAILURES=$((E2E_FAILURES + 1))
else
  printf 'PASS  no first-party code or harness skips the peer SAN verification\n'
fi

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
EOF
wait_healthy 300
wait_applied "$ETCD_IMAGE_V0" "$ETCD_DELIVERED_V0" 120

CERTDIR="$(cert_dir_for "$QUORUM_NAME")"
ENDPOINTS="$(current_endpoints)"
assert_placement "bottom-rung launch"
assert "[bottom] placement settled (current counts spec.members, equals target)" \
  placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"
assert "[bottom] appliedImage is the 4.20 digest pin" test "$(applied_image)" = "$ETCD_IMAGE_V0"
assert "[bottom] appliedVersion is $ETCD_DELIVERED_V0" test "$(applied_version)" = "$ETCD_DELIVERED_V0"
assert_all_report "bottom" "$ETCD_VERSION_V0"

# cert_sans <context> <namespace> <secret> — the serving certificate's IP
# SANs, one per line (the readvertise.sh helper, verbatim).
cert_sans() {
  kubectl --context "$1" -n "$2" get secret "$3" -o jsonpath='{.data.tls\.crt}' | base64 -d \
    | openssl x509 -noout -ext subjectAltName | tr ',' '\n' | sed -nE 's/.*IP Address:([0-9.]+).*/\1/p'
}
# cert_covers_pod_ip <plane> <member> — the member's ISSUED certificate
# names its own pod's IP (ND12): same-plane peers connect pod-to-pod, so
# the dialer's source address must be a SAN or the peer listener rejects
# the client certificate. Checked at the bottom rung and again at the
# top: every rung's certificates keep the posture.
cert_covers_pod_ip() {
  local pod_ip
  pod_ip="$(kubectl --context "$(kctx "$1")" -n "$QUORUM_NAME" get member "$2" -o jsonpath='{.status.podIP}')"
  [ -n "$pod_ip" ] || return 1
  cert_sans "$MGMT" "$QUORUM_NAMESPACE" "$2-tls" | grep -qx "$pod_ip"
}
while read -r _member_plane _member_name; do
  [ -n "$_member_name" ] || continue
  assert "[bottom] $_member_name's serving certificate carries its pod IP (ND12)" \
    cert_covers_pod_ip "$_member_plane" "$_member_name"
done < <(members_of "$QUORUM_NAMESPACE" "$QUORUM_NAME")

# One continuous writer across every act: puts a counter with retries;
# the no-lost-writes oracle is its last acknowledged value. The writer
# targets the VIP, never the member endpoints: every act replaces or
# restarts members, and each replacement recreates its Service with new
# NodePorts, so a writer pinned to the bottom rung's endpoints would
# fail every put from the first act on. The VIP is the one stable
# endpoint (its retarget watch follows status.endpoints).
RESULTS="$(mktemp /tmp/quorum-update-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$(vip_url "$(quorum_endpoint_port 0)")" "$RESULTS" &
WRITER_PID=$!
cleanup() {
  kill -TERM "${WRITER_PID:-}" "${REASON_PID:-}" 2>/dev/null || true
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
# S1: the gap path — delete a Dataplane hosting a member, watch it
# re-select and evacuate (ADR-0039/ND9). No spare is "exhausted": a
# routine version update replaces on the members' own planes, so the
# spare exists for exactly this path.
# ============================================================================
log "act S1: the gap path — deleting a Dataplane hosting a member of $QUORUM_NAME"
S1_CURRENT=($(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME"))
S1_EVAC="${S1_CURRENT[$(( ${#S1_CURRENT[@]} - 1 ))]}"
[ "$S1_EVAC" != dp1 ] || S1_EVAC="${S1_CURRENT[0]}"
S1_SPARE="$(free_plane)" || fail "precondition: a free data plane must exist for the gap path"
S1_EVAC_MEMBER="$(q_field "$QUORUM_NAME" "{.status.placement.current[?(@.name==\"$S1_EVAC\")].member}")"
S1_AFTER=()
for dp in "${S1_CURRENT[@]}"; do [ "$dp" != "$S1_EVAC" ] && S1_AFTER+=("$dp"); done
S1_AFTER+=("$S1_SPARE")
log "act S1: deleting Dataplane $S1_EVAC (member $S1_EVAC_MEMBER); the selector must re-select onto $S1_SPARE"

S1_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
S1_WFAIL_BEFORE="$(writer_failures)"
kubectl --context "$MGMT" delete dataplane "$S1_EVAC" --wait=false >/dev/null
wait_for "S1: placement.target admits $S1_SPARE for the gap on $S1_EVAC" 120 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.placement.target[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" \
    = '$(printf '%s\n' "${S1_AFTER[@]}" | sort | paste -sd, -)' ]"
S1_NEW_MEMBER="$(q_field "$QUORUM_NAME" "{.status.placement.target[?(@.name==\"$S1_SPARE\")].member}")"
[ -n "$S1_NEW_MEMBER" ] || fail "S1: no member name in target for $S1_SPARE"
wait_for "S1: quorum healthy on ${S1_AFTER[*]}, placement settled" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.placement.current[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" \
    = '$(printf '%s\n' "${S1_AFTER[@]}" | sort | paste -sd, -)' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.placement.target[*].name}' | tr ' ' '\n' | sort | paste -sd, -)\" \
    = '$(printf '%s\n' "${S1_AFTER[@]}" | sort | paste -sd, -)' ]"
assert "[S1] the evacuated member's replacement joined as voter on $S1_SPARE ($S1_NEW_MEMBER), the evacuee is gone" \
  bash -c "echo '$(voters_json)' | jq -e '(.members | length) == $MEMBER_COUNT and
    ([.members[].name] | contains([\"$S1_NEW_MEMBER\"])) and
    ([.members[].name | contains(\"$S1_EVAC_MEMBER\")] | any | not)' >/dev/null"
S1_OPLOG="$(oplog_since "$S1_START")"
S1_PROM="$(first_line "$S1_OPLOG" "$S1_NEW_MEMBER promoted to voter")"
S1_REM="$(first_line "$S1_OPLOG" "$S1_EVAC_MEMBER removed from the quorum")"
assert "[S1] replacement promoted before evacuee removed (join-first ordering)" \
  test -n "$S1_PROM" -a -n "$S1_REM" -a "$S1_PROM" -lt "$S1_REM"
wait_for "S1: Dataplane $S1_EVAC gone (finalizer released)" 300 \
  bash -c "! kubectl --context $MGMT get dataplane '$S1_EVAC' 2>/dev/null"
assert "[S1] Dataplane $S1_EVAC is gone after its finalizer released" \
  bash -c "! kubectl --context $MGMT get dataplane '$S1_EVAC' 2>/dev/null"
wait_for "S1: evacuated plane $S1_EVAC projection gone" 300 \
  bash -c "! kubectl --context $(kctx "$S1_EVAC") get namespace '$QUORUM_NAME' 2>/dev/null"
# Join-first: the quorum never loses a voter, so the one window is the
# VIP's retarget off the evacuee's endpoint.
assert_writer_bounded "S1" "$S1_WFAIL_BEFORE" 1
assert_placement "after S1 (the gap-path evacuation)"
# Re-register the evacuated plane: the later acts replace on the members'
# own planes and need no spare, but the fleet must end whole.
"$(dirname "$0")/../deploy.sh" dataplanes "$S1_EVAC" >/dev/null
wait_for "S1: re-registered Dataplane $S1_EVAC Ready" 180 bash -c "
  [ \"\$(kubectl --context $MGMT get dataplane '$S1_EVAC' \
      -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"

# ============================================================================
# A3: 4.20@quay -> 4.22@quay, delivered 4.20.20 -> 4.22.0 — replace (the
# real WAL-line crossing: delivered minor AND etcd 3.5.26 -> 3.6.5).
# ============================================================================
start_replace_act
declare_update "$ETCD_IMAGE_V1" "$ETCD_DELIVERED_V1" "$ETCD_VERSION_V1"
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
# The ladder performs MEMBER_COUNT restart/replacement windows per act
# across six acts, plus S1's evacuation window: the total budget is the
# single-window budget (3) times that window count. The per-act asserts
# above carry the same budget where it can be attributed.
assert "write failures bounded across both mechanics (got ${FAILURES:-unknown}, budget 3 per restart window)" \
  bash -c "[ '${FAILURES:-99}' -le $((3 * (MEMBER_COUNT * 6 + 1))) ]"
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
# spec.dataplanes is gone from the API (#42, ADR-0039): a create carrying
# it is pruned silently, so the absence is asserted on the SERVED CRD
# schema, never on a write.
assert "spec.dataplanes is absent from the served CRD schema (the field is gone, not merely rejected)" \
  bash -c "! kubectl --context $MGMT get crd etcdclusters.etcd-multicluster.managed.openshift.io \
      -o jsonpath='{.spec.versions[?(@.name==\"v1alpha1\")].schema.openAPIV3Schema.properties.spec.properties.dataplanes}' | grep -q ."
assert "the quorum is still healthy after the admission matrix" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# ============================================================================
# R1: conservative-wins witness on a second 1-member quorum.
# ============================================================================
log "act R1: 1-member quorum $R1 at 4.20 (control-selected plane, shared with $QUORUM_NAME)"
create_scratch_quorum "$R1" "$R1_PORT_INDEX"
R1_PLANE="$(q_field "$R1" '{.status.placement.current[0].name}')"
R1_MEMBER="$(q_field "$R1" '{.status.placement.current[0].member}')"
R1_CERT="$(cert_dir_for "$R1")"
R1_EPS="$(q_field "$R1" '{.status.endpoints[*]}')"
R1_BEFORE_ID="$(etcd_client "$R1_CERT" "$R1_EPS" member list -w json | jq -r '.members[0].ID')"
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
R1_AFTER_MEMBER="$(q_field "$R1" '{.status.placement.current[0].member}')"
R1_AFTER_PLANE="$(q_field "$R1" '{.status.placement.current[0].name}')"
R1_AFTER_ID="$(etcd_client "$R1_CERT" "$(q_field "$R1" '{.status.endpoints[*]}')" member list -w json | jq -r '.members[0].ID')"
assert "[R1] member ID changed (conservative verdict: replace, not in-place)" \
  test -n "$R1_AFTER_ID" -a "$R1_BEFORE_ID" != "$R1_AFTER_ID"
assert "[R1] Updating/Replacing drove the move (any in-place sample only trails the finished roll)" \
  replacing_drove_the_move "$REASONS_LOG"
assert "[R1] the successor landed on ANOTHER plane ($R1_PLANE -> $R1_AFTER_PLANE: a single voter and its replacement never share a failure domain during the roll)" \
  test "$R1_AFTER_PLANE" != "$R1_PLANE"
assert "[R1] the successor's name is minted on its plane ($R1_MEMBER -> $R1_AFTER_MEMBER)" \
  test "${R1_AFTER_MEMBER%-*}" = "$R1-$R1_AFTER_PLANE"
assert "[R1] the predecessor Member object is gone (its finalizer cleaned the data)" \
  bash -c "! kubectl --context $(kctx "$R1_PLANE") -n $R1 get member '$R1_MEMBER' 2>/dev/null"
log "act R1: deleting the witness quorum"
delete_scratch_quorum "$R1"

# ============================================================================
# R3: the conservative-wins witness at THREE members (ADR-0040). R1's move
# — a patch-only delivered move whose etcd line crosses 3.5 -> 3.6 — on a
# 3-member quorum, where "between replacements" exists: after the first
# member is replaced, the moved member already reports 3.6. Classified
# from that leading edge the rest would be patch-restarted in place across
# the WAL line; from the trailing edge every member is replaced, each on
# its own plane. The last member's post-flip pass must also finish the
# replacement (predecessor Member deleted), whatever its leftover distance
# classifies as. A trailing in-place sample after the LAST replacement is
# legitimate (it restarts nothing); one between replacements is the
# defect.
# ============================================================================
log "act R3: 3-member quorum $R3 at 4.20 (control-selected planes, shared with $QUORUM_NAME)"
create_scratch_quorum "$R3" "$R3_PORT_INDEX" "$MEMBER_COUNT"
wait_for "$R3 EndpointReady=True (its VIP listener serves)" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R3 \
      -o jsonpath='{.status.conditions[?(@.type==\"EndpointReady\")].status}')\" = True ]"
R3_CERT="$(cert_dir_for "$R3")"
r3_ids() {
  etcd_client "$R3_CERT" "$(q_field "$R3" '{.status.endpoints[*]}')" member list -w json \
    | jq -r '.members[].ID' | sort
}
R3_BEFORE_IDS="$(r3_ids)"
R3_BEFORE_PLACEMENT="$(placement_snapshot "$R3")"
assert "[R3] witness quorum runs the bottom rung on $MEMBER_COUNT members" \
  test "$(q_field "$R3" '{.status.appliedImage}')" = "$ETCD_IMAGE_V0" -a "$(wc -l <<< "$R3_BEFORE_IDS")" = "$MEMBER_COUNT"

# R3's own writer, on R3's own VIP listener: cluster1's writer has
# stopped, and R3's three replacement windows are budgeted here.
R3_RESULTS="$(mktemp /tmp/quorum-update-r3-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$R3_CERT" "$(vip_url "$(quorum_endpoint_port "$R3_PORT_INDEX")")" "$R3_RESULTS" &
WRITER_PID=$!
sleep 5 # a few acknowledged writes before the move

log "act R3: declaring the 4.22 image with a PATCH-ONLY delivered move ($PATCH_R3) — the etcd line crosses 3.5 -> 3.6, so every member must be REPLACED"
R3_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_reason_poller "$R3"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$R3" --type merge \
  -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V1\",\"deliveredVersion\":\"$PATCH_R3\",\"etcdVersion\":\"$ETCD_VERSION_V1\"}}" >/dev/null
wait_for "$R3 applied the 4.22 image and $PATCH_R3" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R3 \
      -o jsonpath='{.status.appliedImage}')\" = '$ETCD_IMAGE_V1' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R3 \
      -o jsonpath='{.status.appliedVersion}')\" = '$PATCH_R3' ]"
wait_for "$R3 healthy after the replacements" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R3 \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
stop_reason_poller
kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITER_PID=""

R3_AFTER_IDS="$(r3_ids)"
R3_AFTER_PLACEMENT="$(placement_snapshot "$R3")"
assert "[R3] every member ID changed (3 replacements, no in-place restart)" \
  test -z "$(comm -12 <(printf '%s\n' "$R3_BEFORE_IDS") <(printf '%s\n' "$R3_AFTER_IDS"))" \
    -a "$(wc -l <<< "$R3_AFTER_IDS")" = "$MEMBER_COUNT"
assert "[R3] status.placement unchanged (same planes, same zones)" \
  test "$(placement_planes_zones "$R3_BEFORE_PLACEMENT")" = "$(placement_planes_zones "$R3_AFTER_PLACEMENT")"
assert "[R3] the -a/-b member-name suffix flipped on every plane (each member replaced on its own plane)" \
  suffixes_flipped "$R3_BEFORE_PLACEMENT" "$R3_AFTER_PLACEMENT"
R3_LAST_REPLACING="$(grep -n 'True/Replacing' "$REASONS_LOG" | tail -1 | cut -d: -f1 || true)" # empty fails the assert below
R3_FIRST_INPLACE="$(grep -n -m1 'True/InPlaceRolling' "$REASONS_LOG" | cut -d: -f1 || true)"
assert "[R3] Updating/Replacing drove every replacement: no in-place sample between replacements (F5.1)" \
  test -n "$R3_LAST_REPLACING" -a \( -z "$R3_FIRST_INPLACE" -o "${R3_FIRST_INPLACE:-0}" -gt "${R3_LAST_REPLACING:-0}" \)
R3_OPLOG="$(oplog_since "$R3_SINCE" | grep -F "Member $R3-" || true)"
assert "[R3] $MEMBER_COUNT promotions and $MEMBER_COUNT removals (got $(count_matches "$R3_OPLOG" "promoted to voter")/$(count_matches "$R3_OPLOG" "removed from the quorum"))" \
  test "$(count_matches "$R3_OPLOG" "promoted to voter")" = "$MEMBER_COUNT" \
    -a "$(count_matches "$R3_OPLOG" "removed from the quorum")" = "$MEMBER_COUNT"
assert "[R3] no member was restarted in place (no in-place successor across the WAL line)" \
  test "$(count_matches "$R3_OPLOG" "replaced in place")" = 0
while read -r _r3_plane _r3_member _; do
  [ -n "$_r3_member" ] || continue
  assert "[R3] predecessor $_r3_member is gone from $_r3_plane (no orphan left by the post-flip pass, F5.2)" \
    bash -c "! kubectl --context $(kctx "$_r3_plane") -n $R3 get member '$_r3_member' 2>/dev/null"
done <<< "$R3_BEFORE_PLACEMENT"
assert "[R3] appliedEtcdVersion records the declared line $ETCD_VERSION_V1" \
  test "$(q_field "$R3" '{.status.appliedEtcdVersion}')" = "$ETCD_VERSION_V1"
R3_VERSIONS="$(etcd_client "$R3_CERT" "$(q_field "$R3" '{.status.endpoints[*]}')" endpoint status --cluster -w json)"
assert "[R3] every member reports etcd $ETCD_VERSION_V1 ($(printf '%s' "$R3_VERSIONS" | jq -c '[.[] | .Status.version]'))" \
  test "$(printf '%s' "$R3_VERSIONS" | jq -r --arg v "$ETCD_VERSION_V1" '[.[] | .Status.version] | all(. == $v)')" = true
R3_WRITES="$(grep -o 'writes=[0-9]*' "$R3_RESULTS" | cut -d= -f2)"
R3_FAILURES="$(grep -o 'failures=[0-9]*' "$R3_RESULTS" | cut -d= -f2)"
R3_LAST="$(grep -o 'last=[0-9]*' "$R3_RESULTS" | cut -d= -f2)"
log "R3 writer finished: writes=${R3_WRITES:-0} failures=${R3_FAILURES:-unknown} last=${R3_LAST:-?}"
assert "[R3] writer made progress through the roll (${R3_WRITES:-0} writes)" test "${R3_WRITES:-0}" -gt 10
assert "[R3] writer failures bounded (got ${R3_FAILURES:-unknown} over $MEMBER_COUNT replacement window(s), budget 3 per window)" \
  bash -c "[ '${R3_FAILURES:-99}' -le $((3 * MEMBER_COUNT)) ]"
R3_FINAL="$(etcd_client "$R3_CERT" "$(q_field "$R3" '{.status.endpoints[*]}')" get counter --print-value-only)"
assert "[R3] no lost writes: last acknowledged counter durable (got '$R3_FINAL', >= '${R3_LAST:-?}')" \
  test "${R3_FINAL:-0}" -ge "${R3_LAST:-0}"
log "act R3: deleting the witness quorum"
delete_scratch_quorum "$R3"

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
assert "placement settled at the ladder top" placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"
while read -r _member_plane _member_name; do
  [ -n "$_member_name" ] || continue
  assert "[top] $_member_name's serving certificate carries its pod IP (ND12)" \
    cert_covers_pod_ip "$_member_plane" "$_member_name"
done < <(members_of "$QUORUM_NAMESPACE" "$QUORUM_NAME")
assert "appliedImage is the 5.1 digest pin" test "$(applied_image)" = "$ETCD_IMAGE_V3"
assert "appliedVersion is $ETCD_DELIVERED_V3" test "$(applied_version)" = "$ETCD_DELIVERED_V3"
assert "member list ends at $MEMBER_COUNT voters, no learners" \
  bash -c "echo '$(voters_json)' | jq -e '(.members | length) == $MEMBER_COUNT and ([.members[] | select(.isLearner)] | length) == 0' >/dev/null"

finish

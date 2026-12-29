#!/usr/bin/env bash
# E2E suite: update — roll cluster1 up the OCP payload etcd ladder under the
# MEASURED version model (#44, ADR-0042), exercising BOTH update mechanics
# on real images, under one continuous writer. Classification keys on the
# measured etcd line (ADR-0042 M6): replacement iff the etcd version
# crosses a major or minor; etcd patch moves and delivered-only moves are
# in-place. Every act goes through the canary gate first — no restart or
# replacement starts unless ImageVerified=True (M4):
#
# THE REAL-VERSION ACT PAIRS ARE RESOLVED AT RUN START, never written
# here (#71): the pairs file (state/operand-pairs.env; host-side `make
# update-pairs` = `scripts/operand-pin.sh pairs`) holds ONE continuous chain
# walked by one quorum, resolved from the Cincinnati graphs (nodes + edges =
# compatible endpoints) with etcd MEASURED on every release:
#
#   bottom  V0       created at the first channel's resolved release
#   A1  V0@ref     -> V0@respin delivered V0 -> V0+1                in place
#   A2  V0@respin  -> V0@ref    delivered V0+1 -> V0+2              in place
#       (A1/A2 are SYNTHETIC respins, ADR-0038 ND7: the same digest under a
#       second repository name — a new reference, never new content)
#   A3  V0         -> PF        REPLACE    a cross-channel step whose measured
#                                          etcd crosses a minor (the WAL line)
#   A4  PF         -> V1        PATCH      an in-channel z-edge whose measured
#                                          etcd differs at the patch level: in place
#   A5  V1         -> V2        DELIVERED-ONLY  same measured etcd, another
#                                          release: the image swap restarts
#                                          the pods, nothing else
#
# V0/V1/V2 are the registry channels in ladder order (scripts/lib.sh), PF an
# older release of V1's channel; every version number and etcd line below is
# the RESOLVED value. Each pair act asserts its classification OUTCOME from
# the measured delta — the mechanic is a function of the etcd versions,
# recomputed here independently of the resolver — and the suite FAILS
# CLOSED when the file is absent, stale (older than OPERAND_PAIRS_MAX_AGE_H,
# default 24 h), or lacks a valid pair for an act. A run on the committed
# CACHE (OPERAND_PIN_OFFLINE=1 when resolving) says so at the start and
# again at the end; a cache run never passes for a fresh resolution.
#
# Legacy acts whose pairing source changed: A3 (was V0->V1, now the
# resolved replace pair V0->PF), A4 (was the synthetic V1->V1@respin patch
# rung — ADR-0038 ND7 "no same-minor image pair exists upstream" — now a
# REAL in-channel patch pair) and A5 (was V1@respin->V2, now the resolved
# delivered-only pair); R1/R3/L2 read the resolved V0/V1/V2. A1/A2 stay
# synthetic. In-place acts assert member IDs unchanged, the same placement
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
#   L0  the empty-version window (#44): one member's pod is deleted;
#       while MembersReady=False every OTHER member's serverVersion
#       stays populated (the !allReady pass persists stamps), the down
#       Member's stamp empties with its pod, and the stamp returns no
#       later than PodRunning=True.
#   L2  the floor witness (#44, replaces the deleted L1 — there is no
#       declaration to lie about): from the top rung, spec.image is
#       patched to the 4.20 digest with delivered unchanged — admitted
#       as a legal respin, then REFUSED before any restart:
#       ImageVerified=False/BelowObservedVersion, measuredImage names
#       {V0, 3.5.x}, and the member/pod identity snapshot is IDENTICAL.
#       Reverting the image restores ImageVerified=True, still identical.
#   T0  the #48 init-only witness: the branch member-operator image is
#       rebuilt and redeployed over the standing healthy quorum (make
#       images && make deploy semantics) — zero member pod deletions,
#       zero writer failures, serverVersion populated throughout — then
#       one hand-deleted pod comes back stamped.
#   T1  the #48 coordinated-drift witness: all three member pods are
#       tampered (the pod-template-hash record removed — the API-executable
#       tamper; pod-spec env vars are immutable); each Member reports
#       PodTemplateStale while its pod keeps serving, then control's
#       drift sequencer restarts them ONE at a time, leader last, raft
#       IDs and claims intact, conditions clearing as each returns.
#   R1  conservative-wins witness on a second 1-member quorum at V0:
#       delivered patch-only + the measured etcd crossing a minor => REPLACE, proven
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
# declaration-ahead-of-delivery, etcdVersion absent from the served CRD
# schema — the field is gone, not merely rejected — and dataplanes absent
# the same way) and a verify-equivalent tail. Self-contained: re-creates
# cluster1 at the chain's bottom (V0) and leaves it healthy at the top
# rung (V2) for destroy.sh, which the chain runs next.
set -euo pipefail
# The act-pairs label below replaces lib.sh's generic cache-pins label.
export OPERAND_PINS_LABEL_SKIP=1
source "$(dirname "$0")/lib.sh"
# The creation-canary observer shared with the AWS suite (#15).
source "$(dirname "$0")/../canary-verdict.sh"

# Resolved act pairs (host: make update-pairs): validates the chain, prints
# the source label (live | CACHE), and re-points V0/V1/V2 (and PF) at the
# resolved releases.
act_pairs_load

MGMT="$(kctx mgmt)"
MEMBER_COUNT=3
# Scratch quorums. No quorum declares a port (#36, ADR-0043): the operator
# picks each one's VIP port and the suite reads it back from status.endpoint.
R1="update-r1"
R3="update-r3"
# Synthetic respin declarations (ADR-0038 ND7): each respin act declares
# the next patch number; the image content never changes.
PATCH_V0_A="$ETCD_DELIVERED_PATCH" # V0+1 — onto the V0 respin (A1)
PATCH_V0_B="$(bump_patch "$ETCD_DELIVERED_V0" 2)" # V0+2: back onto the registry reference (A2)
PATCH_R1="$(bump_patch "$ETCD_DELIVERED_V0" 3)" # V0+3: the R1 witness's conservative-wins write
PATCH_R3="$PATCH_R1"               # R3: the same write on a 3-member quorum
# One canary verdict's budget: the suite's existing L2 verdict wait (the
# operator's 180 s canary deadline, updateGateTimeout, plus a pass). The
# creation-canary gate and both L2 verdict waits read it.
CANARY_VERDICT_BUDGET=240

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
    printf 'FAIL  %s (denied without naming %q) — denial output: %s\n' "$desc" "$want" "$out"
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
    uid="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" -o jsonpath='{.metadata.uid}')"
    claims="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get pvc -o name 2>/dev/null | grep -F "/$member-" | sort | paste -sd, - || true)"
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

count_distinct_members() { # <text> — distinct members named by "Deleted the pod of member <m> …" lines
  printf '%s\n' "$1" | sed -n 's/.*Deleted the pod of member //p' | cut -d' ' -f1 | sort -u | wc -l || true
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
    hits="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" logs "$member" -c etcd --since-time="$2" 2>/dev/null \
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

declare_update() { # <image> <delivered>
  local patch="{\"spec\":{\"image\":\"$1\",\"deliveredVersion\":\"$2\"}}"
  log "declaring image ${1##*@} / delivered $2 (the canary measures the etcd line)"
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
# still failed after its retry budget: five attempts, ~35 s in all).
writer_failures() {
  grep -c write-failure "$RESULTS" 2>/dev/null || true
}

# replacing_drove_the_move <reasons-log> — True/Replacing was observed,
# and every True/InPlaceRolling sample comes AFTER the last
# True/Replacing one: the replacement mechanic drove the whole move. A
# TRAILING in-place sample is legitimate operator behavior, not a
# mis-verdict: once a roll's work is done but the applied state has not
# advanced, the leftover distance (delivered-only patch, the etcd line
# already satisfied by the replacement itself) classifies in place and
# restarts nothing (observed live: R1's single-voter replacement logged
# one True/InPlaceRolling sample as its last in-flight observation,
# right before Completed; #42 d09cb54). An in-place sample BETWEEN two
# replacements is the mid-roll re-classification defect (ADR-0040 F5.1)
# and fails — on a single voter the first and last Replacing samples
# bracket the same replacement, so the #42 R1 shape is unchanged.
replacing_drove_the_move() {
  grep -q 'True/Replacing' "$1" || return 1
  local last_replacing first_inplace
  last_replacing="$(grep -n 'True/Replacing' "$1" | tail -1 | cut -d: -f1 || true)"
  first_inplace="$(grep -n -m1 'True/InPlaceRolling' "$1" | cut -d: -f1)"
  [ -z "$first_inplace" ] || [ "$first_inplace" -gt "$last_replacing" ]
}

# writer_recovered <label> — wait until the writer has ACKNOWLEDGED a
# write made after this call (the quorum's counter, read from the
# members, passes its current value). Writes are sequential, so every
# failed put that preceded that write has already appended its record:
# the act's outage is complete in the results file. An act's completion
# signals (applied advanced, QuorumHealthy=True) do not cover the write
# path — in run 5 of the #44 branch tier every in-place act's writer
# outage outlived them, by 8 s (A1) to 62 s (the since-retired A6, whose tail ran through
# L0 and L2 into T0). Bounded: a write path that never recovers fails
# the suite.
writer_recovered() {
  local label="$1" v0 v deadline
  deadline=$(( $(date +%s) + 300 ))
  v0=""
  while :; do
    v="$(etcd_client "$CERTDIR" "$(current_endpoints)" get counter --print-value-only 2>/dev/null || true)"
    if [ -z "$v0" ]; then
      v0="$v"
    elif [ -n "$v" ] && [ "$v" -gt "$v0" ]; then
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "[$label] the writer acknowledged no write within 300s (counter stuck at '${v:-unreadable}'): the write path never recovered"
    fi
    sleep 2
  done
}

# assert_writer_bounded <label> <before-count> <windows> — the writer's
# availability budget: at most 3 hard failures per controlled member
# restart window, the single-window budget the single-event suites
# (readvertise, consumer) established. Counted per act so a runaway act
# cannot hide inside a healthy total — and counted only once the write
# path has recovered (writer_recovered), so the act's whole outage,
# including the tail past its completion signals, is charged to the act
# and the next act's baseline starts on a working write path.
assert_writer_bounded() {
  local label="$1" before="$2" windows="$3" delta
  writer_recovered "$label"
  delta=$(( $(writer_failures) - before ))
  assert "[$label] writer failures bounded (got $delta over $windows restart window(s))" \
    test "$delta" -le $((3 * windows))
}

act_in_place() { # <label> <image> <delivered> <expected-etcd>
  local label="$1" image="$2" delivered="$3" expected="$4"
  log "act $label: IN-PLACE move to ${image##*@} (delivered $delivered)"
  local since before_ids before_snap before_placement before_wfail
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  before_ids="$(member_ids)"
  before_snap="$(member_snapshot)"
  before_placement="$(placement_snapshot)"
  before_wfail="$(writer_failures)"
  start_reason_poller "$QUORUM_NAME"
  declare_update "$image" "$delivered"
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
  assert "[$label] ImageVerified=True after the roll (the gate admitted the image)" \
    bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"ImageVerified\")].status}')\" = True ]"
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
  assert "[$label] ImageVerified=True after the roll (the gate admitted the image)" \
    bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"ImageVerified\")].status}')\" = True ]"
  assert "[$label] Updating/Replacing drove the move (any in-place sample only trails the finished roll)" \
    replacing_drove_the_move "$REASONS_LOG"
  # The trailing in-place sample is admitted only because that pass
  # restarts nothing: prove it, as R3 does (MemberReplacedInPlace is
  # recorded on every in-place restart).
  assert "[$label] no member was restarted in place (no in-place successor across the WAL line)" \
    test "$(count_matches "$oplog" "replaced in place")" = 0
  assert_writer_bounded "$label" "${BEFORE_WFAIL:-0}" "$MEMBER_COUNT"
  assert_all_report "$label" "$expected"
  assert_placement "after $label"
}

# --- witness helpers (#44/#48, ADR-0042) -------------------------------------

# quorum_identity — everything a refused image must leave untouched: one
# "<member> <member-uid> <pod-uid> <etcd-restarts>" line per settled
# member (sorted), plus the raft IDs and appliedImage. The L2 floor
# witness compares this before, during and after the refusal.
quorum_identity() {
  local plane member uid poduid restarts
  while read -r plane member; do
    [ -n "$member" ] || continue
    uid="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" -o jsonpath='{.metadata.uid}')"
    poduid="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get pod "$member" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
    restarts="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get pod "$member" \
      -o jsonpath='{.status.containerStatuses[?(@.name=="etcd")].restartCount}' 2>/dev/null || true)"
    printf '%s %s %s %s\n' "$member" "$uid" "${poduid:-none}" "${restarts:-0}"
  done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME") | sort
  printf 'IDS %s\n' "$(member_ids)"
  printf 'IMG %s\n' "$(applied_image)"
}

# t0_snapshot — the standing quorum as the #48 init-only witness sees it:
# one "<member> <pod-uid> <etcd-restarts> <stamp> <serverVersion>" line
# per settled member (sorted). An operator rollout must return the SAME
# string: no pod deleted, no container restarted, no stamp or observed
# version lost.
t0_snapshot() {
  local plane member poduid restarts stamp serverver
  while read -r plane member; do
    [ -n "$member" ] || continue
    poduid="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get pod "$member" -o jsonpath='{.metadata.uid}')"
    restarts="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get pod "$member" \
      -o jsonpath='{.status.containerStatuses[?(@.name=="etcd")].restartCount}')"
    stamp="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" -o jsonpath='{.status.etcdVersion}')"
    serverver="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
      -o jsonpath="{.status.memberStatuses[?(@.name==\"$member\")].serverVersion}")"
    printf '%s %s %s %s %s\n' "$member" "$poduid" "${restarts:-0}" "${stamp:-none}" "${serverver:-none}"
  done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME") | sort
}

# canary_pods — etcd-version canary pods left in the quorum's namespace
# on any plane (the canary label is the operator's own). Empty = none.
canary_pods() {
  local dp found=""
  for dp in "${DATA_PLANES[@]}"; do
    found+="$(kubectl --context "$(kctx "$dp")" -n "$(quorum_ns)" get pods \
      -l etcd-multicluster.managed.openshift.io/canary=etcd-version -o name 2>/dev/null || true)"
  done
  printf '%s' "$found"
}

# wait_stamped_return <label> <plane> <member> <old-pod-uid> [expected] —
# wait for the member's replacement pod and assert its pod-start stamp
# lands NO LATER than PodRunning=True: the member operator writes the
# stamp and the condition from the same status pass, so the first sample
# reporting the NEW pod running must already carry it (#44, ADR-0042
# §6.2). With <expected>, the stamp must equal it.
wait_stamped_return() {
  local label="$1" plane="$2" member="$3" olduid="$4" want="${5:-}"
  local deadline=$(( $(date +%s) + 600 )) poduid line running version
  while :; do
    poduid="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get pod "$member" \
      -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
    if [ -n "$poduid" ] && [ "$poduid" != "$olduid" ]; then
      line="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" \
        -o jsonpath='{.status.conditions[?(@.type=="PodRunning")].status} {.status.etcdVersion}')"
      running="${line%% *}"; version="${line#* }"
      if [ "$running" = True ]; then
        if [ -n "$want" ]; then
          assert "[$label] $member's stamp returned no later than PodRunning=True (etcdVersion=${version:-EMPTY}, want $want)" \
            test "$version" = "$want"
        else
          assert "[$label] $member's stamp returned no later than PodRunning=True (etcdVersion=${version:-EMPTY})" \
            test -n "$version"
        fi
        return 0
      fi
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "[$label] $member did not return running on a new pod within 600s"
    fi
    sleep 1
  done
}

# label_waker_start/stop — pin the control operator's observe cadence for
# the L0 window: every label write is an EtcdCluster update event, so the
# reconciler runs within seconds instead of on the 30 s steady requeue.
# Without it a member's pod-missing window — the member operator
# recreates the pod within seconds — can open and close between control
# passes, leaving MembersReady=False unobserved.
label_waker_start() {
  (
    i=0
    while :; do
      i=$((i + 1))
      kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" label etcdcluster "$QUORUM_NAME" \
        eqo-l0-wake="$i" --overwrite >/dev/null 2>&1 || true
      sleep 2
    done
  ) &
  WAKER_PID=$!
}
label_waker_stop() {
  if [ -n "${WAKER_PID:-}" ]; then
    kill "$WAKER_PID" 2>/dev/null || true
    wait "$WAKER_PID" 2>/dev/null || true
    WAKER_PID=""
  fi
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" label etcdcluster "$QUORUM_NAME" \
    eqo-l0-wake- >/dev/null 2>&1 || true
}

# no_member_stale — no Member of cluster1 carries PodTemplateStale=True
# (the T1 roll's completion condition).
no_member_stale() {
  local plane member stale
  while read -r plane member; do
    [ -n "$member" ] || continue
    stale="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" \
      -o jsonpath='{.status.conditions[?(@.type=="PodTemplateStale")].status}' 2>/dev/null || true)"
    if [ "$stale" = True ]; then return 1; fi
  done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
  return 0
}

# t1_sampler_start <member:plane:pod-uid>... — the T1 witness's recorder:
# once a second, per member, its pod uid, whether its pod is down
# (missing or not Running) and its PodTemplateStale flag; one quorum-health
# line per sample. The invariants are checked online and recorded as
# tagged lines (the subshell cannot touch the parent's failure count):
# REPORT at the first all-stale sample with every pod still serving (the
# report phase), CHANGE at each member's first pod identity change (the
# restart-order witness), V2D when two members are down in one sample
# (the one-at-a-time violation).
t1_sampler_start() {
  T1_LOG="$(mktemp /tmp/quorum-update-t1-XXXXXX)"
  : > "$T1_LOG"
  (
    declare -A preuid changed
    for t in "$@"; do preuid["${t%%:*}"]="${t##*:}"; done
    n=0
    reported=0
    while :; do
      n=$((n + 1))
      # Sample QuorumHealthy BEFORE the per-member pod reads (and emit it after)
      # so a drift restart that fires mid-iteration cannot record H False ahead
      # of CHANGE for the restarted pod.
      qh="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
        -o jsonpath='{.status.conditions[?(@.type=="QuorumHealthy")].status}' 2>/dev/null || true)"
      down=0; stalecount=0; changedcount=0
      for t in "$@"; do
        m="${t%%:*}"; rest="${t#*:}"; p="${rest%%:*}"
        state="$(kubectl --context "$(kctx "$p")" -n "$(quorum_ns)" get pod "$m" \
          -o jsonpath='{.metadata.uid} {.status.phase} {.metadata.deletionTimestamp}' 2>/dev/null || true)"
        if [ -z "$state" ]; then
          pud="-"; d=1; del=""
        else
          read -r pud ph del <<< "$state"
          if [ "$ph" = Running ] && [ -z "$del" ]; then d=0; else d=1; fi
        fi
        st="$(kubectl --context "$(kctx "$p")" -n "$(quorum_ns)" get member "$m" \
          -o jsonpath='{.status.conditions[?(@.type=="PodTemplateStale")].status}' 2>/dev/null || true)"
        if [ "$st" = True ]; then s=1; else s=0; fi
        printf 'S %d M %s %s %d %d\n' "$n" "$m" "$pud" "$d" "$s" >> "$T1_LOG"
        down=$((down + d)); stalecount=$((stalecount + s))
        if [ "$pud" != "${preuid[$m]}" ] || [ -n "$del" ]; then
          changedcount=$((changedcount + 1))
          if [ -z "${changed[$m]:-}" ]; then
            changed[$m]=1
            printf 'CHANGE %d %s\n' "$n" "$m" >> "$T1_LOG"
          fi
        fi
      done
      printf 'S %d H %s\n' "$n" "${qh:-unknown}" >> "$T1_LOG"
      if [ "$down" -gt 1 ]; then
        printf 'V2D %d %d members down\n' "$n" "$down" >> "$T1_LOG"
      fi
      if [ "$stalecount" -eq "$#" ] && [ "$reported" -eq 0 ]; then
        if [ "$down" -eq 0 ] && [ "$changedcount" -eq 0 ]; then
          reported=1
          printf 'REPORT %d\n' "$n" >> "$T1_LOG"
        fi
      fi
      sleep 1
    done
  ) &
  T1_PID=$!
}
t1_sampler_stop() {
  kill "$T1_PID" 2>/dev/null || true
  wait "$T1_PID" 2>/dev/null || true
  T1_PID=""
}

# --- scratch quorums (R1 witness) --------------------------------------------

create_scratch_quorum() { # <name> [members]
  # No planes are named (ADR-0039): a fresh 1-member quorum lands on the
  # least-loaded Ready plane (#53, ADR-0048 — with cluster1 settled on
  # three planes that is the fleet's least-loaded fourth plane, not dp1
  # by name), and its conservative replacement moves it onto another
  # plane, which is exactly what the R1 witness wants (a same-plane
  # replacement needs no spare, ND8/ND9). A 3-member one (R3) spreads
  # over three planes shared with cluster1 (ND10: planes are shared
  # hosting).
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $1
spec:
  members: ${2:-1}
  image: ${ETCD_IMAGE_V0}
  deliveredVersion: "${ETCD_DELIVERED_V0}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
EOF
  wait_for "$1 QuorumHealthy=True" 300 bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $1 \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
}

delete_scratch_quorum() { # <name>
  # The scratch quorum's plane namespace is its identity (#54): read it while
  # the CR can still report it. Empty means it never projected, so there is no
  # namespace or node data to wait out.
  local scratch_ns dp
  scratch_ns="$(fleet_ns "$QUORUM_NAMESPACE" "$1")"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$1" \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
  wait_for "$1 EtcdCluster removed" "$CLEANUP_BUDGET_S" bash -c "
    ! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$1' 2>/dev/null"
  [ -n "$scratch_ns" ] || return 0
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $scratch_ns gone on $dp" "$CLEANUP_BUDGET_S" bash -c "
      ! kubectl --context $(kctx "$dp") get namespace '$scratch_ns' 2>/dev/null"
  done
  clean_member_data "$scratch_ns"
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
# Every resolved rung's composed index is served (both arches read back):
# a live resolution of a release the registry has not seen is published
# by the host-side `make update-pairs` (operand-pin.sh pairs --publish).
_reg_read="$(registry_read_host)" || fail "no kind-network address for the local registry — run clusters-up/registry-up"
for _rung in PF V0 V1 V2; do
  _idx="ACT_${_rung}_INDEX"
  index_verify "$_reg_read/$OPERAND_REPO_NAME" "${!_idx}" --tls-verify=false \
    || fail "the $_rung rung ${!_idx} is not served by the local registry (both arches) — run 'make update-pairs' on the host (publishes the resolved rungs), then 'make respin' (the respin references follow the RESOLVED rungs), then retry"
done
log "every resolved rung is served by the local registry (both arches read back)"
d="$ETCD_IMAGE_V0_DIGEST" # the V0 respin: A1/A2 move onto it
curl -sf -o /dev/null \
  -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json' \
  "http://$(registry_api):5000/v2/etcd-operand-respin/manifests/$d" \
  || fail "respin $d not published — the respin references follow the RESOLVED rungs, so the order is: 'make update-pairs' (host) -> 'make respin' -> retry; 'make images' run BEFORE 'make update-pairs' respins the cache's rungs, not the resolved ones (OPERAND_PAIRS_FILE, default state/operand-pairs.env)"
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
# Clean slate: cluster1 at the chain's bottom, the first channel's resolved release (V0).
# ============================================================================
standing="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)"
if [ -n "$standing" ]; then
  log "deleting standing EtcdClusters: $(echo "$standing" | tr '\n' ' ')"
  # Each standing quorum's identity, read while its CR can still report it
  # (#54): the plane namespaces and the node data dirs are keyed by it, and
  # both become unreadable off the CR once it is deleted.
  stale_fns="$(for cr in $standing; do fleet_ns "$QUORUM_NAMESPACE" "${cr##*/}"; done | sort -u)"
  # shellcheck disable=SC2086 # one object name per word
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete $standing --wait=false >/dev/null
  wait_for "standing EtcdClusters removed" "$CLEANUP_BUDGET_S" bash -c "
    [ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -o name 2>/dev/null)\" ]"
  for fn in $stale_fns; do
    [ -n "$fn" ] || continue
    for dp in "${DATA_PLANES[@]}"; do
      wait_for "namespace $fn gone on $dp" "$CLEANUP_BUDGET_S" bash -c "
        ! kubectl --context $(kctx "$dp") get namespace '$fn' 2>/dev/null"
    done
    clean_member_data "$fn"
  done
fi

# --- the creation-canary gate (#15) -------------------------------------------
# The creation canary is asynchronous and report-only (OD-5): the quorum
# goes healthy and applies V0 while ImageVerified is still absent or
# Unknown/Measuring and measuredImage is unset (two kind runs sampled
# exactly that and then moved straight on to A1's spec.image write). The
# gate waits — bounded by CANARY_VERDICT_BUDGET — for the verdict on the
# fixture THIS run created (UID and generation from the create response),
# decides on one coherent object read (canary-verdict.sh), and asserts on
# that same read. Anything but a converging pending — a refusal, a timeout,
# a failed read, a replaced or mutated object, a stale verdict or a wrong
# measurement — stops the suite before the first spec mutation. Pod stamps
# are asserted separately and never stand in for the measurement.

# bottom_read <timeout-s> — the one EtcdCluster read the gate decides on,
# on the management cluster, its GET bounded by the observer's remaining
# budget. Refuses (no request at all) without a positive whole-second
# bound: kubectl reads --request-timeout=0 as "no timeout".
bottom_read() {
  case "${1:-}" in ""|0*|*[!0-9]*) return 2 ;; esac
  kubectl --context "$MGMT" --request-timeout="${1}s" -n "$QUORUM_NAMESPACE" \
    get etcdcluster "$QUORUM_NAME" -o json
}

# bottom_canary_gate — wait for the creation canary's verdict, assert both
# halves of the measurement on the gate's final read, fail closed. assert()
# only counts a FAIL row, so the gate keeps each assertion's own result: a
# failure of either one stops the suite even when the wait said verified.
bottom_canary_gate() {
  local verified=1 v_ok=1 m_ok=1
  canary_wait_verified "[bottom]" "$CANARY_VERDICT_BUDGET" "$BOTTOM_UID" "$BOTTOM_GEN" \
    "$ETCD_IMAGE_V0" "$ETCD_VERSION_V0" bottom_read || verified=0
  canary_json_verified "$CANARY_WAIT_JSON" "$BOTTOM_UID" "$BOTTOM_GEN" || v_ok=0
  canary_json_measured "$CANARY_WAIT_JSON" "$ETCD_IMAGE_V0" "$ETCD_VERSION_V0" || m_ok=0
  assert "[bottom] ImageVerified=True/Verified (the canary measured the bottom rung digest at creation)" \
    test "$v_ok" -eq 1
  assert "[bottom] measuredImage records the bottom rung digest at etcd $ETCD_VERSION_V0" \
    test "$m_ok" -eq 1
  if [ "$verified" -ne 1 ] || [ "$v_ok" -ne 1 ] || [ "$m_ok" -ne 1 ]; then
    dump_artifacts || true
    fail "[bottom] creation canary not verified (wait=$verified ImageVerified-assertion=$v_ok measuredImage-assertion=$m_ok): $CANARY_WAIT_DIAG — stopping before the first spec mutation (A1)"
  fi
  log "ready: [bottom] creation canary $CANARY_WAIT_DIAG"
}

log "creating $QUORUM_NAME at the chain's bottom, V0 (etcd $ETCD_VERSION_V0 / delivered $ETCD_DELIVERED_V0)"
# create, not apply: the clean slate above leaves no $QUORUM_NAME, and the
# response is the fixture's identity — the UID and generation the canary
# gate must see again.
BOTTOM_CREATED="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - \
  -o jsonpath='{.metadata.uid} {.metadata.generation}' <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_NAME
spec:
  members: $MEMBER_COUNT
  image: ${ETCD_IMAGE_V0}
  deliveredVersion: "${ETCD_DELIVERED_V0}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
EOF
)"
read -r BOTTOM_UID BOTTOM_GEN _ <<< "$BOTTOM_CREATED"
if [ -z "${BOTTOM_UID:-}" ] || [ -z "${BOTTOM_GEN:-}" ]; then
  fail "the create response for $QUORUM_NAME carried no UID/generation (got '$BOTTOM_CREATED')"
fi
log "created $QUORUM_NAME uid=$BOTTOM_UID generation=$BOTTOM_GEN"
wait_healthy 300
wait_applied "$ETCD_IMAGE_V0" "$ETCD_DELIVERED_V0" 120

CERTDIR="$(cert_dir_for "$QUORUM_NAME")"
ENDPOINTS="$(current_endpoints)"
assert_placement "bottom-rung launch"
assert "[bottom] placement settled (current counts spec.members, equals target)" \
  placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"
assert "[bottom] appliedImage is the bottom rung digest pin" test "$(applied_image)" = "$ETCD_IMAGE_V0"
assert "[bottom] appliedVersion is $ETCD_DELIVERED_V0" test "$(applied_version)" = "$ETCD_DELIVERED_V0"
# The canary measured spec.image at creation (OD-5: report only, never a
# creation gate — so the SUITE waits for it, bounded, before A1 moves
# spec.image) and every founding pod stamped its version at start.
bottom_canary_gate
while read -r _bottom_plane _bottom_member; do
  [ -n "$_bottom_member" ] || continue
  assert "[bottom] $_bottom_member's pod-start stamp is $ETCD_VERSION_V0" \
    bash -c "[ \"\$(kubectl --context $(kctx "$_bottom_plane") -n $(quorum_ns) get member $_bottom_member \
        -o jsonpath='{.status.etcdVersion}')\" = '$ETCD_VERSION_V0' ]"
  assert "[bottom] $_bottom_member's serverVersion matches its stamp" \
    bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.memberStatuses[?(@.name==\"$_bottom_member\")].serverVersion}')\" = '$ETCD_VERSION_V0' ]"
done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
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
  pod_ip="$(kubectl --context "$(kctx "$1")" -n "$(quorum_ns)" get member "$2" -o jsonpath='{.status.podIP}')"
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
"$(dirname "$0")/writer.sh" "$CERTDIR" "$(quorum_endpoint "$QUORUM_NAMESPACE" "$QUORUM_NAME")" "$RESULTS" &
WRITER_PID=$!
cleanup() {
  kill -TERM "${WRITER_PID:-}" "${REASON_PID:-}" "${WAKER_PID:-}" "${T1_PID:-}" 2>/dev/null || true
  # L0's cordon must not survive the suite: a later run's member pods
  # would be unschedulable on the cordoned node.
  if [ "${L0_UNCORDONED:-1}" -eq 0 ] && [ -n "${L0_NODE:-}" ]; then
    kubectl --context "$(kctx "$L0_PLANE")" uncordon "$L0_NODE" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
log "writer started (pid $WRITER_PID)"

# ============================================================================
# run_pair_act <label> <class> <image> <delivered> <from-etcd> <to-etcd> —
# one RESOLVED pair act. The expected mechanic is computed here from the
# MEASURED etcd delta (never from a version written in this suite) and
# must equal the class's required mechanic AND the one the resolver
# recorded; the act then runs the mechanic the delta dictates.
# ============================================================================
run_pair_act() {
  local label="$1" class="$2" image="$3" delivered="$4" from="$5" to="$6" mech want recorded up
  mech="$(etcd_mechanic "$from" "$to")"
  up="${class^^}"
  case "$class" in
    patch|delivered) want=in-place ;;
    replace)         want=replace ;;
    *) fail "unknown pair class $class" ;;
  esac
  recorded="ACT_${up}_MECHANIC"
  log "act $label: the resolved $class pair — etcd $from -> $to is a '$(etcd_delta "$from" "$to")' move (the resolver recorded: ${!recorded})"
  assert "[$label] the resolved $class pair classifies $want by its measured etcd delta ($from -> $to)" \
    test "$mech" = "$want"
  assert "[$label] the suite's own classification equals the resolver's recorded mechanic" \
    test "$mech" = "${!recorded}"
  case "$mech" in
    in-place) act_in_place "$label" "$image" "$delivered" "$to" ;;
    replace)
      start_replace_act
      declare_update "$image" "$delivered"
      finish_replace_act "$label" "$image" "$delivered" "$to" ;;
    *) fail "[$label] the resolved pair classifies '$mech' (not a legal forward move)" ;;
  esac
}

# ============================================================================
# A1: V0@ref -> V0@respin, delivered V0 -> V0+1 — in place.
# SYNTHETIC rung (ADR-0038 ND7): the respin is the same digest under a
# second repository name; only the reference and the declaration move.
# ============================================================================
log "act A1 rung note: SYNTHETIC — $ETCD_IMAGE_V0_RESPIN is the V0 digest under the respin repository"
act_in_place A1 "$ETCD_IMAGE_V0_RESPIN" "$PATCH_V0_A" "$ETCD_VERSION_V0"

# A2: V0@respin -> V0@ref, delivered V0+1 -> V0+2 — in place.
log "act A2 rung note: SYNTHETIC — back onto the registry reference of the same digest"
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
  bash -c "! kubectl --context $(kctx "$S1_EVAC") get namespace '$(quorum_ns)' 2>/dev/null"
# Join-first: the quorum never loses a voter, so the one window is the
# VIP's retarget off the evacuee's endpoint.
assert_writer_bounded "S1" "$S1_WFAIL_BEFORE" 1
assert_placement "after S1 (the gap-path evacuation)"
# Re-register the evacuated plane: the later acts replace on the members'
# own planes and need no spare, but the fleet must end whole.
"$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$S1_EVAC" >/dev/null
wait_for "S1: re-registered Dataplane $S1_EVAC Ready" 180 bash -c "
  [ \"\$(kubectl --context $MGMT get dataplane '$S1_EVAC' \
      -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"

# ============================================================================
# A3: V0 -> PF, delivered V0+2 -> PF's release — the REPLACE pair (a
# cross-channel step whose measured etcd crosses a minor: the real WAL-line
# crossing; the delivered minor is admission ordering only, #44).
# ============================================================================
log "act A3: the REPLACE pair — $ACT_V0_VERSION -> $ACT_PF_VERSION (graph link: $ACT_REPLACE_LINK)"
run_pair_act A3 replace "$ETCD_IMAGE_PF" "$ETCD_DELIVERED_PF" "$ETCD_VERSION_V0" "$ETCD_VERSION_PF"

# ============================================================================
# A4: PF -> V1 — the PATCH pair (an in-channel z-edge whose measured etcd
# differs at the patch level), in place. REAL: both ends are official
# releases (ADR-0038 ND7's synthetic respin rung is retired for this act).
# ============================================================================
log "act A4: the PATCH pair is REAL — $ACT_PF_VERSION -> $ACT_V1_VERSION (graph link: $ACT_PATCH_LINK)"
run_pair_act A4 patch "$ETCD_IMAGE_V1" "$ETCD_DELIVERED_V1" "$ETCD_VERSION_PF" "$ETCD_VERSION_V1"

# A5: V1 -> V2 — the DELIVERED-ONLY pair, IN PLACE (#44, ADR-0042 M6): the
# two releases measure the SAME etcd, so the image swap restarts the pods
# on the new digest and nothing else moves.
log "act A5 rung note: the DELIVERED-ONLY pair (link $ACT_DELIVERED_LINK) — the image swap is the only restart"
run_pair_act A5 delivered "$ETCD_IMAGE_V2" "$ETCD_DELIVERED_V2" "$ETCD_VERSION_V1" "$ETCD_VERSION_V2"

# ============================================================================
# L0: the empty-version window (#44, ADR-0042 §6.2/OD-3). One member's pod
# is deleted; the member operator empties its stamp (the podIP lifecycle:
# no pod, no stamp) and writes PodRunning=False, and control's !allReady
# pass must keep every OTHER member's serverVersion populated (before #44
# it emptied all of them). The member operator recreates the pod within
# ~2 s — faster than any observe cadence — so the label waker alone
# cannot keep the window from opening and closing between control passes
# (found in the #44 branch tier: MembersReady=False was never observed).
# The member's node is therefore CORDONED before the delete: the
# recreation lands Unschedulable/Pending, which holds PodRunning=False
# and the empty stamp (the stamp certifies a pod that finished its
# etcd-version init container) until control's pass observes the window;
# the uncordon after the sampled rounds lets the window close. The stamp
# must return no later than PodRunning=True.
# ============================================================================
log "act L0: the empty-version window — deleting one member's pod"
L0_PLANE=""; L0_MEMBER=""; L0_OTHERS=()
while read -r plane member; do
  [ -n "$member" ] || continue
  if [ -z "$L0_MEMBER" ]; then L0_PLANE="$plane"; L0_MEMBER="$member"; else L0_OTHERS+=("$plane:$member"); fi
done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
[ -n "$L0_MEMBER" ] || fail "L0: no settled members found"
L0_NODE="$(kubectl --context "$(kctx "$L0_PLANE")" -n "$(quorum_ns)" get pod "$L0_MEMBER" -o jsonpath='{.spec.nodeName}')"
[ -n "$L0_NODE" ] || fail "L0: $L0_MEMBER's pod has no node assigned"
L0_UNCORDONED=0
l0_uncordon() {
  if [ "$L0_UNCORDONED" -eq 0 ]; then
    kubectl --context "$(kctx "$L0_PLANE")" uncordon "$L0_NODE" >/dev/null 2>&1 || true
    L0_UNCORDONED=1
  fi
}
log "act L0: deleting $L0_MEMBER's pod on $L0_PLANE (the others keep serving; $L0_NODE cordoned to hold the window)"
L0_OLD_UID="$(kubectl --context "$(kctx "$L0_PLANE")" -n "$(quorum_ns)" get pod "$L0_MEMBER" -o jsonpath='{.metadata.uid}')"
L0_BEFORE_IDS="$(member_ids)"
L0_WFAIL_BEFORE="$(writer_failures)"
label_waker_start
kubectl --context "$(kctx "$L0_PLANE")" cordon "$L0_NODE"
kubectl --context "$(kctx "$L0_PLANE")" -n "$(quorum_ns)" delete pod "$L0_MEMBER" --wait=false >/dev/null
wait_for "L0: MembersReady=False (the window opened)" 120 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"MembersReady\")].status}')\" = False ]"
L0_SAMPLES=0
L0_UNMEASURED=0
while :; do
  L0_STATUS="$(q_field "$QUORUM_NAME" '{.status.conditions[?(@.type=="MembersReady")].status}')"
  if [ "$L0_STATUS" = True ]; then break; fi
  L0_SAMPLES=$((L0_SAMPLES + 1))
  if [ "$L0_SAMPLES" -gt 30 ]; then fail "L0: MembersReady never returned to True (last: $L0_STATUS)"; fi
  for om in "${L0_OTHERS[@]}"; do
    assert "[L0] ${om#*:}'s serverVersion stays populated while $L0_MEMBER is down (the !allReady pass persists stamps)" \
      bash -c "[ -n \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
          -o jsonpath='{.status.memberStatuses[?(@.name==\"${om#*:}\")].serverVersion}')\" ]"
  done
  # The stamp-empty half of the window, read from ONE Member status
  # object: the member operator writes podIP and the stamp from the same
  # pod in the same status pass (the podIP lifecycle), and a stamp needs
  # a finished init container, which needs the pod's sandbox — so a
  # Member reporting no pod address (pod gone, or recreated Pending on
  # the cordoned node) must report no stamp. One read, no straddle: a
  # pod-object read followed by a stamp read races the init container's
  # finish (observed live in the #44 branch tier with a phase read), and
  # a pod-GONE-only condition never fires under the cordon — the pod
  # object is back, Pending, within ~2 s (it ran 0 times in run 5).
  # wait_stamped_return witnesses the stamp's return.
  L0_ADDR_STAMP="$(kubectl --context "$(kctx "$L0_PLANE")" -n "$(quorum_ns)" get member "$L0_MEMBER" \
      -o jsonpath='{.status.podIP}|{.status.etcdVersion}' 2>/dev/null || true)"
  if [ -n "$L0_ADDR_STAMP" ] && [ -z "${L0_ADDR_STAMP%%|*}" ]; then
    L0_UNMEASURED=$((L0_UNMEASURED + 1))
    assert "[L0] $L0_MEMBER's stamp is empty while it reports no pod address (the stamp follows the podIP lifecycle)" \
      test -z "${L0_ADDR_STAMP#*|}"
  fi
  # Two sampled rounds prove the window, and the stamp-empty half must
  # have run at least once; then the uncordon lets the member return
  # (the pod schedules, the init container stamps it). Past ten rounds
  # the uncordon fires regardless and the count assert below fails.
  if [ "$L0_SAMPLES" -ge 2 ] && { [ "$L0_UNMEASURED" -ge 1 ] || [ "$L0_SAMPLES" -ge 10 ]; }; then
    l0_uncordon
  fi
  sleep 2
done
assert "[L0] the window was observed ($L0_SAMPLES sample(s) with MembersReady=False)" test "$L0_SAMPLES" -ge 1
assert "[L0] the down member was sampled unmeasured ($L0_UNMEASURED sample(s) with no pod address: the stamp-empty half ran)" \
  test "$L0_UNMEASURED" -ge 1
label_waker_stop
wait_stamped_return "L0" "$L0_PLANE" "$L0_MEMBER" "$L0_OLD_UID" "$ETCD_VERSION_V2"
wait_for "L0: MembersReady=True again" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"MembersReady\")].status}')\" = True ]"
wait_healthy 180
assert "[L0] $L0_MEMBER's serverVersion refreshed on the EtcdCluster ($ETCD_VERSION_V2)" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.memberStatuses[?(@.name==\"$L0_MEMBER\")].serverVersion}')\" = '$ETCD_VERSION_V2' ]"
assert "[L0] raft member IDs unchanged (a pod bounce, not a replacement)" \
  test "$L0_BEFORE_IDS" = "$(member_ids)"
assert_writer_bounded "L0" "$L0_WFAIL_BEFORE" 1
assert "[L0] no canary pod is left (the image never changed)" test -z "$(canary_pods)"

# ============================================================================
# Admission matrix (ADR-0040 V3, reshaped by #44; cluster1 sits at the top rung V2). Every denied write is side-effect-free: admission rejects
# it. The etcdVersion clear/re-set rows are GONE with the field: there is
# no etcd-line declaration to clear or re-set, and the floor lives at the
# roll gate (L2 below witnesses it). The field's absence is asserted on
# the SERVED CRD schema, the dataplanes technique.
# ============================================================================
rejected "delivered version moving backwards is denied" \
  "may never move backwards" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"deliveredVersion\":\"$(bump_patch "$ETCD_DELIVERED_V2" -1)\"}}"
rejected "pre-release delivered string is denied by shape" \
  "three numeric components" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p '{"spec":{"deliveredVersion":"5.2.0-rc.1"}}'
rejected "raising deliveredVersion without a new image is denied (declaration ahead of delivery)" \
  "requires a new spec.image" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p '{"spec":{"deliveredVersion":"5.2.0"}}'
assert "spec.image unchanged after the denied writes" test "$(q_field "$QUORUM_NAME" '{.spec.image}')" = "$ETCD_IMAGE_V2"
assert "spec.deliveredVersion unchanged after the denied writes" \
  test "$(q_field "$QUORUM_NAME" '{.spec.deliveredVersion}')" = "$ETCD_DELIVERED_V2"
# spec.dataplanes is gone from the API (#42, ADR-0039): a create carrying
# it is pruned silently, so the absence is asserted on the SERVED CRD
# schema, never on a write.
assert "spec.dataplanes is absent from the served CRD schema (the field is gone, not merely rejected)" \
  bash -c "! kubectl --context $MGMT get crd etcdclusters.etcd-multicluster.managed.openshift.io \
      -o jsonpath='{.spec.versions[?(@.name==\"v1alpha1\")].schema.openAPIV3Schema.properties.spec.properties.dataplanes}' | grep -q ."
# spec.etcdVersion is gone the same way (#44, OD-8): the measurement is
# the etcd line, and nothing declares it.
assert "spec.etcdVersion is absent from the served CRD schema (the declared line is retired, #44)" \
  bash -c "! kubectl --context $MGMT get crd etcdclusters.etcd-multicluster.managed.openshift.io \
      -o jsonpath='{.spec.versions[?(@.name==\"v1alpha1\")].schema.openAPIV3Schema.properties.spec.properties.etcdVersion}' | grep -q ."
assert "the quorum is still healthy after the admission matrix" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# ============================================================================
# L2: the floor witness (#44, ADR-0042 M4) — replaces the deleted L1
# (there is no declaration to lie about; the measurement is the line).
# From the top rung, spec.image is patched to the 4.20 digest (runs etcd
# 3.5.x < the observed floor 3.6.x) with delivered unchanged: ADMITTED
# as a legal respin, then refused BEFORE any restart — ImageVerified=
# False/BelowObservedVersion, measuredImage={V0, 3.5.x}, and the
# member/pod identity snapshot IDENTICAL. Reverting the image restores
# ImageVerified=True with the snapshot still identical.
# ============================================================================
log "act L2: the floor witness — patching spec.image to the V0 digest (etcd $ETCD_VERSION_V0 < floor $ETCD_VERSION_V2), delivered unchanged"
L2_IDENTITY_BEFORE="$(quorum_identity)"
L2_WFAIL_BEFORE="$(writer_failures)"
start_reason_poller "$QUORUM_NAME"
assert "[L2] the regressed image write is ADMITTED (a legal respin; the floor is the roll gate's, not admission's)" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V0\"}}"
wait_for "L2: ImageVerified=False/BelowObservedVersion and measuredImage={V0, $ETCD_VERSION_V0}" "$CANARY_VERDICT_BUDGET" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"ImageVerified\")].status}/{.status.conditions[?(@.type==\"ImageVerified\")].reason}')\" = False/BelowObservedVersion ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.measuredImage.image}')\" = '$ETCD_IMAGE_V0' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.measuredImage.etcdVersion}')\" = '$ETCD_VERSION_V0' ]"
assert "[L2] appliedImage never advanced to the refused image (still the top rung)" \
  test "$(applied_image)" = "$ETCD_IMAGE_V2"
assert "[L2] the member/pod identity snapshot is IDENTICAL (no restart, no replacement — refused before any restart)" \
  test "$L2_IDENTITY_BEFORE" = "$(quorum_identity)"
# The measurement deletes every canary it read, but the pod OBJECT's
# removal after that Delete is the kubelet's, asynchronous: a Succeeded
# pod still shows in a label list for the seconds it takes to disappear
# (observed live: the refusal flipped ImageVerified within ~1 s of the
# deletes and the immediate list still caught a Terminating canary). A
# bounded poll, not a synchronous list: the pods must still be GONE.
# (Hand-rolled rather than wait_for only so the failure names the pods
# left behind; wait_for itself runs functions fine.)
L2_CANARY_DEADLINE=$(( $(date +%s) + 60 ))
until [ -z "$(canary_pods)" ]; do
  if [ "$(date +%s)" -ge "$L2_CANARY_DEADLINE" ]; then
    fail "[L2] canary pods still present after 60s (the measurement must clean up after itself): $(canary_pods)"
  fi
  sleep 2
done
log "ready: [L2] no canary pod is left (the measurement cleaned up after itself)"
assert_writer_bounded "L2" "$L2_WFAIL_BEFORE" 0
log "act L2: reverting spec.image to the top rung (one spec write, one gate pass — no declaration to clear)"
assert "[L2] the revert write is ADMITTED" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V2\"}}"
wait_for "L2: ImageVerified=True on the reverted image" "$CANARY_VERDICT_BUDGET" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"ImageVerified\")].status}')\" = True ]"
stop_reason_poller
assert "[L2] no roll mechanic ever engaged (no InPlaceRolling or Replacing sample in flight)" \
  bash -c "! grep -qE 'InPlaceRolling|Replacing' '$REASONS_LOG'"
assert "[L2] the identity snapshot is still IDENTICAL after the revert" \
  test "$L2_IDENTITY_BEFORE" = "$(quorum_identity)"
assert "[L2] appliedImage is the top rung again" test "$(applied_image)" = "$ETCD_IMAGE_V2"

# ============================================================================
# T0: the #48 init-only witness (#44, ADR-0042 §6.7) — a member-operator
# rollout over the standing healthy quorum restarts NOTHING. The act
# follows `make images && make deploy` semantics: rebuild the branch's
# operator images, then re-apply and restart the operators (deploy.sh
# operators rolls the member operators on every plane and control on
# mgmt; the harness reuses the mutable :dev tag, so the restart re-runs
# the image). The branch member operator carries the stamp init
# container and the podTemplateHash init-exclusion; on this fleet the
# standing pods were created by it (same render), and on a fleet whose
# pods predate the stamp the same asserts cover the digest-fallback floor
# (the AWS run of this witness). Either way: zero member pod deletions,
# zero writer failures — then one hand-deleted pod comes back stamped.
# ============================================================================
log "act T0: rebuilding and redeploying the branch operators over the standing quorum (make images && make deploy semantics)"
T0_SNAPSHOT="$(t0_snapshot)"
T0_WFAIL_BEFORE="$(writer_failures)"
"$(dirname "$0")/../../scripts/kind/images.sh" operators >/dev/null
"$(dirname "$0")/../../scripts/kind/deploy.sh" operators >/dev/null
log "act T0: operators redeployed — asserting the rollout restarted nothing"
assert "[T0] zero member pod deletions (pod UIDs, restartCounts, stamps and serverVersions all unchanged)" \
  test "$T0_SNAPSHOT" = "$(t0_snapshot)"
assert "[T0] ImageVerified stays True across the rollout (spec.image unchanged)" \
  test "$(q_field "$QUORUM_NAME" '{.status.conditions[?(@.type=="ImageVerified")].status}')" = True
assert "[T0] no canary pod ran (spec.image unchanged, no measurement due)" test -z "$(canary_pods)"
assert_writer_bounded "T0" "$T0_WFAIL_BEFORE" 0
assert "[T0] the quorum stayed healthy through the rollout" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
log "act T0: hand-deleting one member's pod — its replacement must come back stamped (the init container runs on new pods)"
T0_PLANE=""; T0_MEMBER=""
while read -r plane member; do
  [ -n "$member" ] || continue
  if [ -z "$T0_MEMBER" ]; then T0_PLANE="$plane"; T0_MEMBER="$member"; fi
done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
T0_OLD_UID="$(kubectl --context "$(kctx "$T0_PLANE")" -n "$(quorum_ns)" get pod "$T0_MEMBER" -o jsonpath='{.metadata.uid}')"
T0_WFAIL_RETURN="$(writer_failures)"
kubectl --context "$(kctx "$T0_PLANE")" -n "$(quorum_ns)" delete pod "$T0_MEMBER" --wait=false >/dev/null
wait_stamped_return "T0" "$T0_PLANE" "$T0_MEMBER" "$T0_OLD_UID" "$ETCD_VERSION_V2"
wait_healthy 180
assert_writer_bounded "T0-return" "$T0_WFAIL_RETURN" 1

# ============================================================================
# T1: the #48 coordinated-drift witness (#44, ADR-0042 §6.7 part 2 / M9).
# Process-shaping drift on ALL THREE member pods — the tamper case. The
# tamper removes the pod-template-hash annotation from each member pod:
# that annotation is the record of the rendered template that created
# the pod, and drift detection compares it against the template the
# member operator renders now (podTemplateHash, #48), so removing it is
# the hand-tamper that fires the report (reason PodSpecChanged — the
# live and rendered specs are otherwise equal). The plan's "stray env
# var" shape is not API-executable (pod-spec env vars are immutable) and
# a live-spec edit would not reach the annotation comparison in any
# case. The member operator must REPORT (PodTemplateStale) and keep
# every pod serving; control's drift sequencer then restarts them ONE at
# a time, leader last, health-gated — same Members, same raft IDs, same
# claims; conditions clear and stamps refresh as each returns.
# ============================================================================
log "act T1: coordinated drift — tampering all three member pods (pod-template-hash record removed)"
# Events live an hour: consecutive suite runs overlap, so the event
# asserts below are scoped to this act's start — an unscoped count
# sees the previous run's MemberDriftRestart events too (observed
# live: two runs within the TTL counted 6).
T1_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
T1_BEFORE_IDS="$(member_ids)"
T1_BEFORE_SNAP="$(member_snapshot)"
T1_STATUS_JSON="$(etcd_client "$CERTDIR" "$(current_endpoints)" endpoint status --cluster -w json)"
T1_LEADER_EP="$(printf '%s' "$T1_STATUS_JSON" | jq -r '[.[] | select(.Status.leader == .Status.header.member_id)][0].Endpoint')"
T1_LEADER="$(printf '%s' "$(voters_json)" | jq -r --arg ep "$T1_LEADER_EP" '.members[] | select(.clientURLs | index($ep) != null) | .name')"
[ -n "$T1_LEADER" ] || fail "T1: could not identify the quorum's leader"
log "act T1: leader is $T1_LEADER (its restart must be the last)"
T1_TRIPLES=()
while read -r plane member; do
  [ -n "$member" ] || continue
  T1_TRIPLES+=("$member:$plane:$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get pod "$member" -o jsonpath='{.metadata.uid}')")
done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
[ "${#T1_TRIPLES[@]}" -eq "$MEMBER_COUNT" ] || fail "T1: expected $MEMBER_COUNT members, got ${#T1_TRIPLES[@]}"
T1_WFAIL_BEFORE="$(writer_failures)"
t1_sampler_start "${T1_TRIPLES[@]}"
for t in "${T1_TRIPLES[@]}"; do
  rest="${t#*:}"
  kubectl --context "$(kctx "${rest%%:*}")" -n "$(quorum_ns)" annotate pod "${t%%:*}" \
    etcd-multicluster.managed.openshift.io/pod-template-hash- >/dev/null
done
log "act T1: all three pods tampered — waiting for the report and the coordinated roll"
wait_for "T1: no Member carries PodTemplateStale (every drift restart landed)" 900 no_member_stale
wait_for "T1: quorum healthy after the drift roll" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
# The two waits above can both pass while the LAST restart is still
# settling: PodTemplateStale clears when the new pod lands, and
# QuorumHealthy holds a stale True through the !allReady passes (they
# return before the health probe). The sequencer's own completion
# signal is the settle point — without waiting for it the sampler
# stops and the asserts run before the last member's new uid, its
# MemberDriftRestart event and the Completed condition are observable
# (observed live: run 3 of the #44 branch tier raced exactly there
# while all three restarts and the leader-last order were confirmed in
# the operator's own event log).
# The settle point is exactly False/Completed — the state the assert
# below requires. The condition is never removed: the sequencer only
# ever sets it (drift.go reconcileDrift completes it to False/Completed
# and nothing in the control operator removes a condition), and the AWS
# merge-batch rerun 5 passed that assert. The predicate is built once and
# polled, so every poll runs its kubectl (an unescaped \$( ) in the
# bash -c string runs it ONCE, in this shell, and freezes the answer —
# the "not True" form shipped that way and passed on its first poll).
# A timeout dumps the quorum's conditions before failing.
T1_DRIFT_PRED="[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
    -o jsonpath='{.status.conditions[?(@.type==\"DriftRolling\")].status}/{.status.conditions[?(@.type==\"DriftRolling\")].reason}')\" = False/Completed ]"
T1_DRIFT_DEADLINE=$(( $(date +%s) + 300 ))
until bash -c "$T1_DRIFT_PRED" >/dev/null 2>&1; do
  if [ "$(date +%s)" -ge "$T1_DRIFT_DEADLINE" ]; then
    kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o json 2>/dev/null \
      | jq -c '.status.conditions[]?' | sed "s/^/[$(basename "$0")] T1 condition at timeout: /" >&2 || true
    fail "timed out after 300s waiting for: T1: DriftRolling=False/Completed (the drift sequencer finished)"
  fi
  sleep 2
done
log "ready: T1: DriftRolling=False/Completed (the drift sequencer finished)"
t1_sampler_stop
assert "[T1] the report phase was witnessed (all three stale, every pod still serving)" \
  bash -c "grep -q '^REPORT' '$T1_LOG'"
assert "[T1] never more than one member pod down at a time (one at a time)" \
  bash -c "! grep -q '^V2D' '$T1_LOG'"
assert "[T1] the quorum stayed healthy through the report phase (before any restart)" \
  bash -c "awk '/^CHANGE/{exit} /H False/{bad=1; exit} END{exit bad}' '$T1_LOG'"
T1_ORDER="$(grep '^CHANGE' "$T1_LOG" | cut -d' ' -f3 | paste -sd, -)"
assert "[T1] all three pods restarted, the leader ($T1_LEADER) LAST (restart order: $T1_ORDER)" \
  bash -c "[ \"\$(grep -c '^CHANGE' '$T1_LOG')\" = $MEMBER_COUNT ] &&
    [ \"\$(grep '^CHANGE' '$T1_LOG' | tail -1 | cut -d' ' -f3)\" = '$T1_LEADER' ]"
T1_EVENTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get events \
  --field-selector reason=MemberDriftRestart -o json)"
# The K8s event channel drops repeated (same object, same reason) events
# — the count and ordering witnesses therefore read the operator log, the
# same channel the AWS twin trusts; the API event count is recorded, not
# gated. Distinct-member counting also admits the sequencer's legal
# DriftRestartBackoff retry (a member whose pod returned still stale is
# deleted again), which a raw delete count reads as an extra restart.
log "T1: MemberDriftRestart events visible in the API since $T1_SINCE: $(echo "$T1_EVENTS" | jq --arg since "$T1_SINCE" '[.items[] | select(.lastTimestamp >= $since)] | length' 2>/dev/null || echo '?') (recorded, not gated)"
T1_OPLOG="$(oplog_since "$T1_SINCE")"
assert "[T1] control drove exactly $MEMBER_COUNT distinct members' drift restarts (operator log)" \
  test "$(count_distinct_members "$T1_OPLOG")" = "$MEMBER_COUNT"
assert "[T1] the leader's drift restart is the last (operator log)" \
  test -n "$(printf '%s\n' "$T1_OPLOG" | grep -F 'Deleted the pod of member' | tail -1 | grep -F "$T1_LEADER")"
# Leadership moved off the leader BEFORE its restart (plan §8.4) — the
# property the label above always named but no predicate read. Read
# from the operator log (event ordering within one second is not
# reliable): the sequencer records "Leadership moved off <leader> to
# <member> before its drift restart" (drift.go, moveLeadershipOff) ahead
# of the delete; branch-tier run 3 showed exactly that order.
T1_OPLOG="$(oplog_since "$T1_SINCE")"
T1_MOVED_AT="$(printf '%s\n' "$T1_OPLOG" | grep -nF "Leadership moved off $T1_LEADER to " | grep -F 'before its drift restart' | tail -1 | cut -d: -f1 || true)"
T1_LEADER_DELETED_AT="$(printf '%s\n' "$T1_OPLOG" | grep -nF "Deleted the pod of member $T1_LEADER " | tail -1 | cut -d: -f1 || true)"
assert "[T1] leadership moved off the leader ($T1_LEADER) before its drift restart (operator log)" \
  test -n "$T1_MOVED_AT" -a -n "$T1_LEADER_DELETED_AT" -a "${T1_MOVED_AT:-0}" -lt "${T1_LEADER_DELETED_AT:-0}"
assert "[T1] raft member IDs unchanged (restart-in-place, not replacement)" \
  test "$T1_BEFORE_IDS" = "$(member_ids)"
assert "[T1] every Member kept its identity and its claim (a drift restart is not a replacement)" \
  test "$T1_BEFORE_SNAP" = "$(member_snapshot)"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "[T1] $member's stamp refreshed on its new pod (etcd $ETCD_VERSION_V2)" \
    bash -c "[ \"\$(kubectl --context $(kctx "$plane") -n $(quorum_ns) get member $member \
        -o jsonpath='{.status.etcdVersion}')\" = '$ETCD_VERSION_V2' ]"
  assert "[T1] $member's pod carries the pod-template-hash record again (rendered == live, no loop)" \
    bash -c "[ -n \"\$(kubectl --context $(kctx "$plane") -n $(quorum_ns) get pod $member \
        -o jsonpath='{.metadata.annotations.etcd-multicluster\\.managed\\.openshift\\.io/pod-template-hash}')\" ]"
done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
assert "[T1] no PodTemplateStale remains" no_member_stale
assert "[T1] DriftRolling=False/Completed (the sequencer finished)" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"DriftRolling\")].status}/{.status.conditions[?(@.type==\"DriftRolling\")].reason}')\" = False/Completed ]"
assert_all_report "T1" "$ETCD_VERSION_V2"
assert_writer_bounded "T1" "$T1_WFAIL_BEFORE" "$MEMBER_COUNT"
assert_placement "after T1 (the coordinated drift roll)"

# ============================================================================
# Writer verdict: bounded failures, zero lost writes, across the acts and
# the witnesses.
# ============================================================================
kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITER_PID=""
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2)"
FAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2)"
LAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2)"
log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"

assert "writer made progress across the acts and witnesses (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 30
# The ladder performs MEMBER_COUNT restart/replacement windows per act
# across six acts, plus S1's evacuation window, L0's pod-bounce window
# and T1's three drift-restart windows (T0 restarts nothing, L2 refuses
# before any restart): the total budget is the single-window budget (3)
# times that window count. The per-act asserts above carry the same
# budget where it can be attributed.
assert "write failures bounded across both mechanics and the witnesses (got ${FAILURES:-unknown}, budget 3 per restart window)" \
  bash -c "[ '${FAILURES:-99}' -le $((3 * (MEMBER_COUNT * 6 + 5))) ]"
FINAL="$(etcd_client "$CERTDIR" "$(current_endpoints)" get counter --print-value-only)"
assert "no lost writes: last acknowledged counter durable (got '$FINAL', >= '${LAST:-?}')" \
  test "$FINAL" -ge "${LAST:-0}"

# ============================================================================
# R1: conservative-wins witness on a second 1-member quorum.
# ============================================================================
log "act R1: 1-member quorum $R1 at V0 $ETCD_DELIVERED_V0 (load-aware pick of the least-loaded plane; the conservative replace moves it onto another)"
create_scratch_quorum "$R1"
R1_PLANE="$(q_field "$R1" '{.status.placement.current[0].name}')"
R1_MEMBER="$(q_field "$R1" '{.status.placement.current[0].member}')"
R1_CERT="$(cert_dir_for "$R1")"
R1_EPS="$(q_field "$R1" '{.status.endpoints[*]}')"
R1_BEFORE_ID="$(etcd_client "$R1_CERT" "$R1_EPS" member list -w json | jq -r '.members[0].ID')"
assert "[R1] witness quorum runs the bottom rung" \
  test "$(q_field "$R1" '{.status.appliedImage}')" = "$ETCD_IMAGE_V0"

log "act R1: declaring the V1 image with a PATCH-ONLY delivered move ($PATCH_R1) — the MEASURED line crosses $ETCD_VERSION_V0 -> $ETCD_VERSION_V1 (a minor), so the verdict must be REPLACE"
start_reason_poller "$R1"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$R1" --type merge \
  -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V1\",\"deliveredVersion\":\"$PATCH_R1\"}}" >/dev/null
wait_for "$R1 applied the V1 image" 600 bash -c "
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
# The predecessor's deletion is asynchronous: the Member's finalizer
# drains its data before the object disappears, and the roll's own
# waits (applied advanced, quorum healthy) do not cover it. Bounded
# wait, not a synchronous get.
wait_for "[R1] the predecessor Member object is gone (its finalizer cleaned the data)" 120 \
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
log "act R3: 3-member quorum $R3 at V0 $ETCD_DELIVERED_V0 (control-selected planes, shared with $QUORUM_NAME)"
create_scratch_quorum "$R3" "$MEMBER_COUNT"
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
"$(dirname "$0")/writer.sh" "$R3_CERT" "$(quorum_endpoint "$QUORUM_NAMESPACE" "$R3")" "$R3_RESULTS" &
WRITER_PID=$!
sleep 5 # a few acknowledged writes before the move

log "act R3: declaring the V1 image with a PATCH-ONLY delivered move ($PATCH_R3) — the MEASURED line crosses $ETCD_VERSION_V0 -> $ETCD_VERSION_V1 (a minor), so every member must be REPLACED"
R3_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start_reason_poller "$R3"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$R3" --type merge \
  -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V1\",\"deliveredVersion\":\"$PATCH_R3\"}}" >/dev/null
wait_for "$R3 applied the V1 image and $PATCH_R3" 900 bash -c "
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
assert "[R3] Updating/Replacing drove every replacement: no in-place sample between replacements (F5.1)" \
  replacing_drove_the_move "$REASONS_LOG"
R3_OPLOG="$(oplog_since "$R3_SINCE" | grep -F "Member $R3-" || true)"
assert "[R3] $MEMBER_COUNT promotions and $MEMBER_COUNT removals (got $(count_matches "$R3_OPLOG" "promoted to voter")/$(count_matches "$R3_OPLOG" "removed from the quorum"))" \
  test "$(count_matches "$R3_OPLOG" "promoted to voter")" = "$MEMBER_COUNT" \
    -a "$(count_matches "$R3_OPLOG" "removed from the quorum")" = "$MEMBER_COUNT"
assert "[R3] no member was restarted in place (no in-place successor across the WAL line)" \
  test "$(count_matches "$R3_OPLOG" "replaced in place")" = 0
while read -r _r3_plane _r3_member _; do
  [ -n "$_r3_member" ] || continue
  # Same asynchronous finalizer drain as R1's predecessor: bounded wait.
  wait_for "[R3] predecessor $_r3_member is gone from $_r3_plane (no orphan left by the post-flip pass, F5.2)" 120 \
    bash -c "! kubectl --context $(kctx "$_r3_plane") -n $R3 get member '$_r3_member' 2>/dev/null"
done <<< "$R3_BEFORE_PLACEMENT"
assert "[R3] measuredImage records the measured line {V1, $ETCD_VERSION_V1} (the canary's record, not a declaration)" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R3 \
      -o jsonpath='{.status.measuredImage.image}')\" = '$ETCD_IMAGE_V1' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $R3 \
      -o jsonpath='{.status.measuredImage.etcdVersion}')\" = '$ETCD_VERSION_V1' ]"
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
assert "appliedImage is the top rung (V2) digest pin" test "$(applied_image)" = "$ETCD_IMAGE_V2"
assert "appliedVersion is $ETCD_DELIVERED_V2" test "$(applied_version)" = "$ETCD_DELIVERED_V2"
assert "member list ends at $MEMBER_COUNT voters, no learners" \
  bash -c "echo '$(voters_json)' | jq -e '(.members | length) == $MEMBER_COUNT and ([.members[] | select(.isLearner)] | length) == 0' >/dev/null"

act_pairs_label
finish

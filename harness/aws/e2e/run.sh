#!/usr/bin/env bash
# AWS fleet e2e: THE chain runner (#39). One process owns the suites'
# lifecycle end to end: it runs them stop-on-fail in order, and its EXIT
# trap — success or mid-run death — clears every harness quorum with the
# operators live and asserts the fleet's zero state, so no chain can
# leave harness quorums or pool NLBs behind even when it stops mid-run.
# Standalone launch.sh keeps the quorum it creates (interactive use);
# here, the chain owns teardown.
#
# Usage:
#   harness/aws/e2e/run.sh smoke            launch one -> operate one ->
#                                           stop one
#   harness/aws/e2e/run.sh merge-batch      the merge-batch gate:
#                                           launch one -> verify ->
#                                           operate one -> stop one ->
#                                           launch three -> operate
#                                           three -> failover -> stop
#                                           three -> move -> multi ->
#                                           readvertise -> samename ->
#                                           [operators at
#                                           ENDPOINT_PORT_RANGE=2379-2381
#                                           -> pool -> operators
#                                           restored] -> update ->
#                                           [mixed-arch, when MIXED_ARCH=1]
#                                           -> assert_fleet_zero -> verify
#   harness/aws/e2e/run.sh tuning           the #15 focused tuning
#                                           acceptance, ALONE (below)
#   harness/aws/e2e/run.sh <suite[:arg]>... explicit suites, in order
#                                           (launch/operate/stop take
#                                           :one|:three; failover, move,
#                                           multi, readvertise, samename,
#                                           pool, update, mixed-arch and
#                                           verify take no argument; pool
#                                           is bracketed by the operator
#                                           redeploy and its restore, as
#                                           in merge-batch)
#
# tuning (#15, ADR-0057) is OPT-IN and runs ALONE: the single word
# `tuning` is the whole mode, never a merge-batch step (the merge-batch
# list above is unchanged) and never beside another word, flag or
# argument. It is the focused tuning acceptance owed BESIDE a green
# merge-batch (as its own chain), and it refuses to start beside any
# standing EtcdCluster. Several suites run the harness-quorum sweep as
# their own clean slate (update.sh and mixed-arch.sh included), so no
# prefix is safe; every other mode naming tuning is refused by
# harness/aws/e2e/chain-modes.sh as this script's FIRST act — exit 2,
# before lib.sh is sourced (it reads the fleet), before any log or exit
# file exists, before the EXIT trap is installed and before any step
# runs. In the tuning mode the EXIT trap is scoped from the start: it
# deletes NOTHING — no harness-quorum sweep, on success or failure,
# TEARDOWN or not — and verifies the zero state read-only and fail-closed
# (assert_fleet_zero_strict), failing the chain visibly on residue, which
# is left as found. Every other mode keeps the #39 sweep unchanged.
#
# Markers (one per step, teed to the log and stdout):
#   CHAIN_STEP: <n>/<total> <name> start=<UTC ISO-8601>
#                                      before each step
#   CHAIN_STEP_DONE: <name> elapsed=<n>s end=<UTC ISO-8601>
#                                      after a step exits 0
#   CHAIN_STOPPED_AT: <name> rc=<rc>   the failing step, then the chain
#                                      exits
#   CHAIN_RESULT: PASS <n> FAIL <n> rc=<rc>   the final line
#
# Logs go to $AWS_STATE_DIR/chain-<ts>.log (tee); the EXIT trap writes
# $AWS_STATE_DIR/chain-<ts>.exit holding rc=, stopped_at=, pass= and
# fail= (the PASS/FAIL line counts of the whole log, the trap's own
# zero-state lines included), elapsed=<n>s (the chain's wall clock) and
# the CHAIN_RESULT line itself, and the process exits with that same rc
# (a residue verdict added by the trap is never a 0 exit beside a red
# file) — the file is self-certifying: a green
# chain reads `CHAIN_RESULT: PASS <n> FAIL 0 rc=0` with `stopped_at=-`
# (scripts/sop-control/aws-verify-chain.sh checks exactly that). The
# step markers keep their original prefixes (`CHAIN_STEP: <n>/<total>
# <name>`, `CHAIN_STEP_DONE: <name>`); the timestamps and elapsed
# seconds are appended after the name. The trap also restores the control
# operator's flags if the pool bracket changed them and the restore step
# never ran, and skips the quorum clear + zero-state assert when
# TEARDOWN=0 is set in the environment (debugging a broken chain on a
# fleet you intend to keep dirty) — except in the tuning mode, whose trap
# clears nothing and always runs the read-only zero-state assert.
#
# A step's own summary line ("== <suite>: N passed, M failed") and exit
# code are its verdict; the runner never re-implements a suite's
# assertions. The failure-domain policy is FAILURE_DOMAIN in the
# environment (default cluster; the suites read it themselves).
set -euo pipefail
# The tuning mode rule holds BEFORE any live work (#15), for EVERY mode —
# no word (smoke, merge-batch, a flag) bypasses it: lib.sh's sourcing below
# already reads the fleet, so a mode naming tuning other than `tuning`
# alone is refused here — nothing read, written or logged, no exit file,
# no trap, no step.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/chain-modes.sh"
chain_mode_ok "$@" || {
  printf 'usage: %s tuning — unsupported tuning mode: tuning runs alone (run any other suite as its own chain)\n' "$0" >&2
  exit 2
}
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

E2E_DIR="$(cd "$(dirname "$0")" && pwd)"
AWS_E2E_RUN_TS="$(date -u +%Y%m%dT%H%M%SZ)"
CHAIN_T0=$SECONDS
LOG="$AWS_STATE_DIR/chain-$AWS_E2E_RUN_TS.log"
EXIT_FILE="$AWS_STATE_DIR/chain-$AWS_E2E_RUN_TS.exit"
: > "$EXIT_FILE" 2>/dev/null || true

usage() {
  cat >&2 <<EOF
usage: $0 smoke | merge-batch | tuning | <suite[:arg]>...
  smoke        launch one -> operate one -> stop one
  merge-batch  the full merge-batch gate (see the header comment)
  tuning       the #15 focused tuning acceptance — opt-in, ALONE only
               (never part of merge-batch, never beside another word)
  suites       launch:one|three operate:one|three stop:one|three
               failover move multi readvertise samename pool update
               mixed-arch verify
EOF
  exit 2
}

# Everything the chain prints (suites included) is teed to the log, so
# the PASS/FAIL tallies and the step markers survive the process.
exec > >(tee -a "$LOG") 2>&1

# --- the steps ---------------------------------------------------------------
# One function per step; NEED_RESTORE brackets the pool act, whose
# operator runs a THREE-port --endpoint-port-range (pool.sh's shape).
NEED_RESTORE=0
# BROAD_TEARDOWN — 1 (the #39 default): the EXIT trap sweeps every harness
# quorum. The tuning mode sets it to 0 when the mode is selected, BEFORE
# the trap is installed, and nothing sets it back: that chain's trap
# deletes nothing.
BROAD_TEARDOWN=1
s_launch_one()     { "$E2E_DIR/launch.sh" one; }
s_operate_one()    { "$E2E_DIR/operate.sh" one; }
s_stop_one()       { "$E2E_DIR/stop.sh" one; }
s_verify()         { "$AWS_DIR/verify.sh"; }
s_launch_three()   { "$E2E_DIR/launch.sh" three; }
s_operate_three()  { "$E2E_DIR/operate.sh" three; }
s_failover()       { "$E2E_DIR/failover.sh"; }
s_stop_three()     { "$E2E_DIR/stop.sh" three; }
s_move()           { "$E2E_DIR/move.sh"; }
s_multi()          { "$E2E_DIR/multi.sh"; }
s_readvertise()    { "$E2E_DIR/readvertise.sh"; }
# W2 (#54, ADR-0049): two same-named quorums in two management namespaces —
# the cross-namespace takeover witness, on the real ELB path.
s_samename()       { "$E2E_DIR/samename.sh"; }
# The pool bracket: the operator AND pool.sh both read the narrowed
# range (pool.sh asserts the operator's flag against its own copy), and
# the restore must never inherit a caller's ENDPOINT_PORT_RANGE — L4
# found s_pool without it (pool.sh saw the 2379-2428 default and
# refused), and a caller-exported range turned the restore into a
# re-apply of the narrow one.
POOL_PORT_RANGE=2379-2381
s_pool_deploy()    { NEED_RESTORE=1; ENDPOINT_PORT_RANGE=$POOL_PORT_RANGE "$AWS_DIR/deploy.sh" operators; }
s_pool()           { ENDPOINT_PORT_RANGE=$POOL_PORT_RANGE "$E2E_DIR/pool.sh"; }
s_pool_restore()   { env -u ENDPOINT_PORT_RANGE "$AWS_DIR/deploy.sh" operators; NEED_RESTORE=0; }
s_update()         { "$E2E_DIR/update.sh"; }
# The #71 mixed-arch witness: one quorum with amd64 AND arm64 members on the
# one composed index digest. It fails closed unless the fleet offers both
# architectures to member pods (a Graviton NodePool, #63), so merge-batch
# runs it only when MIXED_ARCH=1; name it explicitly otherwise.
s_mixed_arch()     { "$E2E_DIR/mixed-arch.sh"; }
# The #15 focused tuning acceptance (ADR-0057) on EKS: opt-in, the whole
# mode alone — never added to merge-batch, whose step count is unchanged.
# It owns only what it creates (UID-registered, UID-preconditioned
# deletes), so its chain never sweeps (the tuning mode below).
s_tuning()         { bash "$E2E_DIR/tuning.sh"; }
# The zero-state step fails the chain when its asserts fail (assert only
# counts; the step converts the count into an exit code for run()).
s_assert_zero() {
  local before="$E2E_FAILURES"
  assert_fleet_zero
  [ "$E2E_FAILURES" -eq "$before" ]
}

STEP_NAMES=()
STEP_FUNCS=()
add_step() { STEP_NAMES+=("$1"); STEP_FUNCS+=("$2"); }

# add_explicit <suite[:arg]> — validate and append one caller-named step
# (the pool bracket excepted: it always deploys and restores around the
# act, exactly as merge-batch does).
add_explicit() {
  local suite="${1%%:*}" arg=""
  case "$1" in *:*) arg="${1#*:}" ;; esac
  case "$suite" in
    launch|operate|stop)
      case "$arg" in
        one|three) add_step "$suite-$arg" "s_${suite}_${arg}" ;;
        *) printf '%s\n' "suite $suite needs :one or :three (got '$1')" >&2; usage ;;
      esac ;;
    failover|move|multi|readvertise|samename|update|mixed-arch|verify)
      if [ -n "$arg" ]; then
        printf '%s\n' "suite $suite takes no argument (got '$1')" >&2; usage
      fi
      add_step "$suite" "s_${suite//-/_}" ;;
    pool)
      if [ -n "$arg" ]; then
        printf '%s\n' "suite pool takes no argument (got '$1')" >&2; usage
      fi
      add_step pool-deploy s_pool_deploy
      add_step pool s_pool
      add_step pool-restore s_pool_restore ;;
    *) printf '%s\n' "unknown suite: $suite" >&2; usage ;;
  esac
}

case "${1:-}" in
  smoke)
    [ $# -eq 1 ] || usage
    add_step launch-one s_launch_one
    add_step operate-one s_operate_one
    add_step stop-one s_stop_one ;;
  merge-batch)
    [ $# -eq 1 ] || usage
    add_step launch-one s_launch_one
    add_step verify s_verify
    add_step operate-one s_operate_one
    add_step stop-one s_stop_one
    add_step launch-three s_launch_three
    add_step operate-three s_operate_three
    add_step failover s_failover
    add_step stop-three s_stop_three
    add_step move s_move
    add_step multi s_multi
    add_step readvertise s_readvertise
    add_step samename s_samename
    add_step pool-deploy s_pool_deploy
    add_step pool s_pool
    add_step pool-restore s_pool_restore
    add_step update s_update
    if [ "${MIXED_ARCH:-0}" = 1 ]; then add_step mixed-arch s_mixed_arch; fi
    add_step assert-fleet-zero s_assert_zero
    add_step verify s_verify ;;
  tuning)
    # Alone only (chain-modes.sh refused every other form above; the count
    # check is defence in depth). The trap is scoped before it exists.
    [ $# -eq 1 ] || usage
    BROAD_TEARDOWN=0
    add_step tuning s_tuning ;;
  ""|-h|--help) usage ;;
  *)
    for spec in "$@"; do
      add_explicit "$spec"
    done ;;
esac

# --- the runner --------------------------------------------------------------
# run <index> — print the step marker, run the step, and on failure print
# CHAIN_STOPPED_AT and exit with the step's code (the EXIT trap then owns
# teardown). if/fi with an explicit return 0: a step helper ending in
# [ cond ] && action would return 1 when the step PASSED and stop a green
# chain after its first step.
CHAIN_STOPPED_AT="-"
run() {
  local i="$1" rc=0 step_t0 step_elapsed
  step_t0=$SECONDS
  printf 'CHAIN_STEP: %d/%d %s start=%s\n' "$((i + 1))" "${#STEP_NAMES[@]}" "${STEP_NAMES[$i]}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if "${STEP_FUNCS[$i]}"; then
    step_elapsed=$((SECONDS - step_t0))
    printf 'CHAIN_STEP_DONE: %s elapsed=%ss end=%s\n' "${STEP_NAMES[$i]}" "$step_elapsed" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  else
    rc=$?
    printf 'CHAIN_STOPPED_AT: %s rc=%d\n' "${STEP_NAMES[$i]}" "$rc"
    CHAIN_STOPPED_AT="${STEP_NAMES[$i]}"
    exit "$rc"
  fi
  return 0
}

# --- the EXIT trap (#39: the chain owns the lifecycle) -----------------------
# Always runs: restores the operator's flags if the pool bracket changed
# them and the restore step never ran, clears every harness quorum with
# the operators live, asserts the zero state, and writes the .exit file
# with rc, stopped-at and the PASS/FAIL tallies. TEARDOWN=0 skips the
# quorum clear and the zero-state assert (never the .exit file). The
# tuning mode (BROAD_TEARDOWN=0) never clears anything: it only verifies
# the zero state read-only, TEARDOWN or not.
on_exit() {
  local rc="$?"
  local residue=0 before_failures pass fail chain_elapsed
  if [ "${NEED_RESTORE:-0}" = 1 ]; then
    printf '[chain] restoring the control operator (deploy.sh operators, default --endpoint-port-range)\n'
    if env -u ENDPOINT_PORT_RANGE "$AWS_DIR/deploy.sh" operators; then
      NEED_RESTORE=0
    else
      printf '[chain] WARN: the operator restore failed — the fleet may still carry --endpoint-port-range=2379-2381\n'
    fi
  fi
  if [ "${BROAD_TEARDOWN:-1}" = 0 ]; then
    # The tuning mode (#15): no sweep, success or failure, TEARDOWN or not —
    # tuning removed only its own UID-registered fixtures. The verification
    # is read-only and fail-closed (a failed read is residue, never an empty
    # fleet); residue is left exactly as found.
    printf '[chain] teardown: scoped (tuning mode) — the chain deletes nothing; verifying the zero state read-only\n'
    before_failures="$E2E_FAILURES"
    ( assert_fleet_zero_strict && [ "$E2E_FAILURES" -eq "$before_failures" ] ) || residue=1
    if [ "$residue" = 0 ]; then
      printf '[chain] teardown: the zero state holds\n'
    else
      printf '[chain] teardown: ZERO STATE FAILED — residue left as found (nothing deleted): report it, never sweep it\n'
      if [ "$rc" -eq 0 ]; then rc=1; fi
    fi
  elif [ "${TEARDOWN:-1}" = 1 ]; then
    printf '[chain] teardown: clearing harness quorums and asserting the fleet zero state\n'
    before_failures="$E2E_FAILURES"
    ( clear_harness_quorums ) || residue=1
    ( assert_fleet_zero && [ "$E2E_FAILURES" -eq "$before_failures" ] ) || residue=1
    if [ "$residue" = 0 ]; then
      printf '[chain] teardown: the zero state holds\n'
    else
      printf '[chain] teardown: ZERO STATE FAILED — the chain left residue behind\n'
      if [ "$rc" -eq 0 ]; then rc=1; fi
    fi
  else
    printf '[chain] teardown skipped (TEARDOWN=0)\n'
  fi
  pass="$(grep -c '^PASS' "$LOG" 2>/dev/null || true)"
  fail="$(grep -c '^FAIL' "$LOG" 2>/dev/null || true)"
  chain_elapsed=$((SECONDS - CHAIN_T0))
  printf '[chain] elapsed=%ss\n' "$chain_elapsed"
  printf 'CHAIN_RESULT: PASS %d FAIL %d rc=%d\n' "${pass:-0}" "${fail:-0}" "$rc"
  {
    printf 'rc=%d\n' "$rc"
    printf 'stopped_at=%s\n' "$CHAIN_STOPPED_AT"
    printf 'pass=%d\n' "${pass:-0}"
    printf 'fail=%d\n' "${fail:-0}"
    printf 'elapsed=%ss\n' "$chain_elapsed"
    printf 'CHAIN_RESULT: PASS %d FAIL %d rc=%d\n' "${pass:-0}" "${fail:-0}" "$rc"
  } > "$EXIT_FILE"
  # The process exits with the recorded rc, so a residue verdict the trap
  # added is never a green exit code beside a red exit file.
  exit "$rc"
}
trap on_exit EXIT

# --- go ----------------------------------------------------------------------
printf '[chain] mode=%s steps=%d log=%s\n' "${1:-}" "${#STEP_NAMES[@]}" "${LOG#"$ROOT"/}"
for i in "${!STEP_NAMES[@]}"; do
  run "$i"
done
printf '[chain] every step green\n'

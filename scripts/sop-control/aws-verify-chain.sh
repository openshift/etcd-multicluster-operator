#!/usr/bin/env bash
# scripts/sop-control/aws-verify-chain.sh
#   [--mode <merge-batch|smoke|tuning|"suite list">]
#   [--start-from <gates|registry|deploy|verify-fleet|e2e>]
#   [--skip-gates] [--full-sop] [--dry-run]
#
# Tier 3 of the #49 verification cadence, in-repo and account-agnostic
# (#61): the once-per-merge-batch AWS chain, replacing ad-hoc per-host
# wrapper scripts. Outer steps, in order, from --start-from:
#
#   gates         make gates                    (Tier 1; --skip-gates when
#                                                it already ran on this commit)
#   registry      scripts/aws/registry.sh all   (--full-sop: control run of
#                                                mco-aws-registry)
#   deploy        scripts/aws/deploy.sh all     (--full-sop: control run of
#                                                mco-launch-eks)
#   verify-fleet  control run of mco-verify-fleet (non-zero on SOP-STOP,
#                                                via verdict.sh)
#   e2e           control run of mco-suite-run, then the chain RESULT is
#                 CERTIFIED from the runner's own exit file: the newest
#                 chain-*.exit written during this step must carry
#                 `CHAIN_RESULT: PASS <n>=1+ FAIL 0 rc=0` and
#                 `stopped_at=-`. A control model that printed SOP-DONE
#                 over a red chain still fails here (rc 4).
#
# Environment: MCO_CHAIN_MODE (= --mode), FAILURE_DOMAIN (default
# cluster), MCO_CONTROL_MODEL (passed through to run.sh), START_FROM,
# DRYRUN=1 (= --dry-run). Flags win over the environment.
#
# --dry-run validates the arguments and prints the resolved step plan;
# it touches neither AWS nor make, and needs no site binding.
#
# Each outer step is logged with UTC start/end and elapsed seconds to
# $AWS_STATE_DIR/verify-chain-<UTC-ts>.log; the run ends with a
# VERIFY_CHAIN_RESULT: block fit to paste into a pull request description.
#
# Exit codes: 0 green; 2 usage; 4 chain certification failed; otherwise
# the failing step's own code (verdict.sh: 2 = SOP-STOP, 3 = no marker).
#
# Run on the HOST, against the site binding.
set -euo pipefail

SOP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SOP_DIR/../.." && pwd)"

STEPS=(gates registry deploy verify-fleet e2e)

usage() {
  cat >&2 <<EOF
usage: $0 [--mode <merge-batch|smoke|tuning|"suite list">]
          [--start-from <gates|registry|deploy|verify-fleet|e2e>]
          [--skip-gates] [--full-sop] [--dry-run]
  --mode        chain mode (default merge-batch; env MCO_CHAIN_MODE);
                tuning (#15) runs alone, never in a suite list
  --start-from  first outer step to run (default gates; env START_FROM)
  --skip-gates  skip 'make gates' (Tier 1 already ran on this commit)
  --full-sop    run registry/deploy as control-model SOPs, not scripts
  --dry-run     print the resolved plan, touch nothing (env DRYRUN=1)
EOF
  exit 2
}

# The tuning mode rule (#15), shared with run.sh and mco-suite-run.
# shellcheck source=../../harness/aws/e2e/chain-modes.sh
source "$ROOT/harness/aws/e2e/chain-modes.sh"

# valid_mode <mode> — smoke | merge-batch | tuning | a word list of suites.
# tuning is the opt-in #15 acceptance and runs ALONE: chain_mode_ok is
# applied FIRST, to every mode, so any other mode naming tuning (`update
# tuning`, `smoke tuning`, `tuning:<arg>`, ...) is refused with its reason
# before anything else is validated or run.
valid_mode() {
  local mode="$1" word
  # shellcheck disable=SC2086 # a mode is a word list
  chain_mode_ok $mode || return 1
  case "$mode" in
    smoke|merge-batch|tuning) return 0 ;;
    "") return 1 ;;
  esac
  for word in $mode; do
    case "$word" in
      launch:one|launch:three|operate:one|operate:three|stop:one|stop:three) ;;
      failover|move|multi|readvertise|samename|pool|update|mixed-arch|verify) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

# step_index <name> — print the step's position, or fail
step_index() {
  local i
  for i in "${!STEPS[@]}"; do
    if [ "${STEPS[$i]}" = "$1" ]; then printf '%d' "$i"; return 0; fi
  done
  return 1
}

# step_command <step> <full-sop 0|1> — the resolved command line
step_command() {
  case "$1:$2" in
    gates:*)        echo "make gates" ;;
    registry:0)     echo "scripts/aws/registry.sh all" ;;
    registry:1)     echo "scripts/sop-control/run.sh mco-aws-registry" ;;
    deploy:0)       echo "scripts/aws/deploy.sh all" ;;
    deploy:1)       echo "scripts/sop-control/run.sh mco-launch-eks" ;;
    verify-fleet:*) echo "scripts/sop-control/run.sh mco-verify-fleet" ;;
    e2e:*)          echo "scripts/sop-control/run.sh mco-suite-run" ;;
    *) return 1 ;;
  esac
}

# print_plan — the resolved plan, one PLAN line per outer step
print_plan() {
  local i name from_i state
  from_i="$(step_index "$START_FROM")"
  echo "VERIFY_CHAIN_PLAN: mode=\"$MODE\" failure_domain=$FAILURE_DOMAIN start_from=$START_FROM skip_gates=$SKIP_GATES full_sop=$FULL_SOP"
  for i in "${!STEPS[@]}"; do
    name="${STEPS[$i]}"
    state=run
    if [ "$i" -lt "$from_i" ]; then state="skip (before --start-from)"; fi
    if [ "$name" = gates ] && [ "$SKIP_GATES" = 1 ]; then state="skip (--skip-gates)"; fi
    printf 'PLAN: %d/%d %s: %s [%s]\n' "$((i + 1))" "${#STEPS[@]}" "$name" \
      "$(step_command "$name" "$FULL_SOP")" "$state"
    if [ "$name" = e2e ]; then
      printf 'PLAN:      env MCO_CHAIN_MODE="%s" FAILURE_DOMAIN=%s\n' "$MODE" "$FAILURE_DOMAIN"
      echo "PLAN:      certify newest new chain-*.exit: CHAIN_RESULT: PASS <n>=1+ FAIL 0 rc=0, stopped_at=-"
    fi
  done
}

# --- chain-result certification (testable; no AWS) ---------------------------

# snapshot_exits <state-dir> — one chain-*.exit path per line
snapshot_exits() {
  local f
  for f in "$1"/chain-*.exit; do
    if [ -e "$f" ]; then printf '%s\n' "$f"; fi
  done
  return 0
}

# newest_new_exit <state-dir> <snapshot-text> — the newest chain-*.exit
# not in the snapshot; empty output (rc 1) when none appeared
newest_new_exit() {
  local f best=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if grep -qxF -- "$f" <<<"$2"; then continue; fi
    if [ -z "$best" ] || [ "$f" -nt "$best" ]; then best="$f"; fi
  done < <(snapshot_exits "$1")
  [ -n "$best" ] || return 1
  printf '%s\n' "$best"
}

# certify_chain_exit <exit-file> — rc 0 iff the runner's own exit file
# records a green chain: CHAIN_RESULT: PASS <n>=1+ FAIL 0 rc=0 and
# stopped_at=-. Otherwise prints why (and the failing suite evidence
# from the sibling log) and returns 4.
certify_chain_exit() {
  local exit_file="$1" log
  if [ ! -s "$exit_file" ]; then
    echo "certify: $exit_file is missing or empty — the chain never finished"
    return 4
  fi
  if grep -Eq '^CHAIN_RESULT: PASS [1-9][0-9]* FAIL 0 rc=0$' "$exit_file" \
     && grep -Eq '^stopped_at=-$' "$exit_file"; then
    return 0
  fi
  echo "certify: $exit_file does not record a green chain:"
  sed 's/^/  | /' "$exit_file"
  log="${exit_file%.exit}.log"
  if [ -f "$log" ]; then
    echo "certify: failing evidence from ${log##*/}:"
    { grep -E '^(CHAIN_STOPPED_AT|CHAIN_RESULT|== |FAIL)' "$log" || true; } | tail -25 | sed 's/^/  | /'
  fi
  return 4
}

# --- outer-step execution ------------------------------------------------------

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

RESULT_LINES=()

# run_step <name> <command...> — run one outer step, teeing to the
# verify-chain log with UTC start/end and elapsed seconds
run_step() {
  local name="$1" start t0 end rc=0
  shift
  start="$(utc_now)"; t0=$SECONDS
  printf 'STEP %s start=%s cmd=%s\n' "$name" "$start" "$*" | tee -a "$VLOG"
  set +e
  "$@" 2>&1 | tee -a "$VLOG"
  rc=${PIPESTATUS[0]}
  set -e
  end="$(utc_now)"
  STEP_ELAPSED=$((SECONDS - t0))
  printf 'STEP_DONE %s rc=%d elapsed=%ds end=%s\n' "$name" "$rc" "$STEP_ELAPSED" "$end" | tee -a "$VLOG"
  RESULT_LINES+=("step_${name}=rc${rc} elapsed=${STEP_ELAPSED}s start=${start} end=${end}")
  return "$rc"
}

# result_block <overall rc> <stopped-at> — the PR-ready summary
result_block() {
  local rc="$1" stopped="$2" verdict=PASS l commit
  if [ "$rc" -ne 0 ]; then verdict=FAIL; fi
  commit="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  {
    echo "VERIFY_CHAIN_RESULT:"
    echo "  result=$verdict rc=$rc stopped_at=$stopped"
    echo "  mode=\"$MODE\" failure_domain=$FAILURE_DOMAIN start_from=$START_FROM skip_gates=$SKIP_GATES full_sop=$FULL_SOP"
    echo "  commit=$commit"
    echo "  elapsed=$((SECONDS - T_ALL))s"
    for l in "${RESULT_LINES[@]:-}"; do
      if [ -n "$l" ]; then echo "  $l"; fi
    done
    echo "  chain_exit=${CHAIN_EXIT_FILE:--}"
    echo "  chain_result=${CHAIN_RESULT_LINE:--}"
    echo "  log=${VLOG#"$ROOT"/}"
    echo "VERIFY_CHAIN_END"
  } | tee -a "$VLOG"
}

# e2e_step — launch the suite-run SOP, then certify the chain's own
# exit file (never the model's SOP-DONE alone)
e2e_step() {
  local snap cert_rc=0 sop_rc=0 cert_out f
  snap="$(snapshot_exits "$AWS_STATE_DIR")"
  export MCO_CHAIN_MODE="$MODE" FAILURE_DOMAIN
  run_step e2e scripts/sop-control/run.sh mco-suite-run || sop_rc=$?
  if f="$(newest_new_exit "$AWS_STATE_DIR" "$snap")"; then
    CHAIN_EXIT_FILE="${f#"$ROOT"/}"
    CHAIN_RESULT_LINE="$(grep -E '^CHAIN_RESULT:' "$f" || true)"
    cert_out="$(certify_chain_exit "$f")" || cert_rc=$?
    if [ -n "$cert_out" ]; then printf '%s\n' "$cert_out" | tee -a "$VLOG"; fi
  else
    echo "certify: no new chain-*.exit appeared in ${AWS_STATE_DIR#"$ROOT"/} during the e2e step" | tee -a "$VLOG"
    cert_rc=4
  fi
  if [ "$sop_rc" -ne 0 ]; then return "$sop_rc"; fi
  return "$cert_rc"
}

main() {
  MODE="${MCO_CHAIN_MODE:-merge-batch}"
  START_FROM="${START_FROM:-gates}"
  FAILURE_DOMAIN="${FAILURE_DOMAIN:-cluster}"
  SKIP_GATES=0
  FULL_SOP=0
  DRY=0
  if [ "${DRYRUN:-0}" = 1 ]; then DRY=1; fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode)       [ $# -ge 2 ] || usage; MODE="$2"; shift 2 ;;
      --start-from) [ $# -ge 2 ] || usage; START_FROM="$2"; shift 2 ;;
      --skip-gates) SKIP_GATES=1; shift ;;
      --full-sop)   FULL_SOP=1; shift ;;
      --dry-run)    DRY=1; shift ;;
      -h|--help)    usage ;;
      *) echo "unknown argument: $1" >&2; usage ;;
    esac
  done
  valid_mode "$MODE" \
    || { echo "--mode must be smoke, merge-batch, tuning (alone), or a suite list (got '$MODE')" >&2; usage; }
  step_index "$START_FROM" >/dev/null \
    || { echo "--start-from must be one of: ${STEPS[*]} (got '$START_FROM')" >&2; usage; }

  if [ "$DRY" = 1 ]; then
    print_plan
    return 0
  fi

  # Live run: the binding and the state dir keyed by it.
  # shellcheck source-path=SCRIPTDIR source=../aws/lib.sh
  source "$ROOT/scripts/aws/lib.sh"
  T_ALL=$SECONDS
  VLOG="$AWS_STATE_DIR/verify-chain-$(date -u +%Y%m%dT%H%M%SZ).log"
  CHAIN_EXIT_FILE=""
  CHAIN_RESULT_LINE=""
  : > "$VLOG"
  cd "$ROOT"
  print_plan | tee -a "$VLOG"

  local from_i i name rc=0 stopped="-" cmd
  from_i="$(step_index "$START_FROM")"
  for i in "${!STEPS[@]}"; do
    name="${STEPS[$i]}"
    [ "$i" -ge "$from_i" ] || continue
    if [ "$name" = gates ] && [ "$SKIP_GATES" = 1 ]; then continue; fi
    if [ "$name" = e2e ]; then
      e2e_step || rc=$?
    else
      cmd="$(step_command "$name" "$FULL_SOP")"
      # shellcheck disable=SC2086 # the resolved command is a word list
      run_step "$name" $cmd || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then stopped="$name"; break; fi
  done
  result_block "$rc" "$stopped"
  return "$rc"
}

# Sourceable for the unit tests (guard-test.sh): run only when executed.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi

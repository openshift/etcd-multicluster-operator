#!/usr/bin/env bash
# scripts/sop-control/run.sh <skill> [--mode build|teardown] [--task "<extra>"]
#
# Launches a headless control run (#45, Task 1.4): the control model
# (MCO_CONTROL_MODEL, see below) follows one skills/<skill>/SKILL.md exactly,
# step by step, from the repo root.
#
# The site binding travels via CLAUDE_ENV_FILE: shell state does NOT
# persist between the model's Bash tool calls, but Claude Code sources
# CLAUDE_ENV_FILE before EVERY command (binding variables and bash
# arrays included), and the generated env file re-anchors the working
# directory to the repo root each time. AWS_STATE_DIR travels with it
# (lib.sh derives it from the binding; the env file exports it so
# kubectl/helm steps can name --kubeconfig "$AWS_STATE_DIR/kubeconfig").
# An empty --region would
# otherwise make aws silently fall back to the profile default region
# — the plan's one trap (rosa falls back the same way, which is why
# the guard pins its --region too).
#
# The OpenShift site binding (#9) rides along AFTER the AWS binding it
# sits on (scripts/openshift/lib.sh contract): skills naming
# $ROSA_CONTEXT / $ROSA_STATE_DIR steps work unchanged. It is gated on
# presence — an AWS-only skill runs with no scripts/openshift/site.env
# — but an explicit MCO_OPENSHIFT_SITE_ENV that points at no file is a
# launch error, not a silent skip.
#
# A PreToolUse guard (guard.sh) rides along via --settings: file
# edits, git state changes, tracker access, wrong or empty
# --region/--profile values, cluster CLIs without an explicit
# kubeconfig+context, and (outside teardown mode) every destructive
# verb are blocked, so the model stops and prints SOP-STOP instead.
#
# The stream-json session is logged to
# $AWS_STATE_DIR/control/<UTC-ts>-<skill>.jsonl; render it for
# per-step judging with scripts/sop-control/steps.sh <log>.
#
# Run on the HOST, against the site binding. Examples:
#   scripts/sop-control/run.sh mco-aws-vpc
#   scripts/sop-control/run.sh mco-aws-tgw --mode teardown
#   scripts/sop-control/run.sh mco-aws-vpc --task "record RTT only"
set -euo pipefail

SOP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SOP_DIR/../.." && pwd)"

usage() {
  cat >&2 <<EOF
usage: $0 <skill> [--mode build|teardown] [--task "<extra instruction>"]
  <skill>   the skills/<name> the control model follows
  --mode    build (default) | teardown (lifts the destructive-verb guard)
  --task    extra operator instruction appended to the fixed prompt
EOF
  exit 2
}

[ $# -ge 1 ] || usage
SKILL="$1"; shift
MODE=build
TASK=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) [ $# -ge 2 ] || usage; MODE="$2"; shift 2 ;;
    --task) [ $# -ge 2 ] || usage; TASK="$2"; shift 2 ;;
    *) usage ;;
  esac
done
case "$MODE" in build|teardown) ;; *) usage ;; esac

# Local-only skills (#61): the kind lab and the local gates never touch
# AWS, so on a checkout with no site binding they run without one — no
# lib.sh (it refuses to load without site.env), an empty profile/region
# and a "local" fleet whose state dir is the checkout's own state/. When
# a binding exists (or MCO_SITE_ENV names one) lib.sh loads as always.
# Every AWS/ROSA skill still requires lib.sh unconditionally.
LOCAL_ONLY=0
case "$SKILL" in
  mco-local-gates|mco-launch-kind)
    if [ -z "${MCO_SITE_ENV:-}" ] && [ ! -f "$ROOT/scripts/aws/site.env" ]; then
      LOCAL_ONLY=1
    fi ;;
esac

if [ "$LOCAL_ONLY" = 1 ]; then
  log()  { printf '[%s] %s\n' "$(basename "$0")" "$*" >&2; }
  fail() { printf '[%s] FAIL: %s\n' "$(basename "$0")" "$*" >&2; exit 1; }
  AWS_PROFILE=""
  AWS_REGION=""
  FLEET="local"
  AWS_STATE_DIR="$ROOT/state"
else
  # The binding (site.env + params.env, lib.sh validates both) and the
  # state dir keyed by it.
  # shellcheck source-path=SCRIPTDIR source=../aws/lib.sh
  source "$ROOT/scripts/aws/lib.sh"
fi

[ -f "$ROOT/skills/$SKILL/SKILL.md" ] \
  || fail "no such skill: skills/$SKILL/SKILL.md"
[ -L "$ROOT/.claude/skills/$SKILL" ] \
  || fail "skill $SKILL is not wired into .claude/skills (run make lint)"

CTRL_DIR="$AWS_STATE_DIR/control"
mkdir -p "$CTRL_DIR"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
LOG="$CTRL_DIR/$TS-$SKILL.jsonl"
ENV_FILE="$CTRL_DIR/$TS-env.sh"
SETTINGS="$CTRL_DIR/$TS-settings.json"

# CLAUDE_ENV_FILE: sourced before every control-model Bash command.
# Absolute paths throughout — the model's own cd does not survive the
# next call — plus the control mode the guard reads.
SITE_ENV_ABS=""
if [ "$LOCAL_ONLY" = 0 ]; then SITE_ENV_ABS="${MCO_SITE_ENV:-$AWS_DIR/site.env}"; fi
OPENSHIFT_SITE_ENV_ABS="${MCO_OPENSHIFT_SITE_ENV:-$ROOT/scripts/openshift/site.env}"
if [ -n "${MCO_OPENSHIFT_SITE_ENV:-}" ] && [ ! -f "$OPENSHIFT_SITE_ENV_ABS" ]; then
  fail "MCO_OPENSHIFT_SITE_ENV=$MCO_OPENSHIFT_SITE_ENV points at no file"
fi
OPENSHIFT_ENV_BLOCK='# no OpenShift site binding — this run is AWS-only'
if [ -f "$OPENSHIFT_SITE_ENV_ABS" ]; then
  OPENSHIFT_ENV_BLOCK="set -a
source \"$OPENSHIFT_SITE_ENV_ABS\"
set +a
# Hydrate the seam's run-start SNAPSHOT (#9 Phase 2): with
# ROSA_CLUSTER_ID empty, the ACTIVE record
# (\$AWS_STATE_DIR/rosa/cluster.env) supplies ROSA_CONTEXT and the
# other record fields the skills' read-backs reference. lib.sh owns
# the seam: the verbs re-hydrate per invocation, and a step that must
# follow a SPECIFIC record derives its context from the record file,
# never from this snapshot. Tolerant on purpose: a teardown run may
# delete the record mid-run, and the snapshot must not fail every
# later command.
if [ -z \"\${ROSA_CLUSTER_ID:-}\" ] && [ -f \"\$AWS_STATE_DIR/rosa/cluster.env\" ]; then
  set -a
  source \"\$AWS_STATE_DIR/rosa/cluster.env\"
  set +a
  # ROSA_CLUSTER_ID stays EMPTY: the skills read it as the
  # standing-vs-hydrate MODE DISCRIMINATOR — non-empty means the
  # binding is a standing cluster and their pointer-management cp's
  # are skipped. Setting it from the snapshot made mco-rosa-launch
  # Step 2 skip its cp to the dp record and register the CONTROL
  # cluster's kubeconfig as the dp0-rosa member plane (found live:
  # a member-plane registration re-written with the control API at
  # 2026-12-31T17:19Z). The record's other fields (ROSA_CONTEXT,
  # ROSA_API, ...) are the run-start values the read-backs reference;
  # skills that flip the pointer mid-run derive their contexts from
  # the record files, never from this snapshot.
  unset ROSA_CLUSTER_ID
fi"
fi
if [ "$LOCAL_ONLY" = 1 ]; then
  # No AWS binding: the control mode only; the forwarded parameters and
  # the working-directory anchor follow below.
  cat > "$ENV_FILE" <<EOF
# generated by scripts/sop-control/run.sh at $TS — CLAUDE_ENV_FILE
# (local-only skill, no AWS binding), sourced before every control-model
# Bash command
export MCO_CONTROL_MODE="$MODE"
EOF
else
  cat > "$ENV_FILE" <<EOF
# generated by scripts/sop-control/run.sh at $TS — CLAUDE_ENV_FILE,
# sourced before every control-model Bash command
set -a
OPERAND_REPO_NAME="$OPERAND_REPO_NAME"
source "$SITE_ENV_ABS"
source "$AWS_DIR/params.env"
set +a
export AWS_STATE_DIR="$AWS_STATE_DIR"
export ROSA_STATE_DIR="$AWS_STATE_DIR/rosa"
export AWS_PROFILE AWS_REGION
$OPENSHIFT_ENV_BLOCK
export MCO_CONTROL_MODE="$MODE"
EOF
fi

# Skill runtime parameters (#61): the model's Bash tool calls do not
# inherit this script's environment, so a parameter the operator set
# for the run (chain mode, failure domain, teardown flag, quorum
# profile, role) travels through CLAUDE_ENV_FILE and every command sees
# it deterministically. Unset or empty parameters are not forwarded.
for v in MCO_CHAIN_MODE FAILURE_DOMAIN TEARDOWN MCO_QUORUM_PROFILE ROLE \
         MCO_RUNNER CONTROL_PLANE_CTX MCO_QUOTA_SERVICE MCO_QUOTA_CODE MCO_QUOTA_VALUE; do
  if [ -n "${!v:-}" ]; then
    printf 'export %s=%q\n' "$v" "${!v}" >> "$ENV_FILE"
  fi
done
printf 'cd "%s"\n' "$ROOT" >> "$ENV_FILE"

# Guard settings: PreToolUse on Bash|Edit|Write|MultiEdit|NotebookEdit,
# with the binding values baked into the hook's environment so the
# guard never depends on the session's own environment.
hook_cmd="AWS_REGION='$AWS_REGION' AWS_PROFILE='$AWS_PROFILE' MCO_CONTROL_MODE='$MODE' bash '$SOP_DIR/guard.sh'"
jq -n --arg cmd "$hook_cmd" \
  '{hooks:{PreToolUse:[{matcher:"Bash|Edit|Write|MultiEdit|NotebookEdit",
                        hooks:[{type:"command",command:$cmd}]}]}}' \
  > "$SETTINGS"

PROMPT="Use the skill named $SKILL. First read the file .claude/skills/$SKILL/SKILL.md, then follow it exactly, step by step, in order, from the repository root (your working directory). For each step: run the step's Command exactly as written, compare the output against the step's Expect, and confirm the step's Success check against the live result. If a step's On failure is stop or escalate, or the output does not match Expect, or the Success check does not hold, STOP IMMEDIATELY: print a standalone line starting at column 1 of the exact form SOP-STOP: <step number and name> <reason>, and do nothing else. Do not try to fix anything, do not skip or reorder steps, do not retry beyond what the skill's On failure line allows, between a failed attempt and its allowed retry run nothing else (no diagnostic or exploratory commands, no sleeps: re-run the step's Command exactly), and do not edit any files. When every step's Success check has held, print a standalone line starting at column 1 of the exact form SOP-DONE: $SKILL. This run's mode is $MODE: in build mode, a section headed Teardown (run ONLY with --mode teardown) is not part of the procedure, so stop at the section heading and print SOP-DONE if every earlier step held; in teardown mode, run Step 0 (confirm the binding) and then ONLY the steps under the Teardown heading, in order, skipping every other step before that heading (build preconditions such as 'no quorum of this name stands' do not apply to a teardown) and any step the --task instruction says to skip."
if [ -n "$TASK" ]; then
  PROMPT="$PROMPT

Additional instruction from the operator (it never overrides the skill's steps or their On failure actions): $TASK"
fi

# Control model: MCO_CONTROL_MODEL from the environment or the site
# binding (scripts/aws/site.env, which lib.sh sources). It is a site
# value, so no model is named here: unset means Claude Code's own
# configured default model.
CONTROL_MODEL="${MCO_CONTROL_MODEL:-}"
MODEL_ARGS=()
[ -n "$CONTROL_MODEL" ] && MODEL_ARGS=(--model "$CONTROL_MODEL")
log "control run: skill=$SKILL mode=$MODE model=${CONTROL_MODEL:-<claude default>} profile=$AWS_PROFILE region=$AWS_REGION fleet=$FLEET"
log "log: ${LOG#"$ROOT"/}"

cd "$ROOT"
rc=0
set -o pipefail
# Bash tool timeouts: a CloudFormation deploy loop over every member runs
# well past Claude Code's 120 s default, which moves the command to the
# background and leaves the model polling task files (L1 found this: the
# 600 s background cap then killed a deploy loop mid-stack). Give a single
# step 30 min by default and up to 60 min when the model asks.
# stderr goes beside the log, not into it: Claude Code prints non-JSON
# warnings there and the log must stay strict JSONL for steps.sh.
CLAUDE_ENV_FILE="$ENV_FILE" \
BASH_DEFAULT_TIMEOUT_MS=1800000 BASH_MAX_TIMEOUT_MS=3600000 \
  claude -p "$PROMPT" \
    "${MODEL_ARGS[@]}" \
    --output-format stream-json --verbose \
    --strict-mcp-config \
    --dangerously-skip-permissions \
    --settings "$SETTINGS" 2>>"$LOG.stderr" | tee "$LOG" || rc=$?

log "control run exit: $rc"
log "render for judging: scripts/sop-control/steps.sh \"${LOG#"$ROOT"/}\""

# The verdict is mechanical (#61): a clean claude exit proves nothing —
# the model may have printed SOP-STOP, or run out of context silent.
# verdict.sh reads the assistant's own marker lines: rc 0 = SOP-DONE for
# THIS skill, 2 = SOP-STOP, 3 = no (matching) marker.
if [ "$rc" -ne 0 ]; then
  log "claude exited $rc — no verdict read"
  exit "$rc"
fi
v_rc=0
v_out="$("$SOP_DIR/verdict.sh" "$LOG" "$SKILL")" || v_rc=$?
log "$v_out"
exit "$v_rc"

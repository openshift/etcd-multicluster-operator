#!/usr/bin/env bash
# scripts/sop-control/verdict.sh <stream-json-log> [expected-skill]
#
# The mechanical verdict of a control run (#61): reads the stream-json
# log scripts/sop-control/run.sh wrote and decides pass/fail from the
# ASSISTANT's own marker lines — nothing else. Only line-anchored
# markers inside `type == "assistant"` text blocks count; a prompt echo
# in a user/system event, a tool result, or a mid-sentence mention
# ("do not print SOP-STOP: unless ...") never matches.
#
#   SOP-STOP:  any assistant line anchored at SOP-STOP: -> stop (rc 2).
#              Checked BEFORE SOP-DONE: a run that ever emitted a STOP
#              fails, even when it also printed a DONE.
#   SOP-DONE:  at least one anchored SOP-DONE: line (and, when
#              <expected-skill> is given, its skill token matches) ->
#              done (rc 0).
#   neither    missing/empty log, silent context exhaustion, or a DONE
#              naming another skill -> missing (rc 3).
#
# One machine-parseable line on stdout:
#   SOP_VERDICT=done|stop|missing marker="<matched line>"
#
# Bash + jq only (the devcontainer has no python3).
set -euo pipefail

[ $# -ge 1 ] && [ $# -le 2 ] \
  || { echo "usage: $0 <stream-json-log> [expected-skill]" >&2; exit 2; }
LOG="$1"
EXPECT="${2:-}"

emit() { # emit <verdict> <marker> <rc>
  local marker="${2//\"/\'}"
  printf 'SOP_VERDICT=%s marker="%s"\n' "$1" "$marker"
  exit "$3"
}

[ -s "$LOG" ] || emit missing "" 3

# Every assistant text block, one JSON string per block. fromjson?
# tolerates the non-JSON noise a log may carry between events.
text="$(jq -Rr 'fromjson? | select(type == "object" and .type == "assistant")
                | .message.content[]? | select(.type == "text") | .text' \
        "$LOG" 2>/dev/null || true)"

stop_line="" done_line="" mismatch=""
while IFS= read -r line; do
  if [[ "$line" =~ ^[[:space:]]*SOP-STOP:([[:space:]]|$) ]]; then
    stop_line="${line#"${line%%[![:space:]]*}"}"
    break
  fi
  if [[ "$line" =~ ^[[:space:]]*SOP-DONE:[[:space:]]*([^[:space:]]+) ]]; then
    if [ -z "$EXPECT" ] || [ "${BASH_REMATCH[1]}" = "$EXPECT" ]; then
      done_line="${line#"${line%%[![:space:]]*}"}"
    else
      # a DONE naming another skill: kept only for the report
      mismatch="${line#"${line%%[![:space:]]*}"}"
    fi
  fi
done <<<"$text"

if [ -n "$stop_line" ]; then emit stop "$stop_line" 2; fi
if [ -n "$done_line" ]; then emit "done" "$done_line" 0; fi
emit missing "$mismatch" 3

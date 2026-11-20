#!/usr/bin/env bash
# scripts/sop-control/steps.sh <log.jsonl>
#
# Renders a control run's stream-json log (scripts/sop-control/run.sh)
# for per-step judging: every Bash tool_use in execution order with
# its command, the assistant text that preceded it in the same message
# (the step it claims to be running), and its tool_result (is_error,
# the reported exit code when present, and the first/last 15 lines of
# the output), plus the assistant's SOP-STOP/SOP-DONE marker lines and
# the final result text. Writes <log>.steps.md.
#
# Bash + jq only (the devcontainer has no python3).
#
# SC2016: the printf format strings are literal by design.
# shellcheck disable=SC2016
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: $0 <control-run-log.jsonl>" >&2; exit 2; }
LOG="$1"
[ -f "$LOG" ] || { echo "steps: no such log: $LOG" >&2; exit 1; }
OUT="$LOG.steps.md"

declare -a ORDER=()
declare -A CMD CTX RES ERR
MARKERS=""
FINAL=""

# add_markers <text> — collect SOP-STOP/SOP-DONE lines
add_markers() {
  local m
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    MARKERS+="  - $m"$'\n'
  done < <(printf '%s\n' "$1" | grep -E '^SOP-(STOP|DONE):' || true)
}

while IFS= read -r line; do
  [ -n "$line" ] || continue
  type="$(jq -r '.type // empty' <<<"$line" 2>/dev/null)" || continue
  case "$type" in
    assistant)
      nblocks="$(jq -r '.message.content | length' <<<"$line")"
      ctx=""
      for ((b = 0; b < nblocks; b++)); do
        bt="$(jq -r ".message.content[$b].type // empty" <<<"$line")"
        case "$bt" in
          text)
            txt="$(jq -r ".message.content[$b].text // empty" <<<"$line")"
            add_markers "$txt"
            ctx="$txt"
            ;;
          tool_use)
            name="$(jq -r ".message.content[$b].name // empty" <<<"$line")"
            if [ "$name" = "Bash" ]; then
              id="$(jq -r ".message.content[$b].id // empty" <<<"$line")"
              CMD[$id]="$(jq -rj ".message.content[$b].input.command // empty" <<<"$line")"
              CTX[$id]="$ctx"
              ORDER+=("$id")
            fi
            ;;
        esac
      done
      ;;
    user)
      nblocks="$(jq -r '.message.content | length' <<<"$line")"
      for ((b = 0; b < nblocks; b++)); do
        bt="$(jq -r ".message.content[$b].type // empty" <<<"$line")"
        [ "$bt" = "tool_result" ] || continue
        id="$(jq -r ".message.content[$b].tool_use_id // empty" <<<"$line")"
        [ -n "$id" ] || continue
        RES[$id]="$(jq -r ".message.content[$b].content
                            | if type == \"string\" then .
                              else ([.[]?.text // empty] | join(\"\")) end" <<<"$line")"
        ERR[$id]="$(jq -r ".message.content[$b].is_error // false" <<<"$line")"
      done
      ;;
    result)
      FINAL="$(jq -r '.result // empty' <<<"$line")"
      [ -n "$FINAL" ] && add_markers "$FINAL"
      ;;
  esac
done < "$LOG"

# first/last 15 lines of a result body
clip() {
  awk 'NR <= 15 { print; next } { buf[NR - 15] = $0 }
       END {
         c = NR - 15
         if (NR > 30) { print "..."; for (i = c - 14; i <= c; i++) print buf[i] }
         else if (NR > 15) { for (i = 1; i <= c; i++) print buf[i] }
       }'
}

{
  printf '# Control-run steps: %s\n\n' "$(basename "$LOG")"
  printf 'Log: %s\n\n' "$LOG"
  n=0
  for id in "${ORDER[@]}"; do
    n=$((n + 1))
    printf '## %d. Bash %s\n\n' "$n" "$id"
    if [ -n "${CTX[$id]:-}" ]; then
      printf 'Claims (assistant text before the call):\n\n```\n%s\n```\n\n' \
        "$(printf '%s\n' "${CTX[$id]}" | grep -v '^[[:space:]]*$' | head -5)"
    else
      printf 'Claims: (no assistant text before the call)\n\n'
    fi
    printf 'Command:\n\n```\n%s\n```\n\n' "${CMD[$id]}"
    exitline="$(printf '%s\n' "${RES[$id]:-}" | grep -E 'Exit code [0-9]+' | tail -1 || true)"
    printf 'Result (is_error=%s%s):\n\n```\n' \
      "${ERR[$id]:-unknown}" "${exitline:+, $exitline}"
    printf '%s\n' "${RES[$id]:-<no result recorded>}" | clip
    printf '```\n\n'
  done
  printf '## SOP markers\n\n'
  if [ -n "$MARKERS" ]; then
    printf '%s' "$MARKERS"
  else
    printf '  (none printed)\n'
  fi
  printf '\n## Final result\n\n```\n%s\n```\n' "${FINAL:-<no result line>}"
} > "$OUT"

echo "steps: wrote ${OUT#"$PWD"/}"

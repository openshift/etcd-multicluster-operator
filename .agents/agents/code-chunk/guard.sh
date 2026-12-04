#!/usr/bin/env bash
# PreToolUse guard for delegated coding chunks (.agents/agents/code-chunk).
#
# A coding chunk edits files and runs local gates. It never publishes, never
# reaches a live cloud or cluster, and never touches site bindings or secrets.
# Reads the hook JSON on stdin; exit 2 (message on stderr) blocks the call.
#
#   blocked in Bash:
#     - git push, git remote (also behind -C dir / -c k=v / --flags)
#     - a command whose program is aws, rosa, eksctl, kubectl, oc, helm or a
#       nested claude session (command position: after ; & | ( ) ` newline,
#       env assignments, env/sudo/nohup/time and shell keywords)
#     - any argument naming a *site.env, .env or .env.* file (read OR write;
#       the *.example templates are allowed)
#   blocked in Read/Edit/Write/MultiEdit/NotebookEdit:
#     - a path whose basename is *site.env, .env or .env.* (not *.example)
#
# Quoted strings are one token, so a commit message that names `kubectl` or
# `site.env` is text, not an invocation. A guardrail against accidents, not a
# security boundary: `bash -c "<quoted>"` is not unwrapped. Fail closed:
# unreadable input blocks.
#
# Self-test: bash .agents/agents/code-chunk/guard-test.sh
set -uo pipefail

block() { echo "code-chunk guard: $*" >&2; exit 2; }

command -v jq >/dev/null 2>&1 || block "jq is required to evaluate hook input (failing closed)"
input="$(cat)" || block "could not read hook input (failing closed)"
printf '%s' "$input" | jq -e 'type == "object"' >/dev/null 2>&1 \
  || block "hook input is not a JSON object (failing closed)"
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty')" \
  || block "could not read tool_name (failing closed)"

# is_env_file <path> — basename is *site.env, .env or .env.*, and not *.example
is_env_file() {
  local p="$1" base
  base="${p##*/}"
  case "$base" in
    *.example) return 1 ;;
    *site.env|.env|.env.*) return 0 ;;
  esac
  return 1
}

case "$tool" in
  Read|Edit|Write|MultiEdit|NotebookEdit)
    path="$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty')" \
      || block "could not read the tool path (failing closed)"
    if [ -n "$path" ] && is_env_file "$path"; then
      block "$tool on $path is blocked: site bindings and .env files are the human's"
    fi
    exit 0
    ;;
  Bash) ;;
  *) exit 0 ;;
esac

cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty')" \
  || block "could not read the command (failing closed)"
[ -n "$cmd" ] || exit 0

# Quote-aware segmenter: one output line per simple command, tokens separated
# by \001 (quotes removed, a quoted string stays one token).
segments="$(awk '
  BEGIN { RS = "\001"; ORS = "" }
  function endtok() { if (intok) { line = line (n++ ? "\001" : "") tok; tok = ""; intok = 0 } }
  function endseg() { endtok(); if (line != "") print line "\n"; line = ""; n = 0 }
  {
    s = $0; q = ""; tok = ""; intok = 0; line = ""; n = 0
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (q != "") {
        if (c == q) q = ""
        else if (c == "\\" && q == "\"" && i < length(s)) { i++; tok = tok substr(s, i, 1) }
        else tok = tok c
        continue
      }
      if (c == "\"" || c == "\047") { q = c; intok = 1; continue }
      if (c == "\\" && i < length(s)) { i++; tok = tok substr(s, i, 1); intok = 1; continue }
      if (c ~ /[;&|()`\n]/) { endseg(); continue }
      if (c == " " || c == "\t") { endtok(); continue }
      tok = tok c; intok = 1
    }
    endseg()
  }' <<<"$cmd")" || block "could not parse the command (failing closed)"

while IFS= read -r seg; do
  [ -n "$seg" ] || continue
  IFS=$'\001' read -r -a toks <<<"$seg"

  # Any token naming a site binding / .env file (also after = or a redirect).
  for t in "${toks[@]}"; do
    cand="${t#"${t%%[!0-9<>]*}"}"
    if is_env_file "$cand" || is_env_file "${cand#*=}"; then
      block "'$t' names a site binding or .env file — ask the human for the values you need"
    fi
  done

  # Program: skip env assignments, wrappers and shell keywords.
  idx=0
  while [ "$idx" -lt "${#toks[@]}" ]; do
    case "${toks[$idx]}" in
      [A-Za-z_]*=*|env|sudo|nohup|time|command|exec|if|then|elif|else|do|while|until|'!'|'{'|'}') idx=$((idx + 1)) ;;
      *) break ;;
    esac
  done
  [ "$idx" -lt "${#toks[@]}" ] || continue
  prog="${toks[$idx]##*/}"

  case "$prog" in
    aws|rosa|eksctl|kubectl|oc|helm)
      block "$prog is blocked: a coding chunk never reaches a live cloud or cluster (use the make targets)" ;;
    claude)
      block "nested claude sessions are blocked in a coding chunk" ;;
    git)
      j=$((idx + 1)); sub=""
      while [ "$j" -lt "${#toks[@]}" ]; do
        case "${toks[$j]}" in
          -C|-c) j=$((j + 2)) ;;
          -*) j=$((j + 1)) ;;
          *) sub="${toks[$j]}"; break ;;
        esac
      done
      case "$sub" in
        push) block "git push is blocked: publishing is the human's closeout step" ;;
        remote) block "git remote is blocked: the chunk never touches remotes" ;;
      esac ;;
  esac
done <<<"$segments"

exit 0

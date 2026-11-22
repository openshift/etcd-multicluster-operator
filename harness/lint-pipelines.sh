#!/usr/bin/env bash
# Pipeline lint (#1): flag variable assignments that capture a pipeline
# into tail/head/grep/awk without a pipefail guard. Under
# set -euo pipefail such an assignment aborts the script silently when
# the filter matches nothing — a truncated pass count that reads like a
# green run, which is the M10 failure mode. Make the capture deliberate
# with an explicit `|| true` (plus a count guard where a truncated
# capture would lie), PIPESTATUS handling, or a `# lint-ok: pipefail`
# marker on the line — the marker is for pipelines whose failure is
# genuinely intended to abort, never for silencing a surprise.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

hits=0

# check_line <file> <lineno> <text> — one logical line; ifs only, so
# the lint's own set -e cannot abort on a non-matching test
check_line() {
  local file="$1" lineno="$2" text="$3"
  if [[ "$text" == *"# lint-ok: pipefail"* ]]; then return 0; fi
  if [[ "$text" == *"|| true"* || "$text" == *"PIPESTATUS"* || "$text" == *"set +o pipefail"* ]]; then
    return 0
  fi
  # an assignment (shell or make flavour)...
  if ! [[ "$text" =~ ^[[:space:]]*(local[[:space:]]+(-[[:alpha:]]+[[:space:]]+)*)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*(:?=) ]]; then
    return 0
  fi
  # ...capturing a command substitution whose pipeline ends in a filter
  # that fails or truncates on an empty match
  if ! [[ "$text" =~ \$\(.*[|][[:space:]]*(tail|head|grep|awk)([[:space:]]|$) ]]; then
    return 0
  fi
  printf '%s:%s: unguarded pipeline capture: %s\n' "$file" "$lineno" "$text"
  hits=$((hits + 1))
}

# scan <file> — join backslash continuations so a capture spanning
# lines is seen whole; report the line the logical line starts on
scan() {
  local file="$1" raw line="" start=0 lineno=0
  while IFS= read -r raw || [ -n "$raw" ]; do
    lineno=$((lineno + 1))
    if [ -z "$line" ]; then start=$lineno; fi
    if [[ "$raw" == *\\ && "$raw" != *\\\\ ]]; then
      line+="${raw%\\}"
      continue
    fi
    line+="$raw"
    check_line "$file" "$start" "$line"
    line=""
  done < "$file"
  if [ -n "$line" ]; then check_line "$file" "$start" "$line"; fi
}

for f in $(find "$ROOT/harness" "$ROOT/scripts" "$ROOT/aws" "$ROOT/kind" \
              "$ROOT/kustomize" -name '*.sh' | sort) "$ROOT/Makefile"; do
  scan "$f"
done

if [ "$hits" -gt 0 ]; then
  printf 'lint-pipelines: %d unguarded pipeline capture(s)\n' "$hits" >&2
  exit 1
fi
echo "lint-pipelines: no unguarded pipeline captures"

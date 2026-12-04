#!/usr/bin/env bash
# Path gate (#45): every path literal a script builds from its own
# location, or from $ROOT, must resolve to something that exists. The
# C0a layout move broke exactly this class of reference (AWS e2e
# suites walking ../.. towards a directory that had moved) and no
# other gate can see it: shellcheck cannot follow $(dirname "$0")-
# relative sources (SC1091 is "not following", never "not found"),
# the pipeline lint is syntactic, and the suites only run live.
#
# Checked forms, per line of every superproject *.sh:
#   $(dirname "$0")/<rel>                  resolved against the script's dir
#   $(dirname "${BASH_SOURCE[0]}")/<rel>   normalized to the above first
#   $(cd "$(dirname …)"[/rel] && pwd)/<rest>
#   source/. with a literal relative operand
#   $ROOT/<literal>                        resolved against the repo root
#
# A literal ends at the first quote, whitespace or $; a match that
# continues into a variable ($ROOT/prefix-$VAR suffix) is skipped
# whole — it cannot be resolved statically. Comment lines are not
# code and are skipped. Targets that are gitignored run state (state/,
# e2e-artifacts/, built binaries) are skipped — they are created at
# run time. Run inside the devcontainer (make lint).
#
# SC2016: the RE_* assignments are regex literals — the $ characters
# must not expand. SC2094: check()/scan_source() only print; the
# read-and-"write"-same-file pairing with the scan loop's redirection
# is a false positive (lint-pipelines.sh carries the same shape).
# shellcheck disable=SC2016,SC2094
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BS0='${BASH_SOURCE[0]}' # normalized to "$0" before matching
RE_A='\$\(dirname "\$0"\)(/[^"[:space:]$}]*)'
RE_B='\$\(cd "\$\(dirname "\$0"\)(/[^"]*)" && pwd\)(/[^"[:space:]$}]*)?'
RE_D='\$ROOT(/[^"[:space:]$}]*)'
RE_S='^[[:space:]]*(source|\.)[[:space:]]+([^[:space:];&|]+)'

findings=0

# ok_target <absolute-path> — exit 0 when the gate should not require
# the target to exist (gitignored run state) or it does exist
ok_target() {
  case "$1" in
    "$ROOT/state"|"$ROOT/state/"*) return 0 ;;
    # e2e-artifacts/ is gitignored with a directory-only pattern, which
    # `git check-ignore` does not match until the directory exists — a
    # fresh clone has none, so name it here like state/.
    "$ROOT/e2e-artifacts"|"$ROOT/e2e-artifacts/"*) return 0 ;;
  esac
  git -C "$ROOT" check-ignore -q -- "$1" 2>/dev/null && return 0
  [ -e "$1" ]
}

# check <file> <lineno> <base-dir> <rel> — resolve base+rel and report
# it when the target is missing. <rel> starts with / (or is empty).
check() {
  local target
  [ -n "$4" ] || return 0
  target="$(realpath -m "$3$4")"
  if ! ok_target "$target"; then
    printf 'path-gate: %s:%s -> %s (missing)\n' \
      "${1#"$ROOT"/}" "$2" "${target#"$ROOT"/}"
    findings=$((findings + 1))
  fi
}

# scan_source <file> <lineno> <dir> <line> — the source/. form with a
# literal relative operand (operands carrying variables, absolute
# paths and process substitutions are not statically resolvable)
scan_source() {
  local op="$4"
  [[ $4 =~ $RE_S ]] || return 0
  op="${BASH_REMATCH[2]%\"}"; op="${op#\"}"
  case "$op" in
    *'$'*|/*|'('*|'<'*) return 0 ;;
    ./*|../*) check "$1" "$2" "$3" "$op" ;;
    *)       check "$1" "$2" "$3" "/$op" ;;
  esac
}

# scan_file <file> — every form, every line; several forms can share a
# line, so each matcher consumes its match and re-matches the tail.
# A match whose next character is $ continues into a variable: skipped.
scan_file() {
  local file="$1" dir raw line lineno=0 rest match after base
  dir="$(dirname "$file")"
  while IFS= read -r raw || [ -n "$raw" ]; do
    lineno=$((lineno + 1))
    [[ $raw =~ ^[[:space:]]*# ]] && continue
    line="${raw//"$BS0"/'$0'}"

    rest="$line"
    while [[ $rest =~ $RE_A ]]; do
      match="${BASH_REMATCH[0]}"
      after="${rest#*"$match"}"
      [[ $after == \$* ]] || check "$file" "$lineno" "$dir" "${BASH_REMATCH[1]}"
      rest="$after"
    done

    rest="$line"
    while [[ $rest =~ $RE_B ]]; do
      match="${BASH_REMATCH[0]}"
      after="${rest#*"$match"}"
      if [[ $after != \$* ]]; then
        base="$(realpath -m "$dir${BASH_REMATCH[1]}")"
        check "$file" "$lineno" "$base" "${BASH_REMATCH[2]}"
      fi
      rest="$after"
    done

    scan_source "$file" "$lineno" "$dir" "$line"

    rest="$line"
    while [[ $rest =~ $RE_D ]]; do
      match="${BASH_REMATCH[0]}"
      after="${rest#*"$match"}"
      [[ $after == \$* ]] || check "$file" "$lineno" "$ROOT" "${BASH_REMATCH[1]}"
      rest="$after"
    done
  done < "$file"
}

while IFS= read -r f; do
  scan_file "$f"
done < <(find "$ROOT/harness" "$ROOT/scripts" "$ROOT/aws" "$ROOT/kind" \
           "$ROOT/kustomize" -name '*.sh' -type f | sort)

if [ "$findings" -gt 0 ]; then
  printf 'path-gate: %d broken path reference(s)\n' "$findings" >&2
  exit 1
fi
echo "path-gate: all path literals resolve"

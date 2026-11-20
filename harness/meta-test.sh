#!/usr/bin/env bash
# Meta-test (#1): prove that a failing suite cannot report green, by
# making one fail on purpose and asserting on make's exit code — never
# on grepped output. Tier A is synthetic and needs no clusters:
#   4a  a script exiting non-zero fails a make target
#   4b  the same script piped into tail -1 in a recipe STILL fails the
#       target — the M10 masking shape, closed by the Makefile's
#       SHELL/.SHELLFLAGS. The throwaway makefile carries the repo
#       Makefile's actual flag lines, so this test fails if those lines
#       disappear from the repo.
#   4c  a failing assert() inside a real suite lib exits non-zero
#       through finish()
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

failures=0

# expect_fail <description> <command...> — the command must exit
# non-zero; anything else is a masking regression
expect_fail() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'FAIL  %s (command unexpectedly succeeded)\n' "$desc"
    failures=$((failures + 1))
  else
    printf 'PASS  %s\n' "$desc"
  fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

printf 'fails() { return 7; }\nfails\n' > "$WORK/fail.sh"

# --- 4a: a script exiting non-zero fails the make target ---------------
printf 'bad:\n\t@bash %s/fail.sh\n' "$WORK" > "$WORK/Makefile"
expect_fail "4a: a script exiting non-zero fails the make target" \
  make -C "$WORK" bad

# --- 4b: the same script piped into tail -1 still fails the target ------
{
  grep -E '^(SHELL|\.SHELLFLAGS)[[:space:]]*:?=' "$ROOT/Makefile" || true
  printf 'bad:\n\t@bash %s/fail.sh | tail -1\n' "$WORK"
} > "$WORK/Makefile"
expect_fail "4b: the same script piped into tail -1 still fails the target" \
  make -C "$WORK" bad

# --- 4c: a failing assert() exits non-zero through finish() -------------
expect_fail "4c: a failing assert() exits non-zero through finish()" \
  bash -c '
    cd "$1"
    source "$1/harness/e2e/lib.sh"
    dump_artifacts() { :; } # Tier A is cluster-free: keep the exit
                            # attributable to the assertion count alone
    assert "deliberately failing assertion (meta-test 4c)" false
    finish
  ' _ "$ROOT"

if [ "$failures" -gt 0 ]; then
  printf 'meta-test: %d check(s) failed\n' "$failures" >&2
  exit 1
fi
echo "meta-test: all checks passed"

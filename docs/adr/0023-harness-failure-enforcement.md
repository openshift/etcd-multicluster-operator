# ADR-0023: Harness failure enforcement — three layers plus a proof

- **Status:** Accepted
- **Date:** 2026-11-08

## Context

The M10 incident class: a suite piped into a filter reported green
while failing — `cmd | tail -1` takes the filter's exit status, and
nothing in the harness failed. The bug was fixed ad hoc at the time (16
of 18 scripts carried `set -euo pipefail`), but nothing enforced it and
nothing proved it: the two sourced libs could leave a forgetful caller
unprotected, Makefile recipes ran under `/bin/sh` with no pipefail (one
`| tail` away from the same mask), and no test demonstrated that a
failing suite turns the chain red (#1).

## Decision

Failure enforcement is three layers plus a proof, each catching what
the previous cannot:

1. **`set -euo pipefail` in every script.** In the two sourced libs it
   is a safety net for callers that forget, not the enforcement
   mechanism — sourcing turns it on for the caller's shell.
2. **`SHELL := /bin/bash` and `.SHELLFLAGS := -eu -o pipefail -c` in
   the Makefile.** Recipe-level pipelines now fail the target instead
   of taking the filter's exit status. `.ONESHELL` stays off — recipes
   are single-line and it would change error attribution. The
   reproduced before/after, on a recipe whose piped command returns 7:
   - without the flags: `make exit: 0` — the failure is masked
   - with the flags: `make: *** [Makefile:5: bad] Error 7`,
     `make exit: 2` — the failure is surfaced
3. **The pipeline lint (`make lint`, first in the e2e chain).**
   pipefail closes the mask but creates a quieter hazard: a captured
   `VAR="$(cmd | grep …)"` whose filter matches nothing aborts the
   script silently at the assignment — a truncated pass count that
   reads like a green run. `harness/lint-pipelines.sh` flags that shape
   (piped into tail/head/grep/awk, captured into a variable, without an
   explicit `|| true`, `PIPESTATUS` handling, or a `# lint-ok: pipefail`
   marker), joining backslash continuations so multi-line captures scan
   whole. The marker is for pipelines whose failure is genuinely
   intended to abort, never for silencing a surprise.

The guarantee is the meta-test (`make meta-test`, in the e2e chain
after lint): it makes a failure happen on purpose and asserts on
make's exit code, never on grepped output. Its 4b case reproduces the
M10 shape — a recipe whose piped command fails — and its throwaway
makefile inherits the repo Makefile's actual `SHELL`/`.SHELLFLAGS`
lines, so removing those lines from the repo makes the meta-test fail.
Tier A is synthetic and cluster-free; the full chain runs lint and
meta-test ahead of the six suites.

## Consequences

+ A failing suite, a failing recipe command, and a masked pipeline each
  provably turn `make e2e` red; the proof is executable and runs first
  in every chain.
+ `make -n e2e` expansion is unchanged by the shell flags, and the
  chain's assertion total is unchanged: 90 across the six suites.
− The lint's class is pipelines into tail/head/grep/awk; pipelines into
  other filters (`cut`, `jq`, `base64`) are outside it even where they
  share the no-match abort shape (#1).
− The watchdog now runs `-e`, so a failed remediation command exits it
  where it previously looped; its healthy path is verified live (#1).
− Tier A proves the make-level shape synthetically; injecting a failing
  assertion into a live suite (Tier B) is not implemented (#1).

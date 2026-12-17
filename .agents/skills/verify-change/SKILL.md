---
name: verify-change
description: "Choose and run verification for a change: scripts/select-suites.sh, Tier 1 make gates, Tier 2 kind suites after warm-ladder, Tier 3 aws-verify-chain.sh with verdict.sh; format the pull request evidence block."
metadata:
  internal: true
---

# verify-change

Prove a branch with the cheapest sufficient evidence. Policy: `TESTING.md` and
ADR-0051. Never choose suites from memory.

## 1. Choose

`make verify-plan` (runs `scripts/select-suites.sh` against `origin/main` over
all three repositories). Record its output verbatim; it prints Tier 1, the Tier 2
suites in producer order, the witnesses the diff triggers, and whether the
change is AWS-touching. Selection is a floor: do not drop a suite it names.
Variants: `--base <ref>`, `--format env|targets`.

## 2. Tier 1 — every commit and chunk

`make gates` (both submodules' `test lint api-lint`, then superproject `lint`,
`meta-test`, `image-gate`). Each gate must exit 0. Quote each summary line.

## 3. Tier 2 — the branch's kind suites

Skip when the selector says none. Otherwise, in the devcontainer:

1. **Mount check.** `podman container inspect eqo-dev --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}'`
   must show THIS checkout. If not: `make dev-down dev-up`. Confirm the
   container is on the kind network (`podman network connect kind eqo-dev` if
   in-container cluster calls time out).
2. Lab up and current: `make clusters-up images deploy` (after a CRD shape
   change, `clusters-down` first; never reuse).
3. `make update-pairs` (host-side; resolves the update suite's act pairs from the graphs) then `make respin` (the respin references for the RESOLVED rungs; `make images` before `update-pairs` does not cover them) then `make warm-ladder` before any plan that includes `e2e-update`.
4. Run the selected targets in the selector's order (`make e2e-create e2e-admission ...`).
5. `scripts/watchdog.sh --report` after unattended runs; an intervention is a
   failure.

Record each suite's assertion tally (its own summary line). Re-run triggered
witnesses (`L0`, `W1`, `W2`, ...) and cite their evidence.

## 4. Tier 3 — per merge batch, on the host

Owed once per merge batch, not per branch. Needs the site binding (never read
or print it).

1. `scripts/sop-control/aws-verify-chain.sh --dry-run --mode merge-batch` to
   print the plan. Then `--mode merge-batch` (add `--skip-gates` only when Tier 1
   already ran on this exact commit).
2. Exit codes: `0` green; `2` usage; `4` chain certification failed (the control
   model said done but the chain's own `chain-<ts>.exit` is not
   `CHAIN_RESULT: PASS <n> FAIL 0 rc=0` and `stopped_at=-`); otherwise the
   failing step's code from `verdict.sh` (`2` = `SOP-STOP`, `3` = no marker).
3. Judge the runs: `scripts/sop-control/steps.sh <log.jsonl>` renders
   `<log>.steps.md`; judge it against `scripts/sop-control/judge.md`. A correct
   `SOP-STOP` is a pass of the SOP, not of the change; classify the cause
   (product, harness, environment).
4. Classify every failure before fixing it: product, harness, environment.

## 5. The pull request evidence block

Paste into the pull request (`.github/PULL_REQUEST_TEMPLATE.md`):

```
select-suites: <output of make verify-plan>
Tier 1: <each gate: summary line>
Tier 2: <suite>: <tally> ... ; witnesses: <name>: <evidence>
Tier 3: <VERIFY_CHAIN_RESULT: block, or "not owed: <reason>">
```

Redact nothing portable; use `<region>`, `<profile>`, `<fleet>` in place of
site values. A tier skipped needs a stated reason.

## Done when

Every tier the selector owes has output in the block, every gate exits 0, and
no failure remains unclassified.

# ADR-0051: Agent-first repository architecture and tiered verification — context-budgeted guides, two-tier skills, repo guards, three verification tiers

- **Status:** Accepted
- **Date:** 2026-12-04
- **Work items:** #65 (this decision); closes #49 and #61 with it; hosted GitHub
  Actions CI tracked in #64
- **Amends:** [ADR-0046](0046-harness-lifecycle-as-portable-sop-skills-and-site-bindings.md)
  (the control run's verdict, and the in-repo Tier-3 chain it left to per-host
  wrappers; #49 was recorded there as partial)

## Context

The repository is worked on by human maintainers and coding agents together.
Three things made that fragile.

1. **The contributor layer lived outside the repository.** Contributor skills
   and the wrappers that ran Tier-3 verification were kept per host, off-repo.
   A fresh checkout had the operational SOPs (`skills/mco-*`, ADR-0046) but not
   the workflow around them: how to plan, verify, review and close out a work
   item. Each submodule carried a boilerplate `AGENTS.md` that gave an agent
   neither the compile coupling (`control-operator` consumes
   `member-operator/api/v1alpha1` through `replace => ../member-operator` **and**
   a committed `vendor/`) nor the invariants agents get wrong.
2. **#61 — the control run could not be trusted mechanically.**
   `scripts/sop-control/run.sh` returned the exit status of the model session,
   not of the SOP: a run that printed `SOP-STOP:` could exit 0, and one that
   printed `SOP-DONE:` over a red chain was believed. The `mco-local-gates`
   skill gated a submodule only when it visibly changed, though a sibling
   operator consumes naming schemes and API shapes as admission invariants
   without naming them in code.
3. **#49 — the verification cadence was prose.** Which `kind` suites a change
   owed, and when AWS ran, was decided from memory. No timestamps existed, so
   budgets were estimates; the first timestamped runs on 2026-12-02 replaced
   them (see Verification).

The `plans/` convention (plans and priorities live only in the issue tracker)
and the unsigned-local-commit, no-attribution rule were already practice, but
unwritten where an agent reads.

## Decision

### D1 — Context-budgeted `AGENTS.md`, one pointer file, a human document split

Each of the three repositories carries an `AGENTS.md`: the canonical
instruction set, injected into agent context on every turn, so it is terse,
high-signal, and links out. The superproject's states the project identity, the
three-repository topology and compile coupling, the two skill tiers, the
canonical commands, and the invariants agents get wrong. Each repository's
`CLAUDE.md` is the single line `@AGENTS.md`, so no tool-specific copy can drift.

Human-facing material is split out of it: `CONTRIBUTING.md` (the SDLC loop),
`TESTING.md` (tiers and where a test belongs), `REVIEW.md` (the review passes).
`AGENTS.md` links to them and does not restate them.

### D2 — Two skill tiers, packaged agent roles, repository hooks

- `skills/mco-*` stay the account-agnostic operational SOPs (ADR-0046).
- `.agents/skills/*` are the internal contributor skills (`plan-work-item`,
  `implement-from-plan`, `verify-change`, `create-adr`, `review-branch-delta`,
  `closeout-work-item`, `sync-agent-infra`), marked `metadata.internal: true`.
  Both tiers are wired as relative symlinks in `.claude/skills/`;
  `harness/skills-gate.sh` requires every symlink to resolve to exactly one
  of `../../skills/<name>` or `../../.agents/skills/<name>`.
- `.agents/agents/*` packages roles: `sop-runner` (documents
  `scripts/sop-control/`), `code-chunk` (a portable PreToolUse guard for
  delegated coding chunks, table-tested in `make lint`) and `principal-reviewer`
  (a read-only reviewer prompt grounded in `REVIEW.md`, with a Claude Code
  adapter in `.claude/agents/`).
- `.claude/settings.json` wires `scripts/claude-repo-guard.sh` for interactive
  sessions: no hand-edits of generated files (`zz_generated.*`,
  `config/crd/bases/*`, `config/rbac/role.yaml`, `PROJECT`, and
  `control-operator/vendor/**`), of `*site.env` or `.env*`; no `git push`; no
  shell reads of `site.env`. It stands down when `MCO_CONTROL_MODE` is set,
  because `scripts/sop-control/guard.sh` owns control runs.
- `harness/portability-gate.sh` scans the new surface (`.agents/`, `.claude/`
  markdown and JSON, `.gitlab/`, the root documents), so the contributor layer
  stays site-neutral by the same rule as the skills.

### D3 — Three verification tiers, mechanical where it can be

| Tier | Cadence | Mechanism |
|---|---|---|
| 1 | every commit and chunk | `make gates`: `test lint api-lint` in **both** submodules, unconditionally, then superproject `lint meta-test image-gate` |
| 2 | each work-item branch | `scripts/select-suites.sh` (`make verify-plan`) reads the diff in all three repositories and prints the `kind` suites, witnesses and AWS flag owed; unrecognized paths owe the full hostPath and PVC set; table-tested by `harness/select-suites-test.sh` |
| 3 | each merge batch | `scripts/sop-control/aws-verify-chain.sh`, skill-governed: control runs of the SOPs, with the chain result **certified** from the runner's own `chain-*.exit` |

The control run's result is mechanical: `scripts/sop-control/verdict.sh` reads
only the assistant's line-anchored markers, and `run.sh` exits `0` (done), `2`
(stop, which wins over a done) or `3` (no marker). The chain adds `4` when
certification fails. The control model defaults to
`rits/thinkingmachines/Inkling-2-Small`. In `merge-batch`, the `samename` suite
(ADR-0049's witness) runs every batch.

### D4 — Measured wall-time baseline; cross-hub same-name by construction

Chain step markers carry UTC start, end and `elapsed=`, and the exit file
records the chain's total, so budgets are measured, not estimated. The
2026-12-02 baseline replaced the cold-node-era budgets (Verification). Cross-hub
same-name resolution (#54) is **proven by construction** plus a unit test on the
`(clusterID, namespace, name)` identity, with the cross-namespace case run live
by `samename` in each `merge-batch`; a second management cluster is not stood up.

### D5 — Hosted CI and scheduled scans are out of scope

Tier 1 to Tier 3 run locally today. Hosted CI on GitHub Actions and the Stage-6
scheduled scans wait on the move to GitHub and are tracked in #64. Nothing here
presumes them: every command is the same one a CI job will call.

## Rejected options

- **Per-tool copies of the agent guide** (`CLAUDE.md`, `.cursorrules`, ...). They
  drift; one `AGENTS.md` and a one-line pointer cannot.
- **A long `AGENTS.md`.** It is paid for on every turn; depth lives in the
  human documents and ADRs it links to.
- **Selecting suites by judgment.** A floor computed from the diff cannot forget
  a suite or a triggered witness; memory can.
- **Trusting `SOP-DONE` alone for Tier 3.** The marker is the model's claim; the
  chain's own exit file is the evidence, so both must agree.
- **Gating only the changed submodule.** A sibling consumes this repository's
  schemes as admission invariants; "no change needed" must be tested.

## Consequences

- A fresh checkout contains the whole contributor workflow, the guards that
  bound an agent, and the mechanical verdicts; nothing depends on an off-repo
  wrapper.
- Every change owes a Tier-1 run of both operators even when one is untouched.
  That costs minutes per commit and removes a class of cross-repo surprise.
- The verdict contract means a caller can script against `run.sh` and
  `aws-verify-chain.sh` exit codes.
- The guards are accident guards, not security boundaries: they match common
  spellings, and quoted `bash -c` payloads and SSM payloads are not unwrapped.
  Review still reads every command (`scripts/sop-control/judge.md`).
- The selector's rules are code, so a new suite or change class must update
  `scripts/select-suites.sh` and its test; `sync-agent-infra` carries that row.
- **Current limitations:** hosted CI and scheduled scans (#64); a second
  management cluster is not part of any witness (D4).

## Verification

Measured on 2026-12-02 on the witness fleet (timestamped chain, first run with
`elapsed=` on every step marker):

| Quantity | Before (estimate) | Measured |
|---|---|---|
| `update` suite | 3-5 h | ~45-55 min |
| 9-step verification chain (`launch:one -> operate:one -> stop:one -> launch:three -> operate:three -> stop:three -> move -> update -> verify`) | >4 h (under old `update` budget) | 83 min (`1h 23m 18s`) |
| full `merge-batch` | 8-11 h | ~2.5-3.5 h |

Mechanism witnessed locally: `scripts/sop-control/guard-test.sh` (control guard,
`verdict.sh` cases, chain certification, `claude-repo-guard.sh`),
`.agents/agents/code-chunk/guard-test.sh`, `harness/select-suites-test.sh`,
`harness/skills-gate.sh` (internal-skill contract and both symlink roots) and
`harness/portability-gate.sh` over the new surface.

Live witnesses recorded at `Accepted` (2026-12-03/04 on `eqo-usw2` in `us-west-2` under `rits/thinkingmachines/Inkling-2-Small`):

| Witness | Recorded value |
|---|---|
| CP-C: a clean `aws-verify-chain.sh --mode merge-batch` on a green fleet, rc 0 and certified | `2026-12-03`, `CHAIN_RESULT: PASS 800 FAIL 0 rc=0` (`chain-20261203T142129Z.log`, inner `elapsed=9670s` / `2h 41m 10s`, outer `elapsed=10238s` / `2h 50m 38s`, `SOP-DONE: mco-verify-fleet` + `SOP-DONE: mco-suite-run`, `0` permission denials) |
| CP-C: prior witness-fleet chain (#4/#56, #39's consecutive baseline) + full 2-cluster ROSA HCP create/hydrate/3-pilot cross-plane verify/teardown (#9 Phase 2) | `2026-12-02` `CHAIN_RESULT: PASS 501 FAIL 0 rc=0` (`0` denials) followed on `2026-12-03/04` by full 7-skill AWS fleet build + `PASS 800 FAIL 0 rc=0` merge-batch + 8-step 2-cluster ROSA HCP cycle (`mco-rosa-create` `mgmt`/`dp`, `mco-rosa-hydrate` `mgmt`/`dp`, `mco-rosa-verify` Pilots A/B/C + 38 assertions + Consumer A/B/C probes, `mco-rosa-teardown`, `mco-rosa-create --mode teardown` `dp`/`mgmt`, all `SOP-DONE`) |
| CP-C: `samename` assertion tally in that chain | `17 passed, 0 failed` (`elapsed=249s`, step `12/18`) |
| CP-C: a control run exiting `2` on a `SOP-STOP` and `3` on a missing/unanchored marker, live | `rc=2`: `mco-rosa-create` (`20261204T114653Z`, `SOP_VERDICT=stop`); `rc=3`: `mco-rosa-hydrate` (`20261204T123001Z`, `SOP_VERDICT=missing` before column-1 marker rule in `da2d289`) |

Unwitnessed by design: cross-management-cluster same-name resolution (D4);
hosted CI behaviour (#64).

## References

[ADR-0046](0046-harness-lifecycle-as-portable-sop-skills-and-site-bindings.md),
[ADR-0049](0049-fleet-scoped-quorum-identity.md),
[ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md);
`AGENTS.md`, `CONTRIBUTING.md`, `TESTING.md`, `REVIEW.md`; `scripts/select-suites.sh`,
`scripts/sop-control/`; `skills/mco-suite-run/references/suites.md`.

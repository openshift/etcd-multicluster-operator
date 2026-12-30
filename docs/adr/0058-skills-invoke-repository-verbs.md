# ADR-0058: Fleet skills invoke the repository verbs; the SOP keeps only the judgment

- **Status:** Proposed — offline gates witnessed (see Verification); no
  live control run of a converted skill yet
- **Date:** 2026-12-30
- **Work items:** #80
- **Amends:** [ADR-0046](0046-harness-lifecycle-as-portable-sop-skills-and-site-bindings.md)
  ("The skills contract": commands are raw and self-contained; the
  consequence that every skill duplicates its CI equivalent's logic)

## Context

ADR-0046 made every fleet operation a skill whose steps are the real
`aws`/`kubectl`/`eksctl`/`rosa` invocations, with the wrapper script cited
per step as the "CI equivalent". It accepted the cost explicitly: "every
skill duplicates its CI equivalent's logic in SOP form … a behavior change
still touches two places by design." By the #15 qualification the catalog
was 22 skills, about 11,000 lines and 304 steps, re-implementing roughly
9,000 lines of `scripts/aws` and `scripts/openshift`.

Two failures traced to that shape during #15:

1. **Transcription.** A control run (`scripts/sop-control/run.sh`) hands the
   model a SKILL.md whose Command blocks are 4-space-indented Markdown; the
   model must strip the indent before running each block. Ordinary commands
   survive an imperfect strip. Here-documents and inline YAML do not: an
   indented terminator never closes. A small control model failed setup on
   exactly that four times running (`b90fb99` replaced the eight here-docs in
   the two skills it hit with `jq -n` and fenced the rule to four skills; 26
   remained elsewhere).
2. **The gate checked a different text.** `harness/skills-gate.sh` replays
   each block through the control guard after de-indenting it with
   `awk sub(/^    /, "")` — a deterministic copy — while the live run executes
   the model's own transcription. Every skill passed the gate and failed live.

The scripts already own each procedure's ordering, waits, idempotency and
tagging, and are what the e2e chain and `fleet.sh` run. The duplication was
the price of "procedures a human can follow without the scripts"; in
practice every live run used both, and the skill version rotted between runs.

## Decision

**D1 — A step that changes cloud or cluster state runs one repository verb.**
`scripts/aws/<x>.sh <verb>`, `scripts/openshift/<x>.sh <verb>`,
`harness/aws/e2e/<suite>.sh`, or a `make` target. A skill never carries a raw
`aws`/`kubectl`/`oc`/`eksctl`/`helm`/`rosa`/`skopeo` call that creates,
changes or deletes something. The script is the one home of the procedure.

**D2 — The skill keeps the judgment.** Preconditions, Expect, a Success
read-back, On failure and Idempotent stay per step. Raw CLI calls remain for
read-only checks — describe/get/list/wait/exec/logs/inspect, `--dry-run`
validations — so a step's Success is still proven by an independent live query,
never by the verb's exit code or its own log. The per-step `CI equivalent:`
line is retired: the Command is the verb.

**D3 — No here-documents in any skill.** The rule `b90fb99` fenced to four
skills applies to the catalog.

**D4 — The gate holds the contract mechanically.** `harness/skills-gate.sh`
runs every Command block through the control guard with
`MCO_GUARD_LINT=raw-mutation`, which reuses the guard's invocation tokenizer
(quoted text blanked, segments split at shell boundaries) to report any raw
state-changing call; it also fails a here-document and a
`scripts/...sh <verb>` whose verb the script's dispatch `case` does not
handle. Control runs never set the lint flag.

**D5 — The guard classifies every destructive repository verb.** Build mode
blocks, in addition to the existing `scripts/aws/*.sh` verbs:
`deploy.sh fleet-reset`, `sts.sh decommission-static`, every
`scripts/openshift/*.sh` destructive verb (`create.sh delete`, `iam.sh down`,
`network.sh down|detach`), `scripts/openshift/teardown.sh` at all, and the
e2e suites that delete fleet objects (`stop.sh`, `move.sh`, `multi.sh`).
Before this, a build-mode control run could invoke any OpenShift teardown.

## Consequences

+ A behavior change has one home (the script); the skill changes only when
  the judgment (what to check, when to stop) changes.
+ A control model transcribes one short line per change step instead of a
  multi-line block; the failure class behind `b90fb99` is gone for every
  skill, and the gate's de-indented copy and the model's transcription are
  the same one-liner.
+ The catalog shrinks to the judgment; the PR for #80 records the per-skill
  line counts and the disposition of every removed assertion.
+ The guard now refuses OpenShift teardown verbs in build mode.
− A human can no longer follow a skill without the scripts. Every live run
  already used them; the raw commands remain readable in the scripts.
− A step's granularity is the verb's: a verb that does five things is one
  step with read-backs after it, so a failure mid-verb is diagnosed from the
  verb's log, and resumption is the verb's own idempotency.
− Proofs that needed a raw mutation with no script equivalent (for example a
  temporary security-group rule to ping across the TGW) leave the skills;
  each one is mapped in the #80 PR to the script check that proves the same
  property or recorded there as uncovered.
− Long verbs run as one Bash call under the runner's 30-minute default
  (60 when asked); a verb that can run longer says so in Expect, and its
  re-run resumes.

## Verification

Offline, on the #80 branch: `scripts/sop-control/guard-test.sh` (the D5
blocks and the D4 lint, with 25 of the new cases failing on the previous
guard), `harness/skills-gate.sh` (zero raw mutations, zero here-documents,
every cited verb dispatched), `harness/portability-gate.sh`,
`harness/path-gate.sh`, `harness/select-suites-test.sh` and the harness
offline tests. Counts are in the #80 PR.

## Residual / unwitnessed boundaries

- No converted skill has been run live by a control model. `Accepted` waits
  for a control run of each converted family (AWS build and teardown, the
  quorum lifecycle, the ROSA layers) on a fleet.
- `mco-suite-run`, `mco-launch-kind`, `mco-local-gates`, `mco-aws-fleet-cycle`
  and `mco-rosa-hydrate` already invoked verbs and are unchanged.
- The verb check reads each wrapper's top-level dispatch `case`; a verb
  validated only inside a function is not seen, and a variable verb
  (`"$ROLE"`, `$mode`) is left to Expect.

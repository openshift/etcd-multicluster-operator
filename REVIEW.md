# Review standard

How a branch is reviewed — by a human maintainer, by the `principal-reviewer`
agent (`.agents/agents/principal-reviewer/`), or by both. Used by the skill
`.agents/skills/review-branch-delta` and at closeout (`CONTRIBUTING.md`, stage 6).

Review the whole delta across all three repositories, not one pull request at a time:

    git diff origin/main...HEAD                         # superproject
    git -C member-operator  diff origin/main...HEAD     # member-operator
    git -C control-operator diff origin/main...HEAD     # control-operator

Three passes, in this order. A finding belongs to the first pass that would
catch it. Review what changed and what it touches; do not audit the codebase.

## Pass 1 — Correctness, reconcile idempotency and crash windows

Does it do what the work item's NEEDS says, and keep doing it after a crash?

- **Idempotency.** A reconcile pass re-run from any partial state converges.
  Re-fetch before update; no decision cached across passes in memory.
- **Mid-roll crash durability (ADR-0050).** Rollout intent is persisted before the
  destructive step it justifies. Ask: if the operator dies between this delete
  and the next create, what does the next pass see?
- **Partial projection.** One unreachable data plane must not block, wedge or
  falsely complete work on the others; its state is observed, not assumed.
- **Version classification (ADR-0040, ADR-0042).** The floor is the trailing-edge
  *measured* etcd version from pod-start stamps, never a tag parsed from an image
  reference; an empty measurement is a state, not a version.
- **Exit-code masking.** No `cmd | filter` whose failure the filter swallows;
  `harness/lint-pipelines.sh` fails the shape. Captures use `|| true` or
  `PIPESTATUS` on purpose.
- **Zero-state cleanup.** Suites and chains leave nothing behind, including on
  failure; zero-state queries live only in `harness/aws/e2e/lib.sh`.
- **Spec vs Status.** An operator-chosen value written into `spec`, or a user
  decision inferred from `status`, is a design bug.
- Shell: unquoted expansions, `set -e` traps inside `if`, state assumed to
  persist between agent Bash calls.

## Pass 2 — API, RBAC, IAM and security boundaries

- **API changes** pass `docs/api-review-checklist.md` and `make api-lint` with
  zero findings (ADR-0020): documented fields, "when omitted" behaviour,
  enum values explained, CEL for every stated relationship, bounded strings and
  arrays. `Member.spec` stays immutable after projection (ADR-0037).
- **Cross-repo compile coupling.** A `member-operator` API change has its
  `go mod vendor` and `make manifests generate` in `control-operator`, and the
  merge order (member → control → pointer bump) is respected.
- **Member planes stay IAM-free.** No cloud IAM annotation or credential on a
  member pod or its service account; no `nodes` RBAC on the member operator; no
  privileged or root pod; no `RunAsUser: 0`. OpenShift `restricted-v2` SCC
  admits the member pod unmodified (ADR-0046, ADR-0050).
- **Control IAM template parity.** Changes to the control operator's AWS calls
  update `control-operator/config/aws/iam` and its rendered-versus-live
  checks (`scripts/aws/iam-render.sh`, `harness/iam-neutrality.sh`).
- **Images.** Red Hat images by digest only (`harness/image-gate.sh`); the operand is the composed OCP-payload etcd index, never an `origin-etcd` tag or a bare child digest (ADR-0053).
- **Site neutrality.** No region, zone id, account id, fleet or profile value in
  portable files (`harness/portability-gate.sh`); bindings are never read or
  committed.

## Pass 3 — ADR, scope and companion infrastructure

- **Scope.** Compare the diff to the work item's NEEDS and WHAT IT RETIRES.
  Missing coverage and unrelated additions are both findings; new scope is
  filed as its own work item, not smuggled in.
- **ADR accuracy.** The ADR says what the code does. Sweep for the superseded
  term: grep the active docs, ADRs, skills and comments for vocabulary the change
  retired (an ADR's own history is exempt).
- **Verification evidence.** The pull request's tiers match `scripts/select-suites.sh` for
  this diff; every suite it names has a tally, every triggered witness a
  re-run. A suite skipped needs a stated reason, not silence.
- **Companion infra (`sync-agent-infra`).** Changed commands, script verbs, APIs
  or workflows moved their docs, skills, selector rules and agent guides in the
  same change.
- **Churn.** A file edited more than twice across the branch is a design smell:
  find the missing abstraction or the wrong first cut.
- **Docs hygiene.** No `TODO`/`FIXME`, no plans in ADRs or `AGENTS.md`, no AI
  attribution footers, terse wording (omit needless words).

## Severity and signal rules

| Severity | Meaning | Examples |
|---|---|---|
| **Blocking** | the change is wrong or unsafe; do not merge | bug, race, crash-window loss, security or IAM regression, a failing or bypassed gate |
| **Important** | a design or invariant problem; fix before merge or justify | spec/status violation, missing witness, ADR contradicts code, unsynced companion docs |
| **Nit** | taste; at most **two** per review | naming, phrasing, a comment that restates the code |

- Every finding names the file and line, the failing scenario (inputs and state →
  wrong result), and the smallest fix. No scenario, no finding.
- Say what you verified and what you did not run.
- Skip generated and vendored files: `vendor/`, `zz_generated.*`,
  `config/crd/bases/*`, `config/rbac/role.yaml`, `PROJECT`. Review the source
  that generates them, and that regeneration was run.
- Do not restate the diff, praise, or pad. An empty review is a valid review.
- A reviewer reads and reports; it does not edit, push, or run live cloud or
  cluster commands.

# ADR-0046: Harness lifecycle as portable SOP skills and site bindings

- **Status:** Accepted 2026-11-22
- **Date:** 2026-11-22
- **Work items:** #45 (this decision); closes #39, #57, #38 and #52 with
  it; #49 keeps its CI-job and wall-time scope with a note naming what
  landed here
- **Amended by:** [ADR-0058](0058-skills-invoke-repository-verbs.md) (#80):
  a change step invokes the repository verb; raw commands remain only for
  read-only checks (the skills contract below and its duplication
  consequence)

## Context

Until #45 the AWS fleet's lifecycle was operator knowledge plus scripts
that mixed site identifiers into the tree: `params.env` defaulted a
profile, a region and an admin CIDR; `verify.sh` asserted physical zone
ids of one region; run state lived at one fixed path, so a second
binding would overwrite the first one's kubeconfig. The 2026-11-19
teardown of the us-east-2 fleet was done by hand — there was no
teardown script at all, and `sts.sh down`/`lbc.sh down` each left
artifacts behind. #45's note 25321100 asked for the IAM the harness
runs under as versioned artifacts, with member pods holding none. The
item's acceptance asked the harder question behind all of it: if the
machinery is really portable, an agent following written procedures
alone must be able to build a fleet in an empty region, run the e2e
against it, and leave nothing behind.

The #45 implementation plan (2026-11-20, "Owner decisions" table)
settled the shape before any code moved; its decisions D2–D7 are
recorded here with their live evidence. OpenShift was steered out of
#45 mid-flight (D5 superseded, 2026-11-20): the ROSA/IPI tooling is
parked under `parked/openshift/` for #9, and no OpenShift skill is in
the catalog.

## Decision

**The harness lifecycle is a catalog of SOP skills over site-bound
scripts, proven live by a control model that follows only the skills.**

### The site binding (D2, D3)

`scripts/aws/params.env` stays checked in and carries only the fleet
*shape* (CIDRs, instance types, versions, pool caps). Who and where —
profile, region, fleet name, admin CIDRs — moves to a gitignored
`scripts/aws/site.env` (`site.env.example` documents it; `MCO_SITE_ENV`
redirects the path for tests and other checkouts), sourced by `lib.sh`
before `params.env`, which fails closed on any empty binding field. Run
state is keyed by binding (`state/aws/$FLEET.$AWS_REGION`), so a second
fleet or region cannot overwrite the first one's kubeconfig, rendered
IAM documents or logs. The witness binding was a new fleet name in a
new region (`eqo-usw2`, us-west-2), proving no fleet prefix or region
is baked into a resource path.

### The skills contract

Every harness operation that launches, verifies, exercises or tears
down the fleet is a skill in `skills/mco-*/SKILL.md`: six sections
(Inputs, Preconditions, Procedure, Verification, Failure taxonomy,
Blast radius), every step carrying its Command, Expect, Success
(a read-back query, never an exit code alone), On failure and
Idempotency. Commands are **raw and self-contained** — the real
`aws`/`kubectl` invocation with `--profile`/`--region`/`--kubeconfig`
named, no sourced state between steps — because shell state does not
persist between an agent's tool calls; earlier results are re-derived
by read-only query, never carried in variables. Each skill names its
**CI equivalent**: the one repo script that automates the same
procedure (`scripts/aws/*.sh`, `harness/aws/e2e/run.sh`, Makefile
targets). Skills are versioned with the code they describe — a change
to a verb updates its skill in the same MR — and are account-agnostic
(the portability gate fails on any profile, region, fleet, account or
zone identifier). `harness/skills-gate.sh` (in `make lint`) enforces
the format and replays every Command block through the control guard.

### The guard + runner control model

Unattended runs go through `scripts/sop-control/run.sh <skill>`:
a headless control-model session that follows one SKILL.md exactly,
stops at the first failed Success check (`SOP-STOP`), and prints
`SOP-DONE` only when every step held. The binding travels via
`CLAUDE_ENV_FILE` (sourced before every command, with the repo root
re-anchored), because exports do not survive between tool calls. A
PreToolUse guard (`scripts/sop-control/guard.sh`, table-tested in
`make lint` as `guard-test`) blocks file edits, git state changes,
tracker access, wrong or empty `--region`/`--profile` values, cluster
CLIs without an explicit kubeconfig+context, and — outside
`--mode teardown` — every destructive verb. Build runs stop at a
skill's Teardown heading; teardown runs execute Step 0 plus only the
Teardown section.

### Who may run what identity (D4)

Product IAM lives with the product code that uses it: the control
operator's IRSA role and the dp-admin role it assumes are templates in
`control-operator/config/aws/iam/` (the "every client method is
granted" coverage test stays inside one repo), and the member
operator's access-entry template plus the members-need-zero-IAM
contract are in `member-operator/config/aws/`. Environment IAM — the
harness-runner role and the per-plane LBC roles — lives in
`aws/roles/`. **The final e2e chain runs under the assumed
harness-runner role; every lifecycle verb (up/park/down/cycle) runs
under the build profile and refuses the runner** (`down` ends by
deleting the runner role it would be using; `up` creates IAM and OIDC
beyond the runner policy). `status` and `sanity` run under either
identity. Scripts render every IAM document from those templates
(`iam-render.sh`); nothing inlines policy JSON.

### Park as the resting shape (D7)

After a green e2e the fleet parks (`fleet.sh park`): zero harness
quorums with the operators live so their finalizers clean up, LBC and
STS down, clusters and exactly the recorded OIDC providers deleted,
VPC/TGW/bastions kept (~$10/day; re-up resumes at the clusters step).
A full `down` — park plus the network, ECR, the runner role and the
mgmt control role, ending at `status --expect-empty` — is proven but
not the default. OIDC providers are never pattern-deleted: park
records the exact issuer ARNs to state before the clusters go, and
deletion touches only those.

### Deferred (D5, D6)

OpenShift fleet skills are #9's scope (D5, superseded before any
skill landed). A CI job that smoke-runs a skill is deferred (D6): the
control runs below are #45's evidence, and the chain-runner
equivalents (`make lint`'s skills-gate/guard-test) already gate the
contract in CI.

## Live evidence (the witness fleet, 2026-11-20 → 2026-11-22)

Every phase below ran on the us-west-2 binding from an empty region,
live phases executed by the control model following only `skills/`,
judged one execution step at a time.

| Phase | What ran | Result |
|---|---|---|
| L1 network | `mco-aws-vpc`, `mco-aws-tgw` control runs | both SOP-DONE, zero missteps; 6 VPC stacks + 5 bastions Online; TGW 6 attachments, 30/30 route tables routed, ICMP proof revoked by rule id |
| L2 build | the seven build-layer skills (clusters, registry, identity, launch, verify) | all SOP-DONE; identity 13/13 analyzer-clean and live==rendered; verify via the skill 99 PASS / 0 FAIL, via `verify.sh` 105 PASS / 0 FAIL |
| L3 quorum pilot | `mco-quorum-lifecycle` one+three, build and teardown; `mco-verify-fleet` | all SOP-DONE with correct end states (zero quorums, no pool NLB, no EBS orphans); the item's acceptance-8 pilot pair |
| L4 e2e under the runner role | smoke ×2 back-to-back (no manual cleanup between), merge-batch, pool bracket, post-merge verify | smoke 2/2 = 120/0 (#39's two-back-to-back acceptance at smoke size); merge-batch 770/0 (404/0 + 366/0); pool proof 63/0; closing default-range verify 107/0; every chain ended in its EXIT-trap zero state |
| L6 create/teardown cycles | 3 full `down`s to a provably empty region; 3 builds from empty; 1 uninterrupted cycle | 3 downs all `status --expect-empty` rc=0; builds included one clean end-to-end cycle (`CYCLE_RESULT: 1 cycles, rc=0`, up 75 min, down 47 min); sanity 27/0 ×3 |
| L5 park/re-up | park, selective rebuild from park via the five layer skills, verify, final down | park 26 min to the parked shape; selective rebuild 51 min (eks 34, registry no-op 2, identity 5, deploy 5, verify 5); supervisor `verify.sh` 105/0; park→verified fleet 2h04m (vs ~3h from empty); final down to empty rc=0 |

### Defect yield

Every defect the live phases found was a **harness or skill defect,
never a product defect** — nothing in control-operator or
member-operator needed fixing. The end-of-item passes alone (L6+L5)
yielded eight: TGW attachment waits counting `deleted` states, park
re-runs against gone clusters, OIDC-record truncation on merge,
parallel eksctl creates contending on one login session (429),
preflight counting the fleet's own resources as foreign, an EKS 409
delete-and-settle retry, IAM eventual consistency on a just-created
principal, and two skill-text defects (an impossible park Success
line; a hard-coded cycle count). All of them were first-time-it-ran
timing or ordering issues — code whose exact interleaving had never
executed on real AWS before that run — which is the strongest evidence
the skills-and-control-runs model works: the runs found them, one
execution step at a time, and each fix was proven by a re-run.

### Residual: what has never actually run

The same lens, applied to the merged result, leaves paths with **no
first-run witness** — recorded here as the boundary of the evidence,
not as pending work:

- `fleet.sh up` without `--sanity` (the `verify`-ending branch) and a
  completed `cycle` with n ≥ 2 (only n = 1 ever finished; the
  failure-stopped path is witnessed).
- `mco-aws-teardown`'s build-mode Steps 1–3 and its raw ordered chain
  (path 2, Steps 6–14): only the scripts path and the park/down verbs
  ran live; the borrowed-VPC return procedure is also unwitnessed.
- The retry ceilings: `awsx_iam_principal_retry` fired exactly once
  (attempt 1 of 7); `clusters.sh`'s three-attempt delete settle/retry
  never exhausted; `fleet.sh`'s serial data-plane retry never fired;
  `wait_cluster_settled`'s 20-minute give-up never fired.
- `sts.sh runner-down`'s access-entry removal only ever ran as a no-op
  (by the time `down` reaches runner-down the clusters, and with them
  the entries, are gone).
- `mco-local-gates` and `mco-launch-kind` have never been executed by
  a control run (the kind lab was outside L1–L6); `mco-quorum-lifecycle`'s
  optional teardown acts (move, a second coexisting quorum) are covered
  by the raw suites, not via the skill; `mco-verify-fleet`'s optional
  node-probe tail never ran live.
- The refusal branches (`cycle` on a non-empty footprint, the guard's
  cycle-is-destructive block in build mode, preflight's collision and
  quota failures) never fired on the live binding.
- Long lifecycle runs depend on a credential-lifetime precondition the
  scripts cannot see: an `aws login` session caps at ~12 h while
  `export-credentials` shows only the rolling access-token expiry — a
  cycle outliving the session fails mid-phase (witnessed once, 2026-11-21).
  Every phase is idempotent, so the resume is safe, but the check is
  the operator's.

## Consequences

+ The fleet's whole lifecycle — build, prove, exercise, park, destroy —
  is reproducible by a careful junior operator, a CI runner or an
  agent following versioned procedures, against any binding, with the
  destructive surface named per skill and guarded per command.
+ Site identifiers have exactly one home (the gitignored binding), so
  a second fleet or region is a copy of `site.env.example`, not a
  code change; the runbook prose has exactly one home too (the
  skills), so the scripts' README is a table, not a second runbook.
+ The harness runs under an assumed, least-privilege role for the
  final e2e and the build identity for lifecycle verbs — the split is
  enforced by the scripts themselves (refusal), not by convention.
+ Park and re-up are first-class (~26 min park, ~51 min selective
  rebuild vs ~75 min from empty), so an idle fleet costs ~$10/day
  instead of ~$40/day.
− Every skill duplicates its CI equivalent's logic in SOP form (the
  raw commands); the contract accepts that duplication as the price
  of procedures a human can follow without the scripts, and the
  skills-gate/guard replay keeps the two from drifting silently — but
  a behavior change still touches two places by design.
− The control runs are the evidence, not a CI job (D6): a skill can
  still rot between live runs, and the unwitnessed paths above rot
  first. #49 owns the witness-re-run scoping for change classes.
− The guard's static rules cannot inspect payload contents (e.g. SSM
  command payloads); the per-step judging carries that load in
  unattended runs.

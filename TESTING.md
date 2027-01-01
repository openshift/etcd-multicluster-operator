# Testing and verification

How this repository proves a change, and where a new test belongs. The
verification decisions are recorded in [ADR-0051](docs/adr/0051-agent-first-repository-architecture-and-tiered-verification.md)
and [ADR-0060](docs/adr/0060-risk-tiered-suite-selection-and-verification-lanes.md).
Agent summary: [`AGENTS.md`](AGENTS.md). Suite-by-suite
detail (what each proves, budgets, judgment boundaries):
[`skills/mco-suite-run/references/suites.md`](skills/mco-suite-run/references/suites.md).

## The three verification tiers

Verification is tiered by cost. Tier 1 is owed always. The selector derives
Tier 2 from the diff for routine and branch verification. Tier 3 runs once
per merge batch. Release qualification selects every suite and witness.

| Tier | Cadence | Command | What it covers |
|---|---|---|---|
| 1 | every commit and chunk | `make gates` | `test lint api-lint` in **both** submodules, then superproject `lint meta-test image-gate` |
| 2 | routine iteration, each work-item branch, and release qualification | `make verify-plan PROFILE=routine\|branch\|release`, then `make fips-check` and the kind suites it names | fixture-safe producer order and the witness list. `PROFILE` defaults to `branch` |
| 3 | each merge batch and release qualification | `scripts/sop-control/aws-verify-chain.sh --mode merge-batch` plus the merge-batch kind set (`make e2e e2e-multi e2e-pvc`) | `AWS_SUITES` lists targeted live checks. Release adds `make e2e-release`, separate `tuning` and `mixed-arch` chains, real S3/KMS backup and restore, and ROSA pilots |

Rules that make the tiers trustworthy:

- **Both submodules, always.** `make gates` runs both operators' gates whichever
  repository visibly changed: a sibling consumes naming schemes and API shapes
  as admission invariants without naming them in code, so "the other repo
  needs no change" is a claim the gates test, not assume (#61).
- **Selection is a floor.** The `branch` profile reads the diff in all three
  repositories against `origin/main` by default. An unclassified path selects
  the full kind hostPath and PVC set. The table test is `harness/select-suites-test.sh`.
- **Evidence goes in the pull request**: the selector output, per-suite assertion tallies
  and, for Tier 3, the `VERIFY_CHAIN_RESULT:` block.
- Hosted CI (GitHub Actions) and scheduled scans are not wired yet; that is
  tracked in #64. Until then every tier is run locally.

Skill: `.agents/skills/verify-change` walks the three tiers and formats the
evidence.

## Verification profiles and kind targets

| Profile | Kind selection | Convenience target |
|---|---|---|
| `routine` | Smoke (`e2e-create e2e-admission e2e-destroy`) plus explicitly matched suites. Unclassified changes owe smoke. Docs, skills and gates with no live rule owe zero kind suites. | `make e2e-smoke` runs `fips-check e2e-create e2e-admission e2e-destroy` (~8–10 min on a warm lab). Use the printed target order for a plan with targeted suites. |
| `branch` (default) | Union of matched suites. Unclassified paths owe `e2e-create e2e-admission e2e-scale e2e-readvertise e2e-consumer e2e-replace e2e-update e2e-destroy e2e-pvc` and witnesses `L0 W1 W2`. | `make verify-plan` prints the plan. `make e2e-functional` runs `fips-check e2e-create e2e-admission e2e-scale e2e-consumer e2e-destroy` (~20 min on a warm lab). |
| `release` | All 15 kind suites and witnesses `L0 W1 W2 readvertise-1voter failover perf`, independent of the diff. | `make e2e-release` runs `e2e e2e-availability e2e-recovery e2e-backup e2e-tuning e2e-multi e2e-pvc perf-smoke`. `e2e` runs the gates and `fips-check` before the live suites. |

Run an explicit kind plan with `make -j1 fips-check` followed by the printed
targets on the same command line. Prepare the update ladder before any plan
that includes `e2e-update`. When tuning shares a plan with any suite that
leaves `cluster1` running, the selector inserts `e2e-destroy` after the last
such suite and before the standalone drills. Tuning checks that the fleet is
empty before it creates fixtures.

The selector accepts `--base <ref>`, `--stdin` for repo-qualified paths, and
`--format markdown|env|targets`. An invalid profile exits 2. `env` includes
`PROFILE` and `AWS_SUITES` alongside the existing tier keys. The release AWS
list is `merge-batch tuning mixed-arch`, each as a separate chain mode. Run
`smoke` and `tuning` as separate modes when a targeted plan includes them.
See the path-to-suite and AWS command table in the [suite reference](skills/mco-suite-run/references/suites.md#the-change-class-table).

## What Tier 1 runs

| Gate | Where | Catches |
|---|---|---|
| `make test` | each submodule | manifests/generate drift, `fmt`, `vet`, envtest unit tests |
| `make lint` | each submodule | `golangci-lint` findings |
| `make api-lint` | each submodule | OpenShift `kube-api-linter` findings on `./api/...` (zero allowed) |
| `harness/lint-pipelines.sh` | superproject | pipelines that mask an exit code |
| `harness/path-gate.sh` | superproject | script path literals and `source`s that do not resolve |
| `harness/iam-neutrality.sh` | superproject | IAM templates that name a site |
| `harness/portability-gate.sh` | superproject | region, zone, account, owner or binding values in portable files |
| `harness/zero-state-gate.sh` | superproject | zero-state helpers outside `harness/aws/e2e/lib.sh` |
| `harness/skills-gate.sh` | superproject | skill contract, control-guard replay, `.claude/skills` wiring; no raw state-changing CLI call, no here-document, and only dispatched wrapper verbs in a Command block (ADR-0058) |
| `scripts/sop-control/guard-test.sh` | superproject | the control guard, the verdict, chain certification, the repo hook |
| `.agents/agents/code-chunk/guard-test.sh` | superproject | the coding-chunk guard |
| `harness/select-suites-test.sh` | superproject | the suite selector's table |
| `harness/tuning-safety-test.sh` | superproject | the tuning drill's fail-fast preflight, UID-scoped cleanup and owned plane-template patch/rollback, against a stubbed kubectl (#15). Also the live-shape gauges: the quota gauge on the real etcd 3.6 `endpoint status` shape (`Status.dbSizeQuota`) and the 3.5 client's field-absent shape (fails), and the PriorityClass check on the API's omitted `globalDefault` (passes), an explicit `true` and a missing class (fail). Act D's fragmentation writes are driven as shipped through `lib.sh`'s real `etcd_client`, against a stub `etcdctl` that refuses any argv string of 128 KiB or more (Linux `MAX_ARG_STRLEN`, E2BIG). Every 1 MiB value must arrive on stdin, exactly `FRAG_BYTES` long. A put that fails without reading its stdin stops the act with etcdctl's own exit status, not head's or tr's SIGPIPE. The same block is driven through its threshold wait against a backend model of etcd 3.6.16, where `dbSizeInUse` keeps a compaction's freed pages until a later write commits. Exactly one small write of its own key (not a sentinel, not under `FRAG_PREFIX`) must land after the compaction and before the threshold read, and nothing may be written between the fragmentation puts and the compaction. A failed write of that key stops the act. The block is also driven from the writes through the reclaim wait wherever the cadence tick lands: at the compaction-commit write, right after the threshold poll, or later (the control). Every baseline is read before the quorum can turn eligible, so an early cycle still passes. Every act D read names exactly three voters by member ID: zero rows, a lost or duplicated voter, a failed read, and a voter the cycle skipped (even when the sorted sizes pair up as halved) all fail. Act D's leader-last proof is driven through its quorum watch. Fed kubectl's `get --watch -o json` stream shape, the reader records every pending-list write in order. A dropped watch records nothing, and the assertion fails. The watch must be proven established (its first object read) before the first write. A watch that ended before it was stopped, was never established or was already gone fails the leader-last assertion, however many samples it recorded. Its exit status and stderr are logged. A held watch is stopped and reaped by `maint_watch_stop` and by the EXIT-trap cleanup. The leader holds only when the same voter leads in the same Raft term at both reads. It is joined to the member list by member ID, never by URL text; two self-declared leaders or an unlisted ID fail. Act D's DefragStarted wait is driven as shipped against a time-stepped event store that honours field selectors. An earlier same-name quorum's event (another UID) is never counted, and its expiry mid-wait never masks this object's new event. An unreadable quorum UID, a UID other than the one this run's create response registered, or a failed count before the cycle fails the act. Like kubectl, the stub prints a write's object only for `-o json` (otherwise the human `…patched` line), so `patch_planes` must ask for it. The stub lists claims and volumes as kubectl does and fails loudly on anything it does not model. The absence reads of acts E–G (no claims, no volumes, no applied configuration, no flag, no capacity refusal, identity unchanged) never pass on a failed read. Act C's `fieldValidation=Ignore` witness is driven as shipped against a stub that answers as the API server does: a PUT without a resourceVersion gets the live 422, a stale one gets the live 409 Conflict, and the current one reaches admission. It passes when the first PUT conflicts and the retry, from a fresh read, reaches admission. Every posted object carries this object's uid and a resourceVersion. A Conflict on all 5 attempts fails it, a 422 fails it after exactly one PUT, and a denial that names no field still fails it |
| `harness/aws-tuning-safety-test.sh` | superproject | the opt-in EKS tuning suite (`harness/aws/e2e/tuning.sh`), against a stubbed fleet API (#15). Every case runs in a clean `env -i` shell. It counts only after a readiness token written once the preamble and every extracted function have loaded. A refusal passes only with its specific reason (a predicate's clean `REFUSED`, never an error exit). Broken-setup controls must be judged FAIL. Its read-only preflight refusals reach zero writes. Every fixture write carries the owner's UID (or a re-read resourceVersion on status), every delete is UID-preconditioned, and replaced UIDs are caught. Cleanup is bounded and idempotent. Also covered: the maintenance verdict against the actual status shapes (a recovery claim, an action intent and malformed records refuse; the recovered controls settle), the per-voter/serial/retention predicates, the quota gauge on the real etcd 3.6 shape (`Status.dbSizeQuota`; the 3.5 field-absent shape refuses), drift against the kind drill (the quota-gauge and PriorityClass predicates included), the fail-closed zero state (its static checks read a fully captured, failure-checked stream, with large-output and reworded-claim controls), and the chain wiring and the run-alone mode rule. Act D is driven as shipped through its threshold wait (the suite's own `etcdc`/`etcdc_stdin` behind a `kc` exec stub) against the same backend model as the kind battery. It must stream every 1 MiB value on stdin and land one small write of its own key between the compaction and the threshold read, with nothing written between the fragmentation puts and the compaction. A failed write of that key stops the act. As in the kind battery, the block is also driven through the reclaim wait wherever the cadence tick lands. `thresholds_json` and the reclaim check name exactly three voters by member ID, each judged against its own fragmented size. Act D's quorum watch is driven the same way as in the kind battery (kc's own argv behind a `kubectl` stub). It must be proven established, and it fails closed when it ended early. Its reader also records every ambiguous outcome (`C;<verdict>`) in order. The leader is joined by member ID. Act D's recorded DefragStarted counts are driven as shipped against the same kind of time-stepped event store. They count only this quorum object's events (by UID), a failed count is recorded as unreadable (never 0), and an unreadable or foreign UID fails the act. `updating_reason_not` never reads a failed read as "not refused". `assert_serial` runs as the acts call it, with its label, under `set -u`, and its counted PASS line names the act. Act C's `fieldValidation=Ignore` witness is driven the same way as in the kind battery: the stub answers 422 without a resourceVersion and 409 Conflict on a stale one, so only the bounded Conflict-only retry from a fresh read reaches admission. The stub prints a write's object only for `-o json`. `leader_held`, `same_identity`, the per-voter readers, the leader join and `leader_last_trace_ok` are checked byte-identical with the kind drill |
| `harness/aws-tuning-chain-test.sh` | superproject | the REAL `harness/aws/e2e/run.sh` chain end to end in a sandbox, with its mode gate, EXIT trap, exit file and exit code. It uses the real `lib.sh` and `chain-modes.sh`, and the real `tuning.sh` for every refusal and early failure, against a stubbed fleet API and fake clock (#15). Proven: a refused tuning run never deletes a pre-existing labelled quorum or a same-name successor; a failed read is never an empty fleet; owned cleanup removes exactly its own fixtures, once each; residue is left as found and fails the chain; and the chain result is truthful. Every mode naming tuning other than `tuning` alone (prefixes such as `update tuning`, composites, flags, arguments) exits 2 before any fleet call, prefix step, log or exit file, beside pre-existing quorums and prefix stand-ins that would run the real sweep if reached. The #39 sweep is unchanged for every non-tuning mode (`update verify`, merge-batch). The green tuning path and every non-tuning suite are STAND-INS: the test proves the runner's modes, trap and exit status, not a live act |
| `harness/update-canary-wait-test.sh` | superproject | the creation-canary gates (`harness/canary-verdict.sh` plus `bottom_read`/`bottom_canary_gate` extracted verbatim from the kind and EKS update suites, with the EKS lib's real `kc`), against a stubbed kubectl and a fake clock that also advances while a read runs (#15). Every GET must carry a positive `--request-timeout` equal to the seconds left and reach the management cluster. No read starts without budget, and a Verified completing at or after the deadline is discarded (a one-second-early control advances). A failed substantive assertion stops the gate even on a verified wait. Refused, stale, malformed, replaced, mutated, wrong and unreadable reads stop it before A1. The kind `create.sh` path is driven as shipped: its `create_read`/`create_canary_gate` and the section where it asserts the measurement. Measuring then Verified passes, with both assertions keeping their text. Measuring forever, a verdict for an older generation, ImageVerified=False and read errors stop it with the matching diagnostic. The gate's budget is the update suite's 240 s |
| `make meta-test` | superproject | the harness's own failure enforcement (ADR-0023) |
| `make image-gate` | superproject | non-Red-Hat or upstream etcd image references |

`make fips-check` (every operator pod reports FIPS mode) runs against a deployed
lab after `make deploy`. `make e2e`, `make e2e-smoke`, `make e2e-functional`,
and `make e2e-release` all run it before the live suites.

## Reading a failure

Classify before fixing; the fix lives in a different place for each class.

- **Product** — the operator did the wrong thing. Fix the code, add the lowest
  layer test that would have caught it.
- **Harness** — the suite or script is wrong (a bad assertion, a wrong path, an
  order assumption). Fix forward in the harness; never edit a suite while a
  chain is running it.
- **Environment** — the lab or account, not the change (a cold registry pull,
  kernel limits, a stopped node, a stale kubeconfig). Record it, repair the
  environment, re-run; it is not a green result until it re-runs green.

A suite that passed only because a watchdog intervened has failed
(`scripts/watchdog.sh --report`).

## Where a new test belongs

Put the test at the cheapest layer that can fail for the right reason.

| What you are proving | Layer | Where / how |
|---|---|---|
| Pure logic, a classifier, version parsing, name derivation, IAM document reflection | Go unit test | next to the code in each submodule; `make test` |
| CRD CEL rules, admission webhook, controller reconcile against an API server | `envtest` | `make test` in the submodule (`internal/controller`, `internal/webhook`) |
| Multi-cluster projection, VIP, rolling update, PVC mechanics, node restarts | `kind` suite | `harness/e2e/*.sh`, run as `make e2e-<suite>` |
| Availability probing, auto-replacement pacing, quorum-loss recovery (ADR-0052) | `kind` drill | `make e2e-availability` / `make e2e-recovery` (self-contained; recovery executes `docs/runbooks/quorum-loss-recovery.md` verbatim) |
| Backup/restore end to end (S3 snapshot Jobs, on-demand trigger, retention, presigned restore, `1 -> 3` growth, ADR-0055) | `kind` drill | `make e2e-backup` (self-contained; deploys its own S3 mock — `make images` must have published it) |
| Workload tuning and hub-coordinated maintenance end to end (baseline admission and live settings, config-only and combined rolls, fail-closed guards — the curve-preference refusal under `fieldValidation=Ignore` proven by a real server dry run, a PUT of the live object re-read before each attempt (its uid and resourceVersion kept). Only a 409 Conflict from a concurrent controller write is retried, at most 5 attempts with no pause. A 422 or any other answer is judged at once, and a Conflict on every attempt fails the witness — real defragmentation past the fixed thresholds, legacy opt-in/removal on proven PVC-backed claims, restored-`1 -> 3` effective settings, ADR-0057) | `kind` drill | `make e2e-tuning` (self-contained and fail-fast: it refuses a non-empty fleet before any mutation and removes only its own UID-registered fixtures; deploys its own S3 mock fixture, the backup drill's image, for its restore act; budget ~90-120 minutes — the maintenance cadence is fixed and the drill waits it out) |
| Real EBS, NLB, STS, TGW, Karpenter behaviour | AWS suite | `harness/aws/e2e/*.sh`, driven by `harness/aws/e2e/run.sh` |
| Workload tuning and maintenance on the EKS fleet's real shape (PVC-backed members on the fleet's own claim template, the NLB endpoint, the ECR rungs; ADR-0057) | AWS suite, opt-in | `harness/aws/e2e/tuning.sh` through the chain mode `tuning`, ALONE (`aws-verify-chain.sh --mode tuning`). It is NOT a merge-batch step; it is owed beside a green merge-batch, as its own chain. Every other mode naming tuning is refused before any live work (`update.sh` and `mixed-arch.sh` run the harness-quorum sweep themselves, so no prefix is safe). Before any write it refuses any standing quorum, and it writes no shared object. Its chain's trap deletes nothing and verifies the zero state read-only. Four acts are named NOT RUN ON EKS. The restore and the full 8Gi shape have their evidence in `make e2e-tuning`. The forced ambiguous defrag is claimed by control-operator envtest (ADR-0057 Tier 1), which this run does not verify. The stalled-roll rollback has no verifiable witness |
| ROSA HCP behaviour (SCC posture, web identity, mixed fleet) | OpenShift verify | `scripts/openshift/verify.sh` and the `mco-rosa-verify` skill |
| A harness script's shape (paths, pipelines, portability, zero state) | repo gate | `harness/*-gate.sh`, `harness/lint-pipelines.sh`, with a table test when it parses input |

`test/e2e` inside each submodule is an unused scaffold; real end-to-end lives
here. A bug found only by a live suite earns a cheaper regression test below it
when the logic can be isolated.

## The kind lab: mechanics and sharp edges

Five `kind` clusters (`mgmt`, `dp1`..`dp4`) on rootless Podman with a local
registry. Every make target runs inside the devcontainer `eqo-dev` through
`podman exec`.

1. **Mount check.** The container runs the tree it was *created* from. After a
   re-checkout or move, confirm the bind mount before trusting a result:
   `podman container inspect eqo-dev --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}'`.
   Wrong tree: `make dev-down dev-up`.
2. **Kind network.** A fresh container is not on the `kind` network, and every
   in-container cluster call then fails with a `dial tcp ...:6443: i/o timeout`
   that looks like a dead cluster. Fix: `podman network connect kind eqo-dev`
   (or re-run `make clusters-up`).
3. **Resolve the act pairs, warm the ladder.** `make update-pairs` (HOST: it
   needs the Cincinnati graph, the OpenShift pull secret and qemu) resolves the
   update suite's replace / patch / delivered-only pairs from the update
   graphs, publishes each rung to the kind registry and writes
   `state/operand-pairs.env`; `OPERAND_PIN_OFFLINE=1` uses the labelled
   committed cache instead (the suite's output says so). `make respin` then
   publishes the respin references for the RESOLVED rungs (`make images` run
   before `update-pairs` respins the cache's rungs and `e2e-update` fails
   closed). `make warm-ladder` then pre-pulls those rungs so `e2e-update` never meets a cold registry pull
   (throttling surfaces as `CanaryTimedOut`). Run both after `clusters-up` and
   before `e2e-update`; the suite fails closed without a fresh pairs file.
4. **Watchdog.** `scripts/watchdog.sh --report` prints recorded interventions and
   exits non-zero if there were any. An intervention is a product finding, not
   steady state; run `--report` at the end of any unattended run.
5. **Host kernel limits.** Five systemd-running kind nodes exhaust the defaults:
   `fs.inotify.max_user_instances` must be at least 1024, and
   `kernel.keys.maxkeys` (default 200) must be raised or pods fail to create
   containers. `skills/mco-launch-kind` carries the exact commands.
6. **CRD shape change = reset.** A spec field added or removed means
   `make clusters-down clusters-up images deploy`, never reuse.
7. **Order.** Suites are producers for each other (`create` → `admission` →
   `scale` → `readvertise` → `consumer` → `replace` → `update` → `destroy`);
   `e2e-multi`, `e2e-pvc` and `perf-smoke` are self-contained, as are the
   availability drills (ADR-0052): `e2e-availability` (#59 probing and
   placement eligibility, #24 SuggestOnly-then-Enabled replacement, #31
   backoff pacing) and `e2e-recovery` (the #21 quorum-loss runbook, executed
   verbatim — release-blocking), the backup drill (#6, ADR-0055):
   `e2e-backup` (scheduled S3 snapshots with on-demand trigger and
   retention pruning, then a creation-time presigned restore that grows
   `1 -> 3` to full HA; needs the `s3mock` image `make images`
   publishes), and the tuning drill (#15, ADR-0057): `e2e-tuning`
   (baseline settings live, config-only and combined rolls, the
   fail-closed guards, real defragmentation, legacy opt-in/removal on
   proven PVC-backed claims, a restored `1 -> 3` quorum's effective
   settings; needs the `s3mock` image `make images` publishes, and
   refuses to run beside any standing quorum instead of sweeping it —
   run it on a clean fleet, after `e2e-destroy` or on its own). Run an
   explicit subset in that order; `make verify-plan` already does.

`make perf-smoke` uses the cached V0 and V1 rungs and the V0 respin from
`make images`. It runs two in-place respin waves and then a replace-class
wave across eight one-member quorums by default. The replacement crosses
an etcd minor, checks every placement member name and the first and last
quorums' etcd member IDs for changes, and records wall time, per-roll
p50/max and peak concurrent `Updating=True/Replacing`. The single-voter
successor lands on a spare plane, where the full member name changes
even when both names end in `-a`. `SMOKE_REPLACE_WAVE=0 make perf-smoke`
runs just the in-place waves. [ADR-0059](docs/adr/0059-consolidated-hub-workflow-and-nonblocking-gates.md)

## AWS and OpenShift (ROSA HCP) fleet verification

**Binding versus shape.** `scripts/aws/site.env` (gitignored; profile, region,
fleet, admin CIDRs) says *who and where*; the checked-in `scripts/aws/params.env`
says *what shape*. OpenShift adds `scripts/openshift/site.env`. Portable files
(docs, skills, `harness/`, `.agents/`) never carry binding values; the
portability gate enforces it.

**Backup IAM (#6, ADR-0055).** An `EtcdCluster` with `spec.backup` uploads
snapshots from the management cluster: before exercising that on AWS/ROSA,
render `control-operator-backup.policy.json.tpl` with the site binding's
bucket and KMS key ARNs and attach it as the `backup-lifecycle` inline
policy on the control operator's mgmt IRSA role
(`scripts/aws/README.md`). The kind fleet needs none of it — `make
e2e-backup` proves the same wire format against the in-cluster S3 mock.

**Control runs.** `scripts/sop-control/run.sh <skill>` executes one skill
headlessly under `scripts/sop-control/guard.sh`. The control model is
`MCO_CONTROL_MODEL` (environment or `scripts/aws/site.env`; Claude Code's default when unset). The
verdict is mechanical, from the assistant's own line-anchored markers
(`scripts/sop-control/verdict.sh`):

| rc | Meaning |
|---|---|
| 0 | `SOP-DONE: <skill>` printed, no `SOP-STOP:` |
| 2 | `SOP-STOP:` printed (wins over a `DONE`) |
| 3 | no marker, or a `DONE` naming another skill |

Render a run for per-step judging with `scripts/sop-control/steps.sh <log>`; the
rubric is `scripts/sop-control/judge.md`.

**The chain.** `scripts/sop-control/aws-verify-chain.sh` runs gates, registry,
deploy, verify-fleet and e2e, with `--dry-run` to print the plan first. It is
**dual-certified**: the control run must print `SOP-DONE`, *and* the runner's own
`chain-<ts>.exit` must carry `CHAIN_RESULT: PASS <n> FAIL 0 rc=0` with
`stopped_at=-`. A model that claims success over a red chain exits 4. Each outer
step logs UTC start, end and `elapsed=`.

**ROSA, two phases.**
- *Phase 1* attaches a standing ROSA HCP cluster named in the OpenShift binding
  (`mco-rosa-preflight` → `-network` → `-images` → `-identity` → `-launch` →
  `-verify`).
- *Phase 2* creates the cluster first (`mco-rosa-create`), then hydrates it through
  the same layers (`mco-rosa-hydrate`). The seam: with `ROSA_CLUSTER_ID` empty,
  `scripts/openshift/lib.sh` derives the cluster fields from run state.

**Witness re-run rules** (the selector prints the ones a diff triggers; evidence
holds until the machinery it witnessed changes):

| Witness | Scope | Re-run when |
|---|---|---|
| `L0` empty-version window | kind-only (`e2e-update`); AWS notes only, never gates | the member stamp/version path changes |
| `W1` single-voter PVC in-place crash (ADR-0050) | kind `e2e-pvc` | in-place intent, claim retention or version classifier changes |
| `W2` founder data hygiene, no cleaner pods (ADR-0050) | kind `e2e-create` | member projection, pod template or data-dir handling changes |
| `samename` (#54, ADR-0049) | AWS, single hub, runs in every `merge-batch` | identity derivation, plane-namespace naming or target-group/listener tagging changes |
| `mixed-arch` (#71) | AWS, opt-in in `merge-batch` (`MIXED_ARCH=1`) or named explicitly; needs Graviton member capacity | the operand index, the first-party multi-arch builds or the member NodePool shape change |

Cross-hub same-name resolution is proven **by construction**, not by a second
management cluster: the fleet identity is `(clusterID, namespace, name)`
(ADR-0049), the cross-namespace case runs live in `samename`, and a unit test on
the identity tuple covers cross-`clusterID`.

**Timing.** Measured baselines (2026-12-02) and per-suite budgets are in
`suites.md`; the chain's total `elapsed=` is recorded in its exit file.

# ADR-0057: HyperShift-parity workload tuning and hub-coordinated maintenance — a typed EtcdCluster policy, the Member effective configuration, and leader-last defrag

- **Status:** Accepted 2026-12-30 (#15) — witnessed on control
  `2e3a948`, member `1ab6f7e`: Tier 1, all 15 selected kind suites (the
  `e2e-tuning` drill 209/0, acts A–G), the EKS tuning chain (222/0) and the
  merge-batch chain (669/1; the one failure is a harness sampling artifact,
  recorded under Verification)
- **Date:** 2026-12-28
- **Work items:** #15 (supplies the tuning half of the #75 ROSA HCP
  migration's parity preconditions, [ADR-0054](0054-rosa-hcp-managed-to-unmanaged-migration.md) D5;
  the metrics/scrape surface stays #20 and certificate renewal #19)
- **Amends:** [ADR-0016](0016-mvp-operand-shape.md) (the operand gains a
  bounded, rendered workload configuration), [ADR-0032](0032-dataplane-volume-templates.md)
  (a per-quorum storage floor joins the per-Dataplane claim template),
  [ADR-0037](0037-dataplane-admission-webhook.md) (Member admission gains
  `spec.effectiveConfig` immutability and an observed applied-config
  gate), [ADR-0040](0040-version-handling-consolidated.md)/[ADR-0042](0042-measured-etcd-versions.md)
  (the update engine's target is a canonical effective image+config, and
  the tuning-flag preflight joins the canary)
- **Cross-references:** [ADR-0004](0004-rtt-measured-tuning.md) (timing
  stays measured, never derived from hub RPC times), [ADR-0028](0028-latency-spike-result-same-region-three-azs.md)
  (the 100/1000 ms measured profile this builds on), [ADR-0046](0046-harness-lifecycle-as-portable-sop-skills-and-site-bindings.md)/[ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md)
  (zero cloud IAM, no new sidecars), [ADR-0053](0053-official-ocp-payload-operand.md)
  (the payload operand the flags were measured on), [ADR-0055](0055-backup-restore-s3-kms-presigned.md)
  (the backup path maintenance serializes with)

## Context

HyperShift's inboard `Managed` etcd runs a production posture the outboard
operator did not match: an 8 GiB backend quota, a Raft snapshot every
10,000 entries, 300m/600Mi requests with a non-preempting priority class,
a bounded TLS policy, a conditional leader-safe defragmentation
controller, and per-`HostedCluster` PVC sizing. The outboard operator
rendered none of these — the member renderer passed no quota (the
binary's 2 GiB default), no snapshot count (100,000 on 3.5), 100m/256Mi
requests, no priority class, and no maintenance at all.

The #15 audit (HyperShift `main@83195fd9` and the CPO sources named by
the release payloads, compared against this repository at the branch
base) established the facts this decision stands on:

- Quota and snapshot count are **not HostedCluster fields**: all seven
  audited primary templates hard-set `8589934592` and `10000`, and an
  omitted quota really is 2 GiB everywhere. The backend quota gauge was
  measured on **14 payload binaries** (seven releases × two
  architectures; 28 isolated single-member mTLS startups): every
  unconfigured member reported 2 GiB, every tuned one 8 GiB.
- 300m/600Mi are **requests, not limits**, with sidecar budgets separate
  and a `PreemptNever` class (`hypershift-etcd`, priority 100002000).
- The TLS path is `spec.configuration.apiServer.tlsSecurityProfile`;
  4.20/4.22 renderers do not project server min/ciphers, main does.
  **All 14 binaries reject explicit curve preferences** and ignore the
  curve environment counterpart with a warning, and **all reject a TLS
  1.3 minimum plus a nonempty explicit cipher list**.
- The defrag controller checks voting endpoints every ten minutes for
  **on-disk DB ≥ 100 MiB AND fragmentation ≥ 45 %** (rounded to two
  decimals), serially, leader last when identified, never learners,
  never unconditional.
- No HC fields exist for Raft timing (measured binary defaults
  100/1,000 ms), MVCC compaction (off for the etcd-owned store; the KAS
  compacts its own), backend batching, WAL settings or txn limits.

Support boundary: this ADR is written for the operators' maintainers and
for the #75 migration's parity checklist, not for end users; the
user-facing shape is the `spec.tuning` API documented in the CRD, with a
fresh-quorum example in
`control-operator/config/samples/etcd-multicluster_v1alpha1_etcdcluster.yaml`.

## Decision

**D1. A small typed `EtcdCluster.spec.tuning` policy, never an etcd
argument bag.**
`spec.tuning` carries `backendQuota` (a `resource.Quantity`, 1Gi–8Gi),
`snapshotCount` (1000–100000), `raftTiming` (a creation-time pair:
heartbeat 100–5000 ms, election 1000–50000 ms, at least ten times the
heartbeat), `resources` (requests in whole millicores/bytes, optional
limits at least the requests), `priorityClassName` (a DNS subdomain),
`logLevel` (Normal|Debug), `tls` (`minVersion` VersionTLS12|VersionTLS13
plus, under 1.2, an IANA cipher-suite allowlist of the six secure AEAD
ECDHE suites), `minimumDataVolumeSize` (≥1Gi) and `maintenance`
(Automatic|Disabled). No field exists for unsafe fsync, WAL isolation,
corruption checks, MVCC compaction, feature gates, free-form flags or
environment, and none may be added without measured support across
every supported payload binary. A fresh quorum resolves every omitted
field to the production baseline — 8 GiB quota, 10,000-entry snapshots,
the measured 100/1000 ms pair, 300m/600Mi requests with no limits, the
`etcd-multicluster-member` class, Normal logging, Extensive metrics, a
TLS 1.2 floor — and the resolved values are part of the API contract;
nothing is stored into `spec` (the drill asserts fresh admission leaves
`spec.tuning` empty).

**D2. A durable adoption discriminator, established once, never flipped
by observation.**
`status.tuning.adoption` is stamped at a quorum's first projection:
`Baseline` for a quorum this operator takes from nothing, `Legacy` for
one that already carries members, an applied image or a placement — an
old object with no usable proof of freshness is handled conservatively,
as legacy. Legacy members keep their byte-for-byte legacy render (no
`--quota-backend-bytes`, the 2 GiB binary default) until a **workload**
field is set; maintenance alone adopts nothing (its election is
separate). Adoption is durable: clearing the workload fields after an
enrollment resolves the baseline again, never the legacy render — the
applied configuration is the durable proof. Adopted-vs-legacy is never
inferred from a live member count that a transient outage could change.

**D3. `Member.spec.effectiveConfig`: the immutable transport contract,
observed before it is believed.**
The control operator projects the resolved configuration onto every
member it creates — founder, joiner, restorer and successor — and the
member operator renders it as canonical etcd flags, container resources
and pod priority on **every** launch. One resolution, one validation and
one flag render live in `member-operator/pkg/effectiveconfig`, vendored
by the control operator, so what control projects is what the plane
runs. The configuration is immutable on a Member (ADR-0037's webhook
enforces it): tuning rolls out through member replacement, exactly like
an image change. The member operator reports
`status.appliedConfigHash` — the canonical identity of the resolved
configuration — only for the current, correctly rendered, running pod
with a matching UID; never from `Member.spec`. A legacy Member reports
none. The control operator's roll gate requires the observed hash, so a
mixed or stale member operator can never falsely satisfy a tuned quorum.
A Member without the field renders byte-for-byte as before — nothing is
defaulted into a legacy Member.

**D4. One canonical effective target for every roll; refuse before
disrupting.**
A same-image tuning edit, an image+config edit, join/replacement/founder/
restore and crash recovery all converge through a single canonical
effective target, with the intent persisted before any destructive step
(ADR-0050). Before any roll the operator refuses, with a named condition
reason and no member disturbed: a quota **reduction** — including
removing an override whose baseline would be lower, checked against the
strongest quota the quorum runs (`QuotaReductionRejected`); a TLS
**lowering** — a lower minimum version or the removal of an explicit
suite requirement (`TLSDowngradeRejected`); a quota **raise** a member's
own bound data claim cannot hold twice over (`InsufficientCapacity`, or
`CapacityUnverified` when no readable bound claim proves it — a hostPath
member keeps its lab use and is never reported as verified); and a
priority class missing from any hosting plane (`PriorityClassMissing`),
checked on every due roll, an image-only roll and one whose class name
did not change. Recovery never undoes a higher quota or a tighter TLS
policy: if a safe intersection cannot be represented, the roll halts
with the refusal. The tuning-flag preflight joins the canary: a
disposable canary pod executes the image's own etcd binary with the
resolved flags before any live Member is disturbed
(`ImageVerified=False/TuningUnsupported` for a same-semver asset built
without one), never etcd semver alone.

**D5. Required curve preferences are represented and always rejected.**
Every supported payload binary rejects the curve flag and ignores its
environment counterpart, so a policy that **requires** specific groups
cannot be represented — never silently approximated. `spec.tuning.tls.
curvePreferences` exists in the schema precisely so such a requirement
has a home that the API server cannot prune: the CEL rule, the webhook
and the reconcile-time conversion all fail closed on it, whatever
field-validation mode the client used (unknown fields ARE pruned — a
pruned field is a silently approximated requirement, which is why the
known field is the rejection point). The refusal names the remedy: drop
the field and keep the Go runtime's negotiated groups.

**D6. Per-quorum storage floor; fresh claims sized, live claims never
touched.**
A fresh data claim is sized to the largest of the Dataplane template's
request, `spec.tuning.minimumDataVolumeSize` and twice the effective
backend quota — 8 GiB of quota therefore means at least 16Gi per member
by design, with restore staging and WAL headroom on top of that a site
must judge for itself. A live claim is never shrunk, resized or
recreated to satisfy the floor. A hostPath member has no claim to read:
its existing lab use is permitted, and its capacity is never reported as
verified — a migration preflight must not treat a hostPath floor as
satisfied.

**D7. Hub-coordinated maintenance: fixed thresholds, leader last,
durable and serialized.**
The control operator — never a per-plane cron, Lease, sidecar or extra
operand image — checks a healthy, settled, steady HA quorum's voters
every ten minutes and defragments those past both fixed thresholds:
on-disk backend ≥ 100 MiB AND fragmentation, rounded to two decimals,
≥ 45 %. None of the three constants is a knob. The cycle defragments
one voter per pass, followers first and the Raft leader last (unknown
leader, learners, single voters, restores, moves and active or
unfinished backup Jobs are all skipped, each with its own reason — a
skip is never reported as unhealthy). The defragment dials the
identified voter's own client URL with the quorum's client certificate,
never the VIP. The intent is persisted before dispatch with a deadline
and a compare-and-set claim; an ambiguous outcome (timeout, restart,
another owner's claim) cools the quorum down for a bounded period
instead of dispatching again, and every other phase — membership, scale,
in-place recovery, drift, updates, backup — holds behind an in-flight
intent. `status.maintenance` carries the durable cycle state
(`lastCheckTime`, `pendingMembers`, `action`, `cooldownUntil`) and the
`MaintenanceDefrag` condition reports the verdict. Automatic is the
default for baseline quorums and for adopted legacy ones; an unadopted
legacy quorum never defragments unless explicitly enabled.

**D8. The member priority class and its plane-availability preflight.**
The member manifests install a non-global-default, `PreemptNever`
`etcd-multicluster-member` class (priority 100002000, equivalent to
HyperShift's `hypershift-etcd`) on every data plane, under the
API-contract name the resolved configuration defaults to; a site may
substitute its own class by name. Before any disruptive move the control
identity reads the class on each selected plane — a **get-only** grant
added to the remote-control role
(`member-operator/config/rbac/control_role.yaml`, bound on AWS EKS) and
mirrored in the kind/ROSA copy (`kind/manifests/dp-rbac.yaml`, applied
by `scripts/kind/deploy.sh` and `scripts/openshift/deploy.sh`); the same
grant covers the per-member bound data claim read D4's capacity gate
needs. `harness/meta-test.sh` (check 4d) compares the two files' whole
rule sets, so the reads are provisioned on every fleet shape, not just
documented. No cloud IAM, no wildcard permissions, no `nodes` access and
no member-pod credentials are involved.

**D9. What stays a binary default, deliberately.**
MVCC auto-compaction stays off (a KAS-style consumer owns its own
compaction; no second compactor without a consumer requirement), and
backend batching, WAL limits, fsync behaviour, max request/txn sizes and
corruption checks stay binary defaults — the audited spellings differ
across payload lines (3.5 flags versus 3.6 feature gates), the fork's
`NonBlockingDefrag` exists on 5.0 payloads only, and enabling a flag
merely because it exists is not support. Nothing here turns on
corruption checking, and no unsafe fsync, arbitrary flag, environment
or raw PodSpec escape hatch is exposed anywhere.
Likewise for compute: `resources` are requests with optional limits;
Guaranteed QoS is not mandated, sidecar budgets are not copied onto the
server, and no `GOMAXPROCS`/`GOMEMLIMIT` override is set without an
observed need.

## Consequences

- **Positive:**
  - A fresh quorum runs HyperShift's production posture by default, and
    the #75 migration's tuning-parity precondition has a typed,
    enforceable API to check instead of prose.
  - Legacy quorums upgrade safely: controller-only upgrade changes
    nothing about their running members, and adoption is an explicit,
    durable act.
  - The maintenance scheduler reuses the operator's own identities and
    status plumbing — no new fleet objects, no per-plane components, no
    IAM — and serializes with every other disruptive phase.
- **Negative / accepted trade-offs:**
  - Tuning changes roll through member replacement, like image changes:
    a config-only edit costs a full roll (under the same writer budget
    as a version move).
  - A quota can never be lowered below what any member already runs,
    even to undo a mistake, and a TLS policy can never be loosened once
    a member enforces it — recovery is a spec decision, not a silent
    rollback.
  - The maintenance cadence waits out up to ten minutes of clock; the
    drill pays the same wait, by design (the constants are not knobs).
- **Current limitations (with the owning issue):**
  - Mixed-timing rolls are not qualified, so `raftTiming` is bound at
    creation and immutable (#15 follow-up; changing it means delete and
    recreate).
  - Secure scrape surface, recording rules, fsync/commit/RTT alert
    thresholds and metric-set forwarding remain unexposed — #20; the
    Extensive metrics level alone does not close it.
  - Member certificate renewal rollout remains open — #19.
  - No automatic WAN tuning derives from hub RPC times — ADR-0004
    requires an actual peer-RTT matrix, an observation window and
    hysteresis, none measured here.
  - Hosted CI does not run the tiers yet — #64.

## Verification

Acceptance required all of the following (recorded below):

- Tier 1: member-operator envtest (the fixed pre-feature legacy golden
  render, applied-config observation and stale transitions, admission
  immutability) and control-operator envtest (adoption stamping,
  maintenance-only election isolation, opt-in then removal, the roll
  guards, observed applied state, maintenance cycle under fake
  clock/RPC) — landed with the implementation and run by `make gates`.
- Tier 2: `make e2e-tuning` (this ADR's drill, `harness/e2e/tuning.sh`)
  green on the kind fleet — baseline admission and live settings, the
  config-only and combined rolls under a writer, the fail-closed guards
  including the required curve-preference refusal under an explicit
  `fieldValidation=Ignore` **server dry run** (a real API request — a
  CLI flag refusal is not an admission refusal), real defragmentation
  past both thresholds with followers-first/leader-last order and real
  reclaim, legacy opt-in/durable removal on a seeded-legacy quorum born
  PVC-backed with claims of twice the production quota (the 8 GiB
  enrollment passes the D4 capacity guard on proven bound claims, never
  on an unverifiable hostPath floor), the insufficient-capacity refusal
  on deliberately undersized PVC-backed members, and effective
  container settings on a restored `1 -> 3` quorum — selected
  mechanically by `scripts/select-suites.sh` for the tuning change
  classes. The drill itself is fail-fast: a read-only preflight refuses
  a non-empty fleet (standing quorums in any namespace, fixture-name
  collisions, Dataplane templates it did not set) before any mutation,
  it never sweeps a foreign quorum or its data, and it removes only the
  fixtures it registered from the API's own create responses, each
  through a UID-preconditioned raw DELETE the API server enforces (a
  same-name object another actor created is refused with a Conflict,
  never deleted), and it restores the Dataplane templates it stamped
  only through resourceVersion-tested JSON patches that put back each
  plane's complete prior value, so a concurrent operator edit is never
  clobbered; that safety machinery carries an offline regression
  battery (`harness/tuning-safety-test.sh`, run by `make lint`) with a
  stubbed API asserting zero destructive calls on every fail-fast path,
  no delete without a UID precondition, no patch without the
  resourceVersion test op, and survival of edits simulated to land
  between the drill's read and its write.
- Tier 3: the merge-batch AWS/ROSA chain, including the dataplane-access
  role parity check (`harness/meta-test.sh` 4d) and a live check that
  the control identity's PriorityClass and claim reads are authorized on
  a real plane. Beside it runs the focused, opt-in EKS acceptance
  (`harness/aws/e2e/tuning.sh`, the chain mode `tuning` run alone; never
  a merge-batch step):
  - the kind acts A–D and F on PVC-backed members with the NLB endpoint;
    each declined guard's spec is reverted before any member rolled and
    must clear within a bound (a bounded revert, not a rollback of a
    running roll)
  - D2: the next update admitted only after actual maintenance recovery —
    no durable recovery claim (`status.maintenance.recovery` non-null), no
    `status.maintenance.action` intent, no pending cycle, no running
    cool-down, the verdict present and not active, healthy, voters ready;
    a malformed record never settles
  - act E re-shaped onto the fleet's own claim template: enrollment at
    half the template on retained claims, then a refused baseline raise
    as the durable-removal witness

  That suite writes no Dataplane, StorageClass, PriorityClass or operator
  flag. It runs ALONE, as its own chain: several suites (update and
  mixed-arch among them) sweep every harness quorum as their own clean
  slate, so no other word is safe beside it, and
  `harness/aws/e2e/chain-modes.sh` refuses every other mode naming tuning
  before any live work. In the tuning mode the chain's trap deletes
  nothing: the suite removes only the fixtures it registered
  (UID-preconditioned), and the trap verifies the zero state read-only
  and fail-closed, leaving any residue as found. Its offline batteries
  are `harness/aws-tuning-safety-test.sh` (the suite's parts, with a
  readiness marker and specific-reason refusals) and
  `harness/aws-tuning-chain-test.sh` (the real chain runner end to end
  against a stubbed fleet API; its green tuning path and the other
  suites are stand-ins, so it proves the runner, not a live act). It
  prints these acts as NOT RUN ON EKS,
  never as passes:
  - G, the restore: no S3 endpoint both operators reach without the
    backup IAM attachment
  - the full 8Gi enrollment shape: needs a re-stamped shared template
  - a forced ambiguous defrag, an update held behind an in-flight
    dispatch, and backup/maintenance overlap
  - a rollback of a stalled, running member roll: needs fault injection
    on a shared fleet

  G and the 8Gi shape keep their evidence in the kind drill. The forced
  ambiguous defrag and the held update are Tier 1 control-operator
  envtest claims above, which an EKS run does not re-verify. No tier
  above names a witness for the stalled-roll rollback, and none is
  claimed.

**Witnessed (2026-12-29/30, control `2e3a948`, member `1ab6f7e`):**

- Tier 1: `make gates` and the full control-operator suite under `-race`.
- Tier 2: all 15 selected kind suites green. `e2e-tuning` passed 209/0
  across acts A–G: the leader was defragmented last with leadership held,
  every dbSize halved, legacy adoption ran on bound 16Gi claims, the
  capacity refusal held, and a tuned restore returned to three voters
  with every declared setting live.
- Tier 3, EKS tuning chain (harness `87e64e1`): 222/0, acts A–F. The C1
  curve refusal reached admission through a real
  `fieldValidation=Ignore` dry run. D2 rolled voters one at a time
  (at most one unhealthy), defrag reclaimed space on every endpoint
  with the leader last and its term held, the legacy quota rose on
  retained claims, and the capacity refusal held.
- Tier 3, merge-batch chain (harness `b90fb99`): 669/1, ending in the
  zero state. The one failure is the update suite's T1 "never more than
  one member pod down" sample. Its sequential cross-plane reads saw one
  member's replacement still starting and, seconds later, the next
  member terminating. The operator log shows that delete only after the
  first member's return held. Writer failures were 0, raft IDs were
  kept and the leader restarted last. The witness is recorded as a
  harness artifact and is not claimed as a pass.

Known gaps carried with #15: act G is not run on EKS (it needs S3 and
the backup IAM attachment); the EKS deploy path re-applies the control
RBAC only on `sts.sh up`; and the T1 witness should re-read a
down-counted member before flagging a violation. Nothing in this record
claims qualification of the #75 migration — that gate is
[ADR-0054](0054-rosa-hcp-managed-to-unmanaged-migration.md) D4/D5's, and
it still owes #19, #20 and the live drill.

## Residual / unwitnessed boundaries

- No actual hosted control plane was inspected. Parity is against
  HyperShift `main@83195fd9` plus the CPO sources named by the audited
  release payloads; the HC may select a separate control-plane release
  or override component images, so the #75 cutover must re-record the
  running digests, rendered Pod, actual PVCs and effective policy.
- The 14-binary / 28-readiness evidence was measured offline (arm64
  emulated): it is not a multi-member, load, FIPS-certification or
  production-HCP result, and the payload matrix must be re-run on future
  releases rather than treated as a standing allowlist.
- TLS 1.3 with an explicit suite list is rejected by every audited
  binary; a source policy requiring it (or curve preferences) cannot be
  represented and fails closed at `tls.curvePreferences` — a migration
  importer must refuse such a source explicitly, not approximate it.
- The capacity guard proves only what the member's own bound claim
  reports; a hostPath member is never a capacity proof, and the storage
  headroom a restore needs beyond twice the quota stays a site decision.
- Defragmentation reclaims only what compaction has already freed; it is
  not a backup, and Raft snapshots are not backups (ADR-0055 owns that
  boundary).

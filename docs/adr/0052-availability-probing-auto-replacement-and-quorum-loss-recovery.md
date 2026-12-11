# ADR-0052: Operational availability probing, auto-replacement, membership backoff and quorum-loss recovery

- **Status:** Accepted (2026-12-11)
- **Date:** 2026-12-11
- **Work items:** #59 (proactive Dataplane and zone availability probing,
  debounced), #31 (bounded exponential backoff on unhealthy-cluster
  membership retries), #21 (explicit `QuorumLost` detection with survivor
  telemetry and a release-blocking recovery runbook), #24 (debounced
  automatic failure detection and member replacement, gated by #21)
- **Amends:** [ADR-0005](0005-learner-only-membership.md) (its decision
  stands — this adds the detection, telemetry and human runbook around the
  pause), [ADR-0019](0019-scale-semantics-learner-growth-member-removal.md)
  (re-growth after recovery uses its learner joins),
  [ADR-0036](0036-etcdcluster-failure-domain-policy.md) (D15's correlated
  failure becomes a refusal gate, not just a documented limit),
  [ADR-0039](0039-control-owned-placement.md) (placement resolution gains
  unreachable-plane tolerance), [ADR-0040](0040-version-handling-consolidated.md)
  (auto-replacement reuses its `-a`/`-b` same-plane successor mechanic),
  [ADR-0051](0051-agent-first-repository-architecture-and-tiered-verification.md)
  (the tier model gains the `e2e-availability` and `e2e-recovery` suites)

## Context

Four work items describe one continuous availability → failure-response →
recovery state machine, and three latent defects on `main` blocked parts of
it.

**The blind spots (#59, #21, #24).** A `Dataplane` had one signal — `Ready`,
the reachability of its kubeconfig — so a member operator down on an
otherwise-serving plane, a wedged webhook, and a zone that stopped
scheduling pods were all invisible until a placement landed on them and
stalled. The `EtcdCluster` had no notion of quorum loss: when a
linearizable `MemberList()` failed, `snapshotOf` returned an error without
probing the individual member endpoints, so nothing distinguished "two of
three down, quorum lost, act never" from "API hiccup, retry". And member
failure had no automated response: a dead hostPath member waited for a
human even when its plane was healthy and a same-plane successor was safe.

**The churn defects.** Defect A: `resolvePlacements` aborted on the first
unreachable plane and returned `DataPlaneUnreachable` *before* membership
reconciliation or health probing ran — so with a dead plane, dead voters
were never removed, spares never joined, and quorum-loss was never even
evaluated. Defect B: a failed `MemberList()` hid the per-endpoint `Status()`
answers, so surviving members' raft term, raft index and revision — the
telemetry a recovery source is picked from — were unreachable exactly when
they matter most. Defect C: every failed `MemberAddAsLearner` wrote
`Scaling=True` then `Scaling=False/MembershipError`, bumping
`resourceVersion` and re-enqueueing through the watch, bypassing workqueue
backoff — on an unhealthy cluster this is a tight loop that amplifies the
very instability it retries through (#31).

**Premise corrections to #21/#24 as filed.** Both predate ADR-0034
(no operation objects) and ADR-0039 (status-owned placement), so neither
requests an operation CR: #24's replacement drives `status.placement.target`
or a successor `Member`, and #21's recovery is a runbooked human procedure
with a per-object pause annotation — `--force-new-cluster` is deliberately
NOT an API button (ADR-0005, ADR-0034).

## Decision

### D1 — Fast `Available` splits from debounced `Ready` (#59)

`Dataplane.status` gains `Available`, the immediate verdict of three
operational probes run every reconcile pass: the plane's API answers
(`countMembers`, failure reason `APIServerUnreachable`), the data-plane
member operator's Deployment `etcd-multicluster-member-operator/
etcd-multicluster-member-operator-controller-manager` has ready replicas
(`MemberOperatorUnavailable`), and the webhook Service's EndpointSlices
carry a ready endpoint (`WebhookUnavailable`). `Available=False` means the
plane is ineligible for NEW placements; settled members are untouched.

`Ready` becomes the debounced signal the gap path reads
(`--dataplane-gap-debounce`, default 90s): a probe failure on a plane that
was never `Ready=True` flips `Ready=False` immediately; on a plane that was
`Ready=True` the failure starts a timer, `Ready` holds True with reason
`DegradedTransient`, and flips False only once the debounce elapses. A
transient blip therefore never churns a settled quorum (the
[ADR-0039](0039-control-owned-placement.md) gap path still only ever moves
placement on a debounced `Ready=False`).

Zone health (OD-4) is pure Kubernetes, uniform on EKS, ROSA and kind: a
member pod stuck `Pending` with `PodScheduled=False` beyond
`--dataplane-zone-pending-threshold` (default 3m) marks its
`DataplaneZone.availability` `Impaired`, and new placements skip impaired
zones. No cloud CRD or node-lifecycle coupling.

Probing needs two narrow read-only grants on each plane's control identity —
`get` on that one named Deployment, `list` on EndpointSlices — mirrored
across BOTH bind surfaces (`member-operator/config/rbac/control_role.yaml`
for EKS, `kind/manifests/dp-rbac.yaml` for kind and ROSA), with the parity
enforced cluster-free by `harness/meta-test.sh` check 4d.

### D2 — Unreachable planes no longer abort placement resolution (Defect A)

`memberPlacement` gains an `Unreachable` marker: when a plane in current
cannot be dialed, `resolvePlacements` synthesizes a degraded placement from
the last known member data and continues resolving the rest, instead of
failing the whole pass. Only zero resolvable active/target planes, an
unreachable brand-new target plane, or `noZoneAvailable` fails the pass.
Dead-voter removal, quorum-loss probing and spare joins therefore still
execute while a plane is down; projection to an unreachable retiring member
waits for `cleanupRetiredPlanes`, and unreachable members stay in the
health snapshot (through their last-known client endpoint) so #21 can
report them.

### D3 — Per-quorum exponential backoff, non-oscillating `Scaling` (#31, Defect C)

A thread-safe in-memory `membershipBackoff` tracker, keyed by
`namespace/name`, schedules retries on `etcdserver: unhealthy cluster`
(and the other retryable cluster-health errors: `no leader`, `leader
changed`, deadline exceeded) at 2s, 4s, 8s, 16s, capped at 30s. The
reconciler checks the remaining window before dialing membership and
requeues after it; on a retryable failure it records the attempt and
**returns a requeue instead of an error**, holding `Scaling=True` with
reason `AwaitingHealthyQuorum` (written only on transition, so no
status-write storm) for the whole window rather than flipping
True↔False per attempt. A successful reconcile resets the tracker and
completes `Scaling`. Bounded retry rate and `Scaling` stability are proven
by unit and `-race` tests (`backoff_test.go`, `concurrency_test.go`), and
the kind drill asserts the operator log carries no unhealthy-cluster
tight loop.

### D4 — Explicit `QuorumLost` with survivor telemetry, pause, and a human runbook (#21)

`snapshotOf` (Defect B) ALWAYS probes every member endpoint with a local
`cli.Status()` even when `MemberList()` fails, recording each answering
member's raft term, raft index and revision in
`status.memberStatuses[].{raftTerm,raftIndex,revision}` and each silent
endpoint as unreachable. `QuorumLost` is True when a BOOTSTRAPPED quorum
(the distinction matters: a quorum that never reached `QuorumHealthy` is
bootstrapping, not lost) has no majority of answering members or no leader
among those answering. A sole 1-member quorum is lost exactly when its one
endpoint is unreachable.

Recovery is a human act, assisted by two mechanisms and never automated:

- the `etcd-multicluster.managed.openshift.io/paused` annotation (OD-3),
  honored by BOTH operators — `control-operator` on `EtcdCluster` (no
  plane, PKI, endpoint or membership writes; `Paused=True` condition;
  deletion finalizer still honored) and `member-operator` on `Member` (no
  pod/service/PVC/configmap mutation; deletion still finalizes) — and
- `docs/runbooks/quorum-loss-recovery.md`, the release-blocking procedure:
  verify `QuorumLost=True`, pick the freshest survivor from its telemetry,
  pause the quorum and the survivor, run a one-shot `--force-new-cluster`
  recovery pod on the survivor's own data, unpause, and let the operator
  re-grow the quorum to spec through learner joins.
- `make e2e-recovery` executes the runbook verbatim against a deliberately
  quorum-lost kind fleet, asserting sentinels survive; it is a
  release-blocking drill.

**The hard rule:** recovery NEVER scales down or stops the shared data
plane's `member-operator`. A plane hosts members of many quorums
(ADR-0030); stopping it disrupts every quorum on the plane and trips #59's
`MemberOperatorUnavailable` fleet-wide. Pausing is per-object; the plane
keeps serving everyone else.

### D5 — Debounced, storage-aware automatic member replacement (#24)

`reconcileAutoReplacement` runs every pass on every quorum, with the
effective mode from `spec.autoReplace` (`Enabled` | `SuggestOnly` |
`Disabled`) or, when omitted, the operator's `--auto-replace-mode` flag
(default `Enabled`; OD-1). It classifies ONE sustained unhealthy settled
member per pass, per storage backing:

- **hostPath member (Class A):** its pinned node is missing or `NotReady`
  → debounce `--auto-replace-hostpath-debounce` (default 60s), then
  replace on the SAME plane (OD-2, reusing ADR-0040's `-a`/`-b` successor
  mechanic — stable placement, no spare consumed) when the plane is
  `Available=True`, cross-plane (`selectSpare`, placement target swap)
  when it is not.
- **PVC member (Class B):** a moving or re-attaching member gets the full
  `--auto-replace-pvc-debounce` (default 5m) so volume re-attach and
  `readvertise` self-heal without churn; only a member still unhealthy
  past the debounce escalates.

`SuggestOnly` sets `AutoReplacement=True/Suggested` with a warning event
and mutates nothing; `Disabled` clears the tracker. `Enabled` acts:
`AutoReplacement=True/Replacing`, then `False/Idle` when the quorum is
whole again. The successor lifecycle drives to completion even when
`spec.image == appliedImage` (the update engine's in-flight successor
driver, not just version moves) — that path is envtest-covered.

**Safety gates, fail closed — the operator NEVER auto-acts when:**
`QuorumLost=True` (`PausedQuorumLost`), the quorum has one member
(`SingleMemberProtected` — replacing a lone voter destroys the only data
copy), any roll/scale/evacuation is in flight, or more than one member is
failing simultaneously (`CorrelatedFailure` — ADR-0036 D15: a correlated
event is a human decision). Correlated failure hands off to #21's runbook.

### D6 — Two new kind suites in the tier model

`harness/e2e/availability.sh` (self-contained: #59 probe/visibility/placement
flows, #24 SuggestOnly-then-Enabled replacement under a continuous writer,
#31 log-paced backoff) and `harness/e2e/recovery.sh` (the #21 drill) run as
`make e2e-availability` / `make e2e-recovery`, standalone like `e2e-multi`
and `e2e-pvc` (they create and remove their own quorums). The suite
selector routes the failure-response controller files
(`*failure*`, `*backoff*`, `*health*`) and the dataplane selection files to
them.

## Rejected options

- **An operation CR or an API `--force-new-cluster` button (#21/#24 as
  filed).** Rejected by ADR-0034/0039 and OD-3: quorum-loss recovery mutates
  committed membership; the decision surface is a runbook plus a pause
  annotation, not a field a client can set.
- **Zone impairment from a cloud CRD (Karpenter/NodeClaim) or node
  conditions.** OD-4: cloud-CRD coupling breaks uniformity across EKS,
  ROSA and kind, and node conditions say nothing about member-pod
  schedulability. A stuck-Pending member pod is the actual signal.
- **Auto-replacement of a lone voter or across correlated failures.** Both
  destroy data or act on the wrong diagnosis; both are refused, not
  configured away.
- **`Scaling=True↔False` per retry attempt (status as a log).** Each flip
  is a `resourceVersion` bump that re-enqueues through the watch and
  defeats the workqueue backoff — the defect C behavior. Status reports
  the state, the backoff tracker paces the retries.
- **Debouncing `Available` itself.** The point of the split is that new
  placement eligibility reacts immediately while settled placement
  tolerates blips; debouncing both would reintroduce the blind spot.

## Consequences

- New-placement decisions become conservative for free: a plane with a
  dead member operator or wedged webhook is skipped even though its
  raft members serve fine, and settled quorums keep serving through
  transient plane blips without churn.
- The membership retry rate on an unhealthy cluster is bounded and
  observable, and `Scaling` stops oscillating — condition watchers see
  one state per window, not one per failed attempt.
- `QuorumLost` is now a first-class, warning-event'd condition with
  per-survivor telemetry, but recovery stays exactly as manual as
  ADR-0005 made it — the operator's job is to make the human's decision
  informed, never to make it for them.
- Both control-identity RBAC surfaces must move together whenever the
  probe grants change; the meta-test makes forgetting that a gate
  failure.
- The pause annotation is shared vocabulary across both operators; a
  future change that gives it more semantics touches both CRDs' admitted
  behavior at once.
- **Current limitations:** the backoff does not remove the blocking
  gates in the replace engine (#55); zero-survivor recovery from
  snapshots remains undesigned — the runbook's fallback points at #6;
  members still change identity on replacement rather than surviving a
  node's IP by DNS (#40); five-member quorums stay out of scope
  ([ADR-0045](0045-five-member-quorums-out-of-scope.md), #23 closed
  won't-do); the in-memory backoff and debounce trackers reset on
  operator restart (by design — each restart re-derives from observed
  state, at worst one extra attempt).

## Verification

Accepted on 2026-12-11 with unit/envtest/`-race`, kind Tier-2, and AWS EKS
merge-batch evidence:

- **Unit, envtest & `-race` gates:** `member-operator` `make test lint api-lint`
  PASS (0 lint, 0 api-lint); `control-operator` `make test test-race lint
  api-lint` PASS (controller coverage ~82.1%, 0 lint, 0 api-lint) covering
  backoff bounded-rate and `Scaling` stability (D3), unreachable-plane
  placement tolerance (D2), probe/debounce/zone table tests (D1), `QuorumLost`
  and survivor telemetry (D4), failure classification and same-plane successor
  completion at equal image (D5).
- **CP-A (kind, all 12 suites + FIPS):** **789 PASS / 0 FAIL**, `fips-check`
  5/5, zero residue (`dp1..dp4 Ready=True Available=True MEMBERS=0`) —
  `e2e-recovery` 34/0, `e2e-availability` 46/0, `e2e-create` 69/0,
  `e2e-admission` 25/0, `e2e-scale` 24/0, `e2e-readvertise` 26/0,
  `e2e-consumer` 33/0, `e2e-replace` 52/0, `e2e-update` 214/0, `e2e-destroy`
  16/0, `e2e-multi` 119/0, `e2e-pvc` 131/0. Live CP-A uncovered and fixed two
  control-operator bugs (`6bf7063` gating `QuorumLost` on `AppliedImage != ""`,
  `05b29d0` running `observeAndProbeHealth` inside `handleAwaitingScheduling`
  when a bootstrapped quorum loses a majority of planes).
- **CP-B (AWS EKS `eqo-usw2`, `us-west-2`, site control-model SOP runner):**
  `fleet.sh up --sanity` rc=0, `mco-verify-fleet` `SOP-DONE` rc=0,
  `mco-suite-run --mode merge-batch` **678 PASS / 1 FAIL** (15/16 suites green:
  `launch-one` 26/0, `verify` rc=0, `operate-one` 12/0, `stop-one` 22/0,
  `launch-three` 52/0, `operate-three` 14/0, `failover` 18/0, `stop-three`
  30/0, `move` 28/0, `multi` 46/0, `readvertise` 25/0, `samename` 17/0,
  `pool-deploy` rc=0, `pool` 51/0, `pool-restore` rc=0; `update` 191/1 with
  3,851/0 writer writes and zero-state trap verified clean). The sole failure
  (`[T1] the quorum stayed healthy through the report phase`) was verified from
  `T1_LOG` and operator logs as a cross-WAN sampling-order race in
  `t1_sampler_start` (not a product defect; fixed in both `update.sh` scripts
  at closeout).
- **Coverage boundary:** `e2e-availability` and `e2e-recovery` run on kind
  hostPath; live AWS PVC-backed `#24`/`#21` drills and live EKS `clusterZone`
  zone-impairment drills are tracked in #66 rather than in this merge batch.

## References

[ADR-0005](0005-learner-only-membership.md),
[ADR-0019](0019-scale-semantics-learner-growth-member-removal.md),
[ADR-0034](0034-declarative-lifecycle-no-operation-objects.md),
[ADR-0036](0036-etcdcluster-failure-domain-policy.md),
[ADR-0039](0039-control-owned-placement.md),
[ADR-0040](0040-version-handling-consolidated.md),
[ADR-0048](0048-load-aware-dataplane-and-zone-selection.md),
[ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md),
[ADR-0051](0051-agent-first-repository-architecture-and-tiered-verification.md);
`docs/runbooks/quorum-loss-recovery.md`; `harness/e2e/availability.sh`,
`harness/e2e/recovery.sh`.

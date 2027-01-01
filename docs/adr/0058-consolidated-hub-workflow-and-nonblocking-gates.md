# ADR-0058: Consolidated hub workflow and non-blocking gates

- **Status:** Accepted 2027-01-01 (witnessed by Tier 1 `make gates` + `-race`, all 15 Tier 2 kind suites including `perf-smoke` Wave 3 replace-class wave at 116 s / 8 concurrent, and certified Tier 3 AWS EKS `merge-batch` `CHAIN_RESULT: PASS 798 FAIL 0 rc=0`)
- **Date:** 2027-01-01
- **Work items:** #83, #55
- **Amends:** [ADR-0044](0044-in-place-step-machine-and-concurrent-reconciles.md)
  (extends the one-step-per-pass model to membership and replacement gates),
  [ADR-0052](0052-availability-probing-auto-replacement-and-quorum-loss-recovery.md)
  (separates health observation from failure-response dispatch), and
  [ADR-0056](0056-durable-drift-restart-intent-and-pinned-return-proof.md)
  (centralizes the drift-restart hold and defers disruption after a late release).
- **Related:** [ADR-0020](0020-adopt-openshift-api-conventions.md)
  (conditions in place of `status.phase`),
  [ADR-0034](0034-declarative-lifecycle-no-operation-objects.md)
  (declarative lifecycle without operation CRs), and
  [ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md)
  (local member convergence and durable `in-place-intent` across delete and create).

## Context

Membership, update, drift restart, failure response, restore and maintenance
share a quorum's disruption budget. Their reconcile branches used separate
checks for overlapping holds. Health probing also drove auto-replacement
and live successors, coupling fresh status to permission to disrupt. The
membership and replacement gates could occupy every reconcile worker while
learners caught up, successors became healthy or finalizers released data.

## Decision

### D1 — One hub workflow arbiter

In `control-operator/internal/controller/workflow.go`, `decideWorkflow`
is a pure function of `workflowFacts`. It selects a `workflowState`,
action, operation and requeue cadence. The reconciler collects facts at
each checkpoint and dispatches the selected operation. The state is
private to the controller and appears in debug logs. Conditions,
placements and durable records carry progress across passes.

Each `EtcdCluster` pass authorizes at most one disruptive workflow step.
A phase can fall through after a check with no disruption. A membership
change can fall through to observation with `membershipChanged` set,
which holds further disruptive phases. Each phase owns its own safety
proofs. Within membership, several Raft RPCs can form one step, and the
engine can process another membership change when the preceding gate
is already satisfied.

| Checkpoint | Highest applicable priority first |
|---|---|
| Every decision | Deletion and finalization → recovery pause → persisted maintenance action or recovery hold. The early maintenance gate can resume its own action. |
| Before placement resolution | Resume a pending `in-place-intent` after maintenance clears. Recovery checks the maintenance and drift holds again before a new predecessor delete. |
| In-place hook, after address reconciliation | Repair bootstrap lists. A pending drift record, including an unreadable one, bars the rollback watchdog. |
| Before membership | Give a pending drift restart its early resolution attempt. A still-pending drift or in-place intent holds membership. Otherwise the membership phase may run, subject to its own admission and evidence gates. |
| After health observation | Wait if no probe is available. On a bootstrapped quorum, incomplete evidence with an unmeasured roster, proven loss, or an unknown verdict each holds disruption. A pending drift record can get a late return proof if all Members are ready and the snapshot is healthy. An earlier membership hold or change and a pending in-place intent also hold this phase. |
| After health, degraded and clear of holds | Resume an in-flight successor first. Otherwise dispatch eligible auto-replacement on a bootstrapped quorum, or wait. |
| After health, ready and healthy | Wait for scheduling if required → finish a pending restore → check update → check drift → steady operations. Update and drift yield the pass when they act or ask to requeue. |

An early drift check can retry a recorded delete with fresh proof. A late
check can release the record on return proof only. The pass then requeues,
giving membership the next opportunity before any new disruption.

### D2 — Observe health before dispatch

`observeHealth` in `etcdcluster_controller.go` reads Members and probes
etcd to build a fresh status view and health snapshot.
`reconcilePostHealth` publishes the observation and dispatches
`reconcileAutoReplacement` or `driveInFlightSuccessor` only when the
arbiter selects it. While a drift restart holds disruption, the probe
still uses the recorded roster and available current and remembered
endpoints. The pass reports `QuorumLost`, endpoints and survivor raft
term, raft index and revision. If Members are ready but the snapshot is
unhealthy during the wait, the pass publishes `QuorumHealthy=False`.
Maintenance and pinned rollback proof holds that end the pass early
use `observeHeldQuorum` for read-only probes and status publication.
It refreshes per-member endpoint and survivor telemetry and can withdraw
an earlier healthy verdict when the evidence contradicts it.

### D3 — The member operator owns local convergence

`member-operator` converges its local resources and reports a stale pod
template through `PodTemplateStale`. The hub authorizes deletion of a
running pod for a roll, chooses membership and leadership changes, and
selects defragmentation targets. The member operator has no authority to
initiate those disruptions.

### D4 — Wait between passes for membership and replacement gates

| Gate | Work in a pass | Wait and deadline |
|---|---|---|
| `growMember` in `scale.go` | Adopt the scheduled shell's peer address, add a learner if needed, and project its bootstrap list. Read the roster and attempt promotion once when the learner has a name. If an add reply is ambiguous, re-list and match the learner by peer URL. If a promotion reply is ambiguous, re-list by Raft ID and accept an observed voter. | `learnerWait` records `Scaling=True/AwaitingLearner` (`waiting for learner <name>: ...`) and returns `errScaleWaiting`; `finishMembershipPhase` requeues after 5 s. The 180 s deadline starts when `Scaling=True/AwaitingLearner` is first recorded for that member and is preserved across retries even when the wait message updates. |
| `shrinkMember` in `scale.go` | Verify mutation evidence, transfer leadership if required, remove the member and clean the retired plane's projection when applicable. `quorumStabilized` checks that the roster lists, has no learners or unnamed members and has a leader. | If unsettled, persist `Scaling=True/AwaitingQuorumStabilization` (stamping a fresh transition time on entry from any earlier `Scaling` reason) and requeue after 5 s. `checkScaleStabilization` rechecks this checkpoint before the next membership change. The 180 s deadline is anchored to that transition time, and the checkpoint survives timeout and error backoff. |
| `gateMember` and `gateMemberOn` in `update.go` | Read the successor and observe the roster and quorum once. Verify the target image and ready pod, effective configuration, distinct endpoints, the voting ID and unchanged baseline IDs, a healthy quorum with a leader, and the measured etcd version where supplied. Tuned Members also prove the running configuration. `gateMemberOn` accepts an explicit target for a pinned step. | `errGateWaiting` carries the reason and 5 s requeue through `reportReplacementWait` as `Updating=True/Replacing` (`waiting for member <name>: ...`). The 180 s deadline starts when that member's wait prefix is first recorded on `Updating` (so hours-old settled members and post-flip successors do not fail on a first blip) and is preserved across unmet-reason changes. Expiry returns a health-gate error. |
| `awaitMemberGone` in `update.go` and `recoverInPlaceIntent` in `inplace_intent.go` | Persist `in-place-intent` and latch retention before the UID-preconditioned delete. A single Get tests whether the finalizer has released the old name. Recovery runs before placement resolution and recreates the same-name successor from the intent when the name is free, with the required retained-data proof for pinned rollback. | A terminating Member yields `errInPlaceDeleteWaiting` and a 1 s requeue. The 120 s deadline uses its deletion timestamp. The persisted intent keeps ordinary projection from taking over the name while the delete is outstanding. |
| `voterSafeClient` and `voterPassEndpoints` in `health.go` | Prefer endpoints of already-settled `status.placement.current` members when building `quorumClient`. On any multi-endpoint client (`len(endpoints) > 1`), if a voter-only Cluster RPC fails with `ErrGRPCNotSupportedForLearner`, probe `Status` in parallel (bounded per-probe timeout), remove only endpoints positively reporting `IsLearner=true` while keeping unreachable voters, re-pin with `SetEndpoints`, and retry once. Single-endpoint pinned probes (ADR-0056) never fall back. | Eliminates cross-pass `rpc not supported for learner` stalls during scale-up and cross-plane gap evacuation when a newly joined learner runs before promotion. |

## Rejected options

- **Member-autonomous disruption.** A plane sees its own resources.
  Coordinating votes, leadership and disruptive work requires the hub's
  current quorum-wide evidence.
- **Public `status.phase`.** Holds, progress and health overlap. Existing
  conditions and placement describe those observations independently.
- **Operation CRs.** They duplicate lifecycle state already held by the
  declaration, Member projections and the hub's durable records.
- **External workflow engine.** It adds a second owner for scheduling and
  recovery. The kube workqueue and observed Kubernetes and Raft objects
  already supply those inputs.

## Consequences

- One precedence table makes overlapping holds testable. Health and
  recovery telemetry stay available while disruptive work is held.
- Waiting releases a worker and costs another reconcile and fresh reads.
  Deadlines survive restart and can expire during controller downtime.
  Individual RPCs and the short in-place peer-port wait still occupy a
  worker for their bounded duration.
- The EKS/PVC stalled drift-restart and recovery boundary remains
  unwitnessed live (#66).

## Verification

Control-operator Tier 1 unit, envtest and race checks passed for #83 and
#55 (`0fb37ad`, `5bb311a`, `93faa4f`, `03b164b`, `823eae9`, `aa46247`;
84.8% statement coverage in `internal/controller`). The tests in
`workflow_test.go` cover precedence, and `TestObserveHealthOnlyReads`
checks observation without disruptive dispatch. `nonblocking_gates_test.go`
covers retry, wait-entry deadline anchoring on aged Members, timeouts and
resumption, including lost add and promote replies and learner-to-stabilization
clock resets. `health_test.go` covers parallel learner-endpoint filtering,
unreachable-voter preservation, and strict single-endpoint pinned probes.

`TestConcurrencyLearnerGates` and `TestConcurrencyReplacementGates` use a
real controller-runtime queue with eight workers and fake plane clients and
Raft probes. Eight learner promotions or eight replacement gates enter
concurrently, a ninth healthy quorum is queued, and all eight return a
requeue after one observation. The ninth healthy quorum reaches
`QuorumHealthy=True` within the test's ten-second context, before any retry
is due.

Live witnesses (2027-01-01, superproject `abe2a87`, control `aa46247`,
member `89ddf0b`):

- **Tier 1:** `make gates` passed (`rc=0`, 640 s); `make -C control-operator test-race` passed; `mco-local-gates` SOP exited `SOP-DONE`.
- **Tier 2 (kind, all 15 suites):** `e2e-create`, `e2e-admission`, `e2e-scale`, `e2e-readvertise`, `e2e-consumer`, `e2e-replace`, `e2e-update` (204 PASS, including Act S1 gap evacuation), `e2e-destroy`, `e2e-availability`, `e2e-recovery`, `e2e-backup`, `e2e-multi` (including Act 6 `act_shared_name`), `e2e-pvc`, `e2e-tuning` (209 PASS, 1508 s), and `perf-smoke` (681 s; Wave 1 in-place 134 s, Wave 2 in-place 126 s, Wave 3 V0→V1 replace-class 116 s wall / p50 110 s / max 116 s / peak concurrent `Updating=True/Replacing` 8, every placement member name and sampled etcd member ID changed, 0 operator restarts); `scripts/watchdog.sh --report` reported zero interventions.
- **Tier 3 (AWS EKS, `merge-batch`):** certified `CHAIN_RESULT: PASS 798 FAIL 0 rc=0` (`stopped_at=-`, 18/18 steps including `move` 35/0 with Act B return evacuation, `multi` 46/0, `pool` 51/0, `update` 183/0, and zero-state verification).

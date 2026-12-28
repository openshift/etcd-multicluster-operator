# ADR-0056: Durable drift-restart intent and pinned return proof

- **Status:** Proposed (#68; the serial roll passed kind on `95dee0d`.
  The live EKS/PVC stalled-restart and recovery proof is tracked in #66.)
- **Date:** 2026-12-28
- **Work items:** #68 (serial roll), #66 (stalled-restart recovery and conditions)
- **Amends:**
  [ADR-0042](0042-measured-etcd-versions.md) M9 (a drift-restarted member
  is waited for by a persisted record and a proven return),
  [ADR-0052](0052-availability-probing-auto-replacement-and-quorum-loss-recovery.md)
  D4/D5 (while a restart is pending the floor judges the recorded roster
  and can read `Unknown`; the record is a safety-gate hold),
  [ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md) H3
  (a second durable intent, with different write and decode rules)
- **Related:** [ADR-0005](0005-learner-only-membership.md) (recovery stays
  human), [ADR-0034](0034-declarative-lifecycle-no-operation-objects.md)
  (controller metadata, not an operation object),
  [ADR-0045](0045-five-member-quorums-out-of-scope.md) (quorums are 1 or 3)

## Context

The drift roll (ADR-0042 M9) restarts one stale member per pass by
deleting its pod. Before #68 the wait between restarts was an in-memory
map that cleared when the Member's `PodTemplateStale` turned False. The
member operator clears that condition when it renders the new template,
before the replacement pod runs. On EKS Auto Mode, where pod start lags
render by seconds, the next restart landed while the previous replacement
was still starting. Two of three members were down at once (#68). Kind
hid it because pod start there is sub-second. The in-memory wait was also
lost on a controller restart.

## Decision

Symbols are in `control-operator/internal/controller/`.

### D1 — Commit the restart durably before the delete

- The restart is recorded on the `EtcdCluster` as the annotation
  `etcd-multicluster.managed.openshift.io/drift-restart`:
  `{dataPlane, namespace, member, memberUID, podName, podUID, clusterID, raftID, voters}`.
  `voters` is the measured voting roster, with bounded size and URLs
  reduced to `https://host`.
- It is committed only when a fresh membership read names a nonzero
  cluster and the target as a started voter, and a majority of the other
  voters answers on their own endpoints, under that cluster, with a known
  leader. The one exception is a single-voter quorum, whose restart is the
  outage its size accepts.
- It is written by compare-and-swap (`swapDriftIntent`): an `Update`
  preconditioned on `resourceVersion` and the `EtcdCluster` UID. The swap
  never overwrites or clears a different record, and never writes over
  one it cannot decode.
- `driftDisruptionPreflight` re-reads the Member, the pod, the cluster and
  seat, the surviving majority and the leadership immediately before the
  delete. The delete carries the pod-UID precondition. A Conflict or
  NotFound result never counts as success.
- **Adoption** (`observeDriftRestart`): a chosen member whose pod is
  already gone or terminating, with no record, is recorded without a
  delete. Its membership read is best-effort, so an adopted record can
  carry zero IDs and no roster.
- **Retry:** if the recorded Pod UID is still present and not terminating,
  Kubernetes has not shown that deletion took effect. An earlier request
  can still land. The controller keeps the record and repeats the full
  preflight before issuing a UID-preconditioned retry.

### D2 — Release only on a pinned, identity-bound return proof

`resolveDriftRestart` releases the record (CAS remove) only when:
- the Member carries the recorded UID and reports no other pod;
- the pod under the recorded name has a different UID, is controlled by
  that Member, is not terminating, and is `Running` and `Ready`;
- a client pinned to that member's own endpoint (`pinnedProbeFor`,
  `memberServingAs`) shows a linearizable listing under the recorded
  cluster, the member as a started voter with the recorded raft ID
  advertising the dialed endpoint, and a local status that names the
  member and a known leader.

When the record carries zero IDs (adopted), the identity comparison is
skipped and only the pinned answers' mutual consistency is checked.
Nothing is ever deleted on such a record.

None of these counts as a return: the Member's `Ready` or
`PodTemplateStale`, `QuorumHealthy`, a changed owner, a removed desired
placement, elapsed time, or an answer another voter could have served.

### D3 — The standing record gates every disruptive phase

While the annotation is present, readable or not (`driftRestartPending`),
none of the following runs:
- a second drift restart;
- the membership phase, neither shrinking nor growing;
- a version roll, the in-place watchdog and its rollback, and
  `replaceMemberForPatch`;
- the in-place predecessor delete;
- automatic replacement (`autoReplacementHeld`), including replacement of
  the recorded member itself;
- driving an in-flight successor.

A record that cannot be decoded holds with `DriftRolling=True/DriftIntentInvalid`.
It is never discarded. This is the reverse of ADR-0050 H3's
`in-place-intent`, because discarding a drift record would authorize a
second disruption beside an unproven one.

### D4 — Holds do not end the pass

The record is resolved after the recovery-pause gate, so a paused quorum
does nothing with it, and before any disruptive phase. A hold does not
end the pass: projection, observation and the health probe still run.
- An unreadable Dataplane client, Member or pod, including the
  preflight's re-reads, holds with `DriftRolling=True/DriftTargetUnobservable`.
- A Member that is gone or has a new UID holds with a `DriftTargetGone`
  Warning.
- A pod the Member does not control holds with a `DriftPodNotOwned`
  Warning.
- Only a failed write ends the pass with an error: the CAS, or a retried
  delete whose outcome is unknown.

When members are not all ready and the floor reads no loss, the health
phase writes a generic `DriftRolling` wait message, which can replace a
more specific hold message. `DriftTargetUnobservable` is kept.

### D5 — Quorum verdicts while a restart is pending

The floor judges a baseline built from the record (`pendingDriftBaseline`),
not the desired member count. An answer counts only when it names the
recorded cluster and a roster voter. A linearizable listing from that
cluster replaces the count. Members remembered in `status.knownMembers`
are optional evidence: their silence proves nothing.

| Situation | `QuorumLost` | `AutoReplacement` |
|---|---|---|
| Fewer than a majority of attributable answers with a leader | `True/QuorumLost` | `False/PausedQuorumLost` |
| Unmeasured record (adopted with no listing, older format, or undecodable) and no listing from the expected cluster | `Unknown/QuorumEvidenceIncomplete` | `False/QuorumEvidenceIncomplete` |
| A serving majority with a leader | `False/QuorumIntact` | unchanged, or a floor verdict withdrawn to `False/Idle`; no reason names the hold |
| Effective mode `Disabled` | as above | `False/Disabled`, before any floor verdict |

`Unknown` is neither loss nor health.

`QuorumHealthy` is not refreshed while the roll waits on a not-ready
member and the floor reads no loss. A `True` from before the restart can
stand, stale, for the whole wait. It never shows availability or return
during that window.

### D6 — No automatic release without the proof

The operator never releases a record on a timeout, on the recorded pod
being absent or present, on `DriftTargetGone`, on a target that stays
unobservable, or on a record it cannot decode. Each of those holds D3
until a human acts. Operator messages saying a human must clear the
record point to the runbook's escalation. They do not authorize removal.

The release emits no event of its own. The annotation disappearing does
not, by itself, show a proven return, because it can also be removed by
hand.

## Rejected options

- **Gate on `PodTemplateStale` or the Member's `Ready`.** Both can still
  describe the deleted pod. This was the #68 defect.
- **Gate on `QuorumHealthy`.** It is not refreshed during the wait (D5).
- **Keep the wait in memory.** It is lost on a restart, and a lost delete
  response leaves no trace.
- **Persist in `status`.** Every pass rewrites status wholesale (the
  ADR-0050 reasoning).
- **Unconditional merge patch, as `in-place-intent` uses.** It can
  overwrite another restart's record.
- **Discard an unreadable record.** That authorizes a leapfrog.
- **Prove return through the fleet-wide client.** Any voter can serve its
  listing.
- **Release on timeout, or on the pod UID seen gone or present.** A delete
  sent before a controller crash may still land. The UID precondition only
  limits what it can hit.

## Consequences

**Better:**
- For restarts this controller issues, one member down at a time holds
  across controller restarts and lost delete responses, rather than by
  timing. The window between the last peer check and the delete remains,
  and the UID precondition bounds it.
- An unreadable target plane no longer freezes health reporting. A
  measured majority loss still reaches `QuorumLost=True`.
- There is no API field, CRD, RBAC or IAM change. The record uses the
  existing `etcdclusters` `update` permission, and the delete uses the
  existing plane `pods` `delete` grant.

**Operator boundary:**

These three states are handled independently. Read them from `QuorumLost`
together with the record (runbook Step 0a).
- **`QuorumIntact` with a record that does not clear** (I1 or C1 below):
  the quorum serves. This is not quorum loss, and disaster recovery must
  not start, even at two of three. Alert and escalate. No documented
  procedure clears a record whose member is still a voter.
- **`QuorumLost=True`:** the recovery runbook applies, with the record
  checks in its Step 4.
- **`Unknown`:** neither loss nor health is established. STOP and
  escalate (L2).

**Limitations.** Keep the hold when the target cannot be proven to be
serving. #66 owns the EKS/PVC drill for that hold, including health
condition freshness, missing voter evidence and recovery to three voters.
- **I1: held before the delete.** The record is committed before the
  final preflight. If the controller crashes after the commit, or the
  preflight fails (a peer lost, leadership unknown), the original pod
  may still exist with the recorded UID; that alone does not prove it is serving. The retry waits until a
  majority without the target can be proven. Meanwhile a failed *other*
  peer is not auto-replaced, so one failure can become an indefinite
  two-of-three state. Releasing is unsafe because an earlier process's
  delete may still land on that UID. Signature: the recorded pod still
  carries `podUID`.
- **C1: deleted, never returns.** This is the normal path after the
  delete. The replacement never becomes Ready or provable, for example
  because the node was lost, a zone-pinned claim can't schedule, or the
  image pull fails. The record holds indefinitely, and auto-replacement
  (even of the recorded member) and re-growth stay held. While the rest
  serves, `QuorumLost` reads `False/QuorumIntact`. Signature: the recorded
  pod is NotFound or carries another UID, and no proof completes.
- **L2: an unmeasured record hides a majority loss.** This includes an
  adopted single-voter record with no listing. A real loss reads `Unknown`
  for as long as no listing from the expected cluster answers, and that
  can be permanent. The runbook's entry condition is then never met, and
  no documented recovery path exists for this state.
- **L3: `--force-new-cluster` recovery.** The pause gate runs first, so
  the record does nothing during recovery.
  - *A lost member:* after recovery it is not a voter of the recovered
    membership, so the D2 proof cannot succeed. The record holds and
    blocks re-growth, so the runbook keeps the quorum paused and escalates.
  - *The survivor:* the proof compares the recorded cluster and raft IDs.
    This repository has not verified whether `--force-new-cluster`
    preserves them. If either changed, the record would hold. A changed
    cluster ID would leave no answer attributable, so `QuorumLost` could
    keep reading `True` after a successful recovery.
- **L4:** `QuorumHealthy` can read a stale `True` during the wait (D5).
  The broader audit suggested in #68 is outside this ADR.
- **Single-voter quorums:** the restart is the quorum's own outage. A
  measured one-voter record reads `QuorumLost=True` while the voter is
  down. An adopted one with no listing reads `Unknown` (L2).
- **Memory:** the still-stale backoff is in memory. A controller restart
  costs at most one extra restart per stale member.

## Verification

- Envtest specs in `drift_test.go`, `drift_plane_outage_test.go` and
  `drift_evidence_test.go` (control `95dee0d`) target the decisions
  above. The control suite and race checks passed on that commit.
- No spec covers: `DriftTargetGone`, an unresolvable Dataplane, or
  `DriftIntentInvalid` through `Reconcile`; an adopted single-voter
  `Unknown`; the negative identity proofs; I1 with a peer that never
  returns; C1; concurrent CAS writers; recovery with a standing record.
- `make gates` passed. All 11 selected kind suites passed (660 assertions,
  no failures; L0, W1 and W2 witnessed). T1 observed at most one voter
  down and zero writer failures across three restarts. The ordinary
  `e2e-recovery` drill does not exercise recovery with a standing record.
- Unwitnessed: the #68 EKS timing scenario on this build; whether
  `--force-new-cluster` preserves cluster and member IDs.

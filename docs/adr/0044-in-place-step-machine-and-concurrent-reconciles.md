# ADR-0044: In-place roll as a stateless step machine — one member acted on per reconcile pass, concurrent reconciles

- **Status:** Proposed
- **Date:** 2026-11-18
- **Work items:** #43 (one member per pass), #50 (bootstrap-list recovery,
  folded in), #47 (kind PVC in-place proof, folded in)
- **Supersedes in part:** [ADR-0040](0040-version-handling-consolidated.md)
  — V6's loop that rolls every member inside one pass and gates each member
  with a blocking wait before the next, and V7's in-pass gate. V6's
  successor-of-the-same-identity on retained data, leader last, and V7's
  rollback to `status.appliedImage`, `Updating=False/HealthGateFailed`, the
  returned error and the controller-runtime backoff stand unchanged.

## Context

Rolling a patch-class move used to hold one reconcile worker for minutes per
quorum.

- **One pass rolled everything.** `rollInPlaceOn` deleted and recreated every
  member in one pass, blocking up to 120 s for each delete, 180 s for the
  port and 180 s for the gate, plus the rollback — and the controller had one
  worker (`SetupWithManager` set no `MaxConcurrentReconciles`). A fleet of
  quorums rolled one quorum at a time.
- **The pass order matters.** Endpoint tier → placement → PKI →
  `reconcileAddresses` (re-advertise and peer-URL lag repair) → membership →
  projection (which may return `AwaitingScheduling`) → `observeMembers` →
  the `MembersStarting` early return → health (the `Unhealthy` early return) →
  update → drift.
- **A step machine, taken naively, cannot roll back a stalled member.** The
  update phase runs only after the `MembersStarting` and `Unhealthy` early
  returns, so a successor that never becomes ready would park the quorum
  forever unless something earlier in the pass can see it.
- **The creating pass and the refreshing pass are now different passes** (#50).
  A joined member's pod waits for its bootstrap flags until `InitialCluster`
  is non-empty, and the pass that creates a successor is separated from the
  pass that would refresh its list by the `MembersStarting` gate.
- **Plane clients were throttled by default** (client-go QPS 5, burst 10 on
  both plane `rest.Config` builders), which a concurrent fleet would hit
  first.

## Decision

**D1 — One member is acted on per pass, behind the cluster-wide gates.** The
update phase is reached only when every member is `MembersReady` and the
quorum is `QuorumHealthy`, so a new in-place step can start only in such a
pass. Before this change a roll moved on after a per-member gate inside one
pass; now the cluster-wide gates also stand between every two steps.

**D2 — `rollInPlaceStep` is stateless.** Walking the settled placements leader
last: a member already at the target image has its bootstrap list refreshed
(idempotent) and is gated with **one observation**; if the gate holds the walk
continues, if it fails past its deadline the step is rolled back, otherwise
the pass requeues. The first member not at the target is the pass's one
action: replace it, wait a bounded 30 s for its Service NodePorts (they are
assigned synchronously), refresh its bootstrap list, and requeue. When every
member is at target and gated in one pass, the caller records the applied
state. The condition reason stays `InPlaceRolling`; `MemberUpdating` and
`MemberReplacedInPlace` are unchanged, and `MemberUpdated` is emitted once per
member, when the pass after a step finds that member's gate satisfied.

**D3 — The replacement stays inside one pass.** The step's delete → await-gone
→ create-successor (carrying the `replaced-from` annotation) is never split
across passes. If a pass ended between the delete and the create, the next
pass's projection would recreate the Member as a plain shell without
`replaced-from`, and the join-wipe would treat the retained WAL as stale and
delete it. "One member per pass" means one member acted on per pass, never
half a replacement per pass.

**D4 — The gate deadline is a pure function of observed objects.** A member
is past its deadline when it carries `replaced-from`, runs the spec image,
`spec.image` differs from `status.appliedImage`, and `now` is later than its
`creationTimestamp` plus the 180 s gate timeout. It survives an operator
restart. A rollback replaces the member back to `status.appliedImage`, records
`MemberRolledBack`, sets `Updating=False/HealthGateFailed` and returns an
error, so controller-runtime backs the quorum off (ADR-0040 V7).

**D5 — A pre-gate hook runs right after `reconcileAddresses`, before
membership, projection and `MembersStarting`.** It does two things. *Recovery
(#50):* every settled placement whose Member exists, is a voter in raft and
has an empty `spec.initialCluster` gets its bootstrap list refreshed — the
general repair #50 asks for, not limited to in-place successors. *Watchdog:*
any member past its deadline whose gate is not satisfied is rolled back; this
is what makes a successor that never turns ready recoverable despite the
`MembersStarting` early return. A quorum with no reachable client is skipped
silently, as `reconcileAddresses` does.

**D6 — Peer-port re-adoption belongs to lag repair.** The roll no longer
re-adopts a successor's peer port: the next pass's lag repair runs before
membership and projection, with fresh ports (placement records carry each
Member's live status ports every pass). For three voters the survivors commit
the `MemberUpdate`; a single voter repairs once it answers (ADR-0040 V6).
`readoptSuccessorPort`, `refreshProbeEndpoints` and the post-roll refresh are
deleted; `liveMemberEndpoints`, which the drift roll also used, is replaced
by the pure `placementEndpoints(placements)` (non-retiring, adopted, client
port published) for the drift roll and `rollReplace`.

**D7 — Reconciles are concurrent and the planes' clients are not throttled by
default.** `--max-concurrent-reconciles` (default 8) becomes the
controller's `MaxConcurrentReconciles`; controller-runtime never reconciles
the same key twice at once. The cross-quorum shared state is
each guarded: the plane client cache, the measurement cache and the drift
tracker by their mutexes, the pool cache and the ELB pool lock of ADR-0043
(which replaces the provider mutex), and the thread-safe event recorder.
`--dataplane-qps` (50) and `--dataplane-burst` (100) apply to both plane
`rest.Config` builders (STS and kubeconfig).

**D8 — The harness runs the control operator without limits.** Both harness
deploys give the operator requests of `cpu: 250m, memory: 256Mi` and no
limits, so the density run reads its real consumption; members already run
without limits (requests 100m / 256Mi). The product default
(`config/manager/manager.yaml`) is unchanged.

**D9 — A conflicted status write merges three-way; it never rolls back another
pass's write.** With one member per pass, the roll's progress lives in
`Updating` *between* passes, so a status write that rolls it back hides the roll
and releases `notEvacuable`'s hold on Dataplane evacuation. A pass that reads a
stale informer copy and loses a conflict retries against the status it last saw
on the server: the fields and condition types it changed take its value, every
other field keeps the server's. Every `EtcdCluster` status write goes through
this one path (`persistStatus`). Found by the AWS regression (act A2's
in-flight witness read 36 samples of `False/Completed` over a three-member roll)
and fixed in control-operator `cf9c8ce`.

## Alternatives considered

- **Keep the blocking loop and raise the worker count.** Every in-flight roll
  would hold a worker for minutes, so concurrency would only move the queue.
- **Persist the step in status.** The step is derivable from the objects
  (`replaced-from`, the image fields, `creationTimestamp`), and a status field
  is one more thing an operator restart can leave inconsistent.

## Consequences

- A fleet of quorums rolls concurrently, one member per quorum per pass, and a
  stalled successor is rolled back without waiting for a gate that no longer
  blocks a worker.
- The roll takes more passes per quorum, so its wall time per quorum is no
  longer one pass's blocking waits; update-suite time budgets may shift.
- Limitations: the 180 s blocking gates in `growMember`, `shrinkMember` and the
  replace engine still hold a worker (#55). An operator restart
  between an in-place delete and the successor's create recreates a plain shell
  and the join-wipe deletes the retained WAL; this window already existed and
  D3 does not widen it (#56).
- The kind PVC suite gains an in-place act proving claim retention and
  adoption, ahead of the AWS gp3 run (#47).

## Results

Not yet measured. The AWS regression's update suite and the throughput run
(waves of 10, 25, 50 and 110 quorums, plus the K=25 comparison of eight
workers against one) have not run for this ADR; this section is completed,
and the status moved to Accepted, with their results.

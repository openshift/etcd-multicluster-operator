# ADR-0017: MVP membership and update model — static bootstrap, restart-in-place updates

- **Status:** Accepted — its restart-in-place update model is superseded by
  [ADR-0040](0040-version-handling-consolidated.md) (#42; first by
  [ADR-0038](0038-version-handling-and-update-mechanics.md)); the static
  bootstrap stands
- **Date:** 2026-11-07
- **Amended by:** [ADR-0042](0042-measured-etcd-versions.md) (#44/#48, 2026-11-15):
  restart-on-drift is replaced — init-container churn is excluded from
  `podTemplateHash` and restarts nothing, and process-shaping drift is
  reported (`PodTemplateStale`) and resolved by control's coordinated
  drift roll (one member at a time, leader last, health-gated); a drifted
  or tampered pod serves until that pass, which is accepted behavior

## Context

ADR-0005 mandates learner-based membership mutations for the target system.
The MVP needs only: form a 3-member quorum, then perform a controlled version
update without losing availability. etcd ignores `--initial-*` flags when a
data dir already exists, so a static initial-cluster configuration is
restart-safe; and a 3-member quorum tolerates one member down, so a
one-at-a-time restart cannot lose quorum.

## Decision

Bootstrap is static: the control operator computes the full initial cluster
list (one member per data plane, node-IP peer URLs on port 12380) and
projects it identically to all `QuorumMember`s; all members start with
`--initial-cluster-state=new`. Controlled updates are restart-in-place: the
control operator patches one member's image at a time — leader last — and
gates each step on quorum health (all endpoints healthy with the client
certificate, member list unchanged, restarted member reporting the target
version) before proceeding. Membership is never mutated by updates. At the
time of this decision, learner joins and member replacement (ADR-0005) were
not implemented; both have since landed on the same reconcile skeleton
(ADR-0019, ADR-0021).

## Consequences

+ The simplest correct update story: availability is preserved by quorum
  math, and the health gate stops the roll on the first anomaly.
+ No unsafe member operations are reachable — ADR-0005's spirit holds.
− No horizontal scale or member replacement in the MVP.
− Mixed-version windows (etcd 3.5→3.6) must respect etcd's upgrade
  compatibility rules (all 3.5 members ≥ 3.5.32 before starting); the gate
  enforces "healthy before and between steps".

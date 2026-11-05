# ADR-0006: Reuse etcd-druid operand patterns

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

gardener/etcd-druid is the most mature living etcd operator: per-member
two-container pods (etcd-wrapper for lifecycle/validation +
etcd-backup-restore sidecar), scheduled defragmentation, snapshot-to-object
-store (full + delta), restoration, member control operations, declarative
scale-out. It is strictly single-cluster — no cross-cluster topology,
which is our addition — but the member-level operational surface is the
same problem.

## Decision

Model our operand on etcd-druid's patterns rather than reinventing member
lifecycle: wrapper + backup-restore sidecar per member pod, scheduled
defrag, snapshots to object stores, member control operations, learner
joins. Where the fit is close, contribute upstream instead of forking.

## Consequences

+ Years of hardened operational behavior (defrag timing, snapshot
  integrity, restore paths) inherited rather than rediscovered.
+ Upstream contribution path keeps us compatible with Gardener's ecosystem.
− Some drift is unavoidable (our member pods are single members of a
  cross-cluster quorum, not a whole etcd cluster per CR); the interface
  between druid-shaped sidecars and our projected state needs a design
  pass.

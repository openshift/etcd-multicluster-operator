# ADR-0005: Learner-only membership mutations; no automated quorum-loss recovery

- **Status:** Accepted; implemented by [ADR-0019](0019-scale-semantics-learner-growth-member-removal.md) (learner joins, scale) and [ADR-0021](0021-member-replacement-data-plane-swap.md) (member replacement). One deviation: replacing a *dead* member is remove-first (ADR-0021) — etcd refuses additions while a voter is down, and a down member can no longer be joined ahead of.
- **Date:** 2026-11-05

## Context

etcd supports learner members (non-voting, catch-up-then-promote) for safe
membership changes. It has no witness/arbiter role (open proposal
etcd-io/etcd#20696, unimplemented) — every voter stores the full dataset.
Quorum loss across clusters is a full service outage, and
`--force-new-cluster` recovery is documented-dangerous: it discards a
member's data and can split-brain if misused.

## Decision

All membership mutations (join, replace, scale) go through learner joins:
a replacement joins as a learner, catches up, is verified, and only then
replaces the old member — never the reverse order. The operator detects
quorum loss but NEVER auto-recovers. `--force-new-cluster` is a gated,
runbooked, human-invoked operation; the service exposes the decision, not
the button.

## Consequences

+ The unsafe subset of etcd member operations is simply not reachable by
  automation.
+ Replacement ordering guarantees no quorum-integrity window during
  member swaps.
− Quorum loss requires human intervention with a runbook — slower MTTR
  than automation, accepted deliberately (data safety over availability
  theater).
− Runbooks and recovery drills are release-blocking deliverables, not
  follow-ups.

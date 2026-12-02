# ADR-0009: Fleet model — many quorums per member fleet, multiple controlling hubs

- **Status:** Accepted
- **Date:** 2026-11-05
- **Amended:** 2026-11-09 (#7) — members run on ordinary workers; see the note at the end
- **Amended:** 2026-12-01 (#54, [ADR-0049](0049-fleet-scoped-quorum-identity.md)) — the
  projection-isolation claim below now holds by construction: a quorum's per-quorum
  namespace, target group and listener tag derive from its fleet identity
  (management cluster, namespace, name), so two hubs holding same-named EtcdClusters
  own disjoint projections

## Context

Member/data clusters form a shared fleet: each hosts members of many
quorums, and quorums may be owned by different control-plane clusters
(hubs). Two hubs placing independently into the same member cluster can
overbook nodes and failure domains, and etcd members are fsync-latency
sensitive, so member density per node is a correctness concern, not a
tuning preference.

## Decision

- Keep the placement invariant: every quorum spreads its members across
  distinct member clusters/failure domains. A member-cluster outage costs
  each affected quorum exactly one member — never quorum loss —
  regardless of how many quorums the fleet carries.
- Partition member-cluster capacity explicitly per controlling hub
  (node counts, failure-domain slots, members-per-node limits on the
  `MemberCluster` CR). Hubs place only within their slice. No cross-hub
  scheduler; re-partitioning is administrative.
- Quorum members run on a dedicated machinepool/node class with an
  enforced members-per-node limit (1–2).
- `QuorumMember` resources are namespaced per quorum on the member
  cluster; each hub projects only its own quorums. PKI stays per-quorum
  (ADR-0003), so no cross-hub trust ever arises.
- The member agent's multi-hub shape (one agent multiplexing hub
  connections vs. one agent per hub) is deliberately left open; the
  registration/identity model holds either way.

## Consequences

+ No distributed coordination between hubs; each hub's reconcile loop
  stays self-contained.
+ Failure math composes at fleet scale: one member-cluster outage
  degrades many quorums by one member each and kills none.
+ Cross-hub compromise is structurally impossible (no shared PKI, no
  shared projection).
− Capacity partitioning is coarse; utilization gaps between hubs are
  accepted in v1.
− Enforcing member density and node class requires admission-level
  checks on the member cluster, not just desired-state templates.
− The agent multiplexing question must be resolved before multi-hub
  fleets ship.

## Amendment (2026-11-09, #7): ordinary workers

The control operator no longer assumes members run on a control-plane
node, and the member pod no longer tolerates the control-plane taint. A
member's node is any Ready, schedulable node of its data plane; the
placement is sticky — the member keeps its node while that node stays
Ready, because the node IP is the member's peer identity (ADR-0016). The
dedicated node class above remains how a data plane keeps members apart
from other workloads (on the AWS fleet: the `eqo-member` NodePool); it is
now a data-plane concern rather than a control-plane-node convention.

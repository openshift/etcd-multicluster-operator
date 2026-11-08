# ADR-0019: Scale semantics — 1↔3 via learner joins and member removal

- **Status:** Accepted
- **Date:** 2026-11-07

## Context

ADR-0017 froze membership at exactly three members: the initial cluster
was computed once and etcd never added or removed members. Single-member
quorums are useful (small deployments, seeding), and they need a path to
grow to three — and back. etcd supports membership change only through
its reconfiguration API, and the safe subset (ADR-0005) is learner
joins: add as learner, catch up, promote. Removal must spare the leader
(etcd refuses leader removal). This ADR implements ADR-0005's ordering
for the scaling case and supersedes ADR-0017's fixed size.

## Decision

**Sizes:** `spec.members ∈ {1, 3}` (CRD enum + webhook); one member per
data plane, always. **Transitions** (webhook-enforced): same size keeps
the data plane set unchanged (member replacement is a future flow);
growing must be a superset of the old set (the founding member keeps its
identity and data); shrinking must be a subset (the survivor is chosen
by spec).

**Growth (1→3), one member at a time:** register the learner
(`MemberAddAsLearner`) *before* projecting the joining member's pod —
etcd refuses to boot an unregistered joiner; project the
`QuorumMember` with `initialClusterState=existing` and the current
voters plus itself (the configuration `etcdctl member add` prints);
promote with bounded retries — etcd enforces the learner catch-up
requirement server-side. Interrupted growth is resumable: the
reconciler classifies live membership by name (or peer URL for unstarted
members) and adopts an existing learner instead of re-adding.

**Shrink (3→1), one member at a time:** if the member to remove is the
leader, `MoveLeader` to a survivor first; `MemberRemove`; delete that
data plane's per-quorum namespace (cascading the QuorumMember, pod, and
copied Secrets); gate on the remaining quorum being healthy with a
leader. Availability holds throughout (2/3, then 1/1 both have quorum).
Because a shrunk-away data plane leaves `spec` immediately, the quorum
records `status.knownDataPlanes` (every plane it has ever used) so both
member removal and the finalizer can resolve the plane's kubeconfig
reference after it disappears from spec.

**Operational constraint:** every etcd RPC runs under a 5s per-call
timeout, and health probes use freshly computed placement endpoints —
membership changes leave endpoints dead mid-flight, and clientv3 calls
carry no deadline of their own; an unbounded call wedges the reconcile
worker (observed once during bring-up). Membership mutations are
generation-guarded: before changing membership, the reconciler re-reads
the quorum through the manager's uncached API reader and aborts if the
live generation no longer matches its snapshot — a reconcile holding a
pre-flip spec must never re-add members that a newer spec just removed,
and the informer cache can lag a just-applied patch by seconds.

**Member attribution and stale data:** the quorum records
`status.knownMembers` (member name, data plane, peer URL) so removal —
including unstarted learners, which etcd lists namelessly — attributes
members to their data planes for projection cleanup; mid-growth
flip-backs would otherwise orphan a crashlooping pod and namespace on
the abandoned plane. Before a member joins, a short-lived root busybox
pod on its node (hostPath mount of the data parent) wipes any stale
member data: data left by a removed membership makes a rejoining etcd
resume a dead member ID and never start, since etcd ignores the
--initial-* flags whenever a data dir exists. A started learner that is
already catching up is never wiped. The cleaner requires `pods`
create/delete on the data-plane service account and executes with
hostPath access. It is not hardened for production: dedicated node class,
scoped hostPath, or agent-side cleanup (ADR-0001) (work items #4, #18).

### Testing (design attribute)

Webhook matrix (Ginkgo unit + envtest API roundtrips): sizes 1/3
admitted, 2/5 and count mismatches rejected, superset/subset transition
rules, same-size swap rejected. Harness e2e (`harness/e2e/scale.sh`):
fresh single-member quorum → grow to 3 voters (no learners) → shrink to
the survivor → flip back to 1 mid-growth (no orphaned projections) →
rejoin the removed planes (stale data auto-cleaned) — all under a
continuous writer, asserting durability of the counter and bounded
write failures throughout.

## Consequences

+ Single-member quorums grow to three without downtime or data loss;
  shrinks preserve the survivor's data and quorum availability.
+ Mid-operation spec flip-backs converge to the latest applied spec
  through the same gated operations, with no orphaned projections and
  working rejoins.
+ One membership engine covers growth and orphan cleanup; the learner flow
  is the seam ADR-0005's member replacement reuses (ADR-0021).
− Same-size member replacement is not admitted at this size grammar (added
  by ADR-0021); five-member quorums are not supported (work item #23).
− The data-plane service account can create root pods with hostPath
  access (the cleaner); production deployments must scope this before
  trusting the data planes' kubeconfig distribution.

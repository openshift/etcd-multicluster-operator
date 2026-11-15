# ADR-0021: Member replacement — one-for-one data plane swap

- **Status:** Accepted — its one-for-one `spec.dataplanes` swap is superseded
  by [ADR-0039](0039-control-owned-placement.md) (#42); the add-then-remove
  membership engine it drives stands
- **Date:** 2026-11-08

## Context

ADR-0005 names member replacement as part of the learner mandate: "a
replacement joins as a learner, catches up, is verified, and only then
replaces the old member — never the reverse order." Until now the
validating webhook rejected all same-size data-plane changes, and the
harness had only three data planes. The owner needs two scenarios
proven: replacing a member whose data plane was destroyed (outage
recovery), and retiring any healthy member onto a fourth data plane.

A code review finding shaped this design: the membership engine
already executes replacements in the safe order — the grow loop
(learner add → join → catch up → promote) runs before the shrink loop
in `reconcileMembership` — and the shrink path already moves
leadership off a retiring leader and tolerates unreachable data
planes. A replacement spec is exactly `toAdd=[new]` +
`toRemove=[old]` in drift classification. The only missing piece is
admission.

## Decision

**Admission (webhook):** a same-size update may swap at most one data
plane per update (exactly one removal and one addition; an unchanged
set remains a no-op). More than one swapped pair is rejected. The
rule needs the previous object, so it lives in the validating webhook
rather than CEL (documented per ADR-0020). The message states the
semantics: the replacement member joins as a learner and catches up
before the retired member is removed.

**Execution:** the existing engine, with two refinements. Joining
members are re-projected with a **fresh initial-cluster** on their CR:
the bootstrap flags are immutable-while-running (etcd ignores them with
a data dir present) but the join-time data wipe makes them live again,
and a stale list fails etcd's join validation ("member count is
unequal") — found when a member re-joined across a topology change
carrying its original bootstrap list.
Replacing a **healthy** member: 3 voters → +learner (non-voting,
catches up) → promote → 4 voters with quorum 3 → remove the retired
member → 3 voters — join-first, per ADR-0005. Replacing a **dead**
member (outage): etcd itself refuses membership additions while a
voting member is down ("etcdserver: unhealthy cluster"), so the
engine removes the unreachable retiree first (safe: a down member
contributes nothing, and its removal restores a fully healthy
two-member quorum) and then grows the replacement — remove-first,
forced by etcd's own guard. Config changes are committed by the live
2-of-3 majority throughout; writes never stop.

**Retired-plane janitor:** member removal skips namespace deletion
when a plane is unreachable, and a same-size replacement retires a
plane mid-flight. A steady-state pass — running only when the quorum
is healthy, after re-reading the live spec through the uncached API
reader (a concurrent re-add cannot race the deletion) — deletes the
quorum's namespace on known data planes the live spec no longer
includes. A plane that comes back gets cleaned within a steady
reconcile (30s).

### Lifecycle mechanics during a replacement

| | Mechanic | Treatment |
|---|---|---|
| Allowed | Image changes | Compose: the membership phase precedes `rollUpdate` in every reconcile, so a replacement and a roll serialize |
| Allowed | Spec flip-backs mid-replacement | The generation guard (uncached API reader) aborts stale snapshots; drift classification converges |
| Allowed | Quorum deletion mid-replacement | The finalizer removes learners and projections; unstarted learners are attributed via `knownMembers` |
| Tolerated | 4-voter transitional window | Quorum 3 — healthy-retiree replacements only; dead-retiree replacements remove first (etcd guard), so the window never coexists with a down member |
| Tolerated | Retiring the leader | Leadership is moved to a surviving voter first (existing `moveLeadership`) |
| Blocked | More than one swap per update | Webhook rejection |
| Blocked | Same-name rebuild of a destroyed cluster | The stale etcd member identity collides and the set is unchanged, so admission sees a no-op; the escape hatch is swapping to a differently-named plane |

Residue: hostPath data on a retired plane remains until that plane
ever rejoins this quorum (the join-time auto-clean wipes it); the
namespace is removed at retirement time when reachable, otherwise by
the janitor when the plane returns.

### Testing (design attribute)

Webhook matrix (Ginkgo unit + envtest API roundtrips): one-for-one
swap admitted at sizes 1 and 3, double swap rejected, unchanged
admitted, full create → grow → shrink → swap lifecycle through the
API server. Harness e2e (`harness/e2e/replace.sh`), under a
continuous writer (final clean-slate run: 158 writes, zero failures,
49 assertions across all five suites, watchdog-clean): Act 1 retires a random member onto the fourth
plane — asserting the join-first ordering by comparing the
`MemberPromoted` (new member) and `MemberRemoved` (retiree) event
timestamps — and Act 2 stops a member's node container (apiserver
gone), swaps the dead plane for the previously retired one (its stale
data auto-cleaned), then restarts the node and asserts the janitor
quiesces it. Zero write failures and durable data across both acts.

## Consequences

+ ADR-0005's replacement flow is complete; a destroyed data plane no
  longer means quorum surgery — a spec swap recovers it while the
  quorum serves.
+ The janitor permanently closes the orphaned-projection class for
  retired planes.
− The 4-voter window has no failure tolerance when replacing a dead
  member (documented; the alternative — removing first — risks quorum
  loss instead).
− Same-name rebuild remains unsupported (identity collision); a
  rebuilt cluster must join under a new data-plane name.
− Automatic failure detection (replacement without an owner-driven spec
  change) is not implemented (work item #24).

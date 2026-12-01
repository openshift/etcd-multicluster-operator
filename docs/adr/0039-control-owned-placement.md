# ADR-0039: Control-owned placement

- **Status:** Accepted; amended 2026-11-15 (A1: a single-voter quorum's
  version update moves placement and can be refused for want of a second
  plane; A2: the Dataplane finalizer's release is plane-scoped); amended
  2026-11-30 (A3: candidate selection orders by `(plane, zone)` load
  before the name tie-break — see
  [ADR-0048](0048-load-aware-dataplane-and-zone-selection.md), #53)
- **Date:** 2026-11-14
- **Work item:** #42
- **Supersedes:** [ADR-0021](0021-member-replacement-data-plane-swap.md) (its
  one-for-one `spec.dataplanes` swap as the replacement mechanism — the
  membership engine it drives is kept), and the `spec.dataplanes` half of
  [ADR-0027](0027-dataplane-resource-and-evacuation-semantics.md)
- **Amends:** [ADR-0027](0027-dataplane-resource-and-evacuation-semantics.md)
  (a plane is retired by deleting the `Dataplane`, exactly as decided there;
  what changes is that nothing writes the quorum's spec to react to it),
  [ADR-0036](0036-etcdcluster-failure-domain-policy.md) (the failure-domain
  policy now gates selection instead of validating a declared set)
- **Related:** [ADR-0005](0005-learner-only-membership.md) and
  [ADR-0019](0019-scale-semantics-learner-growth-member-removal.md) (the
  join-first membership engine the selector drives),
  [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md)
  (multi-quorum density, now the supported posture rather than a fixture),
  [ADR-0038](0038-version-handling-and-update-mechanics.md) (the update
  mechanics, whose ND8/ND9/ND10/ND11 this ADR carries; superseded by
  [ADR-0040](0040-version-handling-consolidated.md))

## Context

Since ADR-0021, an `EtcdCluster` named the planes hosting its members in
`spec.dataplanes`, and every member move — an owner retiring a plane, the
control operator rolling a version update, a Dataplane evacuation — was
expressed as a one-for-one edit of that list. That gave the replacement flow
something declarative to converge on, but it put a controller in the position
of writing the spec of the resource it reconciles: the owner's declaration and
the operator's bookkeeping shared one field, and the API could not tell them
apart. A spec write is an intent ("run my quorum on these planes"); a
replacement in flight is a fact ("this member is moving from that plane to
this one"). Folding the second into the first made the spec lie mid-roll,
forced the ADR-0021 webhook into admitting exactly one shape of edit, and
meant version updates (#42) had to rotate the declared plane set just to
replace a member.

Three more facts forced the shape of the answer:

1. **Dataplanes are shared hosting.** A plane is an EKS cluster that carries
   members of *many* quorums — the fleet design is three planes hosting
   hundreds of members from distinct `EtcdCluster`s (ADR-0030's dynamic
   NodePorts and soft anti-affinity exist precisely for that). Which planes a
   quorum's members land on is a fleet-scheduling decision the control
   operator is far better placed to make than each owner: the owner would
   need to know every plane's readiness, zones and load to choose well.
2. **A version update must not move placement.** #42's replacement mechanic
   (ADR-0038 ND8) replaces a member *on its own plane, in its own zone* —
   the plane's availability is not in question in a routine version move.
   Under a spec-owned plane list, every such update had to be framed as a
   plane rotation the owner then had to undo, which is churn with no
   purpose: the cross-plane path is the DR path, not the routine one.
3. **A member's name is not its plane.** A same-plane replacement needs the
   successor to coexist with its predecessor while the learner catches up,
   so the successor needs a *distinct name on the same plane* — the
   `<quorum>-<plane>` naming contract could not express that.

## Decision

**Placement is the control operator's, and it is reported, never declared.**
An `EtcdCluster` spec says *how many* members the quorum has (`spec.members`,
1 or 3), plus its version, endpoint and failure-domain policy. It never names
a plane. The control operator selects the planes and reports the result in
status, following the StatefulSet current/target reporting pattern:

- `status.placement.target[]` — the set the control operator is converging
  on. It changes only on a **gap** (a current plane that is deleting, not
  `Ready`, or missing) or on growth (`spec.members` rose), and then exactly
  one plane is admitted per pass. A settled quorum's target equals its
  current. A plane is never selected merely because it is free.
- `status.placement.current[]` — the observed placement: one entry per
  settled member whose `Member` object exists on its plane. An in-flight
  successor is not listed (the `Member` object is the in-flight record); a
  member being retired leaves `current` only once its projection is gone.

Each entry carries the Dataplane `name`, the `member` name and, under
`failureDomain: clusterZone`, the assigned `zone`. The control operator
**never writes its own spec**: there is no second control-mutable spec
surface, and the version-update mechanics of ADR-0038 act on placement
without touching it.

**Dataplanes are shared hosting, never exclusively owned.** The selector's
only per-quorum constraints are: distinct planes for `failureDomain:
cluster`, distinct zones under `clusterZone` (ADR-0036, which now *gates*
selection rather than validating a declared set), the plane must be `Ready`
and not deleting, and a replacement may not land on the plane it is
retiring. The selector never reads another `EtcdCluster`, never excludes a
plane because another quorum hosts a member there, and imposes no per-plane
member cap — density is the plane's scheduling problem (and the NodePort
budget conversation of #5/#23), not a placement precondition. Three planes
carrying hundreds of members from distinct quorums (ADR-0030) is the
supported posture, not a test fixture. *(Amended 2026-11-30, A3, by
[ADR-0048](0048-load-aware-dataplane-and-zone-selection.md) (#53):
candidate selection now orders by `(plane, zone)` load before the name
tie-break — founding, growth, gap and version replacement all pop from
one reverse-sorted queue fed by `Dataplane.status.members` /
`.zones[].members` plus this hub's unprojected targets. The selector
still never reads another `EtcdCluster` for a per-quorum decision: the
load inputs are aggregate plane-wide counts, every quorum's own
constraints are unchanged, and no per-plane cap exists — load orders
the candidates, it never refuses one. Pure name-order founding and
replacement are retired.)*

**A plane is retired by deleting the `Dataplane`** (ADR-0027's object, with
its finalizer). Nothing edits any quorum's spec to react: each affected
`EtcdCluster`'s next reconcile sees a current plane that is a gap, selects a
replacement into `target`, and the existing membership engine (ADR-0005 /
ADR-0019) adds the learner, waits for the catch-up, promotes it and removes
the retiree. The Dataplane finalizer stays held per cluster until the
re-selection, learner join, promotion, predecessor retirement and projection
cleanup are complete — and blocks, with a named reason, when no replacement
can be selected, rather than releasing on a guess or dropping a member.
(*Amended, A2:* the release also holds on what the plane itself hosts.)

**A member's name is not its plane.** `status.placement[].member` is the
authoritative member name: `<quorum>-<plane>-a` or `-b`, the suffix
alternating so a successor can coexist with the member it replaces on the
same plane. The name drives the projected `Member`, its Certificate, its
data dir and its claim name; the projection contract becomes
`metadata.name == spec.memberName == status.placement[].member`. Only two
suffixes exist per (quorum, plane); a third is refused, and the alternation
flips back to `-a` once `-a` is gone (the join-time wipe clears any
directory an earlier incarnation of the suffix left).

**A version update replaces members on their own planes.** Placement does
not move across a version update (ADR-0038 ND8): the successor is created on
the same plane, in the same zone, and `status.placement` changes only by the
member-name suffix flipping. The cross-plane path is reserved for a real
gap — the plane was deleted, is not `Ready`, or is unavailable — which is
also the only path on which `SpareDataplaneRequired` fires (ADR-0038 ND9):
the refusal means the fleet has fewer distinct planes than the quorum needs
to add-then-remove, never that a plane is "full". (*Amended, A1:* a
single-voter quorum's update is the exception on both counts.)

### Rejected options

- **Owner-named plane sets in spec** (the pre-#42 `spec.dataplanes`, and any
  future `spec.requiredDataplanes` pin). Rejected as the primary mechanism:
  it forces the operator to write the spec it reconciles for every move,
  turns a routine version update into a plane rotation, and asks the owner
  to make a fleet-scheduling decision (readiness, zones, density) it has no
  information to make. If compliance ever needs "this quorum must span
  specific planes", the addition is an optional `spec.requiredDataplanes`
  *pin* the selector must satisfy — never the full set.
- **The control operator writing its own spec** (the original #42 ND3).
  Rejected on principle: a controller must not write the spec of the
  resource it reconciles. The declaration and the bookkeeping cannot share a
  field, because an owner's edit and an operator's edit are then
  indistinguishable at admission and in audit.
- **One member per plane exclusivity** (a plane hosts at most one member,
  of any quorum). Rejected: it denies shared hosting outright, caps the
  fleet at one quorum per three planes, and contradicts ADR-0030. Exclusivity
  is per quorum (distinct planes for `failureDomain: cluster`), never per
  fleet.

## Consequences

+ The spec/flow split is honest: an owner writes intent (size, version,
  endpoint, policy), the operator reports fact (`status.placement`), and no
  reconcile ever mutates a spec to drive itself.
+ A version update leaves `status.placement` untouched (same planes, same
  zones; only the member-name suffix alternates) — no rotation, no churn,
  no event noise, and no fourth plane needed for a routine move.
+ Retiring a plane is one operation — `kubectl delete dataplane dpN` — and
  every quorum on it re-selects, replaces join-first and cleans up through
  one finalizer-gated path.
+ ADR-0021's one-for-one spec swap is superseded: the admission rule that
  admitted exactly that edit is gone with the field, while the add-then-
  remove membership engine it drove is exactly what the selector now
  drives.
− `spec.dataplanes` is a breaking API removal with deliberately no
  migration: nothing has been deployed for real (#42), the kind fleet is
  rebuilt and the AWS fleet's quorum CRs and CRDs are reset and reinstalled
  — with the old operator still live so its finalizers clear the NLB,
  namespaces and PVCs before the CRDs go.
− An owner can no longer see "which planes is my quorum on" in the spec;
  they read `status.placement.current` (a reported, observed set, like a
  StatefulSet's `currentRevision`).
− Stability depends on the selector's discipline (gap-only re-selection,
  one admission per pass); that discipline is what keeps a settled quorum
  from churning, and it is now load-bearing rather than implied by a
  declarative list.

## Amendment, 2026-11-15 — what the gauntlet showed

The kind gauntlet (CP1) and the step-back review of its fixes found two
statements above that the built system contradicts. Both corrections are
behaviour the suites assert; the decisions they amend otherwise stand.

**A1 — A single-voter quorum's version update moves placement.** A 1-member
quorum's replacement successor lands on *another* plane
([ADR-0040](0040-version-handling-consolidated.md) V8): the sole voter and
its successor must not share a failure domain for the duration of the roll,
because losing that plane mid-roll would take both. The flip therefore moves
the quorum's `status.placement.current` entry to the successor's plane
(`status.placement.target` follows on the next pass, as for any settled
quorum), and the predecessor's plane leaves placement. When no other
eligible plane exists, the update is refused with
`Updating=False/SpareDataplaneRequired` — a refusal outside the gap path.
"Placement does not move across a version update" and "`SpareDataplaneRequired`
fires only on the gap path" hold for multi-voter quorums only. The update
suite's R1 act asserts the cross-plane move.

**A2 — The Dataplane finalizer's release is plane-scoped.** Dataplanes are
cluster-scoped and shared (ND10), but a namespaced control operator — a
second hub — lists only its own namespaces' `EtcdCluster`s, so "no cluster
of mine is placed here" is one hub's view, not the plane's. The release
therefore also holds on what the plane itself hosts: when the plane's API
resolves, any `Member` of any quorum on it, whoever owns it, keeps the
finalizer, and whichever hub's drain pass observes the empty plane last
releases it. A plane a known cluster used but that cannot be verified still
holds; an unverifiable plane no known cluster used releases at once (observed
live before the change: the multi-quorum suite's second hub released a plane
another hub's quorums still occupied, and their evacuations deadlocked).

# ADR-0045: Quorum size stays 1 or 3 — five-member quorums are out of scope

- **Status:** Accepted (closes #23 as won't-do)
- **Date:** 2026-11-20

## Context

ADR-0019 fixed the size grammar at `spec.members ∈ {1, 3}` and named
five-member quorums — ADR-0009's 2+2+1 layouts, which tolerate one
data-plane loss plus a further member failure — as future work, tracked as
#23. It was never a consumer requirement: it is a tolerance upgrade over the
shipped three-member quorum, which already survives one member or one zone
loss.

What changed since #23 was filed is that the mechanisms it would need have
each been settled in a way that makes a five-member quorum a second policy,
not a size knob:

- **One member per plane is structural, not incidental.** Placement selects
  one plane per member (ADR-0039), and the size grammar is enforced three
  times: the CRD enum (`+kubebuilder:validation:Enum=1;3` on
  `EtcdClusterSpec.Members`), the validating webhook, and the controller's
  own guard. Five members therefore require five compatible `Dataplane`s —
  the same three planes cannot host a fourth and fifth member.
- **`clusterZone` cannot express a five-member quorum.** ADR-0036 defines
  the policy as a *distinct zone per member* and the AWS fleet registers
  three zones per plane, so size 5 under `clusterZone` is unsatisfiable
  without a new rule allowing two members per zone (a 2+2+1-by-zone policy).
  That decision — recorded on #23 on 2026-11-12 — was never taken, and taking
  it would add a second zone policy beside the one ADR-0036 enforces.
- **The network identity a colocated pair needs already exists.** ADR-0041
  names each member's pod IP in its serving certificate precisely because a
  same-plane learner shares a plane with its predecessor during replacement.
  So the blocker for size 5 is the size grammar and the zone policy, not peer
  connectivity — which is exactly why the size 5 work is a policy expansion
  rather than a missing mechanism, and exactly why it is deferrable without
  consequence.

## Decision

**Five-member quorums are not supported.** `spec.members` stays `{1, 3}`
in the CRD enum, the webhook, and the controller guard. No size-5 grammar,
no 3→5 learner growth path, no 2+2+1-by-zone policy. #23 closes as won't-do;
its 2026-11-12 zone-policy note is retained on the item as the first
decision a reopening needs.

## Consequences

+ The size grammar stays one rule with one enforcement triple, and
  `clusterZone` stays one policy — no second zone-count branch in placement,
  admission, or the scale engine.
+ A routine availability ask maps to three members in three zones, which is
  already proven end to end on both fleets; nothing in the design carries an
  unimplemented size.
+ The 3→5 growth path, the replace/move semantics at size 5, and the bounds
  review that #23 scoped are all retired with it — no speculative code.
− A quorum tolerates exactly one member or one zone loss. A deployment that
  must survive one data-plane loss *plus* a further member failure has no
  supported shape; it is backed by restore (ADR-0011) rather than by a larger
  quorum.
− A quorum can consume at most three planes (or three zones under
  `clusterZone`); capacity planning assumes three members per quorum, and the
  fleet's per-plane density stays a scheduling concern (ADR-0039).
− Multi-member planes are reachable only as the replacement overlap window
  (ADR-0040, ADR-0041), never as a steady state.

## Revisit trigger

Reopen #23 if a consumer needs tolerance of one data-plane loss plus a
further member failure — i.e. an availability target a three-member quorum
cannot meet — or if a fleet registers five or more zones and the owner decides
two members per zone is acceptable under `clusterZone`. Absent one of those,
five-member quorums stay out of scope.

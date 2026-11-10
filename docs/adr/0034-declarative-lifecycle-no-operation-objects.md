# ADR-0034: Declarative-only lifecycle — no operation objects

- **Status:** Accepted (closes #12)
- **Date:** 2026-11-10

## Context

#12 asked whether every lifecycle action can be expressed as a spec
change on the cluster objects, or whether some need explicit request
objects — an `EtcdClusterOperation` kind, or a one-shot record like
HyperShift's `HCPEtcdBackup`. The straining cases it listed: backup
now / restore from snapshot, member move without a named destination,
consumer fencing, quorum-loss recovery, defrag/compaction, cert
rotation, and draining a data plane.

Since #12 was filed, the operator shipped or resolved most of those
cases, none with a request object:

- **Scale and member replacement** (ADR-0019, ADR-0021): a
  webhook-constrained spec diff drives the learner-join engine — one
  plane swap per update, growth/shrink subset rules, downgrades
  rejected at admission (ADR-0018).
- **Data-plane evacuation** (ADR-0027): the one genuinely imperative
  action shipped so far maps to the Kubernetes-native idiom — delete
  the `Dataplane`, a finalizer holds it, the controller picks a spare
  and swaps via the replacement engine, `Evacuating` /
  `EvacuationBlocked` conditions report progress and blocking. Proven
  by the e2e `replace` suite under a live writer with zero failed
  writes.
- **Quorum-loss recovery** (ADR-0005): never in the API at all — a
  gated, runbooked human operation.
- **Operand updates** (ADR-0017, as refined by ADR-0021 and #27's
  replace-based line): members never mutate in place;
  `mergeMemberSpec` keeps image, data dir, and bootstrap flags at
  live values, and changes roll out through replace-based flows one
  member at a time, leader last, behind a quorum-health gate.

The M9-era spec flip-back race during membership changes — the
strongest argument #12 recorded for request objects — was fixed
in-band: a generation snapshot comparison in the scale path and
`status.knownDataplanes` history. The race lived in the engine, not
in the request shape.

## Decision

**No operation or request object kinds.** Lifecycle is expressed
exclusively as:

1. **Spec changes on `EtcdCluster` and `Dataplane`**, with unsafe
   transitions rejected at admission by the validating webhook. The
   admission gate is the single checkpoint for dangerous mutations —
   an imperative request object would have to duplicate it, not
   replace it.
2. **Deletion plus finalizer** for one-shot fleet semantics, per the
   ADR-0027 evacuation precedent.
3. **Replace-based rollout** for anything that would otherwise mutate
   a running member: the change creates a new member via learner
   join; the old member leaves only after the replacement is caught
   up and promoted (ADR-0005 ordering).
4. **Out-of-band runbooks** for operations too dangerous to expose
   at all (ADR-0005, #21).

If an imperative "do this now" action is ever needed on a declarative
object (defrag, snapshot trigger), the form is an annotation trigger
on the existing object — the `kubectl rollout restart` pattern — not
a new kind.

Classification of #12's straining cases:

| Action | Resolution |
|---|---|
| Move/evacuate a member | Spec + deletion/finalizer (ADR-0027) |
| Scale / replace a member | Spec diff, admission-gated (ADR-0019, ADR-0021) |
| Force-new-cluster / quorum-loss recovery | Out of the API; runbook (ADR-0005, #21) |
| Defrag / compaction | Declarative tuning (#15) |
| Cert rotation | Declarative renewal rollout (#19) |
| Backup now / restore from snapshot | Open; owned by #6 (see below) |
| Fence a consumer | Open; owned by #3 (see below) |

## Consequences

+ One API surface. Consumers — increasingly other controllers, per
  the ROSA hosted-control-plane direction — converge on a declarative
  spec instead of orchestrating a request workflow.
+ Admission remains the single place unsafe mutations are rejected;
  there is no second request path to gate.
+ The imperative case that shipped (evacuation) needed no new kind:
  deletion + finalizer + conditions covered ordering, blocking, and
  reporting.
+ The M9 flip-back fix generalized in-band (generation guards,
  status history); request objects would not have prevented it.
− Backup and restore need a result record and an immutable request
  (the `HCPEtcdBackup` precedent). #6 owns that decision within
  ADR-0011's architecture; if it selects a homegrown snapshot path
  over Velero/OADP, it must justify its own object shape there, and
  this ADR does not pre-approve one. If it selects Velero/OADP,
  Velero's own request objects answer the need and nothing is built.
− Consumer fencing (ADR-0012) must carry its ordering and
  confirmation through spec state and status conditions rather than
  an operation record; #3 owns that design.
− The audit trail is conditions, events, and the Kubernetes audit
  log — weaker than immutable request objects if a
  compliance-audit requirement emerges later.

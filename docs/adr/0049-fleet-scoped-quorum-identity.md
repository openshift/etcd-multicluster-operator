# ADR-0049: Fleet-scoped quorum identity — one derived name for every fleet-global object

- **Status:** Accepted (2026-12-02)
- **Date:** 2026-12-01
- **Amends:** [ADR-0009](0009-fleet-model-multi-quorum-multi-hub.md) (the shared-projection
  isolation claim), [ADR-0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md)
  (target-group name and listener-tag value)

## Context

A quorum's name is not fleet-unique. Two management hubs — different namespaces
on one management cluster, or two management clusters sharing one fleet — can
each own an `EtcdCluster` called `orders`, and until now every fleet-global
object was keyed by that bare name:

- the per-quorum **Namespace** on each data plane (`project.go` created
  `Namespace: q.Name`), which also holds the Member CRs, the copied PKI
  Secrets, the member Services and the TargetGroupBindings;
- the AWS **target-group name** `<quorum>-tg`, with a second, hashed form past
  32 characters;
- the **`etcdcluster` listener tag value**, which is how teardown finds a
  quorum's listeners without trusting spec.

Nothing rejected a duplicate: the EtcdCluster webhook is deliberately stateless
(ADR-0038/ADR-0042 carry its only rules) and the second hub of the kind harness
runs with `--webhook-port=-1`, so admission could not be the guard even if a
rule existed.

The failure was silent and unattributable, which is what made it a defect
rather than a hygiene item. Hub B's projection found hub A's Member objects,
and `mergeMemberSpec` preserves the live `spec.owner` (#53, ADR-0048) while
rewriting the rest — bootstrap list, advertisement, zone — so hub B drove hub
A's members while every plane object still claimed hub A owned them. No
condition reported the disagreement, and either hub's teardown deleted the
listener and target group by tag, retiring the other quorum's client path.

ADR-0009 claimed cross-hub isolation ("no shared PKI, no shared projection").
The PKI half held; the projection half did not.

## Decision

**A quorum's fleet identity is the triple (management cluster, management
namespace, name), rendered as one bounded DNS-1123 label.** Every name the
operator creates outside the management namespace derives from it.

- **Identity.** `sha256(clusterID ‖ namespace ‖ name)` where `clusterID` is the
  management cluster's `kube-system` Namespace UID — the same identity #53
  stamps into `Member.spec.owner.clusterID`. Rendered as
  `<sanitized-name-prefix>-<8 hex>`: the prefix is the quorum name lowercased,
  folded to DNS-1123, trimmed and at most 20 characters, so the identity is at
  most **29** characters. A maximum-length identity plus `-tg` is exactly the
  32-character ELBv2 target-group cap.
- **What derives from it.** The per-quorum Namespace on every data plane (the
  namespace *is* the identity), the AWS target-group name (`<id>-tg`, one
  format, no second hashed branch), the `etcdcluster` listener tag value, and
  the default hostPath data directory
  (`/var/lib/kubelet/etcd-multicluster/<id>/<member>`) — that last one is
  node-global, so two same-named quorums whose pods land on one node must not
  share it.
- **What does not move.** Names that live *inside* the per-quorum namespace are
  already isolated once the namespace is: Member names (`<quorum>-<plane>-a/-b`),
  Services, TargetGroupBindings, canary pods, PVCs and the plane-side Secrets
  keep their readable quorum-based names. Member names stay readable in
  `kubectl` output and in etcd's own member list; the 63-character member-name
  budget is a separate, pre-existing limit (its own item).
- **Reporting.** `status.fleet.id` publishes the identity, written before the
  first plane write. Harnesses and operators read it instead of re-deriving the
  hash, so there is exactly one implementation of the naming rule. There is no
  second `namespace` field: the namespace *is* the identity, and a mirror would
  be a redundant read-back.
- **Ownership on the plane.** The namespace carries
  `etcd-multicluster.managed.openshift.io/quorum-namespace` and `…/quorum-name`
  labels plus a `…/quorum-uid` annotation. They are what makes projected
  residue enumerable after the EtcdCluster is deleted — the CR is the only other
  record and it goes first. A namespace of the derived name that another quorum
  owns, or that nobody labelled, is never adopted; the pass fails the projection
  with a named error instead.
- **Fail closed on an unreadable identity.** A reconcile pass that cannot read
  the management cluster's `kube-system` UID exits before its first plane write
  and emits `FleetIdentityUnknown`. There is no fallback to the bare name.

## Rejected options

**Enforce fleet-global name uniqueness instead ("older object wins").** This
prevents takeover with one check and no renames, but it converts a correctness
bug into a cross-tenant availability lever: any hub can hold a name another hub
needs, and the loser has no recourse. It also needs a new reconcile-time guard,
an ordering rule by creation timestamp, a new condition, and it still cannot be
enforced at admission on a webhook-less hub. Names would become a
fleet-scarce resource administered by hand.

**Hash the namespace only when a collision is detected.** Two naming paths for
one concept, and the collision check has the same fleet-wide-read and race
problems as uniqueness enforcement.

**Namespace-qualified identity without the management cluster.** `hash(namespace,
name)` leaves two management clusters sharing one fleet colliding — the
redundancy shape ADR-0009 explicitly allows, and the reason #53 included
`clusterID` in `spec.owner`.

## Amendment: the member-side projection contract (2026-12-01)

This ADR originally assumed the member operator needed no change. That was
wrong, and the first CP-A run proved it: the Member validating webhook required
`spec.quorumName == metadata.namespace`, an equality that only ever held because
the plane namespace *was* the quorum name. Every legitimate Member was refused
(`MembersReady=False/ProjectionFailed`), so no quorum could converge.

The invariant is replaced by the provenance the labels already carry: a Member's
namespace must be labelled with the quorum's name (`quorum-name`), and when the
Member carries an owner its `quorum-namespace` label must agree with it. An
unlabelled namespace is refused, preserving the original intent — a Member
nobody projected cannot land in a namespace control never stamped. The label
keys now live in the member API because both operators read them.

## Consequences

+ The silent takeover path is gone structurally: no collision is possible, so
  there is no guard, no condition, no ordering rule and no race to reason about.
  Two hubs holding same-named quorums own disjoint namespaces, target groups and
  listeners, and either teardown touches only its own objects.
+ One naming rule for every fleet-global object, expressed once in
  `internal/fleet` and read (never re-implemented) by the harness through
  `status.fleet.id`. The shell mirror of the target-group naming rule and the
  32-character fallback branch are deleted.
+ ADR-0009's projection-isolation claim becomes true as written, and #40's
  fleet-wide DNS names inherit the same identity as their label base rather
  than reintroducing the collision one layer down.
+ The member-name budget (#60) is guarded at admission. A member is named
  `<quorum>-<plane>-a|b` and must fit the 63-character DNS-label limit, so
  root-level CEL rules on both CRDs bound quorum names at 44 characters and
  Dataplane names at 16 (owner decision OD-1(b)), which makes the quorum bound
  exact. The API server enforces them unconditionally, including on
  webhook-disabled hubs. `memberNameFor`'s reconcile-time refusal stays as the
  backstop, and a consistency test keeps the CEL literals equal to the Go
  constants they derive from.
− Names in `kubectl` and in the AWS console lose their exact match with the
  EtcdCluster name: `eqo-one` becomes `eqo-one-7f3c9d2e`. The readable prefix
  keeps them recognisable, and the labels and `status.fleet.id` carry the exact
  mapping.
− Identity is derived from the management cluster's UID, so rebuilding that
  cluster changes the identity of every quorum it owns: the predecessors become
  labelled orphans to reclaim by label, not adopted namespace collisions. That
  is an administrative act, and it is now discoverable; the runbook step belongs
  to the recovery item.
− Pre-GA this is a reset on both fleets, not a migration: no live quorum exists
  to convert, and no converter is written.

## What the implementation taught

(filled in at closeout)

## References

- #54 — the work item; its scope note (2026-12-01) records the two corrections
  that narrowed the change surface: member, TGB, canary and plane-side Secret
  names are namespace-local, not fleet-global, and admission cannot be the guard
  because the second harness hub runs without webhooks.
- `control-operator/internal/fleet/identity.go` — the derivation, the label keys
  and the `-tg` rule.
- ADR-0048 (#53) — `Member.spec.owner`, the provenance whose `clusterID` this
  identity folds in.

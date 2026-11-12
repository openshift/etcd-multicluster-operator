# ADR-0036: EtcdCluster failure-domain policy — `cluster` / `clusterZone`, observed zones, enforced placement

- **Status:** Accepted
- **Date:** 2026-11-11
- **Supersedes in part:**
  - [ADR-0002](0002-failure-domain-placement-abstraction.md) — its cloud
    (ZoneAware) detection and verification scope is realized here: zones
    are observed from the cloud account, assigned by the control operator
    and verified from the running pods. The on-prem Labeled/Degraded modes
    remain open, owned by #22.
  - [ADR-0027](0027-dataplane-resource-and-evacuation-semantics.md) — the
    declared `Dataplane.spec.failureDomain` and its soft spare-preference
    heuristic are removed; the evacuation spare must now be zone-compatible
    under `clusterZone`.

## Context

`Dataplane.spec.failureDomain` was a single declared string consulted by
exactly one soft heuristic: `pickSpare` preferred a spare whose string
differed from the surviving members', and fell back to a conflicting one
rather than block. Nothing enforced distinctness (admission checked count,
distinct names and existence only), and nothing read the real topology. The
fleet harness made it worse than unenforced: its values were synthetic
(`harness-dp1`…) and physically wrong — dp1 and dp4 both sat in
`us-east-2a` while their CRs claimed distinct domains. A "failure domain"
that is declared, never checked and falls back silently is a false
guarantee.

The members are reachable through **two** nodes, not one: the node the pod
runs on, and the **advertisement anchor** (`Member.spec.nodeName` /
`advertisedAddress`), because peers and clients dial `anchorIP:NodePort`
and kube-proxy forwards to the pod (ADR-0030, ADR-0032). A zone guarantee
must therefore cover both.

Verified mechanisms (probed live 2026-11-11, us-east-2, profile
`scuppett-dev`) the decision rests on:

| # | Claim |
|---|---|
| V1 | `eks:DescribeCluster` returns each plane's registered subnets under `cluster.resourcesVpcConfig.subnetIds`; Auto Mode `computeConfig` carries no subnets. |
| V2 | `ec2:DescribeSubnets` returns, per subnet, both `AvailabilityZone` (name, `us-east-2a`) and `AvailabilityZoneId` (physical, `use2-az1`). Every fleet VPC registers `use2-az1/2/3`. |
| V3 | Node objects carry only the zone **name** (`topology.kubernetes.io/zone`). |
| V4 | Static Karpenter NodePools (`spec.replicas`) keep a fixed node count regardless of pod demand and launch no demand nodes; `replicas` cannot be removed from an existing pool, so static and dynamic shapes cannot be switched in place. |
| V5 | EBS with `WaitForFirstConsumer` creates a volume in the zone of the pod's node; Karpenter folds a bound PV's zone into later launches. |

## Decision

**D1 — The declared Dataplane field is removed.** `Dataplane.spec.failureDomain`,
its print column and the `pickSpare` string logic are deleted (a breaking
v1alpha1 change, as ADR-0027 did to `spec.dataPlanes`; every consumer is
in-repo). Zones are *observed*, never declared.

**D2 — The policy is per `EtcdCluster`.** `spec.failureDomain` is
`cluster` or `clusterZone`:

- `cluster`: each member runs on a distinct Dataplane (structural: one
  member per listed plane).
- `clusterZone`: `cluster`, plus each member runs in a distinct availability
  zone of its plane.

It defaults to `cluster` (today's implicit behavior, so existing manifests
stay valid) and is **immutable after creation**: a `cluster`→`clusterZone`
flip on a live quorum has no rollout semantics — current placement may
violate it and nothing drives re-placement — so changing policy means
delete and recreate, consistent with the replace-based lifecycle. The
EtcdCluster webhook enforces it.

**D3 — The Dataplane is the observed zone authority.** The control
operator's STS path reads `resourcesVpcConfig.subnetIds` from the
`DescribeCluster` response it already makes for the endpoint, resolves the
subnets with `ec2:DescribeSubnets` on the same assumed-role credentials and
writes `Dataplane.status.zones` — `{id, name, subnets}`, sorted by `id`,
subnets of one zone grouped. The lookup is cached with the endpoint TTL.
The dp-admin role gains `ec2:DescribeSubnets` (an EC2 `Describe*` action
supports no resource scoping, so `Resource: *`). Hydration is advisory at
reconcile time: a failed lookup logs and keeps the previous zones, so a
`DescribeSubnets` outage cannot flip planes NotReady. Kubeconfig-profile
planes (kind) cannot report zones and keep `status.zones` empty.

**D4 — Admission fails closed.** A `clusterZone` EtcdCluster is rejected on
create, and on any update that adds a plane (replacement, evacuation swap),
when a newly referenced Dataplane has no reconciled `status.zones`. The
error names the plane. Planes already in the cluster are not re-checked, so
a plane that loses its zones later cannot wedge unrelated updates.

**D5 — The control operator satisfies the policy at every launch and
replacement, and every member is anchored in its own zone.** Under
`clusterZone` each *new* member (initial launch, grown plane, swapped-in
plane, recreated member — one code path) is assigned a zone of its plane
that no other member holds, alphabetically, **where the plane has a Ready
schedulable node right now**. `Member.spec.zone` (new, immutable, carries
the zone *name*) is the chosen zone; `nodeName`/`advertisedAddress` are the
node selected within that zone; the member pod renders a
`topology.kubernetes.io/zone` nodeSelector. The invariant, for every member
and every backing (hostPath and PVC):

> assigned zone == anchor node's zone == pod node's zone

An anchor in another zone would make the member die with that zone even
though its pod's zone is fine, so a free zone without a Ready node is not a
candidate. When no zone qualifies the member is **not projected**:
`PlacementVerified=False/NoZoneAvailable` names the plane, the occupied
zones and the free zones lacking nodes, and the cluster stays degraded
rather than violate the policy. An existing member keeps its zone and, while
Ready, its node (`mergeMemberSpec` takes the live value; zone changes roll
out through replacement; Member admission-level immutability is owned by
#41). Under `cluster` no zone is assigned.

**D6 — Placement is verified from observation, not declaration.**
`memberStatuses[].zone` is the zone label of the member pod's node. The
`PlacementVerified` condition is `True` when members are on distinct planes
(`DistinctPlanes`) and, under `clusterZone`, in distinct zones whose pod and
anchor zones agree (`DistinctZones`); `False` carries `PlaneCollision`,
`ZoneCollision`, `AnchorZoneMismatch` or `ZoneUnknown`, with a Warning event
on the transition.

**D7 — Evacuation under `clusterZone` blocks rather than conflicts (R2).**
`pickSpare` admits a spare only if its `status.zones` offer at least one
zone no surviving member holds; the retiring member's own zone counts as
free. A spare without zones is not admitted, and neither is any spare while
a surviving member's zone is unobserved. When no spare qualifies the spec is
left alone and the finalizer held: `EvacuationBlocked=True`, reason
`NoSpareDataplane` (no ready spare at all) or `NoZoneCompatibleSpare`
(spares exist but none offers a free zone; the message names the cluster,
its occupied zones and each rejected spare with its zones). It self-unblocks
on the existing requeue when a compatible spare registers or a subnet in a
free zone is added to a spare's cluster. Blocking costs nothing:
evacuation only runs from a settled, healthy quorum, so a blocked drain
leaves the quorum at full strength on the still-up retiring plane — it only
delays retirement; a failing plane goes through ADR-0027's manual swap. A
swap-anyway fallback was rejected: it would produce a two-members-in-one-zone
quorum where a single AZ loss loses quorum, silently violating the policy
the user chose. The chosen spare then goes through the placement path of
D5; if its zone has no Ready node the new member blocks with
`NoZoneAvailable`, which is acceptable because the old member is not removed
until the new one is promoted.

**D8 — The AWS fleet makes every zone reachable, per plane.** The data planes
drop the per-plane zone pin. Each runs one **static anchor NodePool per
zone** (`replicas: 1`, pinned to that zone, nodes labelled
`eqo.harness/member-anchor=true`), so a Ready anchor exists in every zone
(D5 depends on it), plus one **dynamic, unpinned** NodePool for surge
capacity. Static pools cannot be converted in place (V4), so converging an
existing plane deletes the old pool shapes first. The fleet only provides
reachability; which zone a member uses is the control operator's decision.

**D9 — Zone names are the node-selector key; zone IDs are the durable key.**
`Member.spec.zone` and the observed zones carry the zone *name*, because it
is rendered verbatim into a nodeSelector and node labels carry names.
`Dataplane.status.zones` carries both. Same-account fleets may compare
either; cross-account comparisons must use `id`.

## Consequences

+ Zones are observed, not asserted: a `clusterZone` quorum is placed by
  data from the cloud account and its placement is verified from the
  running pods and nodes.
+ The two-node reachability coupling is closed: no member is advertised
  through a node whose zone loss it would not survive anyway.
+ Evacuation can no longer silently produce a same-zone quorum.
+ The EtcdCluster webhook rejects `clusterZone` on planes that have not
  hydrated, with a message naming the plane.
− Breaking v1alpha1 removal of `Dataplane.spec.failureDomain` (in-repo
  consumers only).
− `ec2:DescribeSubnets` widens dp-admin's read surface to the subnet IDs and
  AZ topology of the plane's VPC — the same principal that already
  administers the plane.
− Zone-aware placement is supported on planes that can report zones (the STS
  profile). The kubeconfig/kind profile exercises `cluster` only; it cannot
  create `clusterZone` clusters (D4).
− One static anchor node per zone per plane is always running (three
  i4i.large nodes per data plane in the harness), the cost of a guarantee
  that survives the loss of any one zone.
− A zone can lose its Ready node while a member waits to be (re)created
  there: the member is withheld (`NoZoneAvailable`) instead of placed
  elsewhere, a real-capacity signal rather than a routine state.
− The `NoZoneCompatibleSpare` blocked path cannot occur on the real fleet
  (every plane registers all three zones), so it is covered by unit and
  envtest specs only.
− Five-member topologies need multi-member planes and are not supported by
  the current one-member-per-plane API (#23); `Member` admission does not yet
  enforce `zone` immutability beyond the merge convention (#41).

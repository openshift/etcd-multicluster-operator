# ADR-0036: EtcdCluster failure-domain policy — `cluster` / `clusterZone`, observed zones, enforced placement

- **Status:** Accepted; amended 2026-11-12 (D10–D15: the address is adopted
  from the scheduled pod, members re-advertise on a move, the peer SAN check is
  restored, the density cap is retired — D5 and D8 below are superseded by them;
  D16: the adopted node and address are one grouped field,
  `Member.spec.advertisement`); D12's address model superseded in part by
  [ADR-0041](0041-peer-address-model-pod-ip-sans.md) (2026-11-15, #42:
  same-plane peers connect pod-to-pod, certificates name the pod IP), and the
  join wipe's marker rule amended by
  [ADR-0040](0040-version-handling-consolidated.md) V6 (data marked with the
  replaced Member's UID is kept)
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
  - [ADR-0032](0032-dataplane-volume-templates.md) D6 (amendment) — every
    member Service is `externalTrafficPolicy: Local` again and the peer
    SAN-verification skip is removed (D12).
  - [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md) D6
    (amendment) — the control operator no longer selects nodes, so the
    hard `--max-members-per-node` cap is retired in favour of a soft pod
    anti-affinity (D13); ADR-0013/0016's "the control operator picks the
    node" is superseded by D10.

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
runs on, and the **advertisement anchor** (the flat `Member.spec.nodeName` /
`advertisedAddress` of the time; since D16, `Member.spec.advertisement`), because peers and clients dial `anchorIP:NodePort`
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
replacement, and every member is anchored in its own zone.** *(Superseded
2026-11-12 by D10 and D14: the control operator no longer selects a node or
an anchor, and a zone is eligible without a node. What stands is the zone
assignment itself — a distinct zone of the plane per member, immutable in
`Member.spec.zone`, re-derived at every replacement — and `NoZoneAvailable`
for an exhausted plane. The original text follows as history.)* Under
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
#41). Under `cluster` no zone is assigned. *(Amended by
[ADR-0048](0048-load-aware-dataplane-and-zone-selection.md) (#53):
under `cluster` a plane with reconciled `status.zones` now assigns
`Member.spec.zone` opportunistically — the chosen `(plane, zone)`
slot's zone — so single-member quorums spread across AZs instead of
bin-packing into the first one, while unzoned planes (kind,
kubeconfig-profile ROSA) stay eligible with `Zone: ""`, and
`PlacementVerified` still checks `DistinctPlanes` only: the
opportunistic zone is a spread input, not a verified invariant.)*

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
until the new one is promoted. *(Under D10/D14 a zone without a node no longer
blocks: the pending pod makes the plane launch one.)*

**D8 — The AWS fleet makes every zone reachable, per plane.** *(Superseded
2026-11-12 by D14: one dynamic unpinned NodePool, no static anchor pools and no
anchor label. The original text follows as history.)* The data planes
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

## Amendment, 2026-11-12 — the address follows the pod

D5 made the control operator choose the node, and D8 kept an always-on
"anchor" node in every zone so there was one to choose. That coupled zone
choice to node inventory (a zone with no node was ineligible), forced static
NodePools and cost three idle nodes per plane. Steve's decision: one code path
for both backings and both policies, the address obtained *after* scheduling,
zones detected without any node, and the SAN check restored by re-advertising
on a move instead of skipping it (#8 rework, Chunk 7). Invariants I1–I7 below
are those decisions.

**D10 — The control operator selects the plane and the zone, never a node;
the member's address is adopted from the scheduled pod (I1, I2, I3).**
`selectNode`, the anchor-zone node logic and the node list in placement are
deleted. A new member is projected as a **shell** — no `nodeName`, no
`advertisedAddress`, no bootstrap list — and the member operator creates its
Service and its pod at once, constrained by `topology.kubernetes.io/zone`
when `spec.zone` is set. Scheduling that pending pod is what makes Karpenter
launch a node in the zone (and binds a `WaitForFirstConsumer` claim there).
The member operator reports where the pod landed (`status.nodeName`,
`status.nodeIP` from the pod's `status.hostIP`); the control operator then
**adopts** it: it issues the serving certificate with that IP SAN, waits until
the *issued* Secret actually covers the IP (cert-manager reports `Ready` while
re-issuing, so `Ready` alone is not trusted), and writes
`spec.nodeName`/`spec.advertisedAddress`. Founding members are adopted
together — all-or-nothing, idempotent — and given one static initial cluster
(ADR-0017). A joiner of a running quorum is adopted by the learner flow, which
waits for the pod and registers the learner under the **adopted** peer URL
before the member is given its bootstrap list. Member admission requires
`nodeName` and `advertisedAddress` to be set together (CEL). *(D16 regroups the
two fields as `spec.advertisement {address, nodeName}`; the CEL pairing became
plain required properties.)*

*The bootstrap mechanism.* The pod exists before its flags are known and a
re-advertise must not change the pod's shape, so etcd's address-bearing flags
do not live in the pod spec. The etcd container runs a short `sh` gate on the
operand image (which already ships `sh`, `cat`, `find` and `sleep` — verified
on the 4.22, 5.0 and 5.1 images — so no image enters the supply chain). The
member operator writes a ConfigMap `<member>-bootstrap` with two keys,
`address` (the adopted address) and `flags` (`--advertise-client-urls`,
`--initial-advertise-peer-urls`, `--initial-cluster`,
`--initial-cluster-state`), both empty until the member is adopted. The gate
loops until `address` equals the pod's own node IP (downward API
`status.hostIP`, read when the container starts) and `flags` is non-empty,
then `exec`s etcd with the static flags (the container args) followed by the
file's. A mismatch is *waiting for (re-)adoption*, logged once, never a crash.
The same script runs on every container start, so first start, a restarted
container and a recreated pod are one path. `PodRunning` reports
`AwaitingBootstrap` / `AwaitingReadvertise` while the member waits on control.
`podTemplateHash` omits the adoption-derived scheduling terms (the hostname
pin, the preferred node affinity): they only matter to a pod created after
adoption, and hashing them would delete every pod at its first adoption and at
every re-advertise. The readiness probe dials the client NodePort on
`$NODE_IP`, since the pod no longer carries the address.

*The join wipe survives a node reboot.* A joiner's stale-data wipe is an init
container, and a node reboot recreates the pod sandbox and re-runs the init
containers of the *same* pod, so the pod annotation alone (fixed at creation)
would wipe an initialised member on every reboot — latent since #16 and found
by the kind re-advertise act. The wipe therefore also requires the data dir not
to carry this Member's UID (`.member-uid`, handed over by a pod annotation);
every run, wipe or keep, leaves the marker, and a member that predates it keeps
its data and is marked by its first later pod.

After adoption a **hostPath** member is *required*-pinned to its node (its data
is there); a **PVC-backed** member only *prefers* it — a preferred node
affinity, never a required pin — so a recreated pod avoids a gratuitous move
but may land elsewhere when it must.

**D11 — Re-advertise on move (I4).** When a member's observed `status.nodeIP`
differs from its adopted address — a PVC pod rescheduled onto another node, or
any node that came back with a new IP — the control operator re-adopts through
the same path: new certificate, then `MemberUpdate` of the peer URL through the
healthy quorum, then the new node and address projected, then the member
operator rewrites the bootstrap file and the pod's gate starts etcd on the new
address. The certificate comes first because the member must never start on an
address its certificate does not cover; `MemberUpdate` comes before the
projection because the quorum must know the new peer URL before the member
dials out from it. A **hostPath** member re-advertises only when the *same
node name* returns with a new IP; a hostPath member whose node is gone, or
observed on another node, has no data where it is and stays the replace case
(#24). A quorum with a **single voter** cannot commit a `MemberUpdate` without
the member itself, so there the address is adopted first (letting the member
start) and the lagging peer URL is repaired on the next pass; the repair also
covers an interrupted run. Identity by peer URL survives a move: the member
list is matched by name for started members and, for an unstarted learner, by
its adopted *or* target peer URL, so a re-advertise does not orphan it.

**D12 — The peer SAN check is restored (I5).** Every member Service is
`externalTrafficPolicy: Local` and `--peer-skip-client-san-verification` is no
longer rendered. ADR-0032 D6 removed `Local` because `Cluster` made kube-proxy
SNAT peer connections to a masquerade address no certificate can name. With the
address now *always* the IP of the node the pod runs on, `Local` costs no
reachability, and it preserves the source address: member→peer traffic leaves
through the dialing node's SNAT (kindnet masquerade on kind; the VPC CNI's
external SNAT on AWS), carrying that node's IP, which is the adopted address
and the IP SAN of the dialer's certificate; the connection arrives at the
peer's node with its source intact. The CA chain and `--peer-client-cert-auth`
keep authenticating peers as before; the source-address name match is simply
back on. A quorum that cannot form, replace, move and re-advertise with the
check on, on kind or AWS, is a defect to report with the handshake error and
the observed source address — not a reason to reinstate the skip. *Verified on
kind (2026-11-12):* the full clean-slate chain — create, scale, re-advertise,
consumer, replace, destroy, multi, pvc — ran 341 assertions with 0 failures,
every member Service `Local` and no pod carrying the skip flag; no handshake
was rejected. AWS verification is the supervisor's cue point.

**D13 — The density cap is retired (consequence of D10).** `--max-members-per-node`
cannot be enforced without selecting nodes and is removed from the control
operator, the kind overlay and the AWS deploy. In its place every member pod
renders a *preferred* pod anti-affinity on the member label, topology key
`kubernetes.io/hostname`, across namespaces — a soft spread that the scheduler
and Karpenter honour but that never blocks a launch. ADR-0030 D6's density-aware
`selectNode` and hard cap are superseded; its rationale (fsync contention) is
unchanged and is now a preference, not a guarantee.

**D14 — Zones by construction, with no node-count dependency (I6, I7).** Zone
choice reads `Dataplane.status.zones` (subnets) and the zones the cluster's
other members hold, nothing else; a zone with zero nodes is eligible, and the
Dataplane readiness probe no longer demands a Ready schedulable node (a plane
that scales from zero is placeable). Under `clusterZone`
`spec.zone == pod node zone == advertised node zone` holds because the
advertised node *is* the pod's node; `PlacementVerified` is still computed from
observation and remains the validator, with `AnchorZoneMismatch` kept as a
defensive observed reason. The AWS data planes run **one dynamic, unpinned
`eqo-member` NodePool** over all three subnets (WhenEmpty consolidation, the
fleet's `expireAfter`); there are no static pools and no anchor label. It also
hosts the plane's operator and Load Balancer Controller pods. Static pools
could not have served here anyway (V4: they launch no demand nodes).

**D15 — Correlated moves are a known limit.** `MemberUpdate` needs a healthy
quorum, so re-advertising one member of three is supported and two members
moving at once — for example synchronized node expiry across planes — is a
quorum-loss scenario that re-advertise cannot repair: with two members down no
quorum can commit the peer-URL change. The operator reports it and waits; it
does not guess. Coordinating node disruption across planes and giving members a
stable identity that survives a node's IP (DNS) are tracked as #24 and #40.

**D16 — The adopted node and address are one field, `Member.spec.advertisement`
(Chunk 8).** The two flat spec fields `nodeName` and `advertisedAddress` are
replaced by one grouped field, an API-shape change with no behavior change:

```yaml
spec:
  advertisement:          # the control operator's AGREED advertisement
    address: 10.22.79.219 # IP the quorum agreed to; the cert SAN covers it; the etcd peer URL uses it
    nodeName: i-096d...   # the node that address belongs to (hostPath pin, cleanup placement)
status:
  nodeName: i-096d...     # unchanged: the member operator's OBSERVATION of the scheduled pod
  nodeIP: 10.22.79.219    # unchanged
```

*Why the grouping.* `status.nodeName`/`nodeIP` are the member operator's
**observation** of where the pod landed. `spec.advertisement` is the control
operator's **decision**, written only *after* the serving certificate covers the
address *and* etcd's member list carries the peer URL (`MemberAdd` at join,
`MemberUpdate` at re-advertise). They differ exactly when a pod is pending
adoption or has moved, and that difference is what gates etcd's start (the gate
of D10 waits until `advertisement.address` equals the pod's node IP). The
Kubernetes precedent is `pod.spec.nodeName` (a binding decided by another
controller) against `pod.status.hostIP` (an observation). The flat names read
like observations; the grouped name says what the field is.

*Shape.* `advertisement` is optional: absent means not yet adopted — the pod
exists, unpinned, and etcd waits. When present, `address` (at most 45
characters) and `nodeName` (at most 253) are both required and non-empty, which
replaces D10's CEL pairing rule. kube-api-linter chose the Go shape: a value
struct with `omitzero` (the zero value is not a valid advertisement, so a
pointer is not needed under the `WhenRequired` preference). The control
operator may replace the whole advertisement (re-advertise, D11) and never
blanks it once set (`mergeMemberSpec`). `EtcdCluster.status.memberStatuses[].advertisedAddress`
is the control operator's own status and is unchanged. There is no conversion
shim: the API is v1alpha1 and the fleets are re-created from a clean slate.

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
− *(Amendment)* No node is kept warm: a plane can scale to zero and the first
  member pod in a zone launches the node. The cost is latency — a founding or
  joining member waits for a launch (about three minutes on AWS) and then for
  the kubelet to project the bootstrap file into the running pod (up to about a
  minute) — and the suites' wait budgets are padded for it.
− *(Amendment)* Existing members' pods restart once on upgrade (the pod
  template changed: Local, no skip, the bootstrap gate) — the same class of
  event as #13.
− *(Amendment)* A node IP change now moves a member's address instead of
  requiring replacement, bounded by D11's single-voter order and D15's
  correlated-move limit; a hostPath member whose node is gone is still a
  replacement (#24).
− *(Amendment)* The soft anti-affinity of D13 is a preference: a plane with one
  node (kind) packs members onto it, and the AWS dynamic pool may co-locate
  members when Karpenter bin-packs.
− The `NoZoneCompatibleSpare` blocked path cannot occur on the real fleet
  (every plane registers all three zones), so it is covered by unit and
  envtest specs only.
− Five-member topologies need multi-member planes and are not supported by
  the current one-member-per-plane API (#23); `Member` admission does not yet
  enforce `zone` immutability beyond the merge convention (#41).

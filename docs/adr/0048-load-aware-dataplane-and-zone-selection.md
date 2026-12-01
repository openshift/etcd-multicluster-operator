# ADR-0048: Load-aware Dataplane and zone selection, and Member owner provenance

- **Status:** Accepted 2026-12-01 (CP-A kind and CP-B/C AWS density
  witnesses complete)
- **Date:** 2026-11-30
- **Work items:** #53 (this decision); #54 (cross-namespace quorum
  identity, built on D3); #24 (reactive member replacement, boundary in
  D4); #59 (proactive Dataplane/zone availability probing, boundary in
  D4)
- **Amends:** [ADR-0039](0039-control-owned-placement.md) (candidate
  selection orders by `(plane, zone)` load before the name tie-break,
  retiring pure name-order founding/replacement);
  [ADR-0036](0036-etcdcluster-failure-domain-policy.md) (D5's zone
  assignment: `cluster` assigns `Member.spec.zone` opportunistically on
  zoned planes); [ADR-0027](0027-dataplane-resource-and-evacuation-semantics.md)
  (`status.zones[].members` lands beside `status.members`);
  [ADR-0043](0043-nlb-pool-and-operator-assigned-endpoint-ports.md)
  (retires the single-plane density skew its Results recorded);
  [ADR-0047](0047-openshift-launch-path-rosa-hcp-site-binding-mixed-control-fleet.md)
  (D5: `dp0-rosa`-first now rides the load-aware tie-break, not pure
  name order)

## Context

The #36/#43 density run (ADR-0043) put 110 one-member quorums on the
fleet and exposed three placement facts:

- **Every one-member quorum landed on `dp1`.** Both selection paths —
  founding (`initialTarget`) and gap/version replacement
  (`pickReplacement`) — sorted Ready planes by name and took the first,
  so the 110 single members stacked onto one plane (the run needed
  `dp1`'s member NodePool cap raised 8 → 12 to fit; the fleet's other
  planes stood empty). Three-member quorums fanned out only because the
  distinct-plane policy forces the first three names.
- **`chooseZone` always took `az1`.** Under `failureDomain: clusterZone`
  the zone pick was `offered[0]` — alphabetical — so members of
  different quorums on one plane piled into the same AZ; under
  `failureDomain: cluster` `Member.spec.zone` stayed empty and Karpenter
  bin-packed pods onto whatever AZ nodes already existed. Neither policy
  spread load across availability zones.
- **A projected `Member` carried no cross-cluster provenance.** Native
  `metadata.ownerReferences` cannot cross clusters (the data plane's
  garbage collector resolves owners against the *local* API server and
  would delete a `Member` naming a remote `EtcdCluster`), so nothing on
  a shared plane could say which management cluster — or which hub
  namespace on it — owned a member. #54's cross-namespace and cross-hub
  quorum identity needs exactly that key.

The load inputs to fix the first two already half-existed:
`Dataplane.status.members *int32` counts every `Member` on a plane
across all hubs (a 30 s `MemberList` poll plus watch events), but per
zone there was nothing, and a burst of same-batch creations could all
read `0` before their `Member`s projected (G9: selection runs before
`ensurePKI`/`projectMembers`).

## Decision

### D1 — `Dataplane.status.zones[].members *int32`, beside `status.members`

The Dataplane reconciler's existing member count gains a per-zone
breakdown, populated in the same poll, across every hub sharing the
plane. A `Member`'s zone is its immutable `spec.zone` when set, else
the `topology.kubernetes.io/zone` label of its scheduled node
(`status.nodeName`, resolved by a lazy `NodeList` read only when some
member lacks `spec.zone` — the plane RBAC already grants `nodes
get;list;watch`). The counts are `nil` while the plane's API cannot be
read (`Ready=False`, preserving `{id, name, subnets}`) and `0` when
reachable with no member in that zone. Kubeconfig-profile planes
(kind, the ROSA member plane) report no zones and stay eligible under
the `cluster` policy.

### D2 — One reverse-sort `(plane, zone)` candidate queue for founding,
growth, gap and version replacement

`initialTarget`, `pickReplacement` and `chooseZone` collapse into one
pure evaluator over a candidate queue of `(plane, zone)` slots. The
queue excludes non-`Ready`, deleting, held and retiring planes, and —
under `clusterZone` — zones a surviving member already holds; under
`cluster` a zone held by this quorum's own member is a soft overlap,
sorted last, not an exclusion. The queue is **reverse-sorted** so the
best candidate pops from the tail in O(1), ordered by:

> `quorumZoneOverlap` ASC → `planeLoad` ASC → `planeZoneLoad` ASC
> (0 when unzoned) → `fleetZoneLoad` ASC (0 when unzoned) → `plane`
> ASC → `zone` ASC

so load decides and the names only break ties. Worked example (12 ×
1-member over `dp1..dp4` × `2a..2c`): the pops are
`(dp1,2a), (dp2,2b), (dp3,2c), (dp4,2a), …` — at every step the
per-plane delta is ≤ 1 and the per-AZ delta is ≤ 1. The unzoned-plane
zeros for `planeZoneLoad`/`fleetZoneLoad` keep a kubeconfig-profile
plane from being starved by zoned planes at equal `planeLoad` (the
mixed ROSA+EKS fleet: pilot A still founds onto `dp0-rosa`, which also
wins the name tie-break at equal load).

`failureDomain: cluster` on a plane with reconciled `status.zones`
assigns `Member.spec.zone` **opportunistically** — the chosen slot's
zone — while unzoned planes stay eligible with `Zone: ""`.
`observeZones` returns `(qm.Spec.Zone, "")` under `cluster` (it
returned `("", "")` before), so `status.placement.current[].zone` and
`target[].zone` carry the assignment from pass 1 with zero status
churn and no extra plane API calls. `PlacementVerified` still checks
`DistinctPlanes` only — the opportunistic zone is a spread input, not a
verified invariant.

The load itself is read through a **shared-plane truth plus unprojected
delta**: `load(P) = max(status.members(P) + unprojectedTargets(P),
allLocalPlacements(P))`, per plane and per zone, where
`unprojectedTargets` counts this hub's `Target \ Current` admissions.
Foreign hubs' members are covered by the plane-read status; a burst of
same-batch creates on this hub is covered by the unprojected delta;
`allLocalPlacements` bounds both against a stale status. Selection
passes serialize on the `EtcdCluster` reconciler's `placementMu`
(acquired only when selection actually runs — a settled quorum's
steady pass takes the fast path: no lock, no `EtcdClusterList` read, no
status write).

Settled quorums never move: `needsPlacementChange` returns the current
target unchanged unless a current plane is deleting, not `Ready` or
missing, or `spec.members` rose — ADR-0039's stability rule, unchanged.

### D3 — `Member.spec.owner {clusterID, namespace, name, uid}`, immutable

Projected `Member`s carry explicit cross-cluster provenance in an
optional spec struct — never in `metadata.ownerReferences`, which the
plane's garbage collector would resolve locally and delete. The
control operator stamps it on every created `Member` and in-place
successor:

- `clusterID` — the management cluster's `Namespace/kube-system`
  `metadata.uid` (the standard Kubernetes cluster-ID convention), read
  once at startup through `mgr.GetAPIReader()` (uncached, so
  `--watch-namespace` scoping cannot hide it) with least-privilege RBAC
  (`namespaces`, `resourceNames: [kube-system]`, `get`). Every
  Kubernetes and OpenShift cluster carries it for its lifetime; it
  identifies the source cluster without exposing any control-plane
  network endpoint onto shared data planes, needs **zero CLI flags and
  zero deploy-script changes**, and is the same value every hub on one
  management cluster stamps — the key #54's cross-hub ownership
  comparisons (`m1.Spec.Owner == m2.Spec.Owner`) build on.
- `namespace`, `name`, `uid` — the owning `EtcdCluster`'s identity
  (the uid distinguishes incarnations and cross-hub collisions of one
  namespace/name).

The member operator's validating webhook requires all four fields when
`owner` is set (`name` must equal `spec.quorumName`) and freezes
`spec.owner` for the member's life, like every identity-pinning field.
An in-memory or unpersisted `EtcdCluster` projects no owner (the
struct stays zero under `omitzero`), so test fixtures never violate
the grammar.

### D4 — The availability boundary stays `Ready=True` + non-deleting

The queue's eligibility input remains what ADR-0039 used: a Dataplane
that is `Ready=True` (its API answered the member poll) and not
deleting. `Ready` still means API reachability only — it does not
check the plane's `member-operator` Deployment or webhook health, node
or zone schedulability, and it does not debounce transient blips.
Proactive plane/zone operational availability probing is tracked
separately in **#59** (so *new* placements avoid impaired targets), and
reactive replacement of already-settled members is #24's
quorum-loss-guarded work; neither is silently absorbed here.

## Alternatives considered

- **Read load only from the local `EtcdClusterList`** (the issue's
  original text). Misses foreign members placed by another hub sharing
  the planes, and misses nothing else — rejected for the shared-plane
  truth.
- **Read load only from `Dataplane.status`.** A same-batch burst reads
  all zeros before projection and piles onto one plane (G9); the
  unprojected delta under the selection mutex covers it without
  double-counting once status catches up.
- **Keep name order, add a per-plane member cap.** A cap needs a
  number per fleet shape and refuses rather than spreads when crossed;
  load-aware selection needs neither. Rejected.
- **Always assign `Member.spec.zone` under `cluster`.** Would break
  unzoned planes (kind, kubeconfig-profile ROSA), which cannot report
  zones; opportunistic assignment keeps them eligible.
- **A cluster-ID flag or the API server endpoint as `clusterID`.** A
  flag is one more deploy surface for no benefit; an endpoint leaks
  control-plane network topology onto shared data planes. The
  `kube-system` Namespace uid is universal, immutable and free.
- **`metadata.ownerReferences` for provenance.** Cross-cluster owner
  references are garbage-collected by the plane's own controller
  manager (ADR-0027's analysis); the Member would be deleted.

## Consequences

+ 1-member and 3-member quorums alike spread evenly across Dataplanes
  and availability zones: the 110-quorum density run's expected shape
  is 27-28 members per plane over four planes and 36-37 per AZ over
  three, with `MEMBER_DYNAMIC_MAX_NODES=8` untouched on every plane —
  ADR-0043's temporary `dp1` cap bump is retired (its harness
  instructions removed).
+ Harness suites read placement from `status.placement.current` and
  per-plane/per-zone counts from the Dataplane status; nothing assumes
  a name-ordered founding set anymore (the ROSA pilots keep
  `dp0-rosa`-first only as the tie-break their image sources need).
+ Selection cost stays a steady-pass fast path; the lock and the
  fleet-list read happen only when a quorum actually (re)selects.
− The spread is only as good as the load inputs: a plane whose status
  is up to 30 s stale is corrected by the unprojected delta and the
  `allLocal` bound, but a foreign hub placing through its own stale
  view can still oversubscribe a plane transiently (self-corrects on
  the next poll; no correctness impact, only placement evenness).
− `cluster`-policy zone assignment on zoned planes is opportunistic
  and unverified: `PlacementVerified` still asserts `DistinctPlanes`
  only, so a zone pile-up under `cluster` is a spread defect, not a
  policy violation.
− `spec.owner` is advisory metadata today: nothing acts on it until
  #54 builds identity comparisons on it, and members created before
  this change carry none (the field is optional and stays empty).

## Live Verification

| Witness | Fleet & Shape | Result | Key Spread & Provenance Numbers |
|---|---|---|---|
| **CP-A (`kind`, 2026-11-30)** | Clean-slate 5-cluster `kind` fleet (`mgmt + dp1..dp4`, unzoned kubeconfig planes); full 16-step chain (`make e2e`, `e2e-multi`, `e2e-pvc`, `perf-smoke`) | **16/16 steps `rc=0`, `704 PASS / 0 FAIL`, zero retries** | `multi.sh` 3×3-member spread `dp1=3, dp2=2, dp3=2, dp4=2` + 1-member scratch placed off busiest `dp1` + 2nd `--watch-namespace=hub2` operator stamped identical `clusterID` with `namespace=hub2`; `admission.sh` proved `spec.owner.clusterID` matches `kind-mgmt` `Namespace/kube-system` `uid` and denied owner tamper; `throughput-smoke.sh` 8×1-member batch spread `2/2/2/2` across `dp1..dp4`. |
| **CP-B (`AWS EKS e2e`, 2026-12-01)** | 5-cluster EKS Auto Mode fleet `eqo-usw2` (`us-west-2`: `mgmt + dp1..dp4`, 3 AZs `2a/2b/2c`, `MEMBER_DYNAMIC_MAX_NODES=8` untouched on all 4 planes) | **`e2e-cluster` `358 PASS / 0 FAIL` (`rc=0`); `e2e-clusterzone` `100 PASS / 0 FAIL` (`rc=0`)** | `e2e-cluster` (`launch:one 26/0`, `operate:one 12/0`, `stop:one 22/0`, `launch:three 52/0`, `operate:three 14/0`, `stop:three 30/0`, `move 35/0`, `multi 46/0` with `dp1=3, dp2=2, dp3=2, dp4=2` and shared-plane evacuation off `dp2`, `verify` green); `e2e-clusterzone` (`eqo-three` on `dp1=us-west-2a, dp2=us-west-2b, dp3=us-west-2c`, `launch:three 58/0`, `stop:three 30/0`). |
| **CP-C (`AWS EKS density.sh`, 2026-12-01)** | `TARGET=110` 1-member `failureDomain: cluster` quorums in batches of `10` over `eqo-usw2-vip-{0,1,2}` (`50,50,10`), `HOLD_S=600`, **`limits.nodes=8` untouched on `dp1..dp4`** | **`density.sh` `35 PASS / 0 FAIL` (`rc=0`); `--drain` `4 PASS / 0 FAIL` (`rc=0`); `verify.sh` `rc=0`** | Founding spread: **`dp1=28, dp2=28, dp3=27, dp4=27`** (`sum=110`, gate `24..31`), fleet AZ totals **`us-west-2a=36, us-west-2b=38, us-west-2c=36`** (`sum=110`, gate `32..41`); post-churn (`10` deleted + `10` reused ports `2380..2389` on `vip-0`) per-`(plane, zone)` counts `dp1=28 (2a:10,2b:9,2c:9)`, `dp2=26 (2a:8,2b:9,2c:9)`, `dp3=28 (2a:10,2b:9,2c:9)`, `dp4=28 (2a:9,2b:9,2c:10)`; **peak worker nodes `dp1=3, dp2=4, dp3=3, dp4=3`** (cap `8`, vs ADR-0043's `dp1=12` cap bump); `Member.spec.owner.clusterID` `72f2db57-4db1-43ab-8ca4-dc98ae3d61d5` == `eqo-usw2-mgmt` `Namespace/kube-system` `uid`; 600 s steady hold `2207` ELB calls (`3.68/s` vs `3.67/s` expected), **`0` throttled, `0` errors**, reconcile `p50/p99 = 0.270 s / 14.322 s`. |

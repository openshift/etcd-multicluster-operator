# ADR-0043: NLB pool and operator-assigned endpoint ports — `spec.endpoint.port` removed, one allocator, listener tags as the store

- **Status:** Accepted 2026-11-19
- **Date:** 2026-11-18
- **Work items:** #36 (pool), #37 (ELB call budget)
- **Supersedes in part:**
  - [ADR-0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md)
    — D1's declared port and its `PortConflict` failure reason; D2's single
    fleet NLB (the operator now ensures a pool of them); D4's
    `--aws-nlb-name` (it is now the pool base) and its flag set; D7's
    single-NLB read helpers; and D11's "NLB pool inside the provider" path,
    which this ADR builds. D11's other path, sharding by operator instance,
    stays available and unchanged.
  - [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md) — D7's
    outcome: a collision no longer parks the newer quorum in `PortConflict`;
    it is re-assigned. D7's rule that the older object keeps the endpoint
    stands.

## Context

One control operator must front well over 50 `aws-nlb` quorums, keep its ELB
API traffic inside the account throttle at that density, and not need a
human to pick ports.

- **The listener quota is the wall.** Listeners per NLB are **50 and not
  adjustable**; NLBs per region are 50 (adjustable) and targets per NLB are
  3000 (live `service-quotas`, account 641875867446, us-east-2). Each quorum
  consumes exactly one listener (ADR-0031 D11), so one NLB fronts at most 50
  quorums.
- **Declared ports cannot pack.** Every quorum declared
  `spec.endpoint.port`, defaulted to 2379 by the CRD. Placing a quorum by
  free slot is then impossible: each NLB holds one listener on 2379, so 110
  default quorums would need 110 NLBs, more than the 50 per region. The
  suites worked only because each one pinned a distinct port by hand
  (launch 2379, move 2385, readvertise 2387, multi `BASE_PORT + 2i`, update
  2379/2381/2383), and ADR-0030 D7 parked a collision in `PortConflict`
  (`launch one` and `launch three` both asking for 2379). Packing requires
  operator-assigned ports.
- **The ELB API budget is smaller than it looks.** The throttle is per
  account per region, a token bucket: the non-mutating bucket holds 40 tokens
  refilling at 10/s, and a shared account-level bucket of 40 / 10/s covers
  every ELBv2 action, including calls the planes' Load Balancer Controllers
  make on the account's behalf (`elb-api-throttling.html`). A steady pass
  made about seven calls (DescribeLoadBalancers, ModifyLoadBalancerAttributes,
  DescribeTargetGroups, ModifyTargetGroup, ModifyTargetGroupAttributes,
  DescribeListeners, DescribeTargetHealth); at 110 quorums on a 30 s requeue
  that is about 26 calls/s against 10/s.
- **The provider was single-NLB end to end:** `Config.LoadBalancerName`, one
  provider mutex, `DeleteLoadBalancerIfEmpty(cfg)`, and a management IAM
  policy scoped to one named NLB.

## Decision

**D1 — `spec.endpoint.port` is removed from the API for every provider.**
The operator always picks the port and publishes the consumer URL in
`status.endpoint`; consumers, the harness's kind VIP and every suite read the
port back from there and nowhere else. `EndpointSpec` keeps `host` and
`provider` (the CEL host rule and `MinProperties` are unchanged: external
requires a host, aws-nlb does not). This is a reset, not a migration (the
project is pre-GA; the AWS fleet holds no quorum).

**D2 — One pure allocator serves both providers.**
`internal/endpointalloc` has no AWS or Kubernetes imports. `Pick(hosts,
range, owner, grow, maxHosts)` returns, in order: the slot the owner already
holds on any host; else the lowest-index host with a free port and its lowest
free port; else, when `grow` and fewer than `maxHosts` hosts exist, the
lowest missing index at the range's first port (a new NLB); else
`ErrExhausted`. For `aws-nlb` the hosts are the pool's NLBs and `grow` is
true; for `external` there is one host, `spec.endpoint.host`, and `grow` is
false.

**D3 — `--endpoint-port-range` bounds every pick.** Default `2379-2428`; the
kind harness uses `22379-22428` because the kind node's own etcd owns 2379.
For `aws-nlb` the range is the listener-port set of every pool NLB, so its
size is validated at startup to be at most 50. A narrow range (`2379-2381`)
lets the regression suite prove spill-over with seven quorums. Ports repeat
across NLBs.

**D4 — The NLB pool is named `<--aws-nlb-name>-<n>`.** `--aws-nlb-name`
becomes the pool base (at most 29 characters, validated at startup), giving
`eqo-vip-0`, `eqo-vip-1`, and so on. `--aws-nlb-max-pool` (default 10) bounds
growth; beyond it the quorum reports `PoolExhausted`. The management IAM
policy is scoped to `<base>-*`. Pool members are discovered by listing the
load balancers and filtering `^<base>-\d+$`; one found in a VPC other than
the configured one is rejected.

**D5 — The assignment store is the AWS listener tags** (`fleet`,
`etcdcluster=<quorum>`) for `aws-nlb`, and the published `status.endpoint` of
every live EtcdCluster on the host for `external`. `status.endpoint` is the
fast path and is verified against the tags whenever the pool snapshot is
rebuilt. Assignments are sticky: an existing tagged listener always wins, and
**nothing is ever rebalanced**, because moving a quorum changes its consumer
URL.

**D6 — Freed slots are reused, lowest first, and an empty NLB is deleted.**
Lowest-slot fill keeps NLB 0 rarely empty. An NLB whose listener count reaches
zero is deleted, so zero quorums means zero NLBs pool-wide.

**D7 — A pool lock covers list → pick → create, and nothing slower.** The
steady path takes no lock: a cache hit younger than ten minutes costs one
`DescribeTargetHealth`. The assign path refreshes the snapshot if it is
missing or stale, picks, creates the NLB if the pick says so (event
`NLBPoolGrew`), the target group and the listener, then updates the snapshot
and releases the lock before reading target health. The delete path holds the
lock for the listener delete and the empty-NLB delete (`NLBPoolShrank`) and
deletes the target group **outside** it, because its in-use retry sleeps up to
60 s. The lock is required once reconciles are concurrent (ADR-0044 D8). Any
ELB error on the steady path invalidates that quorum's cache entry.

**D8 — Conflicts become reassignment.** The collision key is the published
`status.endpoint`, for every provider pair. Inside one operator the lock makes
a collision impossible. Two operators sharing one external host (the kind
harness's second hub on the mgmt node IP) can race a first pick; ADR-0030 D7's
rule decides it, the older object keeps the endpoint, and the newer one
re-picks on its next pass, excluding the taken port (event
`EndpointReassigned`). Exhaustion is reported as `EndpointPortsExhausted`
(external) or `PoolExhausted` (aws-nlb); `PortConflict` no longer exists. A
`spec.endpoint.host` change on an external quorum re-assigns it on the new
host. A listener whose tag and port disagree is a `ProviderError`.

**D9 — The ELB call budget is one call per steady pass.** `DescribeLoadBalancers`
and `DescribeListeners` run only when the snapshot is built;
`ModifyLoadBalancerAttributes`, `ModifyTargetGroup` and
`ModifyTargetGroupAttributes` become check-then-set (a describe, and a write
only on drift; the create path writes once with no describe); the delete path's
`DescribeTags` is batched at 20 listener ARNs; the SDK retries in adaptive
mode with six attempts. The only steady call is `DescribeTargetHealth`, about
110 / 30 s = 3.7 calls/s at 110 quorums, against the 10/s bucket shared with
the LBCs.

**D10 — The pool is observable.** The metric
`etcd_multicluster_aws_elb_api_calls_total{operation,outcome}` (outcome
`success`, `throttled` or `error`) counts every ELB API attempt;
`etcd_multicluster_aws_nlb_listeners{load_balancer}` and
`etcd_multicluster_aws_nlb_pool_size` expose utilization. The `EndpointReady`
message names the slot (`endpoint … (eqo-vip-1, listener 7/50): all 1
registered targets are healthy`).

**D11 — An `external` VIP owner reads the port from `status.endpoint`** instead
of declaring it: the contract the kind VIP (`harness/vip/vip.sh`) adopts with
this change, and the one an IaC NLB or HAProxy owner follows in production.

## Alternatives considered

- **Spec-declared ports with first-fit by slot.** Cannot pack: with the
  default 2379 every quorum collides on the first NLB's only free port.
- **Hybrid: pinned ports where declared, assigned where not.** Two code paths,
  and pinning is exactly what made `launch one` and `launch three` collide.
- **One NLB per quorum.** Hits the 50-per-region NLB quota at the 51st quorum.
- **Shard by operator instance** (ADR-0031 D11's first path). Needs a
  human-partitioned fleet and one operator per 50 quorums; it stays supported
  but is not the product path.
- **Rebalancing quorums across NLBs.** Moves a consumer-visible URL.

## Consequences

- One operator fronts quorums across up to `--aws-nlb-max-pool` NLBs (500
  quorums at the defaults), spilling to NLB #2 at the 51st and NLB #3 at the
  101st.
- The harness sets no port anywhere. The kind harness gains coverage of the
  allocator for free (external quorums on the shared VIP pick, free and reuse
  ports), and every suite that pinned a port reads it back instead.
- Limitations: a brand-new NLB is `provisioning` for 2-5 minutes, so the
  quorum that triggers it reports `TargetsUnhealthy` / `NoTargets` meanwhile;
  the density run's two growth quorums (#51, #101) reached `EndpointReady`
  once their NLB was active. A `CreateListener` refusal on a provisioning NLB
  (the requeue path) was not witnessed as its own event — recorded, not
  gated. ELB names and listener tags are
  keyed by the quorum name alone, so same-named quorums in two hub namespaces
  collide on `<quorum>-tg` and the `etcdcluster` tag (#54).
  Every one-member quorum lands on the first Ready plane in name order
  (#53). *(Amended by [ADR-0048](0048-load-aware-dataplane-and-zone-selection.md):
  #53's load-aware `(plane, zone)` selection spreads those quorums across
  every Ready plane, and the temporary `dp1` NodePool cap bump this run's
  supervisor step needed (8 → 12, OD-5) is retired —
  `MEMBER_DYNAMIC_MAX_NODES=8` stands on every plane, with the even plane
  and AZ spread gated in `density.sh`.)*
- The `EtcdCluster` CRD loses a field: a manifest still carrying
  `spec.endpoint.port` is rejected under strict field validation and pruned
  otherwise (asserted by the admission suite).

## Results

AWS fleet, us-east-2, profile `scuppett-dev`, 2026-11-19; control-operator
`ab31b95`, image
`sha256:022906e711d7c1811046b0876db4969ee8707a9a87bad0863365fe72127d5e88`.
Density run: 110 one-member quorums created in batches of ten, then a 600 s
hold. Every row is a gated assertion in `harness/aws/perf/density.sh` unless
marked otherwise.

| Claim | Bound | Measured |
|---|---|---|
| Listener packing | 50 listeners/NLB; NLB #2 at quorum #51, #3 at #101 | gated after every batch: `0\|50` → `0,1\|50,1` → `0,1,2\|50,50,1` → final `0,1,2\|50,50,10` |
| Distinct endpoints | 110 distinct (NLB, port), ports inside 2379-2428 | 110/110 distinct, all in range |
| Steady ELB load at 110 quorums | ≤10/s shared bucket; ~3.67/s expected (quorum/30 s) | **3.68/s** (2208 calls / 600 s); throttled 0, errors 0 |
| Slot reuse after a delete | freed ports reused lowest-first; nothing rebalanced | 10 new quorums took exactly 2380-2389 on `eqo-vip-0`; no other endpoint moved; pool shape unchanged |
| Delete-on-empty | zero pool NLBs with the last quorum | 0 `eqo-vip-*` NLBs and 0 target groups after the drain |
| `Dataplane.status.members` at density | every Ready plane reports, sum ≥110, no per-hub list cap | every Ready plane reported; sum 110; the CRD carries no `activeClusters` |
| `pool.sh` regression (3-port range, 7 quorums: 3/3/1, slot reuse, delete-on-empty) | green | 42/0 (CP-B leg 1) |
| Operator consumption at 110 concurrent rolls | none (harness runs without limits) | peak 578m CPU / 61Mi; 0 restarts across all waves |

Every member measured was PVC-backed (`etcd-gp3`); hostPath members were not
exercised at this scale. The skew that piles every one-member quorum onto the
first plane by name (#53) is what produced 110 members on one plane; the pool
and status claims above are independent of it. *(The skew itself is since
retired by [ADR-0048](0048-load-aware-dataplane-and-zone-selection.md)
(#53): load-aware selection spreads the 110 across every Ready plane,
and the density run re-witnesses without the `dp1` cap bump.)*

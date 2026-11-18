# ADR-0030: Multi-quorum data planes — pod-network members, dynamic NodePorts and one shared VIP

- **Status:** Accepted
- **Date:** 2026-11-09
- **Superseded in part:** [ADR-0043](0043-nlb-pool-and-operator-assigned-endpoint-ports.md)
  (#36) — D7's outcome: a collision on `spec.endpoint.host` + port no longer
  parks the newer quorum in `PortConflict`; `spec.endpoint.port` is gone and
  the operator re-assigns the newer quorum's port (event
  `EndpointReassigned`). D7's rule that the older object keeps the endpoint
  stands. D3's per-quorum bind port is now the port in `status.endpoint`,
  not a declared one, and D4's listener port likewise
- **Superseded in part:** [ADR-0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md)
  — D4's harness-owned NLB and per-target NodePort registrations for the
  **client** path (targets are now member pod IPs on 2379, registered by
  the planes' Load Balancer Controllers). D1/D2, D3, D5–D8, the peer
  path, the certificate-SAN contract and `status.endpoints` stand (#35)
- **Superseded in part:** [ADR-0036](0036-etcdcluster-failure-domain-policy.md)
  (#8 rework, D10/D13) — D6's density-aware `selectNode` and hard
  `--max-members-per-node` cap: the control operator no longer selects nodes
  (the address is adopted from the scheduled pod), so the cap is retired and a
  soft pod anti-affinity spreads members instead. The `externalTrafficPolicy:
  Local` rationale (see "What the implementation taught" #1), superseded for a
  time by ADR-0032 D6, is restored (ADR-0036 D12). Taught items #2 and #3 (the
  withheld `initialCluster`) now describe a shell Member whose pod already
  exists and waits at its gate (ADR-0036 D10).
- **Supersedes in part:** [ADR-0013](0013-mvp-dev-test-harness.md) and
  [ADR-0016](0016-mvp-operand-shape.md) — their `hostNetwork` member pods
  and fixed client/peer ports 12379/12380

## Context

ADR-0009 makes data-plane clusters a shared fleet: each hosts members of
many quorums, possibly owned by different hubs. The MVP operand shape
(ADR-0016) could not support that. A member was a `hostNetwork` pod
pinned to the plane's only worker and bound the node's own ports,
12379/12380 (ADR-0013 chose them because kind's kubelet etcd owns
2379/2380). Two members on one node therefore collided, and the endpoint
tier had the same one-per-quorum assumption: the kind VIP was one
`hostNetwork` HAProxy per quorum on port 22379, AWS had one NLB, target
group and listener per quorum with a fixed target port, and cluster
security groups opened the two fixed ports. Work item #5 asked for a
port/endpoint allocation design **or a move off `hostNetwork`**.

Two shapes were available:

- **Option A — partition the host ports.** Give each hub or quorum a base
  port (`--member-port-base`) and keep `hostNetwork`. Cheap, but it makes
  port allocation an operator responsibility shared across independent
  hubs; collisions become a coordination problem, not an impossibility.
- **Option B — pod-network members.** Move each member into the pod
  network, let the plane's API server allocate a NodePort per member
  Service, and have the member advertise `nodeIP:nodePort`. Endpoint
  identity stays the node IP, so no API or PKI concept changes.

**Steve chose Option B on 2026-11-09, unconditionally.** There is no
latency-spike gate on this decision: the in-kernel DNAT path is expected
to be negligible against the disk and TGW terms, and the peer-path delta
is recorded (D8) rather than gated.

## Decision

**Option B.** The member is a pod-network pod with a listen/advertise
split; the plane's API server allocates its two NodePorts; the endpoint
tier becomes one shared VIP per fleet with one listener per quorum.

| # | Decision | Rationale |
|---|---|---|
| D1 | **Pod-network members with a listen/advertise split.** The pod listens on `0.0.0.0:2379` (client) and `0.0.0.0:2380` (peer); it advertises `https://nodeIP:<nodePort>` for each. One NodePort Service per member, two port entries, `nodePort` omitted. | Removes host-port contention entirely: density is limited only by resources and D6. Standard etcd-behind-NAT shape; certificate SANs are unchanged (node IP + VIP host). The node IP remains the peer identity, so a node-IP change on restart still means member replacement. |
| D2 | **The plane's API server is the authoritative port allocator.** `nodePort` is omitted, so it is assigned synchronously from `--service-node-port-range`; the member operator reads it back and publishes `Member.status.clientNodePort`/`peerNodePort`. | Two hubs on shared planes cannot collide by construction: both go through the same allocator. No port partitioning, cross-hub coordination or operator allocation logic. kube-proxy never binds a NodePort (iptables/IPVS DNAT intercepts before any host daemon), so external squatters and TOCTOU windows are structurally impossible. The default range gives ~2,768 ports against ~6 per 3-member quorum. |
| D3 | **One shared HAProxy on kind.** A single `hostNetwork` HAProxy deployment on the mgmt node holds one `frontend`/`backend` section pair per quorum. The bind port is the quorum's declared `spec.endpoint.port`, sequential from the kind base 22379. | One process for the whole harness, and it emulates the shared-NLB AWS shape (one load balancer, many listeners). The image's reload-not-restart behaviour is preserved: `haproxy -sf` hands the listening sockets to the new master. |
| D4 | **One shared NLB on AWS.** One internal NLB per fleet in a member VPC (ADR-0010's durability rule), one target group and listener per quorum. The listener port is `spec.endpoint.port`; each target is registered with its own `Port` parsed from `status.endpoints`; health checks use `traffic-port`. | Steve's explicit call: many ports from one VIP/NLB minimise infrastructure and cost (an NLB is roughly $16/month plus LCU charges, and the per-account NLB quota stops scaling). The per-member NodePorts are unrelated to the listener port, so `traffic-port` health checks are mandatory. |
| D5 | **Security groups admit the NodePort range.** One rule `tcp/30000-32767` between member nodes (and from the NLB) replaces the per-port rules. | Covers every dynamically assigned port permanently. Fleet-internal CIDR only. The pre-#5 per-port rules are harmless leftovers until the next fleet rebuild. |
| D6 | **Density-aware placement.** *(Superseded by ADR-0036 D13: no node selection, no cap; soft pod anti-affinity.)* `selectNode` prefers the least-occupied Ready schedulable node and is sticky to the current node while it is Ready. A hard cap per node is the control-operator flag `--max-members-per-node` (default 2; 0 = uncapped). | etcd is fsync-latency-sensitive: pod networking removed the port constraint, not the disk-contention constraint. The cap is a correctness setting in production. kind has one node per plane, so the kind harness runs uncapped and measures the noisy-neighbour cost explicitly (see Consequences). |
| D7 | **Endpoint-port uniqueness is enforced at reconcile.** Two `EtcdCluster`s sharing `spec.endpoint.host` may not share `spec.endpoint.port`; the newer one gets `EndpointReady=False` with reason `PortConflict`. | There is no validating webhook for this relationship; a reconcile-time condition follows the existing condition pattern and is envtest-provable. The scan must be fleet-wide, so it uses an uncached read. |
| D8 | **The raft peer path traverses kube-proxy and conntrack**: member → `nodeIP:peerNodePort` → DNAT → peer pod. | Accepted with Option B on 2026-11-09. ADR-0028 measured the direct-path baseline; `harness/aws/node-probe.sh peer-path` re-measures peer RTT, WAL fsync and backend commit through the NodePort path and publishes the delta next to that baseline. In-kernel DNAT is microseconds. The replace, move and failover suites exercise conntrack during member churn. |

### What the implementation taught

Four details were not visible in the design and are now part of the
contract:

1. **`publishNotReadyAddresses: true` is required**, not optional, with
   `externalTrafficPolicy: Local`. A `Local` Service publishes no
   endpoints for a pod that is not Ready, and a founding member cannot
   become Ready before its peers can reach it: bootstrap deadlocks. The
   annotation makes the EndpointSlice carry not-ready addresses, which
   breaks the cycle. `Local` is kept because it preserves the source IP
   and matches the pinned-node advertise model (no second hop).
2. **The learner join is two-phase.** The control operator projects the
   Member **without** an `initialCluster`, waits for the member operator
   to create the Service and publish the peer NodePort, registers the
   learner, and only then re-projects the Member with the real
   `initialCluster`. The wait is one reconcile round because NodePort
   assignment is synchronous.
3. **`initialCluster` is optional on the Member spec** so it can be
   withheld for that first phase. When it is absent the member pod is not
   rendered; the operator requeues. A reconcile-side merge preserves a
   live bootstrap list only when the existing list is non-empty, so the
   withheld phase cannot overwrite it permanently.
4. **The hub is namespace-scoped.** The control operator's cache is
   restricted with `--watch-namespace`; the per-plane kubeconfig Secrets
   and the fleet-wide endpoint-port scan (D7) are read through an
   uncached API reader because they live outside that namespace.

### Shared blast domain — accepted

One HAProxy (kind) and one NLB (AWS) serve every quorum. A VIP failure is
therefore a failure of every quorum's consumer path at once, even though
each quorum's data plane is independent. This is accepted to keep the
endpoint tier at one load balancer per fleet rather than one per quorum.

The kind multi suite drills it: with writers on three quorums, the shared
VIP is scaled to zero for 15 s and then restored. **Every writer lost no
acknowledged write** (key-count gap check = 0), and the restore-to-first-
successful-read time was **576 ms, 595 ms and 618 ms** across the three
quorums. The AWS failover suite measures the same domain at the cue point.

### AWS cue-point results (2026-11-10, eqo fleet, us-east-2)

Measured on the live EKS fleet after the Option B rebuild (four quorums —
`eqo-three` on 2379 plus three suite quorums — on the three single-node data
planes, one shared internal NLB, allocator-assigned NodePorts):

| Result | Measured |
|---|---|
| Quorum coexistence | 4 independent quorums on shared planes through one NLB; zero NodePort collisions across quorums, planes and hubs |
| Failover (member held down 40 s) | new-connection exposure window 10.2 s (ADR-0029 floor holds); NLB marked the victim not-healthy at +12.0 s; longest client failure streak 228 ms (bound 5000 ms) |
| Isolation under churn (replace, move, failover) | zero data gaps and zero lost acknowledged writes on neighbour quorums; NLB target table equal to `status.endpoints` after each transition |
| Availability under churn | a retrying client may observe a small number of failed writes while another quorum's member is replaced on a shared single-node plane (0 and 4 of ~500 across two gated runs); recorded as the cloud profile — the gated integrity bar is zero data gaps, not zero failed writes |
| Peer-path and density | not re-measured at this closeout; D8 acceptance stands on the suite results above. Re-measurement moves to #35, where the endpoint tier becomes a first-class NLB architecture |

### Deferred AWS optimisation (deliberately not taken)

On EKS with the VPC CNI, pod IPs are routable across VPCs over the Transit
Gateway. A future AWS profile could therefore register member pod IPs
directly as NLB targets and/or advertise pod-IP peer URLs, removing both
kube-proxy and NodePorts from the data path. **Not taken now**: it would
introduce a second addressing model (node IP on kind and non-VPC-CNI
clusters, pod IP on AWS) and change the peer-identity and certificate-SAN
contracts. The NodePort model is uniform and its cost is measured, not
assumed (D8).

## Consequences

+ Member density per node is limited by resources and D6, not by port
  collisions; two hubs can share a plane without coordinating.
+ Port allocation is exactly the Kubernetes allocator; the operator has no
  allocation state to lose.
+ The endpoint tier is one HAProxy (kind) or one NLB (AWS) for the whole
  fleet, with per-quorum listeners and per-target NodePorts.
+ Failure-domain isolation and member replacement (ADR-0021/0027) are
  unchanged: the advertised address is still the node IP.
− Back-compatibility is intentionally not preserved. `hostNetwork`
  members at 12379/12380 cannot coexist with this shape; the running
  `eqo-three` fleet is rebuilt at the #7/#5 cue point. Quorums are test
  objects, so the cost is a rebuild, not a migration.
− **Current limitation:** co-located hubs share the cluster-scoped
  `Dataplane` objects and both write their status, so
  `status.activeClusters` can flap. The kind two-hub act proved placement
  and port allocation, not status ownership. Per-hub registries or a
  single status owner is the fix; tracked as a #5 follow-up.
− The shared VIP/NLB is a single blast domain (above). Accepted for cost.
− The raft peer path now includes kube-proxy and conntrack (D8). The
  delta is recorded by `node-probe.sh peer-path`; the pod-IP alternative
  is deferred, not rejected.
− kind has one node per plane, so the harness runs `--max-members-per-node=0`.
  That is a deliberate deviation from the production default of 2, and it
  is compensated by the density measurement: at K=3 members per kind node
  the smoke run measured WAL-shaped fsync 502–522 µs average and
  client-observed commit p50 17 ms, p99 21–24 ms. Those are kind numbers
  with no bounds; the cloud table is produced at the cue point.

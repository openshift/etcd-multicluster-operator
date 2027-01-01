# Multi-Cluster etcd Quorum Service — High-Level Design

**Status:** Draft v0.1 · **Date:** 2026-11-05 · **Owner:** S. Cuppett
**System:** `etcd-multicluster-operator` / API group `etcd-multicluster.managed.openshift.io` (ADR-0024)
**Contributors and agents** start at `AGENTS.md`, then `CONTRIBUTING.md`, `TESTING.md` and `REVIEW.md`. ADR-0051 describes the repository's agent-first structure and verification tiers. ADR-0059 defines the routine, branch and release profiles.

---

## 1. Summary

A Kubernetes operator that provisions and operates an **etcd quorum spanning
multiple independent OpenShift/Kubernetes clusters**: a **control-plane
cluster** runs the primary operator; **member clusters** (cloud or bare
metal) each host one etcd member of a shared quorum. One deployment model
covers both **zone-aware cloud clusters** (AWS same-region, distinct AZs) and
**on-prem clusters without zone awareness** (customer datacenters), differing
only in a *placement policy*, not in architecture.

Closest prior art, reused deliberately: k8ssandra-operator's
control-plane/data-plane split; etcd-druid's operand lifecycle; OCM
klusterlet / Konnectivity's outbound-agent security model. Nobody has shipped
this exact system; the differentiators are the failure-domain abstraction and
the RTT-driven tuning loop.

## 2. Goals and non-goals

**Goals**
- G1: One `EtcdCluster` CR reconciles a 3- or 5-member etcd quorum across
  member clusters, from one control-plane cluster.
- G2: Uniform security posture over untrusted networks: etcd peer + client
  mTLS is the boundary everywhere; underlay encryption optional.
- G3: Cloud profile enforces distinct AZs per member; on-prem profile
  enforces user-declared failure domains, or degrades **loudly**.
- G4: Day-2 as first-class: member replacement, rolling upgrade, backup/
  restore, certificate rotation, quorum-loss runbook.
- G5: Per-deployment tuning derived from **measured** inter-member RTT —
  never hardcoded timings.

**Non-goals (v1)**
- Cross-region / cross-continent quorums (same-region cloud or
  same-country DCs with measured RTT under the SLO only).
- Modifying etcd consensus (no witness/arbiter — unimplemented upstream).
- Automatic quorum-loss recovery (always gated + manual).
- Multi-tenant quota/billing integration (fleet-scale multi-tenancy IS in
  scope — see §13; billing/metering is not).

## 3. Architecture overview

```
                     CONTROL-PLANE CLUSTER (hub)
  ┌────────────────────────────────────────────────────────────┐
  │  EtcdCluster CR ──► QUORUM OPERATOR                         │
  │                     │ decompose        ▲ status/telemetry   │
  │                     ▼                  │                     │
  │              MEMBER AGENT GATEWAY ◄────┘  (outbound-only,   │
  │              (mTLS, per-cluster identity)   hub-initiated)  │
  │  PLACEMENT RESOLVER   PKI/CA CONTROLLER   OVERLAY CTRL(1)   │
  └───────┬──────────────────┬──────────────────┬───────────────┘
          │ projected         │ projected        │ projected
          ▼ desired state     ▼ certs (secret)   ▼ wg config
  ┌───────────────┐   ┌───────────────┐   ┌───────────────┐
  │ MEMBER CLUSTER│   │ MEMBER CLUSTER│   │ MEMBER CLUSTER│
  │  (cloud, AZ-a)│   │  (cloud, AZ-b)│   │ (on-prem DC-c)│
  │               │   │               │   │               │
  │ Member Agent  │   │ Member Agent  │   │ Member Agent  │
  │  └─ StatefulSet/PVC/Service (local reconciliation)        │
  │  └─ Etcd pod: etcd + wrapper + backup-restore + PROBER    │
  └───────┬───────┘   └───────┬───────┘   └───────┬───────┘
          └───────────────────┴───────────────────┘
              raft peer traffic: member ◄──► member
              etcd peer mTLS (quorum CA), direct private path
              or WireGuard overlay (on-prem, non-routable WAN only)

  (1) Overlay Controller instantiated only for on-prem deployments
      where member networks are not mutually routable.
```

Control flow is **hub-and-spoke with outbound agents**: member agents dial
the gateway, receive projected desired state, and report status. No inbound
firewall openings on member clusters; works behind NAT (bare-metal sites).
Raft peer traffic never flows through the hub.

## 4. Major components

| Component | Runs on | Responsibility |
|---|---|---|
| **Quorum Operator** | Control-plane cluster | Reconciles `EtcdCluster`; decomposes into per-member desired state; membership state machine (join/replace/remove via learner); exposes quorum health status |
| **Member Agent Gateway** | Control-plane cluster | Terminates outbound agent connections (mTLS, per-cluster SPIFFE-style identity); routes projected CRs down, status/telemetry up |
| **Member Agent** | Each member cluster | Registers with hub; applies projected state locally (StatefulSet, PVC, Service, Secrets); runs connectivity probes; reports status |
| **Placement Resolver** | Control-plane cluster (in operator) | Provider plugin resolving `EtcdCluster` placement intent to concrete scheduling constraints — see §6 |
| **PKI / CA Controller** | Control-plane cluster | Per-quorum CA created once by the operator and never regenerated (ADR-0015 amended, #36); cert-manager's CA Issuer issues peer + client certs with correct SANs (stable member endpoints), each checked to chain to the quorum CA before adoption; staged rotation |
| **Connectivity Prober** | Member cluster (sidecar) | Continuous RTT mesh + TLS handshake checks to peers; feeds tuning derivation and `QuorumHealthy` conditions |
| **Operand pod** | Member cluster | etcd + lifecycle sidecar (wrapper: validation/init), backup-restore sidecar (snapshot to object store, defrag, member ops) — modeled on etcd-druid |
| **Overlay Controller** | Control-plane cluster (on-prem only) | Orchestrates WireGuard mesh between members when the underlay cannot route between cluster CIDRs; measures and reports its latency penalty |

## 5. API model (CRDs)

**`EtcdCluster`** (hub-scoped) — the service instance:
```yaml
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
spec:
  topology:
    members: 3                  # or 5
    failureDomains: [fd-1, fd-2, fd-3]
  placement:
    mode: ZoneAware | Labeled | Degraded   # §6
  network:
    endpointType: NodeIP | LoadBalancer
    overlay: None | WireGuard
  security:
    caRef: ...                  # or operator-managed CA
    clientCertificatePolicy: ...
  tuning:                       # #15, ADR-0057: typed policy, no argument bag
    backendQuota: 8Gi           # omitted fields resolve the production baseline
    snapshotCount: 10000
    raftTiming: {...}           # creation-time heartbeat/election pair, ms
    resources: {...}            # requests (300m/600Mi baseline), optional limits
    priorityClassName: etcd-multicluster-member
    logLevel: Normal|Debug
    tls: {minVersion, cipherSuites}   # bounded; curve preferences always rejected
    minimumDataVolumeSize: 16Gi # fresh claims take max(template, floor, 2x quota)
    maintenance: Automatic|Disabled  # hub-coordinated defrag, leader last
  backup:
    storeRef: ...               # S3 / S3-compatible
```

**`MemberCluster`** (hub) — registration + capability report per spoke:
agent identity, provider (`aws|gcp|azure|baremetal`), zone labels present?,
routable peer networks?, measured egress.

**`Member`** (member cluster, projected from hub) — the local operand:
pod parameters, cert bundle refs, peer URLs, resolved placement constraints,
backup schedule.

Status conditions on all three: `AgentConnected`, `PlacementVerified`,
`QuorumHealthy` (with RTT p50/p99 and derived timings), `BackupRecent`,
`CertificateFresh`.

## 6. Failure domains: the cloud/on-prem unification

The core abstraction: **a member is pinned to a failure domain; the
Placement Resolver decides what a failure domain means.**

| Mode | When | Mechanism | Verification |
|---|---|---|---|
| **ZoneAware** | Cloud member clusters | `topologySpreadConstraints` on `topology.kubernetes.io/zone` + per-AZ machinepool/subnet pinning (ROSA subnets are AZ-scoped) | Operator reads actual node/pod zones; condition `PlacementVerified=False` if any two members share a zone |
| **Labeled** | On-prem with labeling discipline | User labels nodes (e.g. `etcd-multicluster.managed.openshift.io/failure-domain: rack-3` / `site-b`); members pinned by node affinity to distinct values | Operator requires the labels to exist and be distinct across members; missing label blocks placement, not warns |
| **Degraded** | On-prem without any labels | No pinning; member lands on any suitable node | Quorum runs, but status surfaces a **prominent warning**: failure-domain isolation NOT provided — this is a support-boundary statement, not a log line |

This keeps one operator, one CRD, one reconcile loop; only the placement
policy and its verification differ. Placement is declarative constraints +
loud verification — never bespoke scheduling logic.

## 7. Security model

| Channel | Protection |
|---|---|
| Member agent → hub gateway | Outbound-only TLS; per-cluster client certs (hub CA); SPIFFE-style identities; agent gets least-privilege projection of its own member's state only |
| Hub → member agent (projected state) | Same mTLS channel; secrets (member certs) distributed through it, never through a shared store |
| etcd member ↔ etcd member (raft) | **etcd peer mTLS with quorum CA — mandatory, non-configurable off** (`--peer-client-cert-auth`, trusted CA, cert SANs = stable member endpoints) |
| Client → quorum | Client cert auth (`--client-cert-auth`); per-consumer certs |
| Data at rest | Out of scope for etcd; document LUKS/dm-crypt/PV encryption requirement |

Principles: etcd's own TLS is **the** security boundary in every
environment; underlay encryption (AWS VPC Encryption Controls, customer VPN)
is defense in depth. Rotation is staged member-by-member so quorum never
drops. `--peer-auto-tls` prohibited. FIPS: RHEL/OpenShift FIPS-enabled nodes;
TLS layer is the future hybrid-PQC insertion point.

Pod security (ADR-0050): no pod either operator creates sets `runAsUser` or
mounts a directory shared across quorums. A PVC-backed member pod — the
production shape — carries no `securityContext`, `hostPath`, `hostNetwork` or
host port and admits under OpenShift's default `restricted-v2` SCC (Pod
Security Admission `restricted`) with no custom SCC; stale member data is
wiped inside the member's own pod, scoped to its own volume, never by a
cleaner pod. hostPath-backed members need `hostPath` access and are
dev-harness-only.

## 8. Network variants

**Cloud profile (reference: AWS, same region).** One VPC per member cluster
(BYO-VPC where ROSA requires), full-mesh peering (Transit Gateway when
members > 3). Members in distinct AZs via §6 ZoneAware. Peer traffic direct
over private path — intra-region peering is private though not
transit-encrypted by default, which peer mTLS makes moot. Endpoints: stable
internal per-member LoadBalancer or node IP; certs carry IP/DNS SANs.

**On-prem profile (3 customer DCs, same country).** Members reach each other
over the customer WAN (MPLS/dark fiber/VPN); treat links as untrusted — peer
mTLS covers it. If CIDRs overlap or NAT prevents routing, the Overlay
Controller builds a WireGuard mesh; its measured latency penalty must fit
the SLO or the deployment fails qualification. Endpoints: per-member
NodePort Services advertising the node IP, with IP SANs (pod IPs churn;
ADR-0030). MTU mismatch check is part of qualification.

**Both:** the Connectivity Prober measures the live RTT mesh; the operator
derives `heartbeat ≈ 0.5–1.5× RTT`, `election ≥ 10× RTT` (floored and
capped, identical across members), and refuses to shrink timings below
documented safety margins. Connectivity is a *verified precondition*, never
an assumed topology.

## 9. Operational flows (day-2 first-class)

The control operator's `decideWorkflow` orders the holds and authorizes
one disruptive workflow step per quorum per reconcile pass. Health
observation supplies fresh status independently of that authorization.
Membership, replacement and in-place finalizer gates requeue while they
wait. The member operator converges local resources and reports stale pod
templates for the hub to act on. [ADR-0058](docs/adr/0058-consolidated-hub-workflow-and-nonblocking-gates.md)

- **Bootstrap:** hub creates quorum CA → member certs → first member starts
  → others join as **learners**, catch up, are promoted (etcd-native, safe).
- **Member replacement:** new member joins as learner; only after catch-up
  and verification does the operator remove the failed member — never the
  reverse order. Sustained single-member failures are detected and replaced
  automatically, debounced per storage backing and gated on strict safety
  invariants (never under quorum loss, never a lone voter, never a
  correlated multi-member failure) — `SuggestOnly` and per-CR override
  included (ADR-0052, #24).
- **Rolling upgrade:** one member at a time; quorum health gate between
  steps. An in-place step is recorded on the `EtcdCluster` before its
  destructive write, so an operator restart mid-step resumes it on the
  member's retained data instead of losing it (ADR-0044, ADR-0050).
  Template drift rolls the same way, one member at a time with the leader
  last (ADR-0042 M9). The restart is recorded on the `EtcdCluster` before
  its UID-preconditioned pod delete. No further disruption of any kind
  starts until the member is proven back: a different Ready pod answering
  on its own endpoint as the recorded voter (ADR-0056, #68). Nothing
  releases the record without that proof. A member that never returns
  therefore holds automatic replacement and membership changes until a
  human escalates, and the quorum keeps serving on its majority meanwhile
  (ADR-0056 limitations I1 and C1, covered by the stalled-restart drill in #66).
- **Workload tuning and maintenance (ADR-0057, #15):** a small typed
  `spec.tuning` policy resolves to an immutable per-Member effective
  configuration — quota, Raft snapshot count, the creation-time timing
  pair, requests, a non-preempting priority class, log level and a
  bounded TLS policy — rendered as canonical flags on every launch.
  Fresh quorums run the HyperShift production baseline (8 GiB quota,
  10,000-entry snapshots, 300m/600Mi, TLS 1.2 floor); quorums predating
  the contract keep their legacy render until a workload field adopts
  the baseline, durably. Tuning changes roll through member replacement
  behind fail-closed guards (no quota reduction, no TLS lowering,
  bound-capacity and priority-class pre-flights, a tuning-flag canary
  before any disruption). The hub also coordinates leader-last
  defragmentation of healthy HA quorums past fixed thresholds
  (10 min / 100 MiB / 45%), serialized with every other disruptive
  phase; required curve preferences are represented and always
  rejected, never approximated.
- **Backup/restore (ADR-0055, amending ADR-0011):** policy from the hub,
  data never through it — and execution on the management cluster, not
  the data planes: the control operator runs per-quorum snapshot Jobs
  (an operand-image init container takes `etcdctl snapshot save` through
  the quorum VIP; the operator image uploads to S3 with SSE-KMS, prunes
  the retention tail, and reports `status.backup` plus a `BackupRecent`
  condition; on-demand snapshots ride the `backup-trigger` annotation,
  ADR-0034). Restore is creation-time and immutable (`spec.restore`):
  the control operator presigns a short-lived SigV4 download URL on the
  management cluster, the founding member restores it in its gate script
  (`--bump-revision 1000000000 --mark-compacted`), and the quorum grows
  `1 -> 3` through learner joins once healthy. Data planes stay
  cloud-IAM-free end to end (ADR-0046/0050). Restore drill
  (`make e2e-backup`) is part of qualification.
- **Certificate rotation:** staged, quorum-preserving, automated; alarms on
  expiry runway.
- **Quorum loss:** operator detects, reports `QuorumLost` with per-survivor
  raft telemetry, pauses every automatic response, and **never
  auto-recovers** (ADR-0005 stands). Recovery is
  `docs/runbooks/quorum-loss-recovery.md`: pause the quorum and survivor via
  the `etcd-multicluster.managed.openshift.io/paused` annotation, one-shot
  `--force-new-cluster` on the freshest survivor, then re-grow through
  learner joins (ADR-0052, #21; drilled release-blocking by
  `make e2e-recovery`). The system exposes the decision, not the button.
  While a drift-restart record stands, the floor judges the recorded voting
  roster. With no roster and no listing, it reads `Unknown` rather than
  lost. The record blocks re-growth until it is released. The runbook's
  Step 0a, its Step 4 record checks and its escalation boundary keep the
  quorum paused or as it is and escalate, rather than clear the record.
  The `make e2e-recovery` drill does not exercise that branch (ADR-0056).

## 10. Reference deployment profiles

| | Cloud (AWS) | On-prem (bare metal) |
|---|---|---|
| Member clusters | 3 ROSA/OCP, same region | 3 OCP on bare metal, 3 DCs |
| Failure domains | AZs (ZoneAware) | Site/rack labels (Labeled) or Degraded |
| Inter-member network | VPC peering, private | Customer WAN; WireGuard overlay if non-routable |
| Member endpoint | Fleet VIP (shared NLB) / member NodePorts | NodePort Services on the member node IP |
| Backup | S3 | S3-compatible (Noobaa/MinIO) or customer store |
| Underlay encryption | Optional (VPC Encryption Controls) | Customer VPN if desired |
| Inbound firewall on members | None (agents dial out) | None (agents dial out) |

## 11. Key decisions and rationale

1. **Hub-spoke with outbound agents** (not bidirectional API access):
   works behind NAT/firewalls, matches OCM/Konnectivity precedent, keeps
   member clusters closed.
2. **Failure-domain abstraction for placement** (not "zones" hardcoded):
   one operator serves cloud and on-prem; Degraded mode makes missing
   isolation a support boundary, not a silent risk.
3. **etcd peer/client mTLS mandatory** in all profiles: one security
   posture, independent of underlay trust, uniform compliance story.
4. **RTT-measured tuning, not constants**: per-deployment correctness;
   election/heartbeat derived from live probes with floors and caps.
5. **Learner-based membership mutations only**: the safe subset of etcd
   member operations; no `force-new-cluster` automation, ever.
6. **Reuse etcd-druid operand patterns** (wrapper + backup-restore sidecar)
   rather than reinventing member lifecycle; contribute upstream where close.
7. **Typed tuning policy, measured parity, hub-coordinated maintenance**
   (ADR-0057, #15): the workload posture is a small typed policy resolved
   in one place and rendered as canonical flags — never an etcd argument
   bag — with HyperShift's production values as the frozen baseline, a
   durable legacy/baseline adoption discriminator, fail-closed roll
   guards, and the defrag scheduler on the hub, leader last, with fixed
   thresholds.

## 12. Risks and mitigations

| Risk | Severity | Mitigation |
|---|---|---|
| WAN raft latency above SLO (on-prem variants) | High | Qualification spike per deployment; RTT precondition; refuse to deploy if over SLO |
| Correlated site failure (3 "DCs" sharing power/carrier) | High | Qualification questionnaire; Degraded-mode warning when unverifiable |
| Overlay latency penalty (WireGuard on non-routable WANs) | Medium | Measure in spike; SLO gate; prefer customer routable WAN |
| Cert rotation breaks quorum | Medium | Staged rotation design + drill in qualification |
| etcd member URL instability (pod churn) | Medium | Pod-network members advertise the pinned node IP via a NodePort Service (ADR-0030) + IP SANs |
| Operator split-brain (hub unreachable, members healthy) | Low | Quorum is self-sufficient; hub loss pauses management, not service |
| Upstream etcd witness never lands | Low | None needed — design assumes voters only |

## 13. Fleet model: many quorums, multiple control planes

Member/data clusters are a **shared fleet**: each hosts members belonging
to many quorums, and quorums may be owned by **different control-plane
clusters** (hubs). Implications:

- **Placement invariant unchanged:** every quorum still spreads its members
  across distinct member clusters/failure domains. A member-cluster outage
  therefore costs each affected quorum exactly one member — no quorum is
  ever killed by a single member-cluster loss, no matter how many quorums
  it carries.
- **Per-hub capacity partitioning (v1):** each controlling hub gets an
  explicit slice of each member cluster (node counts, failure-domain
  slots, members-per-node limits) recorded on the `MemberCluster` CR.
  Hubs place within their slice only. No cross-hub scheduler — that would
  reintroduce a distributed-coordination problem the design otherwise
  avoids. Re-partitioning is an administrative act.
- **Dedicated node class for members:** etcd is fsync-latency-sensitive;
  co-locating many members on one node invites disk contention and
  heartbeat misses. Quorum members run on a dedicated machinepool/node
  class and spread by a soft pod anti-affinity (the former hard
  `--max-members-per-node` cap is retired: the control operator does not
  select nodes, ADR-0036).
- **Sharing mechanics (ADR-0030):** members are pod-network pods, not
  `hostNetwork`. Each member's client and peer ports are Kubernetes
  NodePorts **assigned by the plane's API server** — two hubs on the same
  plane therefore cannot collide, with no operator-side allocation state
  or cross-hub coordination. A member advertises `nodeIP:nodePort`; the node
  its pod was scheduled to determines the advertised address, adopted by the
  control operator after scheduling, and a change of that node IP is
  re-advertised in place (ADR-0036), not replaced. Peers on different
  planes reach each other SNAT'd to the dialing node's IP; two members of
  one quorum on one plane (a same-plane replacement's overlap) connect
  pod-to-pod, so every member certificate also names its pod IP (ADR-0041).
  The endpoint tier is one shared L4 VIP per
  fleet (one HAProxy on kind; on AWS one internal NLB owned by the control
  operator, ADR-0031) with one listener/frontend per quorum. On AWS the
  operator creates each quorum's target group and listener, and renders a
  `TargetGroupBinding` per member so each plane's AWS Load Balancer
  Controller registers the member pod IPs on 2379; kind keeps the harness
  HAProxy and the `external` provider unchanged.
- **Namespacing:** `Member` resources are namespaced per quorum on
  the member cluster; hub agents project only their own quorums. A hub's
  operator cache is scoped with `--watch-namespace`; per-plane kubeconfig
  Secrets and the fleet-wide endpoint-port scan are read uncached. PKI
  remains per-quorum (§7), so cross-hub trust never arises.
- **Agent model under multi-hub:** a member cluster may host members owned
  by several hubs. Whether one agent multiplexes several hub connections
  or one agent runs per hub is an open design question (§15) — the
  registration/identity model in §7 holds either way.

## 14. Client exposure: surfacing quorums to hosted kube-apiservers

The primary consumers are **kube-apiservers of HyperShift hosted control
planes** running on management clusters. HyperShift supports this today
via **unmanaged etcd** (`spec.etcd.unmanaged`): the provider supplies an
HTTPS endpoint plus a clientSecret (`etcd-client.crt`, `etcd-client.key`,
`etcd-client-ca.crt`); the control plane operator wires these into the
kube-apiserver, OpenShift API server, and OAuth server. The provider —
this service — owns etcd certificate management and renewal, and the CA
bundle must span CA rotations.

**Binding constraints (verified):**
1. kube-apiserver fails over automatically among the endpoints configured
   in `--etcd-servers`, but the endpoint LIST is restart-gated: changing
   it requires restarting the API servers. The endpoint set must
   therefore be **stable across member replacement**.
2. TLS must not terminate at any load balancer: client-certificate mTLS
   is the security boundary (ADR-0003). This rules out L7/ALB
   termination; only L4 passthrough is acceptable.
3. AWS NLB `ip`-type targets may register addresses outside the NLB's VPC
   (peered VPCs, TGW, DX, VPN; RFC1918/RFC6598 ranges), so a member
   cluster's NLB can front its local member and be reached from peered
   management clusters. `instance` targets are same-VPC only.

**Exposure pattern (see ADR-0008 for the decision record):**

| Layer | Choice |
|---|---|
| Load balancing | **Client-side** (etcd clientv3 balancer) across all member endpoints; L4 NLB passthrough per endpoint; cross-zone LB disabled |
| Endpoint shape | One stable fleet VIP per quorum listener (an NLB in the operator's pool, ADR-0031/0043; the operator picks the listener port and publishes it in `status.endpoint`); members advertise `nodeIP:NodePort`, while the NLB's client targets are member pod IPs on 2379; member replacement retargets the target group through TargetGroupBindings, never the apiserver config |
| TLS | etcd client mTLS end-to-end; member serving certs carry the client-facing DNS names as SANs; LB is a dumb TCP pipe |
| HyperShift wiring | Operator creates/renews the `etcd-client` clientSecret in each hosted-CP namespace; dual-CA bundles during rotation |
| Scale path | An operator-owned NLB pool (`<name>-0..N`, ADR-0043): up to 50 listeners per NLB (the non-adjustable quota), one operator-assigned listener port and target group per quorum, lowest free slot reused first, a new NLB at the 51st quorum and each NLB deleted with its last listener; pod-IP targets on 2379 registered by the per-plane LBCs, `traffic-port` health checks; steady state costs one ELB call per quorum pass |

**Endpoint cardinality (RESOLVED, from `hostedcluster_types.go`):**
`UnmanagedEtcdSpec.Endpoint` is a **single string** (`^https://` pattern,
max 255 chars); there is no endpoint list. `EtcdSpec.ManagementType`
(Managed vs Unmanaged) is immutable after creation. The EtcdSharding
feature gate adds multiple endpoint+TLS *shards* (per-resource routing
via `--etcd-servers-overrides`, 1–10, immutable), but each shard is still
one endpoint — and shards only route kube-apiserver built-in types, not
CRDs or aggregated APIs. **v1 therefore fronts each quorum with ONE
stable VIP** (NLB, TCP 2379, targets = all members). Per-member endpoint
lists are not available in the consumer API; that limitation and the
watch-stream behaviour through the VIP are tracked as work items #25 and
#17.

**Endpoint placement — durability rule:** the endpoint tier must be at
least as durable as the data tier it serves. The fleet NLB lives in a
**dedicated VIP VPC** attached to the Transit Gateway, whose lifecycle is
independent of mgmt and of every member (ADR-0031 D9 — this supersedes
ADR-0010's "member cluster VPCs or a dedicated shared-services VPC"
wording; the VIP VPC's only tenant is the NLB). It is NOT
per-management-cluster: an NLB in management
cluster A serving hosted CPs on management cluster B couples B's data
path to A's failure. With TGW providing any-to-any reachability, the
fleet NLB is reachable from every management cluster, never changes
across hosted-CP moves, and is the single retarget point on member
replacement. Per-management-cluster NLBs are viable only if each
management cluster fronts the quorums its own hosted CPs consume —
acceptable, but adds fan-out retargeting and endpoint churn on moves.

**Hosted control plane mobility and inboard onboarding:**
- **Cross-management-cluster moves (repoint, not restore, ADR-0012):** with
  external quorums, moving a guest across management clusters means creating
  the new `HostedCluster` on the target with the SAME unmanaged-etcd endpoint
  and clientSecret — the new kube-apiserver starts against live, current data.
  Zero etcd RPO; RTO is control-plane provisioning; nodes reconnect via
  Konnectivity exactly as in today's move flow. Hard safety gate: the old and
  new hosted control planes must never run against the same quorum
  simultaneously — enforced by revoking the old hosted CP's client certificate
  before the new one is issued (#3, ADR-0012).
- **Onboarding existing `Managed` ROSA HCP clusters (one-way snapshot cutover,
  ADR-0054, #75):** moving an existing `HostedCluster` off inboard HyperShift
  `Managed` etcd uses a write-paused snapshot dump (`pausedUntil` + scaling the
  three API server deployments to zero), declarative DR restore (#6) onto an
  outboard `EtcdCluster` that satisfies HyperShift tuning, backup, metrics and
  PKI parity (#15, #6, #20, #19) and converges to full 3-member HA before
  customer API servers reactivate, followed by a one-way `Managed → Unmanaged`
  repoint and gated inboard teardown in `openshift/hypershift`. Live
  cross-cluster Learner+Takeover from inboard HyperShift etcd and live
  outboard-to-outboard takeover are out of scope (ADR-0054).

## 15. Work items

Open questions, sequencing, and planned work are tracked as GitHub
issues on this project (`openshift/etcd-multicluster-operator`), not in this
document. Known gaps that shaped the current implementation:

| Gap | Work item |
|---|---|
| kube-apiserver consumption of a quorum through one stable endpoint | #17 |
| Per-consumer client certificates (fencing for hosted-CP moves) | #3 |
| Member agent gateway replacing direct data-plane API access | #18 |
| PKI lifecycle: renewed-cert rollout, CA rotation, root of trust | #19 |
| Multi-tenancy coexistence on a shared data-plane fleet | #5 |
| Backup/restore (management-cluster S3/KMS snapshot Jobs, presigned restore; ADR-0055) | #6 |
| HyperShift-parity workload tuning and hub-coordinated maintenance (typed `spec.tuning`, Member effective configuration, leader-last defrag; ADR-0057) | #15 |
| Persistent volumes instead of hostPath | #13 |
| Real-infrastructure validation (EKS, OpenShift) | #2, #7, #9 |
| Placement heuristics; automatic replacement | #8, #24 |
| ROSA HCP `Managed → Unmanaged` etcd migration (snapshot cutover, tuning parity, full-HA gate; ADR-0054) | #75 |

## 16. Implementation history

| Milestone | Delivered | ADRs |
|---|---|---|
| M1–M6 | mTLS quorum across three kind data planes; rolling update with zero lost writes; clean destroy | 0013–0017 |
| M7 | Validating webhook rejecting etcd version downgrades | 0018 |
| M8 | 1↔3 scaling through learner joins and member removal | 0019 |
| M9 | Flip-back safety, stale-data auto-clean, generation guard | 0019 |
| M10 | OpenShift API conventions; `make api-lint` at zero findings | 0020 |
| M11 | One-swap member replacement; dead-retiree ordering; retired-plane janitor | 0021 |
| #4, #56 | Stale-data wipe in every member pod (founders too), no cleaner pods, OpenShift SCC/PSA posture; crash-safe in-place replacement (durable intent + retained-claim provenance) | 0050 |
| #65, #49, #61 | Agent-first repository architecture: context-budgeted `AGENTS.md`, two-tier skills, repo guards, three-tier verification with a mechanical selector and certified Tier-3 chain (hosted CI: #64) | 0051 |
| #71 | Official OCP release-payload operand: a composed amd64+arm64 index of verbatim per-arch etcd digests (mixed-arch quorums, one digest-pinned ref), an X.Y channel registry with `operand-pin.sh resolve`, graph-resolved update-suite act pairs (test tooling only), the pull secret as a private prerequisite | 0053 |
| #6 | Backup and restore: management-cluster S3/KMS snapshot Jobs with on-demand trigger and retention pruning, SigV4 presigned creation-time restore with restore-then-grow `1 -> 3` HA bootstrap, the data planes cloud-IAM-free | 0055 |
| #15 | HyperShift-parity workload tuning and hub-coordinated maintenance: the typed `spec.tuning` policy and the immutable Member effective configuration with the frozen production baseline, durable adoption, fail-closed roll guards, the tuning-flag canary preflight and the leader-last defrag scheduler; the `e2e-tuning` drill | 0057 |
| #83, #55 | Hub workflow arbitration, health observation independent of dispatch, and non-blocking membership and replacement gates | 0058 (Proposed) |
| #82 | Routine, branch and release verification profiles, fixture-safe kind suite order, and targeted AWS suite selection | 0059 (Proposed) |

Multi-tenancy on a shared data plane — pod-network members, API-server
allocated NodePorts, density-aware placement and one shared VIP fronting
many quorums — is implemented and proven on the kind fleet (ADR-0030,
#5). The AWS profile's cue-point run is the remaining verification.

Everything else this document describes — real-cloud qualification with
the new shape, consumer validation with a kube-apiserver, placement,
observability — is not implemented.

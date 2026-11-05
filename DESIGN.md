# Multi-Cluster etcd Quorum Service — High-Level Design

**Status:** Draft v0.1 · **Date:** 2026-11-05 · **Owner:** S. Cuppett
**Working name:** `quorum-operator` (system) / API group `quorum.io` (placeholder)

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
- G1: One `EtcdQuorum` CR reconciles a 3- or 5-member etcd quorum across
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
- Multi-tenant quota/billing integration.

## 3. Architecture overview

```
                     CONTROL-PLANE CLUSTER (hub)
  ┌────────────────────────────────────────────────────────────┐
  │  EtcdQuorum CR ──► QUORUM OPERATOR                          │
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
| **Quorum Operator** | Control-plane cluster | Reconciles `EtcdQuorum`; decomposes into per-member desired state; membership state machine (join/replace/remove via learner); exposes quorum health status |
| **Member Agent Gateway** | Control-plane cluster | Terminates outbound agent connections (mTLS, per-cluster SPIFFE-style identity); routes projected CRs down, status/telemetry up |
| **Member Agent** | Each member cluster | Registers with hub; applies projected state locally (StatefulSet, PVC, Service, Secrets); runs connectivity probes; reports status |
| **Placement Resolver** | Control-plane cluster (in operator) | Provider plugin resolving `EtcdQuorum` placement intent to concrete scheduling constraints — see §6 |
| **PKI / CA Controller** | Control-plane cluster | Per-quorum CA; issues peer + client certs with correct SANs (stable member endpoints); staged rotation |
| **Connectivity Prober** | Member cluster (sidecar) | Continuous RTT mesh + TLS handshake checks to peers; feeds tuning derivation and `QuorumHealthy` conditions |
| **Operand pod** | Member cluster | etcd + lifecycle sidecar (wrapper: validation/init), backup-restore sidecar (snapshot to object store, defrag, member ops) — modeled on etcd-druid |
| **Overlay Controller** | Control-plane cluster (on-prem only) | Orchestrates WireGuard mesh between members when the underlay cannot route between cluster CIDRs; measures and reports its latency penalty |

## 5. API model (CRDs)

**`EtcdQuorum`** (hub-scoped) — the service instance:
```yaml
apiVersion: quorum.io/v1alpha1
kind: EtcdQuorum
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
  tuning:
    rttPolicy: Auto             # derive heartbeat/election from probes
  backup:
    storeRef: ...               # S3 / S3-compatible
```

**`MemberCluster`** (hub) — registration + capability report per spoke:
agent identity, provider (`aws|gcp|azure|baremetal`), zone labels present?,
routable peer networks?, measured egress.

**`QuorumMember`** (member cluster, projected from hub) — the local operand:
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
| **Labeled** | On-prem with labeling discipline | User labels nodes (e.g. `quorum.io/failure-domain: rack-3` / `site-b`); members pinned by node affinity to distinct values | Operator requires the labels to exist and be distinct across members; missing label blocks placement, not warns |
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
the SLO or the deployment fails qualification. Endpoints: node IPs /
hostNetwork with IP SANs (pod IPs churn). MTU mismatch check is part of
qualification.

**Both:** the Connectivity Prober measures the live RTT mesh; the operator
derives `heartbeat ≈ 0.5–1.5× RTT`, `election ≥ 10× RTT` (floored and
capped, identical across members), and refuses to shrink timings below
documented safety margins. Connectivity is a *verified precondition*, never
an assumed topology.

## 9. Operational flows (day-2 first-class)

- **Bootstrap:** hub creates quorum CA → member certs → first member starts
  → others join as **learners**, catch up, are promoted (etcd-native, safe).
- **Member replacement:** new member joins as learner; only after catch-up
  and verification does the operator remove the failed member — never the
  reverse order.
- **Rolling upgrade:** one member at a time; quorum health gate between
  steps.
- **Backup/restore:** snapshot sidecar to object store (S3 or S3-compatible
  on-prem); scheduled defrag; restore drill is part of qualification.
- **Certificate rotation:** staged, quorum-preserving, automated; alarms on
  expiry runway.
- **Quorum loss:** operator detects, **never auto-recovers**.
  `--force-new-cluster` is a gated, runbooked, human-invoked operation that
  discards a member's data — the UI exposes the decision, not the button.

## 10. Reference deployment profiles

| | Cloud (AWS) | On-prem (bare metal) |
|---|---|---|
| Member clusters | 3 ROSA/OCP, same region | 3 OCP on bare metal, 3 DCs |
| Failure domains | AZs (ZoneAware) | Site/rack labels (Labeled) or Degraded |
| Inter-member network | VPC peering, private | Customer WAN; WireGuard overlay if non-routable |
| Member endpoint | Internal LB / node IP | Node IP (hostNetwork) |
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

## 12. Risks and mitigations

| Risk | Severity | Mitigation |
|---|---|---|
| WAN raft latency above SLO (on-prem variants) | High | Qualification spike per deployment; RTT precondition; refuse to deploy if over SLO |
| Correlated site failure (3 "DCs" sharing power/carrier) | High | Qualification questionnaire; Degraded-mode warning when unverifiable |
| Overlay latency penalty (WireGuard on non-routable WANs) | Medium | Measure in spike; SLO gate; prefer customer routable WAN |
| Cert rotation breaks quorum | Medium | Staged rotation design + drill in qualification |
| etcd member URL instability (pod churn) | Medium | Node IP/hostNetwork endpoints + IP SANs |
| Operator split-brain (hub unreachable, members healthy) | Low | Quorum is self-sufficient; hub loss pauses management, not service |
| Upstream etcd witness never lands | Low | None needed — design assumes voters only |

## 13. Open questions

1. Does the managed service need multi-tenancy (many quorums per fleet) in
   v1, or is one-quorum-per-fleet acceptable?
2. Client-facing surface: plain etcd gRPC, a proxy, or a Kubernetes API
   server facade (this choice shapes the product story)?
3. Should the hub gateway adopt Konnectivity itself (reuse) or a purpose
   gRPC channel (simpler)? Cost/benefit of reuse vs. dependency.
4. On-prem quorum CA root of trust: operator-generated, or anchored to the
   customer's PKI?

## 14. Build sequence

1. **Spike (decision gate):** hand-deployed 3-member quorum over the target
   networks (both profiles); RTT mesh, `etcdctl bench`, overlay penalty if
   applicable; kill criteria = p99 write latency vs. SLO.
2. **EPD + CRD schemas** (§5), placement resolver design detail (§6).
3. **MVP loop:** hub operator + agent + ZoneAware cloud profile, e2e on 3
   kind clusters (k8ssandra-style harness), then 3 ROSA clusters.
4. **On-prem profile:** Labeled + Degraded placement, WireGuard overlay
   controller, node-IP endpoints.
5. **Day-2 hardening:** rotation, restore drills, quorum-loss runbook,
   telemetry/alerting.

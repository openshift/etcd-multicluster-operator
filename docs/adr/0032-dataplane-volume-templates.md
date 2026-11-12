# ADR-0032: Dataplane volume claim templates — PVC-backed members, unpinned, uniformly Cluster-routed (D6 superseded by ADR-0036)

- **Status:** Accepted
- **Date:** 2026-11-10
- **Supersedes in part:**
  - [ADR-0016](0016-mvp-operand-shape.md) — member data on a hostPath
    directory is no longer the only operand shape. A data plane may now
    carry claim templates, and members created there run on PVCs; the
    hostPath default is unchanged for planes that carry none.
  - [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md) —
    its `externalTrafficPolicy: Local` rationale ("preserves the source
    IP and matches the pinned-node advertise model", ADR-0030 "What the
    implementation taught" #1) is superseded **for every member Service**:
    all members, whatever the backing, now use `Cluster` with a
    peer-listener SAN skip (D6). `Local` is not used anywhere. D1/D2,
    D5–D8 and the certificate-SAN contract stand.
    **Superseded in part by [ADR-0036](0036-etcdcluster-failure-domain-policy.md)
    (#8 rework, D10–D12): D6 is reversed — every member Service is `Local`
    again and the peer SAN skip is removed, because the advertised address is
    now always the pod's own node IP and a move re-advertises. The "advertisement
    becomes any live node" and "the control operator still selects a node at
    placement" statements in D3/D4 are superseded likewise: the address is
    adopted from the scheduled pod.**

## Context

The member operand stores its data on a host path under
`/var/lib/kubelet`, which on the AWS profile is instance-store NVMe —
chosen in #7 because it is an order of magnitude faster for `dsync`
writes than the EBS-backed `/var` (measured 172 µs vs 1792 µs per
2300-byte write). The same fleet destroys every member node by design:
`MEMBER_EXPIRE_AFTER=336h`, inside EKS Auto Mode's 21-day cap, so node
replacement is a scheduled biweekly event rather than an edge case. A
hostPath member on a replaced node loses its data completely and can
only be recovered through the replace flow (ADR-0021/0027).

Three forces make an alternative backing necessary:

- **Durability across node churn.** A volume that survives the node turns
  scheduled replacement from data loss into an unattach/reattach.
- **EKS Auto Mode ships no StorageClass.** The fleet must own one; the
  add-on it does provide is the EBS CSI driver
  (`ebs.csi.eks.amazonaws.com`), so gp3 is the available durable volume.
- **Storage is already immutable per member.** Projection keeps
  `dataDir` and image from the existing Member (`mergeMemberSpec`,
  ADR-0017's one-member-at-a-time roll discipline), so storage changes
  have a natural, already-sanctioned rollout path: replacement.

The trade is explicit: gp3 buys durability across node replacement and
costs fsync latency against instance-store NVMe. The instance-store
profile remains the default for kind and for planes that need the
latency; gp3 is chosen per data plane.

A mechanism found while implementing the member API is load-bearing for
the schema design: a CRD field cannot be `[]corev1.PersistentVolumeClaim`.
CRD structural-schema pruning reduces the embedded `ObjectMeta` of an
external type to an empty object, so a claim's name does not survive
admission and neither name-keyed list semantics nor CEL uniqueness can
work (verified against envtest). Both APIs therefore carry a local
item type, `{name, spec}`.

## Decision

**D1 — A data plane carries a list of claim templates.**
`spec.volumeClaimTemplates` is a list of `{name, spec}`, where `spec` is a
`corev1.PersistentVolumeClaimSpec`. The item type is local to each API
(`DataplaneVolumeClaimTemplate` on the Dataplane,
`MemberVolumeClaimTemplate` on the Member — same shape, no cross-import):
CRD schema pruning makes the name a list item property, so the list is
`+listType=map`, `+listMapKey=name`, MinItems 1, MaxItems 2. Two entries
leave room for a separate WAL claim without another API break.

**D2 — Only the `data` claim is honored today.** A claim named `data` is
the member's data volume, mounted at the in-pod `/var/lib/etcd-member`.
`wal` is accepted by the schema but rejected by control-operator
validation until #15 implements `--wal-dir`; any other name is rejected.
A PVC-backed member must carry a `data` claim.

**D3 — The PVC lives and dies with the member.** Claims are named
`<memberName>-<claimName>` (the StatefulSet convention), labeled like the
member and owner-referenced to the Member CR. There is no
`persistentVolumeClaimRetentionPolicy` knob: replaced members never
reuse a predecessor's data, and retention only offers stale-data joins.
For a PVC member the cleanup finalizer deletes the claims instead of
running the root hostPath cleaner pod, which removes that privilege from
the PVC path (#4).

**D4 — The template is stamped at creation and immutable for life.**
Projection copies the data plane's templates into the Member only when
the Member is created; `mergeMemberSpec` keeps `existing.VolumeClaimTemplates`
exactly as it keeps `dataDir` and image. A data-plane change therefore
affects only members created after it. Storage changes roll out through
member replacement (ADR-0021/#27), never in place — the same
one-member-at-a-time discipline as an image roll.

**D5 — hostPath remains the unspecified default.** With no templates a
member keeps today's hostPath data directory under `/var/lib/kubelet`
(the kind dev fast path and the #7 NVMe latency profile). A member is
either hostPath-backed (`dataDir` set) or PVC-backed
(`volumeClaimTemplates` set), never both: control-operator validation
enforces the XOR, and when templates are present `dataDir` is left empty
and ignored. The discriminator is declarative — spec field presence — so
the member operator never infers backing from live cluster state.

**D6 — Every member Service uses `externalTrafficPolicy: Cluster`, and
every etcd peer listener skips the client-cert SAN-vs-source check.**
*(Superseded by [ADR-0036](0036-etcdcluster-failure-domain-policy.md) D12,
#8: `Local`, no skip.)* The
traffic policy is uniform across backings (Steve, 2026-11-10): a quorum
can span data planes with different backings — one hostPath, another
carrying a volume template — so the peer path must behave identically for
every member. `Cluster` makes `nodeIP:nodePort` answer from any live node
in the plane, which an unpinned PVC member requires and a pinned hostPath
member simply does not need to rely on. The cost is one extra kube-proxy
hop and SNAT when the endpoint is reached through a non-hosting node.

That SNAT is not cosmetic, and the #13 gate proved it: etcd's peer
listener matches the peer client certificate's SANs against the
connection's **source address** (`checkCertSAN`), and no certificate can
name a masquerade address, so every peer handshake was rejected
(`tls: "10.244.0.1" does not match any of DNSNames ["dp2-control-plane"]`)
and no quorum formed. The member operator therefore renders
`--peer-skip-client-san-verification=true` on every member. Peer
authentication still requires a certificate from the quorum CA
(`--peer-client-cert-auth`, ADR-0003); only the source-address name match
is skipped. `Local`'s source preservation is traded away uniformly rather
than kept for hostPath members, because a mixed quorum must not have two
peer-path behaviors.

A PVC member's data lives in the claim, so it is rendered with no
hostname selector; the advertisement becomes "any live node in the
plane" and pod churn (drain, consolidation, replacement overlap)
self-heals without operator action. A bound PV's zone, not the pod, now
drives placement — which the fleet's per-plane `DP_ZONE` pin and
Karpenter's PV-topology awareness make safe.
*(The per-plane `DP_ZONE` pin was retired by [ADR-0036](0036-etcdcluster-failure-domain-policy.md), #8:
under `clusterZone` the control operator constrains each member pod to a zone
and anchors it in that zone.)*

**Bootstrap and certificates do not change.** The control operator still
selects a node at placement and advertises its IP. For PVC members
`spec.nodeName` is repurposed as the **advertisement anchor**, not the
pod's node: the certificate SANs and `status.endpoints` keep their
`nodeIP:NodePort` meaning (ADR-0030), and the member may run on a
different node in the plane.
*(Superseded by [ADR-0036](0036-etcdcluster-failure-domain-policy.md) D10 and
D16: the control operator no longer selects a node; the address and the node it
belongs to are adopted from the scheduled pod and carried together as
`Member.spec.advertisement`.)*

**The consumer path is unaffected.** With `provider: aws-nlb` the NLB
targets are member **pod IPs on 2379**, registered by each plane's Load
Balancer Controller from EndpointSlices through the rendered
TargetGroupBinding (ADR-0031 D3). The VIP→NLB→podIP path never enters
NodePort routing, so traffic policy is invisible to it and a reschedule
re-registers the new pod IP automatically — this path becomes fully
self-healing for PVC members.

**Residual failure — anchor-node death (#24).** The PVC member survives
its anchor node's death with its data intact, but its advertised peer
URL is stale: the address (and its certificate SAN) died with the node.
Recovery is a distinct, non-destructive **re-advertise act** — pick a new
anchor node, re-issue the serving certificate, run
`etcdctl member update --peer-urls`, restart. No data loss, no learner
add/remove, no replacement. Failure detection must distinguish
"reschedule/reattach or re-advertise in progress" from genuine member
loss and wait out the window before replacing (#24).

**D7 — hostPath members keep the pin.** For a hostPath
member the pin is data locality, not just advertisement: an initialized
member rescheduled to another node would boot on an empty directory with
its wipe annotation saying already-initialized, and fail or join wrong.
An unschedulable hostPath member is a replacement (#24), as before. The
pin is the only backing-dependent render left: the Service traffic policy
and the peer SAN skip are uniform (D6).

### Credential separation at the peer listener

Every certificate for a quorum is issued by the quorum CA (`<q>-issuer`,
ADR-0015): each member's serving certificate carries `serverAuth` and
`clientAuth`; the consumer certificate (`<q>-client`, secret
`<q>-client-tls`) carries `clientAuth` only and no SANs. With
`--peer-skip-client-san-verification`, the peer listener still verifies
the client certificate's chain against the trusted CA and, through Go's
TLS client-cert handling, the `clientAuth` EKU — and the consumer
certificate satisfies both. A consumer credential is therefore accepted
as a peer credential at the TLS layer. Confirmed live on the kind fleet:
a TLS 1.2 handshake to a member's peer NodePort with the quorum's client
certificate completes with no alert, while a self-signed `clientAuth`
certificate is rejected (`unknown ca`) — chain authentication is intact,
role separation is not. The SAN skip does not widen that:
`checkCertSAN` already returns nil for a certificate with no SANs, so the
consumer certificate was accepted before the skip too; the skip only
removes the accidental source-address pin on member certificates. The
peer identity boundary is the quorum CA, not the certificate role.
Separating consumer credentials from peer credentials — per-consumer CAs,
or a peer listener identity only member certificates satisfy — is a
requirement for #3; it is not built here.

### The fsync trade, stated

| Backing | Device | 2300-byte `dsync`, avg per write |
|---|---|---|
| hostPath default (today) | instance-store NVMe (`/var/lib/kubelet`, xfs) | 172 µs (#7); 144–150 µs (#13) |
| EBS-backed `/var` (the pre-#7 default) | EBS | 1792 µs |
| PVC member (`etcd-gp3`) | EBS gp3, 3000 IOPS / 125 MB/s baseline, ext4 | **2759–2774 µs** |

Measured 2026-11-10 on eqo-dp1 with the probe's recipe (2000 × 2300-byte
`dd oflag=dsync`, three runs per target, one pod mounting both an
`etcd-gp3` claim and an instance-store hostPath on the same node): gp3 is
~19× instance-store NVMe per synchronous WAL-sized write. That sits inside
etcd's operational guidance (WAL fsync p99 under 10 ms) but is the largest
single term in a write's latency on this fleet.

gp3 is selected for **production durability across node replacement**;
the instance-store profile remains the latency choice (#7). Where gp3's
latency exceeds a workload's budget, the alternatives are provisioned-IOPS
gp3 or io2, or the reserved `wal` claim on instance-store NVMe with data on
gp3 (#15) — WAL loss on node replacement is then recovered by the member's
replace path rather than by the volume.

## Consequences

+ A member on a PVC survives node replacement, drain and consolidation:
  the pod reschedules, the volume reattaches, and its Service keeps
  answering from any live node in the plane.
+ Storage changes follow the existing immutable-field discipline: a
  Dataplane template change affects only new members, so adoption rolls
  member-by-member through replacement with no in-place migration.
+ The kind harness and any plane without templates keep the hostPath
  default, and the #7 NVMe latency profile stays available; the uniform
  peer posture (D6) applies to every member, whatever the backing.
+ PVC-backed cleanup is claim deletion, not a privileged hostPath cleaner
  pod: the root/capability requirement leaves the PVC path (#4).
+ The NLB consumer path is untouched and self-healing (pod-IP targets,
  ADR-0031).
− gp3 `dsync` latency is ~19× instance-store NVMe (2.76 ms vs 0.15 ms per
  2300-byte write on this fleet); the delta belongs in the latency
  budget, and the WAL-on-NVMe alternative is the #15 seam.
− PVC members are durable and self-rescheduling but not
  self-*re-advertising*: anchor-node death leaves the member
  running-with-data and unreachable until the re-advertise act (#24).
− Members created before the templates were introduced stay on hostPath
  until replaced — intended rolling adoption, not a migration path.
− A plane with one node has nowhere to reschedule to. The unpin takes
  effect during replacement overlap windows and is the behaviour a
  multi-node plane requires (#23).
− The uniform peer posture changes every member's rendered pod spec (the
  SAN-skip argument) and Service policy, so `podTemplateHash` changes
  once on upgrade and live members restart once. Expected and accepted.
− Consumer and peer credentials share the quorum CA (see "Credential
  separation at the peer listener"); per-consumer credential separation
  is required by #3.

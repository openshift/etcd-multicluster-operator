# ADR-0032: Dataplane volume claim templates — PVC-backed members, unpinned and Cluster-routed

- **Status:** Accepted
- **Date:** 2026-11-10
- **Supersedes in part:**
  - [ADR-0016](0016-mvp-operand-shape.md) — member data on a hostPath
    directory is no longer the only operand shape. A data plane may now
    carry claim templates, and members created there run on PVCs; the
    hostPath default is unchanged for planes that carry none.
  - [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md) —
    for PVC members, its `externalTrafficPolicy: Local` rationale
    ("preserves the source IP and matches the pinned-node advertise
    model", ADR-0030 "What the implementation taught" #1) is void: the
    member is not pinned, so `Local` would take `nodeIP:nodePort` dark on
    every reschedule. PVC members use `Cluster`; hostPath members keep
    `Local`. D1/D2, D5–D8 and the certificate-SAN contract stand.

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

**D6 — PVC members render unpinned; their Service uses
`externalTrafficPolicy: Cluster`.** The node pin
(`kubernetes.io/hostname`) and `Local` traffic policy were two couplings
to the same node: the pin kept a hostPath member's data local, and
`Local` made `nodeIP:nodePort` answer only on the hosting node. A PVC
member's data lives in the claim, so it is rendered with no hostname
selector and a Cluster-policy Service — the advertisement becomes "any
live node in the plane" and pod churn (drain, consolidation,
replacement overlap) self-heals without operator action. The costs are
accepted: one extra kube-proxy hop and SNAT when routed via a non-hosting
node (the same class of kube-proxy/conntrack cost ADR-0030 D8 already
accepts on the peer path; peer mTLS never matched source IPs), and a
bound PV's zone, not the pod, now drives placement — which the fleet's
per-plane `DP_ZONE` pin and Karpenter's PV-topology awareness make safe.

**Bootstrap and certificates do not change.** The control operator still
selects a node at placement and advertises its IP. For PVC members
`spec.nodeName` is repurposed as the **advertisement anchor**, not the
pod's node: the certificate SANs and `status.endpoints` keep their
`nodeIP:NodePort` meaning (ADR-0030), and the member may run on a
different node in the plane.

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

**D7 — hostPath members keep the pin and `Local`.** For a hostPath
member the pin is data locality, not just advertisement: an initialized
member rescheduled to another node would boot on an empty directory with
its wipe annotation saying already-initialized, and fail or join wrong.
An unschedulable hostPath member is a replacement (#24), as before.

### The fsync trade, stated

| Backing | Device | 2300-byte `dsync`, avg per write |
|---|---|---|
| hostPath default (today) | instance-store NVMe (`/var/lib/kubelet`) | 172 µs |
| EBS-backed `/var` (the pre-#7 default) | EBS | 1792 µs |
| PVC member (`etcd-gp3`) | EBS gp3 (3000 IOPS baseline) | not yet measured on this fleet |

gp3 is selected for **production durability across node replacement**;
the instance-store profile remains the latency choice (#7). gp3's dsync
latency on this fleet is unmeasured — #13 owns recording it, and the
latency budget is the acceptance test. The available alternatives are
provisioned-IOPS gp3 or io2, or the reserved `wal` claim on instance-store
NVMe (#15).

## Consequences

+ A member on a PVC survives node replacement, drain and consolidation:
  the pod reschedules, the volume reattaches, and its Service keeps
  answering from any live node in the plane.
+ Storage changes follow the existing immutable-field discipline: a
  Dataplane template change affects only new members, so adoption rolls
  member-by-member through replacement with no in-place migration.
+ The kind harness and any plane without templates are unchanged —
  hostPath remains the default, and the #7 NVMe latency profile stays
  available.
+ PVC-backed cleanup is claim deletion, not a privileged hostPath cleaner
  pod: the root/capability requirement leaves the PVC path (#4).
+ The NLB consumer path is untouched and self-healing (pod-IP targets,
  ADR-0031).
− gp3 `dsync` latency is worse than instance-store NVMe; the measured
  delta belongs in the latency budget, and the WAL-on-NVMe alternative is
  the #15 seam.
− PVC members are durable and self-rescheduling but not
  self-*re-advertising*: anchor-node death leaves the member
  running-with-data and unreachable until the re-advertise act (#24).
− Members created before the templates were introduced stay on hostPath
  until replaced — intended rolling adoption, not a migration path.
− A plane with one node has nowhere to reschedule to. The unpin takes
  effect during replacement overlap windows — on a single-node plane the
  Service-policy change is the visible difference — and is the behaviour
  a multi-node plane requires (#23).

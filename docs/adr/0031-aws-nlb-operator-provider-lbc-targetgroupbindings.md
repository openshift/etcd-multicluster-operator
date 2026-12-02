# ADR-0031: `aws-nlb` operator provider — LBC TargetGroupBindings, a dedicated VIP VPC, and a directional mgmt→data-plane trust boundary

- **Status:** Accepted
- **Date:** 2026-11-10
- **Superseded in part:** [ADR-0043](0043-nlb-pool-and-operator-assigned-endpoint-ports.md)
  (#36, #37) — D1's declared listener port and its `PortConflict` failure
  reason (the operator assigns the port and a collision is re-assigned);
  D2's single fleet NLB (the operator ensures a pool `<base>-0..N`); D4's
  `--aws-nlb-name` (now the pool base) and flag set; D7's single-NLB harness
  reads (`nlb.sh` gains `pool` and `slot`); and D11's pool path, which
  ADR-0043 builds. D11's shard-by-operator path stands.
- **Supersedes in part:**
  - [ADR-0010](0010-single-vip-endpoint-placement.md) — its placement
    wording ("member cluster VPCs or a dedicated shared-services VPC") is
    replaced by **a dedicated VIP VPC whose lifecycle is independent of
    mgmt and of every member** (D9). The single-VIP L4 endpoint shape and
    the durability rule's intent stand.
  - [ADR-0029](0029-aws-quorum-vip-nlb-failover.md) — the harness owns no
    NLB state: the control operator creates the NLB, per-quorum target
    groups and listeners, and the data planes' AWS Load Balancer
    Controllers own target membership (D2/D3/D7). The measured failover
    bound and the exposure-window recording stand.
  - [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md) —
    D4's harness-owned NLB and per-quorum `nlb.sh attach/sync` are
    replaced; client targets are now member **pod IPs on 2379**, which
    realizes the pod-IP optimisation ADR-0030 deferred for the client
    path. D1/D2 (pod-network members, API-server-assigned NodePorts),
    D3, D5–D8, the peer path, the certificate-SAN contract and
    `status.endpoints` (`nodeIP:NodePort`) are unchanged.
  - The #7 decision that the harness owns the fleet NLB.

- **Amended:** 2026-12-01 (#54, [ADR-0049](0049-fleet-scoped-quorum-identity.md)) — the
  target group is named `<fleet identity>-tg` (the identity is bounded at 29 characters, so
  the 32-character ELB cap always holds and the hashed long-name form is gone), and the
  `etcdcluster` listener tag carries the fleet identity rather than the bare quorum name

## Context

ADR-0010/0022/0029/0030 built and measured the endpoint tier: one shared
internal NLB per fleet, one listener and target group per quorum, with
`harness/aws/nlb.sh` creating the load balancer and registering each
member's advertised `nodeIP:nodePort` from `status.endpoints`. The shape
works, and the failover exposure is measured. Three forces now make the
harness the wrong owner:

- The harness is not a controller. Every member move, replacement or
  restart requires a human (or a suite step) to re-run `nlb.sh sync`; a
  missed sync leaves the target group stale, which the #5 cue point saw
  deadlock a health wait. The operator already reconciles membership,
  placement and endpoints; target membership belongs in the same loop.
- On the VPC CNI, member pod IPs are routable across VPCs over the
  Transit Gateway. Registering `podIP:2379` directly removes the
  NodePort/DNAT hop from the **client** path and lets the AWS Load
  Balancer Controller (LBC) register/deregister from EndpointSlices —
  watch-driven, exactly the ownership model the rest of the operator
  uses. ADR-0030 deferred this for the client path; it is now taken.
- Placement is effectively irreversible. An NLB cannot move between VPCs
  and consumers pin its DNS name. Today the fleet NLB lives in dp1's
  VPC, so dp1's VPC cannot be deleted while the fleet lives — which
  contradicts the operator's plane-churn model (ADR-0019/0027:
  move, evacuate, rebuild). The product topology (ROSA) also wants a
  service-owned endpoint anchor rather than a member's VPC.

Verified mechanisms (at source, 2026-11-10) that the decision rests on:

| # | Claim |
|---|---|
| V1 | A `TargetGroupBinding` (TGB) may name a target group in a different VPC (`spec.vpcID`); the LBC registers cross-VPC pod IPs with `AvailabilityZone: all`. |
| V2 | `multiClusterTargetGroup: true` scopes deregistration to the cluster's own tracked targets (snapshot ConfigMap), present since LBC v2.12.0. The pinned chart (`aws-load-balancer-controller` 3.6.2, appVersion v3.6.2) carries it. |
| V3 | `targetType: ip` registers `podIP:containerPort`; instance-ID registration cannot cross VPCs, so `ip` is forced. |
| V4 | TGB spec: `serviceRef {name, port}` selects one Service port; `targetGroupARN` (or name), `targetType`, `vpcID`, `ipAddressType`, `multiClusterTargetGroup`. |
| V5 | Client-IP preservation is unsupported over TGW paths; the target groups already run preservation off with security groups admitting `10.0.0.0/8` from the NLB's source addresses. |
| V6 | There is no OIDC/IRSA in the fleet today; clusters are eksctl-managed and the control operator is applied to mgmt by `harness/aws/deploy.sh`. |

## Decision

**D1 — The provider value is `aws-nlb`.** `spec.endpoint.provider` gains
`aws-nlb`; `external` remains the default, so kind and any manual VIP are
untouched. With `aws-nlb`, `spec.endpoint.host` is **optional**: the
operator creates/ensures the fleet NLB and publishes the consumer URL in
`status.endpoint` (`https://<nlb-dns>:<port>`). `EndpointReady=True` only
when the listener exists and the quorum's target group reports healthy
targets; `ProviderNotConfigured` and `PortConflict` are the failure
reasons. The existing fleet-wide endpoint-port scan (ADR-0030 D7) is
unchanged and now guards operator-created listeners too. Consumers read
`status.endpoint`, never `spec.endpoint.host`.

**D2 — NLB/TG/listener lifecycle is operator-owned, behind an interface.**
`control-operator/internal/awsnlb` defines a small `Client` interface
(ensure load balancer, target group and listener; delete a quorum's
listener/TG; target health; delete the NLB when empty) implemented with
aws-sdk-go-v2 `elasticloadbalancingv2` and a fake for tests. Target-group
contract is preserved exactly: TCP, `health-check-port traffic-port`,
interval 5 s, healthy/unhealthy thresholds 2/2, deregistration delay 0
(ADR-0029 floor), cross-zone on, tags `fleet`/`etcdcluster`. TG naming is
`<quorum>-tg` with the sha256 hash suffix past 32 characters. A finalizer
(`etcdmulticluster.io/aws-nlb`) deletes the listener and target group
with in-use retry, then removes itself; the NLB is deleted when its last
listener is gone.

**D3 — Target membership is TGB rendering, not ELB calls.** For every
projected Member the operator also renders a `TargetGroupBinding` into
the member's namespace on that member's plane, with the same lifecycle as
the Member projection (create on project, delete on unproject/move). It
is rendered as `unstructured` (no Go dependency on the elbv2 CRD; kind
never sees one because kind uses `external`): `targetGroupARN`,
`serviceRef {name: <member Service>, port: 2379}`, `targetType: ip`,
`ipAddressType: ipv4`, `vpcID: <NLB VPC>`,
`multiClusterTargetGroup: true`. TGB name = the member name. Only the
plane's LBC calls `RegisterTargets`/`DeregisterTargets`.

**D4 — Operator flags, feature-gated.** `--aws-region`, `--aws-nlb-name`,
`--aws-nlb-vpc-id`, `--aws-nlb-subnets`. A quorum with `provider: aws-nlb`
on an operator started without them gets `EndpointReady=False`,
reason `ProviderNotConfigured` — no crash, no webhook change.

**D5 — RBAC and identity.** `harness/manifests/dp-rbac.yaml` gives the
projected identity `targetgroupbindings` CRUD on `elbv2.k8s.aws`. On mgmt
the control operator's ServiceAccount carries an IRSA role whose policy is
ELB lifecycle only (create/modify/delete/describe on the fleet's
NLB/listener/target-group ARNs, `DescribeTargetHealth`, tags) —
deliberately **not** `RegisterTargets`/`DeregisterTargets`.

**D6 — Plane LBC roles are scoped.** Per data plane, an OIDC provider
(eksctl) and one IAM role for the `kube-system`
`aws-load-balancer-controller` ServiceAccount, limited to
`DescribeTargetGroups`, `DescribeTargetHealth`, `RegisterTargets`,
`DeregisterTargets` on the fleet's target groups plus `ec2:DescribeVpcs`
(the AZ-override lookup). No load-balancer creation permissions. Helm
chart `aws-load-balancer-controller` 3.6.2 (V2).

**D7 — The harness shrinks; the suites assert.** `harness/aws/nlb.sh`
keeps only read-only verbs (`dns`, `status`, `tg`, `wait`). The AWS e2e
suites create quorums with `provider: aws-nlb`, never call a mutating NLB
verb, wait on `EndpointReady` plus `nlb.sh wait`, read the consumer URL
from `status.endpoint`, and compare the target group against the union of
member EndpointSlice pod IPs on 2379. AWS state remains the truth the
assertions read.

**D8 — member-operator is untouched.** All new logic is in the control
operator.

### D9 — A dedicated VIP VPC, independent of mgmt and every member

The fleet NLB lives in its own **VIP VPC** attached to the Transit
Gateway. Its only tenant is the NLB: no cluster, no bastion, no members.
This replaces ADR-0010's "member cluster VPCs or a dedicated
shared-services VPC" wording for the AWS profile — the VIP VPC's lifecycle
is independent of mgmt and of every member.

Why placement is now a first-class decision:

- **(a) It is irreversible.** An NLB cannot move between VPCs and
  consumers pin its DNS name. Once consumers exist, wherever the NLB was
  created is where it stays; that choice must not be a member's VPC by
  accident.
- **(b) Member-VPC placement contradicts plane churn.** With the NLB in
  dp1's VPC, dp1's VPC is undeletable while the fleet lives — the
  operator's move/evacuate/rebuild model (ADR-0019/0027) says a data
  plane must be disposable.
- **(c) Failure-domain neutrality.** An endpoint anchor hosted by one
  member gives that member (and its VPC) a role beyond "one of N data
  planes"; the endpoint tier must not inherit a member's outage domain.
- **(d) Product topology.** ROSA wants a service-owned endpoint anchor —
  the standard shared-services pattern, and the natural place to attach
  PrivateLink or a cross-account consumer later.

Cost, stated honestly: one extra TGW attachment (about $36/month at
$0.05/hr) plus TGW data processing. Consumer traffic to a dp1 member
gains one TGW hop (dp2–dp4 paths are unchanged — they crossed the TGW
already). The latency delta is expected to be sub-millisecond, the same
class as ADR-0030 D8's NodePort hop; it is measured with `node-probe.sh`
at the live cue point and **recorded, not gated**.

### D10 — Production account topology: the mgmt↔data-plane trust boundary is directional and severed

**Governing principle: the mgmt↔data-plane trust boundary is directional
and severed.** In production, management clusters (and their operators,
including this control operator) live in a separate **mgmt account**; the
VIP VPC, the data-plane VPCs and the Transit Gateway live in a dedicated
**data-plane (DP) account**. In development everything stays in one
account, mgmt included, as a convenience only — **no design decision may
depend on that co-tenancy**. The account split is a deployment parameter
of the same code paths, not a second architecture.

Consequences of the severed boundary:

- **The only cross-account IAM edge is mgmt → DP.** The control operator
  (mgmt account) performs ELB lifecycle in the DP account by **assuming a
  narrow "fleet ELB owner" role there**: the role's trust policy is pinned
  to the control operator's IRSA identity (OIDC `sub` condition) plus an
  `ExternalId` for confused-deputy protection, and its policy is scoped to
  the fleet's NLB/listener/target-group ARNs. **No role in the mgmt
  account ever trusts a DP-account principal** — the DP account cannot
  assume anything in mgmt. The DP account is self-sufficient for target
  registration: plane LBC roles are same-account inside the DP account.
- **Residual risk, stated honestly.** A full mgmt-account compromise
  yields control of the fleet's load balancers only. An attacker can
  divert consumer traffic among etcd members (an availability attack) but
  cannot read etcd data (mTLS, ADR-0003), cannot reach DP networks, and
  cannot touch member pods.
- **Network directionality.** The allowed flows are mgmt → VIP (consumers
  dial the NLB), VIP → DP member pods, and DP peer-to-peer. There are no
  **new** DP → mgmt connections: mgmt-side security groups list no DP
  CIDRs, and because security groups are stateful the return traffic of
  the allowed flows passes; TGW route tables keep mgmt routes off the
  DP/VIP attachments beyond what that return traffic requires.
- **TGW ownership.** The Transit Gateway is owned by the DP account; the
  mgmt account's VPC reaches it through a cross-account VPC attachment
  (RAM resource share plus acceptance). That attachment is the network
  analog of the one IAM edge: mgmt is a *consumer* of DP-owned
  infrastructure, and the DP account can revoke the share unilaterally —
  severing is a delete, not a re-architecture.
- **Why mgmt attaches at all: exactly two flows.** (1) Consumers — the
  hosted kube-apiservers living beside the control operator — dial the
  VIP NLB. (2) The control operator reaches the data planes' **private**
  EKS API endpoints to project Members and render TargetGroupBindings.
  Nothing else crosses the boundary in either direction.
- **EKS control planes stay private.** Cluster API endpoints are
  private-only. An EKS private endpoint is reachable only from networks
  attached to the TGW, so flow (2) *requires* the mgmt attachment: with
  private endpoints and no attachment, the control operator cannot
  reconcile the fleet. The DP cluster security groups admit 443 from the
  mgmt CIDR only. Dev caveat: the harness currently writes kubeconfigs
  from the host against public endpoints; flipping the dev fleet to
  private-only needs a bastion/proxy kubectl path first — recorded as a
  harness follow-up, and dev may keep public endpoints until it exists.
- **Endgame: mgmt's attachment can go to zero.** PrivateLink (the VIP
  NLB exposed as a VPC endpoint service consumed by the mgmt/consumer
  accounts) replaces flow (1), and #18's outbound member-agent replaces
  flow (2). Note the tension: #18 is DP-initiated *toward* mgmt, against
  the severed DP→mgmt direction — if built, its gateway belongs in a
  small DMZ, not the mgmt VPC proper. Recorded as the escalation path,
  not the current design.
- **Plane LBC roles stay same-account inside the DP account.** Planes and
  target groups are both there, so the TGB cross-account fields
  (`iamRoleArnToAssume` / `assumeRoleExternalId`) are **not** needed for
  this split; they remain reserved for the case where a plane itself lives
  outside the DP account.
- **Stricter-isolation escalation.** Exposing the VIP VPC's NLB to the
  mgmt account through PrivateLink — instead of TGW routing — is the
  available next step if the TGW path is judged too broad.

**Current limitation, being closed:** the cross-account assume-role flags
(`--aws-nlb-assume-role-arn`, `--aws-nlb-external-id`; unset = same-account
dev, the default AWS credential chain — IRSA in-cluster) landed on the
control-operator branch with this work.

### D11 — Scale-out: multiple NLBs per control operator

**The ceiling is real and hard:** *Listeners per Network Load Balancer* is
**50 and not adjustable** (AWS NLB quotas; NLBs-per-Region 50 and
target-groups-per-Region 3,000 are adjustable). Each quorum consumes
exactly one listener on its NLB (its `spec.endpoint.port`; D7 enforces
host:port uniqueness), so one fleet NLB fronts at most 50 quorums — the
binding constraint is the listener quota, not the 64K port space. With
cross-zone load balancing on, targets-per-NLB is additionally capped at
500 (~166 three-member quorums) — above the listener wall, but worth
recording.

**Two supported growth paths:**

- **Today, zero code: shard by operator instance.** Each control-operator
  deployment manages exactly one NLB (`--aws-nlb-name`); running N
  operator deployments — partitioned by hub/`--watch-namespace` — yields N
  NLBs with no shared state. Acceptable while fleet counts are small.
- **The product path: an NLB pool inside the provider.** The architecture
  below the provider is already NLB-agnostic: target groups are regional
  resources attached to whichever NLB fronts them, TGBs point at TG ARNs
  (they never name an NLB), and consumers pin the per-quorum
  `status.endpoint`. A pool (`<name>-0..N`, first-fit listener-slot
  placement or explicit per-quorum assignment) is therefore
  provider-scoped work — NLB ensure/delete over a list, listener
  placement policy, `status.endpoint` naming the chosen NLB, and the
  port-conflict scan keyed on resolved host:port (ports may repeat
  across NLB hosts). Member-operator, plane LBCs and consumers are
  untouched. Tracked as its own work item; not built here.

## ROSA posture

On ROSA the same TGB mechanism arrives through Red Hat's
`aws-load-balancer-operator` (OLM) rather than the self-managed helm
chart; the controller must still carry `multiClusterTargetGroup`
(≥ v2.12). The support-posture call — Red Hat's operator versus a pinned
self-managed chart versus operator-native target registration — is
deferred to the ROSA work item (#9) with spike evidence. Nothing in this
ADR's decisions depends on how the LBC is installed.

### EKS Auto Mode interplay (observed at the cue point)

The dev fleet's data planes are EKS Auto Mode clusters, which ship their
own LBC deployment in `kube-system` **and their own TargetGroupBinding
CRD** (`eks.amazonaws.com/v1`) alongside the chart's
`elbv2.k8s.aws/v1beta1`. Two consequences, both observed live:

- The helm release **adopts the Auto Mode deployment name**; the
  reconciling identity is therefore the harness-scoped `eqo-<plane>-lbc`
  role (confirmed by the 403 principals during the cue point), not
  EKS's service-linked identity. Whether Auto Mode reconciles the
  adopted deployment back over a longer window is unverified — flagged
  into the ROSA work item, where the controller install path is decided
  anyway.
- With both CRDs served, a bare `kubectl get targetgroupbindings`
  resolves to the **Auto Mode** CRD and silently shows nothing; the
  operator's bindings must be queried as
  `targetgroupbindings.elbv2.k8s.aws`. The rendered GVK is always
  explicit (unstructured), so the operator itself is unaffected.

## Consequences

+ Target membership is watch-driven and controller-owned: a member move,
  restart or in-place replacement retargets the NLB without a harness
  sync, and a missed manual step can no longer strand a stale target.
+ The client path targets member pod IPs (2379) directly; the NodePort/
  DNAT hop leaves the consumer path. The peer path stays on
  `nodeIP:NodePort` (ADR-0030 D8), so peer identity and certificate SANs
  are unchanged.
+ The endpoint anchor has its own VPC and lifecycle: data planes become
  genuinely disposable, and the anchor is failure-domain neutral.
+ The IAM split keeps `RegisterTargets`/`DeregisterTargets` off the mgmt
  identity and load-balancer lifecycle off the plane identity.
+ kind is unchanged: `provider` defaults to `external` and the harness
  HAProxy VIP serves the same role there.
− One extra TGW attachment and its data-processing charge; consumer
  traffic to a dp1 member takes one extra TGW hop (measured at the cue
  point, recorded not gated).
− The fleet now depends on LBC ≥ v2.12 being live on every data plane; an
  absent or older LBC leaves TGBs un-reconciled. `EndpointReady` gates on
  target health so the failure is visible, and `lbc.sh status` reports the
  release per plane.
− `status.endpoint` is the consumer contract. Anything that reads
  `spec.endpoint.host` for an `aws-nlb` quorum reads an empty field; the
  harness scripts and kube-apiserver wiring read status.
− The account split is not enforced by code today; it is a deployment
  parameter. The assume-role flags and per-account role deployment are
  the #35 follow-up described in D10.

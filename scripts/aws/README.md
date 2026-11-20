# scripts/aws — AWS test fleet

Real-cloud fleet for the latency spike (#2) and the real-cloud e2e (#7).
These scripts run on the **host**, not in the devcontainer.

**Site binding (#45, D2).** Who and where — profile, region, fleet name,
admin CIDRs — lives in `site.env` (gitignored; `site.env.example`
documents the shape, `MCO_SITE_ENV` redirects the path), sourced by
`lib.sh` before `params.env`. The checked-in `params.env` is only the
fleet *shape*: CIDRs, instance types, versions, pool caps. With no
`site.env`, every script fails with the copy-and-fill-in message.

| Script | What it owns |
|---|---|
| `preflight.sh` | pre-flight for a build (#45): identity, tool versions, AZ/instance/version support, Auto Mode roles, quota arithmetic (used + fleet need <= quota), fleet-name collisions against untagged `$FLEET-*` resources, egress-vs-allowlist WARN |
| `network.sh` | one VPC + one bastion/NAT instance per fleet member, plus the cluster-less VIP VPC that hosts the fleet NLB; `create fleet` = every cluster VPC in parallel, `destroy fleet` = every fleet VPC including the VIP |
| `tgw.sh` | the fleet Transit Gateway and each VPC's attachment + routes |
| `clusters.sh` | one EKS Auto Mode cluster per fleet member |
| `node-probe.sh` | storage/SELinux/fsync probe of a data-plane node; `peer-path` and `density` table modes for the #5 measurements (ADR-0030) |
| `verify.sh` | fleet connectivity: mgmt→data-plane APIs, SG NodePort range, member Services/EndpointSlices and node↔node NodePort paths, member PVCs on `etcd-gp3` (ADR-0032), the aws-nlb endpoint tier (TG targets == member pod IPs), NAT egress, the #38 IAM smoke (live == rendered templates, Access Analyzer, policy simulator), member pods IAM-free |
| `e2e/move.sh` | replace a member onto a 4th data plane (#10): declared swap + operator-driven evacuation |
| `e2e/update.sh` | the version ladder (#42, ADR-0040): one 3-member quorum rolled 4.20 → 4.22 → 5.0 → 5.1 under one continuous writer through the NLB — in-place patch acts on the respin rungs (claim retention/adoption, member IDs unchanged), replacement acts on the minor rungs (join-first, `-a/-b` suffix flip, placement unchanged), the S1 gap path (Dataplane deletion → re-selection onto the spare), the R1 single-voter and R3 three-member conservative-wins witnesses (patch-delivered + line-crossing must REPLACE, #46), the admission matrix, and a verify-equivalent tail (zero quorums/claims/volumes, no EBS orphans, every pool NLB gone). The AWS port of `harness/e2e/update.sh` |
| `e2e/readvertise.sh` | delete the NodeClaim hosting a PVC member (#8, ADR-0036): the member re-advertises on its replacement node's new IP in the same zone, the SAN check on, zero data loss |
| `lbc.sh` | the per-plane AWS Load Balancer Controller (helm + scoped IRSA) and the control operator's NLB-lifecycle role (#35, ADR-0031); `mgmt-role-down` removes the control role with both its inline policies |
| `sts.sh` | STS data-plane access (#18, ADR-0035): the fleet `<fleet>-dp-admin` role and its directional trust, one EKS access entry per plane mapped to group `etcd-multicluster-control`, the control ClusterRole/binding on every plane, the `sts:AssumeRole` grant on the control operator's mgmt IRSA role, and `decommission-static` for the retired `quorum-control` identity (SA/ClusterRole/binding/token per plane, `<dp>-kubeconfig` on mgmt); `runner-up`/`runner-down`/`runner-render` manage the harness-runner role the final e2e runs under (#45 D4) |
| `nlb.sh` | READ-ONLY fleet-VIP helpers (ADR-0031, ADR-0043): `pool` (each pool NLB's name, state and listener count), `dns <quorum>` (from `status.endpoint`), `slot <quorum>` (the pool NLB and port of the listener tagged with the quorum), `status`, `tg`, `wait`. The control operator owns the NLB pool, target groups and listeners; the planes' LBCs own target membership |
| `e2e/pool.sh` | the NLB pool (#36, ADR-0043), run with the operator at `ENDPOINT_PORT_RANGE=2379-2381`: seven one-member quorums span `eqo-vip-0/1/2` with 3/3/1 listeners, freed slots are reused at exactly the freed ports, and an NLB is deleted with its last listener |
| `perf/` | the density and throughput runs (110 quorums over the pool; waves of in-place rolls) — separate from the regression chain, see [`perf/README.md`](perf/README.md) |
| `e2e/failover.sh` | kill a follower's etcd and measure, through the shared NLB, how long new connections can still hit it (#17's 5000 ms bound); prints the exposure window for ADR-0029/0031 |
| `e2e/prober.sh` | in-pod prober for `failover.sh`: sequential fresh-connection PUTs, one line per attempt with the serving member |
| `registry.sh` | ECR repos, multi-arch operator/VIP images, mirrored `origin-etcd` operand; `down` deletes the binding's own repositories |
| `fleet.sh` | whole-fleet lifecycle (#45, Task 0.6): `up` (preflight → network → TGW → clusters → registry → deploy → verify, one `=== STEP` marker pair per step in the binding's `fleet.log`), `park` (zero quorums with the operators live, LBC/STS down, clusters gone, exactly the recorded OIDC providers deleted; keeps VPC/TGW/bastions), `down` (park → TGW → network → ECR → runner role → mgmt control role → `status --expect-empty`) and `status` (one line per resource class, everything scoped to the fleet's names or tags) |
| `deploy.sh` | cert-manager, per-plane LBC + IRSA, the `etcd-gp3` StorageClass per plane, operators from ECR, STS data-plane access (`sts.sh`), Dataplane objects (STS auth + the gp3 claim template). The control operator is deployed with `--endpoint-port-range=${ENDPOINT_PORT_RANGE:-2379-2428}`, `--max-concurrent-reconciles=${MAX_CONCURRENT_RECONCILES:-8}`, `--dataplane-qps=50`, `--dataplane-burst=100`, requests 250m/256Mi and no limits (R2 of #36/#37/#43); `lbc.sh` takes an optional `LBC_TGB_CONCURRENCY` for the LBC's TargetGroupBinding workers |
| `e2e/*.sh` | selective launch / operate / stop checks of an EtcdCluster on the fleet, plus the shared-NLB multi-quorum suite |

### The fleet VIP (an operator-owned NLB pool, ADR-0031, ADR-0043)

The endpoint tier is first-class in the control operator. A quorum
declares `endpoint.provider: aws-nlb` (with **no host and no port**); the
operator creates/ensures internal NLBs in the dedicated VIP VPC — a pool
`<fleet>-vip-0`, `-1`, … of at most 50 listeners each, the non-adjustable
quota — one target group and TCP listener per quorum on the lowest free
slot, and publishes the consumer URL in `status.endpoint`
(`https://<nlb-dns>:<port>`) with `EndpointReady=True` once the listener
has healthy targets. The operator picks the port from its
`--endpoint-port-range` (`ENDPOINT_PORT_RANGE` in `deploy.sh`, default
`2379-2428`); the suites never set one and read it back from
`status.endpoint`. An NLB is deleted when its last listener goes. Members advertise `nodeIP:NodePort` in
`status.endpoints` for the peer path and for the certificates, but the
NLB's **client** targets are member **pod IPs on 2379**, registered by
each plane's AWS Load Balancer Controller from the `TargetGroupBinding`
the operator renders per member (ADR-0031 D2/D3). No harness sync step
exists: a member move, restart or replacement retargets the NLB from
EndpointSlices.

The NLB lives in the **VIP VPC** (`network.sh create vip`) — a plain VPC
with private subnets and a TGW attachment, no cluster and no bastion.
Its only tenant is the NLB, so no data plane's VPC is pinned by the
endpoint tier and the anchor is failure-domain neutral (ADR-0031 D9).
Consumer traffic to a dp1 member gains one TGW hop; dp2–dp4 paths are
unchanged. The extra attachment costs about $36/month.

`nlb.sh` is read-only now: `pool` lists the pool NLBs with their state and
listener counts, `dns <quorum>` prints the NLB DNS name in the quorum's
`status.endpoint`, `slot <quorum>` the NLB and port of the listener AWS holds
tagged with the quorum (the allocator's store), `status <quorum>` prints its
target table, `tg <quorum>` its target-group ARN, and `wait <quorum>` blocks
until every target is healthy. AWS state is the truth the e2e suites assert
against.

Health checks are the NLB minimum: TCP, 5 s interval, 2 failures to mark
a target unhealthy, deregistration delay 0 (ADR-0029 floor). An NLB never
re-routes a connection whose target refuses it, so until then a **new**
connection can reach the dead member and be reset. `failover.sh` measures
that exposure window and prints it for ADR-0029/0031. It is recorded, not
asserted against #17's 5000 ms bound. What is asserted is the longest run
of consecutive failures a retrying client sees.

**Production account topology (ADR-0031 D10).** In development everything
— mgmt included — stays in one account as a convenience. Production puts
management clusters in a **mgmt account** and the VIP VPC, data-plane
VPCs and TGW in a dedicated **data-plane account**. The boundary is
directional and severed: the only cross-account IAM edge is mgmt → DP
(the control operator assumes a narrow fleet-ELB-owner role with an
IRSA-pinned trust and an ExternalId); no mgmt role trusts a DP principal.
`lbc.sh` deploys the single-account (dev) shape today; the assume-role
flags are the #35 follow-up.

## Runbook: destroy → apply one data plane

Rebuild one data plane in place. This is the drill that proves the fleet's
rebuild path and the way to replace a plane that has drifted. It touches
one cluster and nothing else: the VPC, its subnets, the bastion and the
TGW attachment survive, so only the cluster-generated identities change.

1. **Retire the Dataplane object** on mgmt — first confirm no EtcdCluster
   names the plane (`kubectl --kubeconfig state/aws/<fleet>.<region>/kubeconfig
   --context eqo-mgmt get etcdclusters -A -o yaml`, look for `dp4` under
   `spec.dataplanes`), then delete `dataplane dp4` and wait for it to go.
   If a cluster did use the plane, the delete is held by the finalizer
   until the operator has evacuated the member (ADR-0027) — do it before
   step 2, while the plane is still reachable. In this drill no EtcdCluster
   used dp4, so the delete returned immediately.
2. **Destroy the cluster**: `scripts/aws/clusters.sh destroy dp4`. It
   deletes the `eqo-member` NodePool, then the eksctl CloudFormation
   stack. Measured on 2026-11-09: **3m27s**.
3. **Create it again**: `scripts/aws/clusters.sh create dp4`. Reuses the
   VPC and subnets from `params.env`, creates the cluster, the node access
   entry, the `eqo-member` NodeClass + NodePool, writes the context.
   Measured: **11m25s** (the control-plane wait dominates; the cluster
   stack itself completed at about 11 minutes).
4. **Re-wire the Kubernetes side**: `scripts/aws/deploy.sh rbac &&
   scripts/aws/deploy.sh operators && scripts/aws/deploy.sh dataplanes`.
   This recreates dp4's EKS access entry and control RBAC (`sts.sh up`),
   rolls the member operator, and waits for `Dataplane dp4 Ready` over
   the STS client. Measured (pre-#18 static-token path): **66s**
   (16:54:03 → 16:55:09).
5. **Check the paths**: `scripts/aws/verify.sh` — read the caveat below
   first if any EtcdCluster is live.

**`EKS_ADMIN_CIDRS` must include the operator's current egress IP.**
`clusters.sh create` writes the new cluster's public-endpoint allowlist
from `EKS_ADMIN_CIDRS` plus the five bastion Elastic IPs, and the harness
on the host reaches that endpoint from its own address. If the egress IP
changed since the fleet was built, every `kubectl` against the new cluster
is refused until `EKS_ADMIN_CIDRS` names it. The 2026-11-09 rebuild ran
with `EKS_ADMIN_CIDRS="136.56.26.9/32 66.187.232.65/32"` and produced the
same seven-CIDR allowlist as before.

**What changes.** Cluster `createdAt`, endpoint DNS name, cluster security
group, the node, and the Dataplane object's uid. **What does not.** The
cluster ARN, the VPC and its three subnets, the public allowlist, the TGW
attachment, and the Dataplane's Ready state.

**`verify.sh` and a live quorum.** The SG checks and the mgmt→API checks
always run. The member path reads every live member's advertised ports
from `status.endpoints` (never a fixed port): each member Service must
publish exactly the status NodePorts with the policy its backing requires
(`Local` for hostPath members, `Cluster` for PVC members — ADR-0032),
kube-proxy must have a ready EndpointSlice, every member's data claim
must be Bound on the `etcd-gp3` class and mounted at
`/var/lib/etcd-member`, and every other member node
must reach one member on both its client and peer NodePorts over the TGW.
With no live quorum those rows are reported as skipped — nothing is
guessed — so the file is green before a quorum exists and gains rows as
one is launched.

## Layout

| Member | VPC CIDR | Stacks |
|---|---|---|
| `mgmt` | 10.20.0.0/16 | `eqo-mgmt-vpc`, `eqo-mgmt-bastion` |
| `dp1` | 10.21.0.0/16 | `eqo-dp1-vpc`, `eqo-dp1-bastion` |
| `dp2` | 10.22.0.0/16 | `eqo-dp2-vpc`, `eqo-dp2-bastion` |
| `dp3` | 10.23.0.0/16 | `eqo-dp3-vpc`, `eqo-dp3-bastion` |
| `dp4` | 10.24.0.0/16 | `eqo-dp4-vpc`, `eqo-dp4-bastion` |
| `vip` | 10.25.0.0/16 | `eqo-vip-vpc` (no bastion, no cluster — NLB only) |

Every VPC is a /16 inside `FLEET_SUMMARY_CIDR` (10.0.0.0/8), so a single
summary route per route table reaches the whole fleet over the Transit
Gateway. `network.sh create` refuses a CIDR already used by another VPC.
The `vip` VPC is created explicitly (`network.sh create vip`) and is not
in `AWS_CLUSTERS`, so no cluster is ever built there; it exists only to
host the fleet NLB (ADR-0031 D9).

Each VPC is `cfn/vpc.yaml` with 3 AZs of /20 public and /20 private
subnets, NAT gateways off, and the free S3 gateway endpoint. Each bastion
is `cfn/bastion.yaml` in NAT-instance mode (t4g.small, Elastic IP, SSM
Session Manager only, no inbound SSH): it adds `0.0.0.0/0 -> instance` to
the VPC's three private route tables.

## Usage

    scripts/aws/network.sh create            # all members, idempotent
    scripts/aws/network.sh create dp1 dp2    # selected members
    scripts/aws/network.sh create vip        # the cluster-less VIP VPC (NLB only)
    scripts/aws/network.sh status            # stacks, bastion state, NAT routes
    scripts/aws/network.sh destroy dp4       # bastion stack, then VPC stack
    scripts/aws/network.sh destroy vip       # the VIP VPC stack only

    scripts/aws/tgw.sh up                    # create the TGW (idempotent)
    scripts/aws/tgw.sh attach fleet          # every fleet VPC that exists
    scripts/aws/tgw.sh attach vip            # the VIP VPC's attachment + routes
    scripts/aws/tgw.sh attach dp1 vpc-0abc   # members by name, any VPC by ID
    scripts/aws/tgw.sh status                # attachments, routes, TGW table
    scripts/aws/tgw.sh detach vpc-0abc       # routes first, then attachment
    scripts/aws/tgw.sh down                  # detach everything, delete TGW

`network.sh status` checks that every private route table's default route
targets that VPC's bastion (`NAT ok`).

`tgw.sh` uses one TGW route table (the TGW default): every attachment is
associated with it and propagates its VPC CIDR, so the TGW holds no static
routes. In each attached VPC, every route table gets
`FLEET_SUMMARY_CIDR -> TGW`; the VPC's own CIDR stays local because it is
more specific. A VPC outside the fleet attaches the same way by ID and is
otherwise untouched; `attach` refuses to replace an existing
`FLEET_SUMMARY_CIDR` route that points elsewhere. The attachment takes one
subnet per AZ, preferring subnets with no internet-gateway route.

    scripts/aws/clusters.sh create           # all members (mgmt, dp1-dp4)
    scripts/aws/clusters.sh create dp1       # one member
    scripts/aws/clusters.sh render dp1       # print the eksctl config only
    scripts/aws/clusters.sh status           # cluster status + nodes
    scripts/aws/clusters.sh kubeconfig       # rewrite all contexts
    scripts/aws/clusters.sh destroy dp4      # member NodePool, then cluster
    scripts/aws/node-probe.sh dp1            # data path, SELinux, fsync
    scripts/aws/node-probe.sh dp1 peer-path  # D8: peer RTT/commit vs ADR-0028 baseline
    scripts/aws/node-probe.sh dp1 density    # K members on this node: fsync/commit table
    scripts/aws/verify.sh                    # connectivity PASS/FAIL checks

    scripts/aws/lbc.sh up                    # per-plane AWS Load Balancer Controller + IRSA
    scripts/aws/lbc.sh mgmt-role             # control operator's NLB-lifecycle IRSA role
    scripts/aws/lbc.sh status                # LBC release and role per plane + mgmt role
    scripts/aws/lbc.sh render dp1            # print the helm/eksctl/IAM commands only

## EKS

Every cluster is EKS Auto Mode (Kubernetes `EKS_VERSION`) in its member's
VPC, on the three private subnets, with the private API endpoint plus a
public endpoint limited to `EKS_ADMIN_CIDRS`. Authentication is access
entries only (`authenticationMode: API`); the creating principal is
cluster admin. The cluster and node roles are the account's standard Auto
Mode roles (`AmazonEKSAutoClusterRole`, `AmazonEKSAutoNodeRole`).

- **mgmt** runs Auto Mode's built-in `general-purpose` and `system` node
  pools.
- **dp1–dp4** run no built-in pools. Each gets the `eqo-member` NodeClass
  (node role, all three of the VPC's private subnets, the cluster security
  group), an EC2 access entry for the node role with
  `AmazonEKSAutoNodePolicy`, and ONE member NodePool, `eqo-member` (#8,
  ADR-0036): dynamic and unpinned — no zone requirement, all three subnets,
  no `spec.replicas` — `MEMBER_INSTANCE_TYPE` (i4i.large, local NVMe)
  on-demand, `expireAfter: MEMBER_EXPIRE_AFTER`, limit
  `MEMBER_DYNAMIC_MAX_NODES` (an operator+LBC node plus one node per member
  of the busiest suite, with headroom), consolidating away when empty
  (`WhenEmpty`). It also hosts the plane's operator and Load Balancer
  Controller pods.

  **No node is kept warm.** A plane can sit at zero nodes: a pending member
  pod makes Karpenter launch a node, in the pod's zone when the member
  carries one (a bound EBS volume keeps its replacements there). The control
  operator never selects a node: it assigns the zone, the pod is scheduled,
  and the member's advertised address is the IP of whatever node the pod
  lands on, adopted afterwards (ADR-0036 D10) — so there is no anchor pool,
  no anchor label and no node count to maintain. Suites budget about
  `NODE_LAUNCH_S` (3 min) per node launch. Static pools launch no demand
  nodes and cannot drop `spec.replicas` in place, so `clusters.sh
  member-pools` converges an existing plane: it deletes every superseded
  static pool (the old zone-pinned static `eqo-member`, `eqo-member-anchor`,
  `eqo-member-anchor-a|b|c`) before applying the dynamic one; their nodes
  drain, and member pods reschedule and re-advertise on their new nodes'
  IPs. Members run on ordinary workers: there are no taints.

Each cluster security group admits `CLUSTER_SG_API_PORT` (443 for the
private API endpoint) and the whole NodePort range
`30000-32767` from `FLEET_SUMMARY_CIDR`, so members reach each other over
the TGW on the per-member NodePorts the plane allocator chose (ADR-0030).

**Cross-cluster API access.** An EKS endpoint name resolves to its private
addresses only inside that cluster's own VPC; from another fleet VPC it
resolves to the public endpoint. So mgmt reaches the data-plane APIs over
the public endpoint, egressing through its NAT instance, and `clusters.sh`
adds every fleet bastion's Elastic IP to each cluster's public allowlist
(`EKS_ADMIN_CIDRS` plus the bastions). The private endpoints stay
reachable over the TGW by IP (tcp/443 is open from the fleet range); using
them by name from another VPC needs Route 53 Resolver forwarding, which
the fleet does not set up.

Kubeconfig contexts `eqo-mgmt`, `eqo-dp1`… are written to
`state/aws/<fleet>.<region>/kubeconfig` (keyed by binding), separate
from the kind harness:

    kubectl --kubeconfig state/aws/<fleet>.<region>/kubeconfig --context <fleet>-dp1 get nodes

### Data-plane node storage (measured, `node-probe.sh dp1`)

Auto Mode nodes are Bottlerocket: the root filesystem is read-only
(erofs) and SELinux is enforcing. On i4i.large the instance-store NVMe
(437 GiB) is mounted at `/mnt/.ephemeral` and bind-mounted for
`/var/lib/kubelet`, `/var/lib/containerd` and `/var/log/pods`; the rest of
`/var` is a 20 GiB EBS volume.

| Data path | Device | 2300-byte `dd oflag=dsync`, avg per write |
|---|---|---|
| `/var/lib/etcd-quorum` (the pre-#7 member default) | EBS `/var` | 1792 µs |
| `/var/lib/kubelet/etcd-quorum` (the member default is now `/var/lib/kubelet/etcd-multicluster/<cluster>/<member>`) | instance-store NVMe | 172 µs |
| `/mnt/.ephemeral/etcd-quorum` | instance-store NVMe | 174 µs |

A hostPath under any of these is created and written by a root pod with
no SELinux options, with `type: spc_t`, and privileged — no extra security
context is needed for the member to write its data. The member data
directory must sit on the NVMe mount on this profile, which is why the
default lives under `/var/lib/kubelet` (the old `/var/lib/etcd-quorum`
landed on EBS at 10× the fsync latency). Data under `/var/lib/kubelet`
counts toward the kubelet's nodefs eviction thresholds.

Auto Mode replaces a node at `expireAfter` (capped at 21 days) and on
drift; members are pod-network pods but advertise the node IP as their
peer identity, so a node roll is a member replacement on that data plane.
A PVC-backed member instead survives the roll (ADR-0032).

**Member storage (ADR-0032).** EKS Auto Mode ships no StorageClass, so
`deploy.sh` applies `etcd-gp3`
(`ebs.csi.eks.amazonaws.com`, gp3, encrypted, `WaitForFirstConsumer`,
compute type `auto`) to every data plane, and `deploy.sh dataplanes`
stamps one 8Gi `data` claim template on `etcd-gp3` into each Dataplane
(`manifests/dataplane-volume-templates.yaml`). New members therefore run
on EBS-backed PVCs, unpinned, with a Cluster-traffic-policy Service; the
shared kind registry stays template-free and keeps the hostPath NVMe path
above. A member's backing is fixed at creation — existing hostPath
members keep it until replaced, and storage changes roll out through
member replacement (ADR-0021/0027).

Teardown order: `clusters.sh destroy` (every cluster), then `tgw.sh down`,
then `network.sh destroy` and `network.sh destroy vip` (a VPC with a TGW
attachment, cluster ENIs, or load balancers cannot be deleted). The fleet
NLB lives in the VIP VPC, so it must be gone — the control operator
deletes it when its last listener is — before that VPC can be deleted.

Reach a bastion with
`aws ssm start-session --profile "$AWS_PROFILE" --region "$AWS_REGION" --target <instance>`
(the `SsmSessionCommand` output of each bastion stack).

## Images, deploy and selective tests

    scripts/aws/registry.sh all              # repos, login, multi-arch build + push, operand mirror, digests
    scripts/aws/deploy.sh all                # cert-manager, STS access, operators, Dataplanes
    harness/aws/e2e/run.sh one three         # launch -> operate -> stop, per profile
    harness/aws/e2e/launch.sh three          # or any single step

**Images.** `registry.sh` creates four ECR repositories in the binding region
(`etcd-multicluster-control-operator`, `-member-operator`, `-vip`, and
`-origin-etcd` for the operand). The operators and VIP are built for
`linux/amd64,linux/arm64` — mgmt is Graviton, the data planes are i4i —
as a manifest list (the builder stage cross-compiles on the host rather
than emulating). The three `origin-etcd` ladder digests from
`scripts/lib.sh` are copied with `skopeo copy --all --preserve-digests`,
so each ECR copy has the same digest as the pin (the upstream operand is
amd64-only, which is all the data planes need). The resulting digest
references are written to the binding's `images.env` (under
`state/aws/<fleet>.<region>/`), which `deploy.sh` and the e2e scripts
read; nothing is baked into manifests.
Nodes pull with the node role through the NAT instance.

**Credentials.** Data-plane access is AWS-native (#18, ADR-0035). The
control operator's mgmt IRSA role (`lbc.sh mgmt-role`) assumes the fleet
`<fleet>-dp-admin` role (`sts.sh up`), and an EKS access entry on each
plane maps that role to the Kubernetes group
`etcd-multicluster-control`. The member-operator repo owns the matching
ClusterRole and group binding (`config/rbac/control_role*.yaml`), which
`sts.sh` applies to every plane. The operator resolves the endpoint and
CA with `DescribeCluster` and mints a short-lived presigned
`GetCallerIdentity` bearer token per request, so no ServiceAccount token
and no `<dp>-kubeconfig` Secret exist on mgmt for the AWS planes. The
assumed role is the operator's `--aws-sts-role-arn` flag;
`spec.sts.roleARN` is the optional per-plane override. Every AWS
Dataplane uses this profile; the kind harness keeps
`kind/manifests/dp-rbac.yaml`.

**Selective tests** (`e2e/`, minutes each, idempotent, Kubernetes objects
only). The AWS fleet is shared, so every quorum the tests create carries
`harness-quorum: "true"`; fleet-wide listings (`verify.sh`, failure dumps)
filter on it, and no cleanup ever deletes by list — only the exact
objects a suite created. `move.sh` refuses the destructive Dataplane
delete when the spare plane hosts another quorum and falls back to a
declared move.

| Script | Proves |
|---|---|
| `launch.sh one\|three [cluster\|clusterZone]` | clean-slate create with `provider: aws-nlb` and the chosen `failureDomain` (default `cluster`; or `FAILURE_DOMAIN` in the environment); `QuorumHealthy`; the failure-domain policy validated (below); member pods Running on ordinary workers (no control-plane label or toleration), ECR operand by digest; `EndpointReady` and the TG equal to the member pod IPs; member list, endpoint health and status from inside the pods |
| `operate.sh one\|three` | a client pod on dp4 (no member) with the cluster's client Secret: a put/get through the published `status.endpoint` VIP, then per-member linearizable reads, txn, delete, no-cert and plain-HTTP rejection |
| `stop.sh one\|three` | delete: pods, Member objects, namespaces and mgmt Secrets/Certificates gone; member data dir removed from the node by the member operator's delete-time cleanup |

**Failure-domain policy (#8, ADR-0036).** Every suite that creates a
quorum (`launch.sh`, `move.sh`, `multi.sh`) states
`spec.failureDomain` explicitly — `cluster` (distinct Dataplanes) or
`clusterZone` (distinct zones too) — and validates it with
`assert_placement` (`e2e/lib.sh`) at launch and after every replacement,
move, evacuation and failover, rather than trusting the operator's own
verdict. `cluster`: one member per distinct Dataplane and
`PlacementVerified=True/DistinctPlanes` for the current generation.
`clusterZone` additionally, for every member, the assigned
`Member.spec.zone`, the zone of its advertised node (`spec.advertisement.nodeName`, whose
IP is advertised), the zone of its pod's node and `memberStatuses[].zone`
are one zone, pairwise distinct across members, with
`PlacementVerified=True/DistinctZones`. Under EITHER policy the same helper
asserts the address-after-scheduling invariants (ADR-0036): every member's
`spec.advertisement.address` equals its pod's node IP (and `status.nodeIP`), every
member Service is `externalTrafficPolicy: Local`, and no member pod carries
a peer SAN-verification skip — the check is on, so a quorum that only forms
with it off is a defect to report, not a configuration. The policy is
immutable, so run the chain once per policy:

    harness/aws/e2e/run.sh one three                           # failureDomain cluster
    FAILURE_DOMAIN=clusterZone harness/aws/e2e/run.sh three    # failureDomain clusterZone
    FAILURE_DOMAIN=clusterZone harness/aws/e2e/move.sh         # evacuation under clusterZone
    FAILURE_DOMAIN=clusterZone harness/aws/e2e/multi.sh
    FAILURE_DOMAIN=clusterZone harness/aws/e2e/readvertise.sh  # node loss -> re-advertise

`readvertise.sh` builds its own three-member quorum (PVC-backed, on the
fleet's gp3 claim), deletes the NodeClaim hosting one member's pod, and
asserts the member re-advertises on its replacement node's new IP in the
SAME zone without being replaced: same Member, same etcd member ID, same
volume, the peer URL updated in etcd's own member list, the certificate
re-issued, the SAN check on, and zero data loss under a continuous writer
(write failures across the member's outage are recorded and bounded, not
zero). Re-advertise needs a healthy quorum (`MemberUpdate`): one member of
three at a time (ADR-0036 D15).

The `NoZoneCompatibleSpare` blocked evacuation cannot be produced on this
fleet (every plane registers all three zones), so it is covered by the
control operator's unit and envtest specs only. `verify.sh` carries the
standing assertions: the dp-admin role allows `ec2:DescribeSubnets`, every
Dataplane has the three hydrated zones (`use2-az1..3`), every plane runs
exactly one member NodePool — dynamic, no replicas, no zone requirement —
with no static or anchor pool and no anchor-labelled node, the control
operator carries no `--max-members-per-node` flag, every live harness
member advertises its pod's node IP behind a Local Service with the SAN
check on, and live harness quorums report `PlacementVerified=True`.

A data plane can host members of **many** quorums. Members are
pod-network pods whose client and peer NodePorts are assigned by that
plane's API server (ADR-0030), so a second quorum's member on the same
node cannot collide, and two hubs need no coordination. The control
operator selects no node and enforces no per-node cap (the former
`--max-members-per-node` is retired, ADR-0036 D13): each member pod only
carries a soft anti-affinity that prefers a node hosting no other member.
`move.sh` builds `eqo-move` on dp1–dp3 while any other quorum keeps
serving; the operator's aws-nlb finalizer removes its listener and target
group when the EtcdCluster is deleted.

`one` is `eqo-one` on dp1; `three` is `eqo-three` on dp1/dp2/dp3. Every
quorum declares `provider: aws-nlb` and no host and no port: the consumer
URL is `status.endpoint`, a listener slot the operator picked on its NLB pool
(`nlb.sh slot`), so `one` and `three` coexist. `e2e/multi.sh` (default three
quorums) proves the coexistence acts end to end and `e2e/pool.sh` the pool. Failure state is
written to `state/aws-deploy/`.

## Templates

`cfn/vpc.yaml` and `cfn/bastion.yaml` are vendored unmodified from
[cuppett/aws-cloudformation-examples](https://github.com/cuppett/aws-cloudformation-examples)
at commit `ee7029bcf782d4059a2315ff5cbb5ef553309135`:

| File | sha256 |
|---|---|
| `cfn/vpc.yaml` | `cc0033e6abbbda0c3756873993dff9b118150a0858ee9401f10768af43fff845` |
| `cfn/bastion.yaml` | `d834800660264a5e1c1ce2f7cf8ffdc27ecf375c33fe00087a3d870b65a8bcc7` |

Re-vendor by copying from a newer commit and updating this table; both
pass `cfn-lint` 1.60.0.

## Cost

Per member: one t4g.small ($0.0168/hr) plus its Elastic IPv4 address
($0.005/hr). The S3 gateway endpoint is free. Interface endpoints are
off; enabling SSM + ECR endpoints in `params.env` would add $0.15/hr per
VPC.

Transit Gateway: $0.05/hr per VPC attachment plus $0.02/GB processed. The
dedicated VIP VPC is one more attachment (about $36/month); consumer
traffic to a dp1 member gains one TGW hop, dp2–dp4 paths are unchanged
(ADR-0031 D9). Each pool NLB is about $16/month plus LCU charges
(ADR-0030 D4); the pool holds zero NLBs with zero quorums.

EKS: $0.10/hr per cluster. Data planes: one i4i.large each ($0.172/hr plus
the $0.0206/hr Auto Mode fee). mgmt: whatever its built-in pools launch
(Auto Mode fee per node on top of EC2).

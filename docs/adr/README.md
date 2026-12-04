# Architecture Decision Records

Decisions are numbered sequentially and never rewritten once accepted;
superseding a decision happens through a new ADR that references it.

| ADR | Title | Status |
|---|---|---|
| [0001](0001-hub-and-spoke-outbound-agents.md) | Hub-and-spoke control plane with outbound agents | Accepted (superseded for cloud data planes by [0035](0035-sts-assume-role-dataplane-access.md), #18; on-prem transport residual owned by #22) |
| [0002](0002-failure-domain-placement-abstraction.md) | Failure-domain placement abstraction (ZoneAware / Labeled / Degraded) | Accepted (cloud ZoneAware scope superseded in part by [0036](0036-etcdcluster-failure-domain-policy.md), #8; on-prem modes remain open, #22) |
| [0003](0003-mandatory-etcd-mtls-boundary.md) | Mandatory etcd peer and client mTLS as the security boundary | Accepted |
| [0004](0004-rtt-measured-tuning.md) | RTT-measured, per-deployment tuning | Accepted |
| [0005](0005-learner-only-membership.md) | Learner-only membership mutations; no automated quorum-loss recovery | Accepted |
| [0006](0006-reuse-etcd-druid-operand.md) | Reuse etcd-druid operand patterns | Accepted |
| [0007](0007-network-topology-defaults.md) | Network topology defaults: same-region cloud, VPC peering, overlay only when non-routable | Accepted |
| [0008](0008-client-exposure-stable-l4-endpoints.md) | Client exposure via stable L4 endpoints and client-side load balancing (HyperShift unmanaged etcd) | Accepted |
| [0009](0009-fleet-model-multi-quorum-multi-hub.md) | Fleet model: many quorums per member fleet, multiple controlling hubs | Accepted |
| [0010](0010-single-vip-endpoint-placement.md) | Single quorum VIP endpoint; endpoint tier placed with the members (API-verified cardinality) | Accepted (placement wording superseded in part by [0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md), #35) |
| [0011](0011-backup-restore-architecture.md) | Backup/restore: data plane direct to object store, control plane policy-only | Accepted |
| [0012](0012-hosted-cp-mobility-repoint.md) | Hosted control plane mobility — repoint, not restore; cert-revocation fencing | Accepted |
| [0013](0013-mvp-dev-test-harness.md) | MVP dev/test harness — kind×4 on rootless podman, devcontainer-driven | Accepted (superseded in part by [0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md), #5) |
| [0014](0014-mvp-hub-member-communications.md) | MVP hub→member communications — direct Kubernetes API access | Accepted (superseded in part by [0027](0027-dataplane-resource-and-evacuation-semantics.md), #11; superseded for AWS data planes by [0035](0035-sts-assume-role-dataplane-access.md), #18) |
| [0015](0015-cert-manager-hub-pki.md) | cert-manager as the hub PKI mechanism | Accepted |
| [0016](0016-mvp-operand-shape.md) | MVP operand shape — bare hostNetwork pod, thin etcd image | Accepted (superseded in part by [0025](0025-origin-etcd-operand-and-explicit-etcdversion.md), #16; by [0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md), #5; and by [0032](0032-dataplane-volume-templates.md), #13; Update #7's deletion-time root hostPath cleaner pod retired by [0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md), #4) |
| [0017](0017-mvp-membership-update-model.md) | MVP membership and update model — static bootstrap, restart-in-place updates | Accepted (restart-in-place update model superseded by [0040](0040-version-handling-consolidated.md), #42; restart-on-drift replaced by [0042](0042-measured-etcd-versions.md), #44/#48: reported and rolled coordinately) |
| [0018](0018-reject-etcd-version-downgrades-at-admission.md) | Reject etcd version downgrades at admission | Accepted (amended by [0025](0025-origin-etcd-operand-and-explicit-etcdversion.md)) |
| [0019](0019-scale-semantics-learner-growth-member-removal.md) | Scale semantics — 1↔3 via learner joins and member removal | Accepted (its five-member limitation is a decision, not future work, per [0045](0045-five-member-quorums-out-of-scope.md), #23; the root busybox join cleaner superseded by [0025](0025-origin-etcd-operand-and-explicit-etcdversion.md), #16, and the member-pod wipe extended to founders by [0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md), #4) |
| [0020](0020-adopt-openshift-api-conventions.md) | Adopt OpenShift API conventions; kube-api-linter enforcement | Accepted (one documented no-booleans exception, `Member.spec.retainData`: [0040](0040-version-handling-consolidated.md) V6, #42) |
| [0021](0021-member-replacement-data-plane-swap.md) | Member replacement — one-for-one data plane swap | Accepted (the `spec.dataplanes` swap superseded by [0039](0039-control-owned-placement.md), #42) |
| [0022](0022-endpoint-tier-and-consumer-validation.md) | Endpoint tier and consumer validation — one VIP proven by a kube-apiserver under churn | Accepted |
| [0023](0023-harness-failure-enforcement.md) | Harness failure enforcement — pipefail, .SHELLFLAGS, pipeline lint, meta-test proof | Accepted |
| [0024](0024-repo-renames-and-api-group-move.md) | Repository renames and API group move — etcd-multicluster | Accepted (superseded in part by [0026](0026-rename-etcdcluster-and-member-objects.md), #28) |
| [0025](0025-origin-etcd-operand-and-explicit-etcdversion.md) | OKD origin-etcd operand and explicit spec.etcdVersion | Accepted (amended by [0040](0040-version-handling-consolidated.md), #42: `spec.etcdVersion` optional; retired by [0042](0042-measured-etcd-versions.md), #44: the etcd line is measured, never declared) |
| [0026](0026-rename-etcdcluster-and-member-objects.md) | Object and submodule renames — EtcdCluster, Member, control-operator/, member-operator/ | Accepted |
| [0027](0027-dataplane-resource-and-evacuation-semantics.md) | Dataplane resource and evacuation semantics | Accepted (declared `failureDomain` and soft spare preference superseded by [0036](0036-etcdcluster-failure-domain-policy.md), #8; the `spec.dataplanes` half superseded by [0039](0039-control-owned-placement.md), #42; `status.members` gains per-zone counts beside it per [0048](0048-load-aware-dataplane-and-zone-selection.md), #53) |
| [0028](0028-latency-spike-result-same-region-three-azs.md) | Latency spike result — same-region three-AZ quorum passes the write SLO on stock etcd tuning | Accepted |
| [0029](0029-aws-quorum-vip-nlb-failover.md) | AWS quorum VIP — harness-owned NLB and the measured failover exposure | Accepted (NLB ownership superseded in part by [0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md), #35) |
| [0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md) | Multi-quorum data planes — pod-network members, dynamic NodePorts and one shared VIP | Accepted (D7's park-in-`PortConflict` outcome and the declared bind port superseded in part by [0043](0043-nlb-pool-and-operator-assigned-endpoint-ports.md), #36; client target model superseded in part by [0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md), #35; `Local` traffic policy rationale for member Services by [0032](0032-dataplane-volume-templates.md), #13 — restored by [0036](0036-etcdcluster-failure-domain-policy.md), #8; density-aware `selectNode` and the per-node cap superseded by [0036](0036-etcdcluster-failure-domain-policy.md) D13, #8) |
| [0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md) | `aws-nlb` operator provider — LBC TargetGroupBindings, dedicated VIP VPC, directional mgmt→data-plane trust | Accepted (D1/D2/D4/D7/D11 superseded in part by [0043](0043-nlb-pool-and-operator-assigned-endpoint-ports.md), #36/#37: NLB pool, operator-assigned ports, no `PortConflict`; D11's shard-by-operator path stands) |
| [0032](0032-dataplane-volume-templates.md) | Dataplane volume claim templates — PVC-backed members, unpinned, uniformly Cluster-routed | Accepted (D6 `Cluster` policy and peer SAN skip superseded by [0036](0036-etcdcluster-failure-domain-policy.md), #8: `Local`, SAN check on; the hostPath deletion cleaner it contrasted with retired by [0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md), #4) |
| [0033](0033-fips-capable-hardened-image-builds.md) | FIPS-capable operator builds on Red Hat Hardened Images | Accepted |
| [0034](0034-declarative-lifecycle-no-operation-objects.md) | Declarative-only lifecycle — no operation objects | Accepted |
| [0035](0035-sts-assume-role-dataplane-access.md) | STS assume-role data-plane access — EKS access entries, no static service accounts | Accepted (D3's stale "cleaner pods" inventory entry corrected by [0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md), #4: canary pods and coordinated drift-roll pod deletions) |
| [0036](0036-etcdcluster-failure-domain-policy.md) | EtcdCluster failure-domain policy — `cluster` / `clusterZone`, observed zones, enforced placement; address adopted from the scheduled pod, re-advertise on move | Accepted (amended 2026-11-12: D5/D8 superseded by D10–D15; D12 address model superseded in part by [0041](0041-peer-address-model-pod-ip-sans.md) and the join-wipe marker rule amended by [0040](0040-version-handling-consolidated.md), #42; D5's zone assignment amended by [0048](0048-load-aware-dataplane-and-zone-selection.md), #53: `cluster` assigns `spec.zone` opportunistically on zoned planes) |
| [0037](0037-dataplane-admission-webhook.md) | Data-plane admission webhook for Member CRs — plane-enforced projection shape, identity/storage immutability and advertisement grammar; self-managed serving certificates, leaf-only rotation | Accepted |
| [0038](0038-version-handling-and-update-mechanics.md) | Version handling and update mechanics — forward only, minor = replace, patch = in-place | Superseded by [0040](0040-version-handling-consolidated.md) (#42) |
| [0039](0039-control-owned-placement.md) | Control-owned placement — `status.placement.{current,target}`, no plane in spec, Dataplanes as shared hosting | Accepted (amended 2026-11-15: A1 single-voter update moves placement, A2 plane-scoped finalizer release; amended by [0048](0048-load-aware-dataplane-and-zone-selection.md), #53: candidate selection orders by `(plane, zone)` load before the name tie-break) |
| [0040](0040-version-handling-consolidated.md) | Version handling and update mechanics — one classification rule, two mechanics, as built | Accepted (two-declared-dimension model superseded by [0042](0042-measured-etcd-versions.md), #44: one measured etcd dimension, delivered is admission-only; V6's one-pass roll loop and V7's in-pass gate superseded in part by [0044](0044-in-place-step-machine-and-concurrent-reconciles.md), #43) |
| [0041](0041-peer-address-model-pod-ip-sans.md) | Peer address model — same-plane peers connect pod-to-pod; member certificates name the pod IP | Accepted |
| [0042](0042-measured-etcd-versions.md) | Measured etcd versions — canary preflight and pod-start stamps | Proposed (#44) |
| [0043](0043-nlb-pool-and-operator-assigned-endpoint-ports.md) | NLB pool and operator-assigned endpoint ports — `spec.endpoint.port` removed, one allocator, listener tags as the store | Accepted 2026-11-19 (#36, #37; the single-plane density skew in its Results retired by [0048](0048-load-aware-dataplane-and-zone-selection.md), #53) |
| [0044](0044-in-place-step-machine-and-concurrent-reconciles.md) | In-place roll as a stateless step machine — one member acted on per reconcile pass, concurrent reconciles | Accepted 2026-11-19 (#43; D3's single-pass atomicity and the #56 restart limitation retired by [0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md), #56: durable in-place intent) |
| [0045](0045-five-member-quorums-out-of-scope.md) | Quorum size stays 1 or 3 — five-member quorums out of scope | Accepted 2026-11-20 (#23, closed won't-do) |
| [0046](0046-harness-lifecycle-as-portable-sop-skills-and-site-bindings.md) | Harness lifecycle as portable SOP skills and site bindings | Accepted 2026-11-22 (#45; closes #39, #57, #38, #52; #49 partial) |
| [0047](0047-openshift-launch-path-rosa-hcp-site-binding-mixed-control-fleet.md) | OpenShift launch path — rosa CLI HCP, the OpenShift site binding, and the mixed-control (mgmt-optional) fleet | Accepted 2026-11-27 (#9; phase-2 2-cluster create/hydrate/cross-plane verify/teardown witnessed live 2026-12-04 in #65) |
| [0048](0048-load-aware-dataplane-and-zone-selection.md) | Load-aware Dataplane and zone selection, and Member owner provenance — per-zone counts, one reverse-sort `(plane, zone)` queue, `Member.spec.owner` | Accepted 2026-12-01 (#53) |
| [0049](0049-fleet-scoped-quorum-identity.md) | Fleet-scoped quorum identity — one derived name for every fleet-global object | Accepted 2026-12-02 (#54) |
| [0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md) | Member data hygiene and crash-safe in-place replacement — one member-scoped wipe, no cleaner pods, durable in-place intent; OpenShift SCC/PSA posture | Accepted 2026-12-02 (#4, #56) |
| [0051](0051-agent-first-repository-architecture-and-tiered-verification.md) | Agent-first repository architecture and tiered verification — context-budgeted guides, two-tier skills, repo guards, three verification tiers | Accepted 2026-12-04 (#65; closes #49, #61 with it; hosted CI tracked in #64) |

Use [`0000-template.md`](0000-template.md) for new records.

## Writing conventions

- An ADR records a decision and the context that produced it. Consequences
  may state **current limitations** ("X is not supported") but not **plans**
  ("X will be added later"). Each limitation points at the work item that
  owns it.
- Priorities, sequencing, TODOs, and open questions live as GitLab work
  items on this project, never in an ADR, README, or `AGENTS.md`.

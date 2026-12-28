# scripts/aws — AWS test fleet

Real-cloud fleet for the latency spike (#2) and the real-cloud e2e (#7).
These scripts run on the **host**, not in the devcontainer.

**Site binding (#45, D2).** Who and where — profile, region, fleet name,
admin CIDRs — lives in `site.env` (gitignored; `site.env.example`
documents the shape, `MCO_SITE_ENV` redirects the path), sourced by
`lib.sh` before `params.env`. The checked-in `params.env` is only the
fleet *shape*: CIDRs, instance types, versions, pool caps. With no
`site.env`, every script fails with the copy-and-fill-in message.

**Operate the fleet via `skills/`.** The runbooks this README used to
carry are SOP skills now, one per fleet layer, versioned with the code
(a change to a `scripts/aws/` verb updates its skill in the same pull request).
The authoring contract and the catalog index live in
[`skills/README.md`](../../skills/README.md); the per-layer map:

| Layer | Skill |
|---|---|
| Preflight + VPCs + bastions | `mco-aws-vpc` |
| Transit Gateway | `mco-aws-tgw` |
| EKS Auto Mode clusters | `mco-aws-eks-cluster` |
| ECR image set | `mco-aws-registry` |
| IRSA, dp-admin, access entries, LBCs | `mco-aws-identity` |
| Operators, Dataplanes, fleet-reset | `mco-launch-eks` |
| Fleet verification (raw read-only queries) | `mco-verify-fleet` |
| One EtcdCluster's lifecycle | `mco-quorum-lifecycle` |
| The e2e chain | `mco-suite-run` |
| Park / full destroy | `mco-aws-teardown` |
| Whole-fleet create/teardown cycles | `mco-aws-fleet-cycle` |

The selective rebuild-one-plane runbook is
[`skills/mco-aws-eks-cluster/references/selective-rebuild.md`](../../skills/mco-aws-eks-cluster/references/selective-rebuild.md).

| Script | What it owns |
|---|---|
| `preflight.sh` | pre-flight for a build (#45): identity, tool versions, AZ/instance/version support, Auto Mode roles, quota arithmetic (used + fleet need <= quota), fleet-name collisions against untagged `$FLEET-*` resources, egress-vs-allowlist WARN |
| `network.sh` | one VPC + one bastion/NAT instance per fleet member, plus the cluster-less VIP VPC that hosts the fleet NLB; `create fleet` = every cluster VPC in parallel, `destroy fleet` = every fleet VPC including the VIP |
| `tgw.sh` | the fleet Transit Gateway and each VPC's attachment + routes |
| `clusters.sh` | one EKS Auto Mode cluster per fleet member |
| `node-probe.sh` | storage/SELinux/fsync probe of a data-plane node; `peer-path` and `density` table modes for the #5 measurements (ADR-0030) |
| `verify.sh` | fleet connectivity: mgmt→data-plane APIs, SG NodePort range, member Services/EndpointSlices and node↔node NodePort paths, member PVCs on `etcd-gp3` (ADR-0032), the aws-nlb endpoint tier (TG targets == member pod IPs), NAT egress, the #38 IAM smoke (live == rendered templates, Access Analyzer, policy simulator), member pods IAM-free |
| `harness/aws/e2e/move.sh` | replace a member onto a 4th data plane (#10): declared swap + operator-driven evacuation |
| `harness/aws/e2e/update.sh` | the version ladder (#42, ADR-0040): one 3-member quorum walked along a chain of act pairs RESOLVED at run start from the update graphs (`scripts/operand-pin.sh pairs`; edges pick compatible endpoints, etcd is measured on every release; a run on the committed cache says so) under one continuous writer through the NLB — in-place respin acts (claim retention/adoption, member IDs unchanged), the REPLACE pair across a minor (join-first, `-a/-b` suffix flip, placement unchanged), a REAL in-channel PATCH pair and the DELIVERED-ONLY pair, each asserting its classification from the measured etcd delta, the S1 gap path (Dataplane deletion → re-selection onto the spare), the R1 single-voter and R3 three-member conservative-wins witnesses (patch-delivered + line-crossing must REPLACE, #46), the admission matrix, and a verify-equivalent tail (zero quorums/claims/volumes, no EBS orphans, every pool NLB gone). The AWS port of `harness/e2e/update.sh` |
| `harness/aws/e2e/mixed-arch.sh` | the #71 mixed-arch witness: ONE 3-member quorum with members on amd64 AND arm64 (Graviton) nodes, every member pinning the same composed index digest (ECR serves it whole, both arches read back), every member reporting the same measured etcd, a write on one member read back through another; fails closed on a fleet offering one architecture or a single-arch placement. Opt-in in `run.sh merge-batch` (`MIXED_ARCH=1`) |
| `harness/aws/e2e/tuning.sh` | #15's focused tuning acceptance (ADR-0057) on the fleet's real shape. Acts:<br>A: a fresh baseline on every ready voter, with 16Gi member-owned claims.<br>B and C4: config and combined image+config rolls under an NLB writer, sampled for serial restart.<br>C1–C3 (and C4 before the class fix): fail-closed guards; each declined spec is reverted before any member rolled, within a bound (a revert, not a rollback of a running roll).<br>D: real defragmentation, leader last, real reclaim, a clean close.<br>D2: the next update gated on actual recovery: no durable recovery claim, no action intent, no pending cycle, no running cool-down.<br>E: legacy opt-in at half the fleet's claim template on RETAINED claims and data, then a refused baseline raise.<br>F: the per-quorum floor above the template.<br>A read-only preflight refuses before any write. Fixtures are written and deleted only under their create-response UID. It writes no shared object, and the shared state is compared by UID at the tail. Four acts print NOT RUN ON EKS: the restore, the full 8Gi shape, the forced ambiguity, and the stalled-roll rollback. Opt-in ONLY, and ALONE: `run.sh tuning` is the one supported mode; never a merge-batch step, never beside another word. `harness/aws/e2e/chain-modes.sh` refuses every other mode naming tuning (`update tuning`, `smoke tuning`, `tuning:<arg>`, ...) before any live work, because `update.sh`, `mixed-arch.sh` and other suites run the harness-quorum sweep themselves. In the tuning mode `run.sh`'s trap deletes nothing and verifies the zero state read-only, leaving any residue as found |
| `harness/aws/e2e/readvertise.sh` | delete the NodeClaim hosting a PVC member (#8, ADR-0036): the member re-advertises on its replacement node's new IP in the same zone, the SAN check on, zero data loss |
| `lbc.sh` | the per-plane AWS Load Balancer Controller (helm + scoped IRSA) and the control operator's NLB-lifecycle role (#35, ADR-0031); `mgmt-role-down` removes the control role with both its inline policies |
| `sts.sh` | STS data-plane access (#18, ADR-0035): the fleet `<fleet>-dp-admin` role and its directional trust, one EKS access entry per plane mapped to group `etcd-multicluster-control`, the control ClusterRole/binding on every plane, the `sts:AssumeRole` grant on the control operator's mgmt IRSA role, and `decommission-static` for the retired `quorum-control` identity (SA/ClusterRole/binding/token per plane, `<dp>-kubeconfig` on mgmt); `runner-up`/`runner-down`/`runner-render` manage the harness-runner role the final e2e runs under (#45 D4) |
| `nlb.sh` | READ-ONLY fleet-VIP helpers (ADR-0031, ADR-0043): `pool` (each pool NLB's name, state and listener count), `dns <quorum>` (from `status.endpoint`), `slot <quorum>` (the pool NLB and port of the listener tagged with the quorum), `status`, `tg`, `wait`. The control operator owns the NLB pool, target groups and listeners; the planes' LBCs own target membership |
| `harness/aws/e2e/pool.sh` | the NLB pool (#36, ADR-0043), run with the operator at `ENDPOINT_PORT_RANGE=2379-2381`: seven one-member quorums span `eqo-vip-0/1/2` with 3/3/1 listeners, freed slots are reused at exactly the freed ports, and an NLB is deleted with its last listener |
| `harness/aws/perf/` | the density and throughput runs (110 quorums over the pool; waves of in-place rolls) — separate from the regression chain, see [`harness/aws/perf/README.md`](../../harness/aws/perf/README.md) |
| `harness/aws/e2e/failover.sh` | kill a follower's etcd and measure, through the shared NLB, how long new connections can still hit it (#17's 5000 ms bound); prints the exposure window for ADR-0029/0031 |
| `harness/aws/e2e/prober.sh` | in-pod prober for `failover.sh`: sequential fresh-connection PUTs, one line per attempt with the serving member |
| `registry.sh` | ECR repos, multi-arch operator/VIP images (`build --platform`, read back per arch), the operand ladder's composed amd64+arm64 index published to ECR under the pinned digests (`mirror`, via `scripts/operand-pin.sh publish --target ecr`); `down` deletes the binding's own repositories |
| `fleet.sh` | whole-fleet lifecycle (#45, Task 0.6 + C5): `up [--sanity]` (preflight → network → TGW → clusters → registry → deploy → verify — or the light `sanity` check with `--sanity` — one `=== STEP` marker pair per step in the binding's `fleet.log`), `park` (zero quorums with the operators live, LBC/STS down, clusters gone, exactly the recorded OIDC providers deleted; keeps VPC/TGW/bastions), `down` (park → TGW → network → ECR → runner role → mgmt control role → `status --expect-empty`), `sanity` (the light up-and-communicating check: clusters ACTIVE + `/readyz`, operators Available, every Dataplane Ready, mgmt → every dp API privately over the TGW probing all in-use ENIs, a dp node-to-node ring; one throwaway namespace per cluster, ≤ 10 min; either identity), `cycle [n]` (refuses a non-empty footprint, then n × up --sanity → down → status --expect-empty, `=== CYCLE i/n up\|down\|empty` markers with per-phase wall-clock, `CYCLE_RESULT` at the end; a failure stops at the failing phase and keeps the fleet as it is) and `status` (fifteen resource-class lines in down's teardown order, everything scoped to the fleet's names or tags; the oidc count unions the live issuers, the recorded ARNs and the eksctl-tagged providers). The lifecycle verbs (`up\|park\|down\|cycle`) refuse the harness-runner identity — only the e2e chain runs under the runner (D4) |
| `deploy.sh` | cert-manager, per-plane LBC + IRSA, the `etcd-gp3` StorageClass per plane, operators from ECR, STS data-plane access (`sts.sh`), Dataplane objects (STS auth + the gp3 claim template). The control operator is deployed with `--endpoint-port-range=${ENDPOINT_PORT_RANGE:-2379-2428}`, `--max-concurrent-reconciles=${MAX_CONCURRENT_RECONCILES:-8}`, `--dataplane-qps=50`, `--dataplane-burst=100`, requests 250m/256Mi and no limits (R2 of #36/#37/#43); `lbc.sh` takes an optional `LBC_TGB_CONCURRENCY` for the LBC's TargetGroupBinding workers |
| `harness/aws/e2e/*.sh` | selective launch / operate / stop checks of an EtcdCluster on the fleet, plus the shared-NLB multi-quorum suite |

## Backup bucket IAM (#6, ADR-0055)

The control operator's backup Jobs upload quorum snapshots to S3 from
the **management cluster**; the data planes never see an AWS credential.
The grant is the `backup-lifecycle` inline policy on the control
operator's mgmt IRSA role (`<fleet>-mgmt-control-operator`), versioned as
[`control-operator/config/aws/iam/control-operator-backup.policy.json.tpl`](../../control-operator/config/aws/iam/README.md)
and rendered site-neutrally by `iam-render.sh` with two binding values —
the bucket ARN and the SSE-KMS key ARN (create both in the binding's
account/region; the template hardcodes neither):

```console
$ scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator-backup.policy.json.tpl \
    BACKUP_BUCKET_ARN=arn:aws:s3:::<backup-bucket> \
    BACKUP_KMS_KEY_ARN=<key-arn> > backup-lifecycle.json
$ aws iam put-role-policy --role-name <fleet>-mgmt-control-operator \
    --policy-name backup-lifecycle --policy-document file://backup-lifecycle.json
```

EtcdClusters then reference the bucket per quorum through
`spec.backup.storage.s3` (bucket, region, optional `kmsKeyARN`);
credentials come from a Secret holding either a bare IAM role ARN
(assumed through the `etcd-backup-job` ServiceAccount's projected token)
or a static AWS credentials file. The kind fleet needs none of this:
`make e2e-backup` proves the same wire format against the in-cluster S3
mock.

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

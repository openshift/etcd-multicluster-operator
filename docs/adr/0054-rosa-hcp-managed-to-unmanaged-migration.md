# ADR-0054: ROSA HCP Managed-to-Unmanaged etcd migration — write-paused snapshot cutover, tuning parity and full-HA gate

- **Status:** Proposed (#75)
- **Date:** 2026-12-27
- **Work items:** #75 (depends on #6, #15, #19, #20; cross-repository HyperShift change in `openshift/hypershift`)
- **Amends:** [ADR-0008](0008-client-exposure-stable-l4-endpoints.md), [ADR-0011](0011-backup-restore-architecture.md), and [ADR-0012](0012-hosted-cp-mobility-repoint.md) — defines the one-way inboard `Managed` to outboard `Unmanaged` onboarding path alongside ADR-0012's cross-management-cluster repoint model

## Context

Existing ROSA HCP clusters run HyperShift's inboard `Managed` etcd (`StatefulSet` inside the management cluster). Onboarding those clusters onto outboard `EtcdCluster` quorums managed by `etcd-multicluster-operator` requires moving live cluster state without losing writes, degrading fault tolerance, or silently regressing etcd tunings.

Direct inspection of `openshift/hypershift` (`main`, 2026-12-27) and `etcd-multicluster-operator` (`control-operator@21b2e4d`, `member-operator@5907dc4`) establishes four binding facts:

1. **Live cross-cluster Learner+Takeover from inboard HyperShift etcd is structurally mismatched to a one-way exit.**
   - HyperShift's inboard `etcd` StatefulSet (`control-plane-operator/controllers/hostedcontrolplane/v2/assets/etcd/statefulset.yaml`, `v2/etcd/statefulset.go:89-95`) advertises cluster-local headless Service DNS (`https://etcd-{0,1,2}.etcd-discovery.<ns>.svc:2380`) on management-cluster pod IPs and hardcodes that peer URL in its `reset-member` init container.
   - Inboard peer mTLS (`control-plane-operator/controllers/hostedcontrolplane/pki/etcd.go:45-55`) issues `etcd-peer-tls` with SANs restricted to `*.etcd-discovery.<ns>.svc`, `*.etcd-discovery.<ns>.svc.cluster.local`, `127.0.0.1`, and `::1`, signed by a single operator-managed CA (`etcd-signer` projected to `etcd-ca`). `etcd-multicluster-operator` likewise mints one self-signed CA per `EtcdCluster` (`control-operator/internal/controller/pki_ca.go:67`) and enforces `--peer-client-cert-auth=true` with IP-SAN verification (`member-operator/internal/controller/member_controller.go:1122-1131`).
   - Forming a live Raft bridge between inboard and outboard members would require retrofitting cross-cluster peer endpoints, routable peer-cert SANs, and dual-CA trust onto HyperShift's inboard StatefulSet solely to vacate it once.
2. **HyperShift already supports an airtight write fence and preserves secret encryption in place.**
   - Setting `HostedCluster.spec.pausedUntil: "true"` propagates to `HostedControlPlane.spec.pausedUntil`, halting CPO reconciliation (`hostedcontrolplane_controller.go:875`).
   - Scaling the three etcd-writing deployments (`kube-apiserver`, `openshift-apiserver`, `openshift-oauth-apiserver`) to `0` replicas in the HCP namespace stops all control-plane writes (the same fence documented in HyperShift's `manual-etcd-backup.md`). Guest worker workloads remain running, and mutating the same `HostedCluster` in place keeps `spec.secretEncryption` (AESCBC / KMS) intact without key export or re-encryption.
3. **HyperShift currently blocks one-way `Managed` to `Unmanaged` transitions and tears down inboard etcd unsafely.**
   - `EtcdSpec.ManagementType` enforces `x-kubernetes-validations: rule: self == oldSelf` on both `HostedCluster` and `HostedControlPlane` (`api/hypershift/v1beta1/hostedcluster_types.go:2476`).
   - `HostedClusterReconciler` (`hypershift-operator/controllers/hostedcluster/hostedcluster_controller.go:3517-3523`) copies `spec.etcd.unmanaged` onto `HostedControlPlane` without clearing `hcp.Spec.Etcd.Managed`, which trips the union CEL rule `self.managementType == 'Managed' ? has(self.managed) : !has(self.managed)`.
   - The `etcd` component's `WithPredicate(isManagedETCD)` causes `controlPlaneWorkload.Reconcile` (`support/controlplane-component/controlplane-component.go:214-216`) to call `c.delete()` immediately on the same reconcile pass without verifying that `kube-apiserver`, `openshift-apiserver`, and `openshift-oauth-apiserver` have left `etcd-client`.
   - `reconcileEtcdCerts` (`hostedcontrolplane_controller.go:1661`) early-returns when `ManagementType != Managed`, leaving `etcd-signer`, `etcd-ca`, `etcd-server-tls`, `etcd-peer-tls`, and `etcd-metrics-*` orphaned. The StatefulSet sets `persistentVolumeClaimRetentionPolicy.whenDeleted: Retain`, leaving `data-etcd-{0,1,2}` PVCs on disk.
   - `reconcileUnmanagedEtcd` (`hostedcontrolplane_controller.go:2449-2457`) requires client Secret keys `etcd-client-ca.crt`, `etcd-client.crt`, and `etcd-client.key`, whereas `EtcdCluster` currently issues `kubernetes.io/tls` (`ca.crt`, `tls.crt`, `tls.key`).
4. **HyperShift inboard etcd and `etcd-multicluster-operator` do not have tuning, backup, or observability parity today.**

   The table states the gap as audited (2026-12-27) and what now exists
   on the #6/#15 branches — neither of which declares this migration
   ready: [ADR-0055](0055-backup-restore-s3-kms-presigned.md) is Accepted
   with live witnesses, [ADR-0057](0057-hypershift-parity-tuning-and-maintenance.md)
   is Proposed with its kind drill and Tier-3 chain unwitnessed.

| Setting | HyperShift inboard `etcd` | `etcd-multicluster-operator` | Impact |
|---|---|---|---|
| `--quota-backend-bytes` | `8589934592` (8 GiB) | 8 GiB baseline through `spec.tuning.backendQuota`, bounded 1Gi–8Gi (#15, ADR-0057); a legacy quorum keeps the 2 GiB binary default until adopted | DBs >2 GiB trigger `NOSPACE` read-only lock on an unadopted legacy quorum |
| Defragmentation | `etcd-defrag-controller` (10m, >100 MB, >45% fragmented, leader-safe) | Hub-coordinated defrag with the same fixed thresholds, followers first, leader last (#15, ADR-0057) | Unreclaimed free space grows into quota |
| TLS security profile | `ETCD_TLS_MIN_VERSION`, `ETCD_CIPHER_SUITES`, `ETCD_LISTEN_CURVE_PREFERENCES` from `HCP.Spec.Configuration.TLSSecurityProfile` | Bounded `spec.tuning.tls`: a 1.2 floor with a secure suite allowlist, 1.3 with no suite list; required curve preferences are always rejected (#15, ADR-0057) | Compliance regression on `Modern` or custom profiles — a source policy requiring curve groups fails closed and must be refused, not approximated |
| `--snapshot-count` | `10000` | 10000 baseline through `spec.tuning.snapshotCount` (#15, ADR-0057) | 10x WAL/memory retention, slower learner catch-up |
| Requests and priority | `300m` CPU / `600Mi` memory, `priorityClassName: hypershift-etcd` | 300m/600Mi requests with no limits and the non-preempting `etcd-multicluster-member` class of equivalent value, through `spec.tuning` (#15, ADR-0057) | Throttling or eviction under ROSA control-plane load |
| PVC size | Per-`HostedCluster` (`Managed.Storage.PersistentVolume.Size`, default `8Gi`) | Per-`Dataplane` template plus the per-quorum `spec.tuning.minimumDataVolumeSize`; a fresh claim takes max(template, floor, 2x quota) (#15, ADR-0057) | Must exceed 2x backend quota and oversized HCs |
| Backup and restore | `HCPEtcdBackup` + OADP (`Managed`-only) | Management-cluster S3/KMS snapshot Jobs, on-demand trigger, retention pruning, SigV4 presigned creation-time restore (#6, ADR-0055 — Accepted) | Cutover coverage now exists on the outboard side |
| Metrics | `ETCD_METRICS=extensive`, `etcd-metrics` proxy (`:2381`), `ServiceMonitor` | `--metrics=extensive` is the fixed baseline level (not user-settable); the secure scrape surface and `ServiceMonitor` remain absent (#20) | Cutover still removes HyperShift's `etcd` ServiceMonitor |
| Cert renewal | CPO-managed rotation | cert-manager renews Secrets without member reload (#19) | Expiry cliff on member serving/peer certs |

## Decision

**D1. One-way `Managed -> Unmanaged` cutover uses write-paused snapshot dump and DR restore, not live Learner+Takeover.**
Migrating an existing ROSA HCP cluster off inboard HyperShift etcd dumps a quiescent etcd snapshot from the inboard StatefulSet and seeds the outboard `EtcdCluster` through `etcd-multicluster-operator`'s DR snapshot-restore path (#6), applying `--bump-revision 1000000000 --mark-compacted` (matching HyperShift's `v2/etcd/etcd-init.sh:32`) and stamping the member UID marker (`.member-uid`) so `wipe-stale-data` preserves the restored data directory (`member_controller.go:1320-1338`). Live cross-cluster Raft peering between HyperShift's inboard StatefulSet and an outboard `EtcdCluster` is rejected.

**D2. Live outboard `EtcdCluster` A -> `EtcdCluster` B takeover is out of scope.**
Once a `HostedCluster` runs on an outboard `EtcdCluster`, fleet movement inside a hub uses member replacement across `Dataplane` objects (ADR-0021, ADR-0039, ADR-0052). Moving a quorum between separate fleets or hubs uses the same #6 DR snapshot backup/restore mechanics rather than a bespoke live takeover state machine.

**D3. Writes are fenced via HyperShift's existing `pausedUntil` and API-server scale-to-zero mechanism.**
No custom read-only admission mode is introduced in HyperShift. Cutover sets `HostedCluster.spec.pausedUntil: "true"` and scales `kube-apiserver`, `openshift-apiserver`, and `openshift-oauth-apiserver` to `0` replicas until the snapshot is captured, restored, and verified on the outboard quorum. Because the `HostedCluster` object is updated in place, `spec.secretEncryption` is unchanged.

**D4. Outboard `EtcdCluster` must reach full 3-member HA before customer API servers reactivate.**
A customer `HostedCluster` is never unpaused against a 1-member outboard quorum. Restore seeds the first member and the control operator scales `1 -> 3` via learner joins (ADR-0019); cutover proceeds to repoint `HostedCluster` only after the target `EtcdCluster` reports `members=3`, `QuorumHealthy=True`, `PlacementVerified=True`, 3 voters, 0 learners, and `EndpointReady=True`.

**D5. Tuning, backup, observability, and PKI parity are hard preconditions for customer cutover.**
An outboard `EtcdCluster` receiving a migrated ROSA HCP control plane must satisfy parity with HyperShift's inboard etcd before the write fence opens:
- Backend quota >= inboard `ETCD_QUOTA_BACKEND_BYTES` (8 GiB), `--snapshot-count=10000`, matching TLS security profile, matching/adequate member requests and PriorityClass, per-quorum PVC headroom >= 2x quota, and active leader-safe defragmentation (#15).
- Active automated S3/KMS snapshot backup and verified restore support (#6).
- `--metrics=extensive` and scrapeable metrics / `ServiceMonitor` (#20).
- Operator-managed HyperShift-format client Secret (`etcd-client-ca.crt`, `etcd-client.crt`, `etcd-client.key`) and member certificate renewal rollout (#19).
- Target measured etcd version >= inboard etcd version (forward-only, ADR-0018/ADR-0042).

**D6. HyperShift enables one-way `Managed -> Unmanaged` cutover with gated teardown and retained PVCs as the rollback net.**
In `openshift/hypershift`:
- `EtcdSpec.ManagementType` CEL allows `self == oldSelf || (oldSelf == 'Managed' && self == 'Unmanaged')`, rejecting transitions from `Managed` clusters with `Managed.Shards` set, and never allowing `Unmanaged -> Managed`.
- `HostedClusterReconciler` clears `hcp.Spec.Etcd.Managed = nil` when `ManagementType == Unmanaged`.
- `control-plane-operator` gates deletion of the managed `etcd` StatefulSet and Services on `kube-apiserver`, `openshift-apiserver`, and `openshift-oauth-apiserver` having either `0` running pods or completed rollout onto the unmanaged endpoint.
- After the managed `etcd` StatefulSet is absent, `control-plane-operator` deletes orphaned managed-etcd PKI (`etcd-signer`, `etcd-ca`, `etcd-server-tls`, `etcd-peer-tls`, `etcd-metrics-*`).
- Inboard PVCs (`data-etcd-{0,1,2}`) stay retained (`whenDeleted: Retain`) until the operator completes post-cutover verification and deletes them explicitly as the final cleanup step.

**D7. The operator-facing procedure is delivered as a portable fleet SOP skill (`skills/mco-hcp-migrate-etcd/SKILL.md`).**
The skill conforms to `skills/README.md` (six sections, self-contained `### Step N` blocks, read-back `Success:` checks, `harness/skills-gate.sh`, and `harness/portability-gate.sh`), enforces all D5 parity checks as read-only preconditions before mutating anything, holds D4's full-HA gate before repointing, and keeps inboard PVCs intact as the rollback path until final verification passes.

## Consequences

- **Positive:**
  - Reuses `#6`'s DR snapshot-restore path as the migration loader — zero throwaway live-takeover machinery, and every migration validates DR restore.
  - Preserves `HostedCluster` identity, guest worker connectivity, and `spec.secretEncryption` in place.
  - Eliminates silent regressions in quota, defragmentation, TLS compliance, backups, and metrics at cutover.
  - Retains a clean rollback boundary on inboard `data-etcd-{0,1,2}` PVCs until post-cutover verification passes.
- **Negative / Accepted Trade-offs:**
  - Cutover incurs a bounded guest control-plane API outage (writes and reads paused while API servers are scaled to `0`) covering snapshot save, restore, `1 -> 3` learner convergence, and API-server startup. Guest workloads on worker nodes continue running.
  - Clusters using TechPreview `Managed.Shards` are excluded from single-endpoint `Managed -> Unmanaged` cutover.
- **Current Limitations (updated 2026-12-28):**
  - Automated S3/KMS backup and the declarative snapshot-restore bootstrap exist and are witnessed (#6, [ADR-0055](0055-backup-restore-s3-kms-presigned.md)).
  - HyperShift-parity tuning (`spec.tuning`: quota, snapshot count, TLS policy, requests/priority class, per-quorum PVC floor) and scheduled defragmentation exist on the #15 branch ([ADR-0057](0057-hypershift-parity-tuning-and-maintenance.md), Proposed — the kind drill and Tier-3 chain are unwitnessed, and legacy quorums keep their legacy render until adopted).
  - HyperShift-format client Secret projection (`etcd-client-*.crt`) and renewed-cert member rollout do not exist yet (#19).
  - `--metrics=extensive` and metrics/ServiceMonitor exposure do not exist yet (#20).
  - Per-consumer client certificates for post-migration cross-management-cluster HCP mobility remain separate (#3, ADR-0012).
  - `openshift/hypershift` still enforces immutable `ManagementType`, leaves `hcp.Spec.Etcd.Managed` populated, deletes the managed `etcd` component ungated, and leaves managed-etcd PKI behind (#75).
  - The SOP skill `skills/mco-hcp-migrate-etcd/SKILL.md` and its e2e witness do not exist yet (#75).

## Verification

Status stays `Proposed` until all of the following witnesses are recorded:

- Unit/envtest and CRD CEL tests in `openshift/hypershift` proving one-way `Managed -> Unmanaged` admission, `Unmanaged -> Managed` rejection, `Managed.Shards` rejection, `hcp.Spec.Etcd.Managed` clearing, gated `etcd` StatefulSet deletion, and managed-etcd PKI cleanup.
- Tier 1 (`make gates`) and Tier 2 (`kind`) witnesses for the required slices of #6, #15, #19, and #20.
- An end-to-end migration drill proving snapshot dump -> restore -> `1 -> 3` full-HA convergence -> tuning-parity verification -> `kube-apiserver` repoint -> zero data loss -> inboard etcd teardown -> retained-PVC cleanup.
- `make lint` (`harness/skills-gate.sh` and `harness/portability-gate.sh`) green on `skills/mco-hcp-migrate-etcd/SKILL.md`.

## Residual / Unwitnessed Boundaries

- Live zero-downtime migration with zero API write-freeze window is explicitly not provided; the design accepts a bounded control-plane API freeze while worker workloads remain unaffected.
- Multi-shard (`EtcdSharding`) managed clusters are not covered.
- Cross-management-cluster HCP mobility after onboarding continues to depend on per-consumer client cert fencing (#3, ADR-0012).

# ADR-0055: Backup and restore — management-cluster S3/KMS snapshot Jobs, on-demand trigger, SigV4 presigned creation-time restore, restore-then-grow

- **Status:** Accepted 2026-12-28 (#6) — witnessed by the local 5-cluster kind Tier 1 + Tier 2 sweep (`make gates`, `make fips-check`, `make e2e-backup`, all 12 Tier 2 suites, `perf-smoke`, 0 failures) and AWS EKS `eqo-usw2` (`us-west-2`: real S3 + SSE-KMS CMK + EKS OIDC IRSA `AssumeRoleWithWebIdentity` scheduled/manual backups, exact `retentionCount=2`, SigV4-presigned HTTPS restore + `1->3` HA growth, 0 signature/token leaks, 18/18 PASS)
- **Date:** 2026-12-27
- **Work item:** #6 (unblocks the #75 ROSA HCP migration, whose ADR-0054 D5 makes active backup and verified restore a cutover precondition)
- **Amends:** [ADR-0011](0011-backup-restore-architecture.md) — the execution boundary of backup and restore (its policy-through-the-hub principle stands)
- **Cross-references:** [ADR-0034](0034-declarative-lifecycle-no-operation-objects.md) (declarative lifecycle, no operation CRs), [ADR-0046](0046-harness-lifecycle-as-portable-sop-skills-and-site-bindings.md) and [ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md) (zero cloud IAM on the data planes), [ADR-0049](0049-fleet-scoped-quorum-identity.md) (the fleet identity that keys snapshot prefixes), [ADR-0054](0054-rosa-hcp-managed-to-unmanaged-migration.md) (the migration that consumes this path)

## Context

ADR-0011 (2026-11-05) sketched backup/restore as a per-member
backup-restore sidecar writing directly to the object store — the
etcd-druid pattern — with credentials distributed through the agent
channel. Three constraints have sharpened since:

1. **Data planes are cloud-IAM-free by decision** (ADR-0046, ADR-0050):
   member pods carry no AWS identity, annotation or credential, which is
   what keeps them admissible under OpenShift `restricted-v2` and the
   zero-state posture verifiable. A per-member S3 sidecar needs per-member
   object-store credentials; distributing them would reverse the boundary
   for zero operational benefit on 1- and 3-member quorums.
2. **Unmanaged etcd owns its own backup story.** HyperShift's
   `HCPEtcdBackup` covers `Managed` etcd only; with outboard `EtcdCluster`
   quorums (and with the ADR-0054 migration off inboard etcd) the provider
   — this system — owns backup and restore end to end.
3. **Snapshot data must never scale through a hub, but must survive one.**
   ADR-0011's own goal stands: backups outlive the management cluster, and
   a fleet carries hundreds of quorums, so snapshot bytes cannot flow
   through the control plane. A per-quorum scheduled Job on the management
   cluster moves the same bytes a sidecar would, without the IAM problem.

Direct inspection of the merged trees (member-operator C1, control-operator
C2 of #6, 2026-12-27) establishes the operand contract the restore relies
on: the official OCP payload etcd image (ADR-0053) ships `sh`, `etcdctl`,
`etcdutl` and `curl`; the member pod's gate script runs after
`wipe-stale-data` (which stamps `.member-uid`) and after address adoption;
and the HyperShift `HCPEtcdBackup` wire format — S3 + optional SSE-KMS,
`<prefix>/<timestamp>.db` keys, trust pinned to
`system:serviceaccount:<ns>:etcd-backup-job` — is the artifact format a
future productization would share.

## Decision

**D1. Declarative backup policy, on-demand trigger, immutable
creation-time restore (ADR-0034).**
`EtcdCluster.spec.backup` carries the whole backup policy —
`storage.storageType=S3`,
`storage.s3.{bucket, region, keyPrefix, credentials, kmsKeyARN, endpoint}`,
`intervalSeconds`, `retentionCount` — with observations in
`status.backup` (`lastSnapshotURL`, `lastBackupTime`, `lastTrigger`,
`lastSnapshotSizeBytes`, `lastJobName`) and a `BackupRecent` condition
(True inside twice the interval, at least 15 minutes; False
`BackupPending`/`BackupStale`/`BackupFailed`/`OperatorImageUnknown`).
On-demand snapshots are requested by bumping the
`etcd-multicluster.managed.openshift.io/backup-trigger` annotation — the
value is consumed into `status.backup.lastTrigger` — never by an
operation CR. `EtcdCluster.spec.restore` is the creation-time restore
input (`url`: `s3://` or `https://`, optional
`s3.{region, credentials, endpoint}` for presigning), immutable after
creation: a snapshot seeds a quorum once, and a live quorum has no
re-seed semantics.

**D2. Management-cluster execution: backup Jobs and SigV4 presigning
(amends ADR-0011; preserves ADR-0046/0050).**
Snapshots are taken by `batch/v1` Jobs the control operator creates in
the quorum's namespace on the **management cluster**: an init container
of the quorum's own operand image runs `etcdctl snapshot save` against
`status.endpoint` with the quorum's client certificate, and the upload
container of the operator's own image (`backup-upload` subcommand)
streams the file to S3 with SSE-KMS when `kmsKeyARN` is set, then prunes
the retention tail under the quorum's prefix
(`<keyPrefix>/<fleetID>/`, ADR-0049) so two quorums sharing a bucket never
prune each other. Credentials are auto-detected from the backup Secret's
`credentials` payload: a bare IAM role ARN
(`arn:aws:iam::…`) runs the container under the `etcd-backup-job`
ServiceAccount with a projected `sts.amazonaws.com` token — the ROSA
STS/IRSA shape, `HCPEtcdBackup`'s wire format — and a static AWS shared
credentials file is mounted read-only; no payload keeps the ambient
(IRSA) identity. Restore presigning is SigV4 `GetObject` minted on the
management cluster for a 30-minute window; the data plane receives only
the short-lived presigned HTTPS URL and never sees an AWS credential.
Snapshot keys follow HyperShift's layout:
`<keyPrefix>/<fleetID>/<unix-timestamp>.db`.

**D3. Restore-then-grow bootstrap.**
A quorum created with `spec.restore` places and restores **one** founding
member (the placement, membership and failure-response paths converge on
1 while the restore is pending, so no peer joins a half-seeded cluster
and nothing replaces or shrinks it). The member pod's gate script runs
after `wipe-stale-data` and after address adoption: it waits for the
restore Secret, downloads the presigned URL with `curl`, fails closed on
an S3 XML error document, stages under `.restore-staging` on the member's
own volume, and runs `etcdutl`/`etcdctl snapshot restore
--bump-revision=1000000000 --mark-compacted` (HyperShift's own flags)
before swapping `member/` into the data directory — preserving
`.member-uid` and the WAL semantics of the restored cluster ID. The
restore is idempotent: a member with `member/snap/db` present skips it
entirely. Once the founding member reports healthy with a leader, the
control operator marks `SnapshotRestored=True`, deletes the
`restore-snapshot` Secret from the fleet namespace (its absence makes
later restarts skip the restore), and the quorum grows `1 ->
spec.members` through the ordinary learner joins of `scale.go`
(ADR-0019). Presigned URLs carry their SigV4 signature in the query
string: every log line, event and condition message names the object
with the query string stripped (`X-Amz-Signature` never appears in pod
logs, `EtcdCluster` conditions or events).

**D4. The OADP/HyperShift boundary.**
The mechanism is 100% self-contained in `etcd-multicluster-operator`:
no Velero/OADP plugin, no HyperShift code, no new image in the supply
chain (the snapshot container is the composed payload operand, the
upload container is the control operator image itself). Snapshot
artifacts are plain etcd v3 snapshot files in S3 under
`HCPEtcdBackup`-shaped keys with optional SSE-KMS, so they are
artifact-interchangeable with HyperShift's own backups — the ROSA HCP
migration (ADR-0054 D1) consumes this exact path as its DR loader.

## Consequences

- **Positive:**
  - The data planes stay cloud-IAM-free — the whole S3/KMS surface,
    credentials included, lives on the management cluster.
  - Backups outlive any management cluster: the bucket is the recovery
    point, and a brand-new quorum anywhere restores from it.
  - Every restore drill doubles as the migration loader; restore is
    exercised as a first-class day-2 act, not a runbook.
  - One execution path serves EKS (IRSA) and ROSA (web identity) through
    the same credential auto-detection.
- **Negative / Accepted trade-offs:**
  - A management-cluster outage pauses scheduled snapshots (the quorum
    keeps serving; `BackupRecent` goes stale and says so). Snapshots are
    full, per-quorum, on an interval — no delta snapshots and no
    cross-member quorum-consistency pre-check beyond `etcdctl`'s own
    snapshot semantics.
  - The restore path is creation-time only: in-place member re-seeding
    from a snapshot (ADR-0011's mode 1) is not provided — member
    replacement on retained claims (ADR-0050) covers the corruption
    cases, and a wrong restore means delete-and-recreate.
  - Backup Jobs snapshot through `status.endpoint`, so a quorum without
    a reachable VIP does not back up; the `BackupRecent` condition
    reports it.
- **Current limitations:**
  - Only S3 storage; AzureBlob from ADR-0011's sketch is not
    implemented.
  - Scheduled defragmentation interplay (snapshot after defrag) is
    #15's, not this one's.
  - Cross-region or cross-account bucket replication is the site's own
    DR story, not the operator's.

## Verification

Status stays `Proposed` until all of the following are recorded:

- Tier 1 in both submodules: the unit/envtest suites of the #6 chunks
  (backup Job builder and backoff, restore projection and Secret
  lifecycle, credential mode parsing, CEL and webhook immutability) and
  the IAM reflection test (`internal/awsbackup/iam_policy_test.go`)
  holding every SDK method called against
  `control-operator-backup.policy.json.tpl`.
- Tier 2: `make e2e-backup` (ADR-0055's drill) green on the kind fleet —
  scheduled backup, on-demand trigger, retention pruning, presigned
  restore, `1 -> 3` growth, sentinel durability, revision floor, SigV4
  redaction — with the suite selected mechanically by
  `scripts/select-suites.sh` for every backup/restore change class.
- Tier 3: the merge-batch AWS/ROSA chain with the `backup-lifecycle`
  inline policy rendered site-neutrally from
  `control-operator-backup.policy.json.tpl`
  (`BACKUP_BUCKET_ARN`/`BACKUP_KMS_KEY_ARN` from the site binding) and
  attached to the control operator's management role.

## Residual / Unwitnessed boundaries

- Delta snapshots and the druid-style quorum-consistency pre-check are
  not implemented; full `etcdctl snapshot save` is the only capture
  path.
- Presigned restore URLs are unencrypted HTTP on S3-compatible test
  endpoints (`endpoint: http://…`); on AWS itself the presigned URL is
  HTTPS by construction.
- Backup of 5-member quorums is out of scope with the quorums
  themselves (ADR-0045).

# ADR-0011: Backup and restore — data plane direct to object store, control plane policy-only

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

Backups must survive the loss of any management cluster (the controlling
hub), and fleets carry hundreds of quorums, so snapshot data cannot scale
through a hub. HyperShift's HCPEtcdBackup CRD (one-shot, immutable, S3 or
AzureBlob, optional KMS encryption) covers *managed* etcd only — with
unmanaged etcd, backup/restore is the external provider's (our)
responsibility. etcd-druid's backup-restore sidecar (full + delta
snapshots, quorum-consistency check before snapshot, defrag) is proven
operand behavior.

## Decision

- **Policy flows through the control plane; etcd data never does.** The
  hub sets backup policy (schedule, retention, bucket, KMS key) on the
  projected member state; each member's backup-restore sidecar snapshots
  directly to the object store (S3/AzureBlob on cloud, S3-compatible
  on-prem) and reports status conditions (`BackupRecent`, snapshot
  revision/timestamp) upstream.
- Snapshots are full + delta (druid pattern), quorum-consistency-checked
  (member revision agreement before snapshot), KMS-encrypted at rest.
- Restore modes:
  1. **In-place member restore:** fresh PVC seeded from the latest
     snapshot set by an init step — used for member data corruption.
  2. **Quorum-level DR:** a new quorum seeded from the object store.
- Restore drills are release-blocking qualification steps, not runbooks
  that ship untested.

## Consequences

+ Backups continue when the hub or a management cluster is down; the
  safety net is independent of the management tier.
+ No bandwidth or trust burden on the hub↔member channel.
+ Alignment with HyperShift's own storage model (S3/AzureBlob + KMS)
  eases the eventual productization story.
− Per-member object-store credentials must be distributed and rotated
  through the agent channel (same machinery as member certs).
− Snapshot consistency checking adds a coordination step between members
  (druid already solves this; reuse).

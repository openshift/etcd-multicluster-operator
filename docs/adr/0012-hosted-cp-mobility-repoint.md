# ADR-0012: Hosted control plane mobility — repoint, not restore

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

The purpose of the fleet design: move HyperShift guests across
management clusters without outages, and keep etcd resilient beyond
individual management-cluster failures. Today's managed-etcd move
procedure (HCPEtcdBackup on the source, new HostedCluster on the target
with `restoreSnapshotURL`) restores from a snapshot — RPO is the backup
gap and the move is heavyweight. `EtcdSpec.ManagementType` is immutable,
but a move creates a new HostedCluster object anyway, so this is not a
constraint.

## Decision

- **A move is a repoint:** create the new HostedCluster on the target
  management cluster with the SAME unmanaged-etcd endpoint (the quorum
  VIP, stable per ADR-0010) and a clientSecret for the same quorum CA.
  The new kube-apiserver starts against live, current data: zero etcd
  RPO; RTO is control-plane provisioning; guest nodes reconnect via
  Konnectivity exactly as in today's move flow.
- **Fencing is mandatory:** the old and new hosted control planes must
  never run against the same quorum simultaneously (two API servers
  writing one etcd is a data-plane split brain). Enforced by revoking
  the old hosted CP's client certificate before the new one is issued —
  the PKI controller gives the quorum service a fencing primitive
  HyperShift does not have natively.
- **Control-data DR for the quorum service itself:** EtcdQuorum CRs are
  declarative and GitOps-able; quorum CA key material is stored
  KMS-encrypted in the object store alongside snapshots; a new hub
  restores the CA and **adopts** the running quorum (an
  `adoptExisting` reconcile mode that reads live member state instead of
  bootstrapping). Hosted-CP clientSecrets can then be re-issued by the
  new hub from the restored CA.

## Consequences

+ Cross-management-cluster moves lose no data and require no etcd
  restore — the quorum is the durable tier, management clusters are
  stateless relative to it.
+ Cert revocation turns the move's dangerous race into a controlled
  handoff.
− The old control plane must be fully stopped and fenced before the new
  one starts — the move procedure is an orchestrated runbook, not a
  fire-and-forget apply.
− CA escrow in the object store must be treated as Tier-0 secret
  material (KMS, tight access); losing it means re-seeding quorums from
  snapshots.
− Adoption mode is extra operator complexity: reconcile-from-live-state
  must not fight existing member state.

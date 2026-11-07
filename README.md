# etcd-quorum-operator

Design repository for a multi-cluster etcd quorum operator: a Kubernetes
operator that provisions and operates an etcd quorum spanning multiple
independent OpenShift/Kubernetes clusters — a control-plane cluster running
the primary operator, member clusters on cloud (zone-aware) and bare metal
(no zone awareness) hosting one etcd member each.

**Status:** design phase; MVP harness and vertical slice under construction
(see [ADR-0013](docs/adr/0013-mvp-dev-test-harness.md) through
[ADR-0017](docs/adr/0017-mvp-membership-update-model.md)).

## Contents

- [`DESIGN.md`](DESIGN.md) — high-level design (architecture, components,
  CRD model, security model, deployment profiles, risks, build sequence).
- [`docs/adr/`](docs/adr/) — architecture decision records. Index:
  [`docs/adr/README.md`](docs/adr/README.md).

## Prior art (verified 2026-11-05)

- k8ssandra-operator — control-plane/data-plane multi-cluster operator
  template.
- gardener/etcd-druid — operand lifecycle patterns (wrapper +
  backup-restore sidecar).
- OCM klusterlet / Konnectivity (HyperShift) — outbound-agent security
  model.
- Rook/Ceph stretch clusters — failure-domain topology thinking (arbiter
  pattern NOT portable to etcd: witness is an unimplemented proposal,
  etcd-io/etcd#20696).

## Spike first

No operator code before the latency spike passes: hand-deploy a 3-member
quorum across the intended cluster locations, measure RTT mesh and p99
write latency (`etcdctl bench`), and compare against the service SLO.
See DESIGN.md §14.

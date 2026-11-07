# etcd-quorum-operator

Design repository for a multi-cluster etcd quorum operator: a Kubernetes
operator that provisions and operates an etcd quorum spanning multiple
independent OpenShift/Kubernetes clusters — a control-plane cluster running
the primary operator, member clusters on cloud (zone-aware) and bare metal
(no zone awareness) hosting one etcd member each.

**Status:** design phase + working MVP vertical slice (see
[ADR-0013](docs/adr/0013-mvp-dev-test-harness.md) through
[ADR-0017](docs/adr/0017-mvp-membership-update-model.md)).

## Contents

- [`DESIGN.md`](DESIGN.md) — high-level design (architecture, components,
  CRD model, security model, deployment profiles, risks, build sequence).
- [`docs/adr/`](docs/adr/) — architecture decision records. Index:
  [`docs/adr/README.md`](docs/adr/README.md).
- [`harness/`](harness/) + `Makefile` — the MVP dev/test harness
  (ADR-0013): 4 kind clusters on rootless podman, driven from a
  devcontainer.
- Submodules: [`control/`](control) (management-cluster operator,
  `EtcdQuorum`), [`operator/`](operator) (data-plane operator,
  `QuorumMember`), [`operand/`](operand) (etcd member image). Clone with
  `--recursive`.

## MVP vertical slice — quickstart

Everything runs from the devcontainer against four kind clusters
(`mgmt` + `dp1`–`dp3`) on rootless podman, with a local registry and
cert-manager-issued mTLS (ADR-0013/0015). Host prerequisites: rootless
podman with the user socket active
(`systemctl --user enable --now podman.socket`) and
`fs.inotify.max_user_instances >= 1024` (four systemd-running kind nodes
exhaust the default 128 — kind's rootless docs call for the same raise).

    make verify-env     # tool + podman-socket checks inside the devcontainer
    make clusters-up    # mgmt + dp1-3 on one podman network, + registry
    make images         # operand (3.5.35 + 3.6.16) and both operator images
    make deploy         # cert-manager on mgmt, dp identities, operators
    make e2e            # create -> update (availability) -> destroy suites
    make clusters-down  # remove clusters, registry, network

The e2e suites prove the MVP gates: a 3-member mTLS quorum forms across
the data planes (`create`); a controlled 3.5.35 → 3.6.16 rolling update
under a continuous writer loses no writes and never mutates membership
(`update`); a single-member quorum grows to three via learner joins and
shrinks back to the survivor with data durable and writes flowing
throughout (`scale`, ADR-0019); deleting the `EtcdQuorum` removes
everything it created (`destroy`). `make dev-exec` opens a shell in the
devcontainer; suite artifacts land in `e2e-artifacts/` on failure.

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

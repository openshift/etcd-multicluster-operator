# ADR-0013: MVP dev/test harness — kind×4 on rootless podman, devcontainer-driven

- **Status:** Accepted (superseded in part by
  [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md), #5:
  members are pod-network pods with API-server-assigned NodePorts, not
  `hostNetwork` on fixed ports)
- **Date:** 2026-11-07

## Context

The MVP loop (DESIGN §16.3) needs a reproducible multi-cluster environment:
one control-plane (hub) cluster and three data-plane member clusters,
networked so etcd peer traffic and cross-cluster API traffic flow. The
development host is Fedora with rootless podman only (no docker, no root).
kind v0.33 supports podman as a provider and reuses a single `kind` network
for all clusters. Component repositories live under
`gitlab.cee.redhat.com/scuppett/etcd-quorum-operator{,-control,-member,-member-operand}`
with short local checkout names (`control/`, `operator/`, `operand/`)
registered as submodules of the design repo.

## Decision

- Four single-node kind clusters (`mgmt`, `dp1`–`dp3`) on the shared `kind`
  podman network, created and driven from a devcontainer that mounts the
  host user podman socket (`CONTAINER_HOST`, `KIND_EXPERIMENTAL_PROVIDER=podman`).
  Kind nodes are siblings of the devcontainer on the host, never nested
  containers; `--security-opt label=disable` works around Fedora SELinux on
  the socket bind-mount (rootless user-namespace confinement remains).
- A local `registry:3` container (published on host loopback 5001, attached
  to the `kind` network) hosts all images. Nodes pull from
  `kind-registry:5000` via per-node containerd `certs.d/hosts.toml` (plain
  HTTP — the registry is dev infrastructure, not part of the etcd trust
  boundary of ADR-0003). Builds push through the published host port; the
  two names address the same repository.
- etcd member ports are **12379/12380**, not 2379/2380: every kind
  control-plane node already binds 2379/2380 for kubeadm's own etcd, and
  member pods are hostNetwork on that same node (ADR-0016). *Superseded in
  part by [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md):
  member pods are pod-network and advertise API-server-assigned NodePorts.*
- Cross-cluster addressing is **node-IP only**: all clusters share the
  default pod subnet and kindnetd does not route pod CIDRs across clusters,
  so pods are never addressed cross-cluster. kind's apiserver serving certs
  cover the node IP (kubeadm always includes the advertise address), so
  kubeconfigs rewritten to `https://<nodeIP>:6443` verify normally.

## Consequences

+ One `make` entrypoint runs the entire fleet from a clean host; the
  devcontainer pins every tool version (kind, kubectl, kubebuilder, go,
  etcdctl).
+ The harness matches the on-prem deployment profile (node-IP endpoints,
  ADR-0007) rather than inventing a cloud-shaped one.
− Member ports differ from production defaults; recorded here so manifests
  are not copied blindly.
− hostPath member data dies with the kind node container; acceptable for a
  dev harness, never for real deployments (ADR-0016).

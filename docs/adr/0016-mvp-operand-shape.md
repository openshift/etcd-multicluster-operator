# ADR-0016: MVP operand shape — bare hostNetwork pod, thin etcd image

- **Status:** Accepted — superseded in part by [ADR-0025](0025-origin-etcd-operand-and-explicit-etcdversion.md) (#16): the operand is now the OKD origin-etcd image consumed directly (digest-pinned, `/usr/bin` layout), not a thin wrapper on the upstream image; and by [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md) (#5): member pods are pod-network and advertise API-server-assigned NodePorts, not `hostNetwork` on fixed ports. Superseded in part by [ADR-0032](0032-dataplane-volume-templates.md) (#13): member data on a hostPath directory is no longer the only backing — a data plane may carry volume claim templates and its members then run on PVCs, while hostPath remains the default when none are set. Update 2026-11-09 (#7)'s deletion-time root hostPath cleaner pod is superseded by [ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md) (#4): no cleaner pod runs; the next member pod's `wipe-stale-data` init container clears stale data at start
- **Date:** 2026-11-07

## Context

ADR-0006 adopts etcd-druid's operand patterns (wrapper + backup-restore
sidecars) as the target state. For the MVP the operand must merely run a
single etcd member reliably on each data plane. The official
`gcr.io/etcd-development/etcd` image (distroless, `CMD ["/usr/local/bin/etcd"]`,
etcd/etcdctl at `/usr/local/bin`) is sufficient. Member pods are hostNetwork
on the data plane's single control-plane node, which kind taints; and
Deployment/StatefulSet rolling creates cannot be used because two
hostNetwork pods cannot both bind the member ports (12379/12380 per
ADR-0013).

## Decision

The MVP operand is a thin image `FROM` the official etcd image (version via
build-arg; the operand repository exists to own later customization). The
data-plane operator reconciles a **bare Pod**, not a workload controller:
hostNetwork, pinned by nodeSelector to the node whose IP is the member's
advertised address, tolerating the control-plane taint, member data on a
hostPath directory, TLS material mounted from Secrets projected by control
(ADR-0015).

## Consequences

+ Zero reinvention of etcd packaging; the upgrade demo is an image tag flip.
+ Explicit member lifecycle in the operator is exactly the seam the full
  design wants — druid-shaped sidecars slot into the same pod later.
− Bare pods carry no rollout or scale semantics — deliberate: membership is
  the operator's job, not a replica set's (ADR-0017).
− hostPath data is dev-harness-only. Real deployments require PVCs and the
  dedicated node class of ADR-0009 (work item #13).
− ADR-0006 patterns (backup-restore sidecar, defrag, snapshots) are not
  implemented (work items #6, #15).

## Update (2026-11-09, #7)

Superseded in part: members no longer pin to a control-plane node or
tolerate its taint — they run on any Ready worker (ADR-0009 amendment) —
and the default hostPath data directory moved from `/var/lib/etcd-quorum`
to `/var/lib/kubelet/etcd-multicluster/<cluster>/<member>`, node-local
fast storage on the AWS profile (ADR-0020: the default is
controller-chosen, so no version bump). Data under `/var/lib/kubelet`
counts toward the kubelet's nodefs eviction thresholds.

Also changed by #7: deleting a `Member` now removes its data from the node.
The member operator holds the `Member` with a finalizer until its pod is
gone and a short root hostPath cleaner pod (operand image, run in the
operator's own namespace because the `Member`'s namespace is terminating)
has removed the data directory. If the node no longer exists the cleanup is
skipped; if the cleaner has not finished after five minutes it is
abandoned with a warning event, so an unreachable node cannot hold a
namespace — and the Dataplane's finalizer — hostage. A rejoining member
still wipes stale data itself (ADR-0019). The "hostPath data outlives the
CRs" consequence above no longer holds.

## Update (2026-12-02, #4)

Superseded in part by
[ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md) H1: the
deletion-time root hostPath cleaner pod described above is retired, along with
the member operator's `CleanupNamespace` and its `nodes` read access. Deleting
a hostPath `Member` without `spec.retainData` stops its pod and releases the
finalizer at once (`DataCleanupSkipped`); the data stays on the node until the
next member pod mounting that directory wipes it at start (the universal
`wipe-stale-data` init container, ADR-0050 H2) or a harness backstop removes
it. PVC-backed members are unchanged: their claims are deleted. The "hostPath
data outlives the CRs" consequence holds again — for hostPath, which remains
dev-harness-only.

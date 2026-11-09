# ADR-0026: Object and submodule renames — EtcdCluster, Member, control-operator/, member-operator/

- **Status:** Accepted
- **Date:** 2026-11-08

## Context

ADR-0024 renamed the repositories to `etcd-multicluster-*` and moved
the API group from `quorum.io` to
`etcd-multicluster.managed.openshift.io`, but deliberately kept two
things: the kind names (`EtcdQuorum`, `QuorumMember`) and the
submodule directories (`control/`, `operator/`).

Both left the project naming one thing two ways:

1. **Kinds.** ADR-0024's own argument — "quorum" is the mechanism, not
   the differentiator — applies to the kinds as much as to the
   repositories. A user asks for an etcd cluster; that it is a quorum
   is etcd's business. `QuorumMember` also repeats what its group
   already says: in `etcd-multicluster.managed.openshift.io`, a
   `Member` can only be an etcd member.
2. **Directories.** `operator/` holds the member operator and
   `control/` the control operator, while their repositories are
   `etcd-multicluster-member-operator` and
   `etcd-multicluster-control-operator`. "operator" alone does not say
   which of the two operators it is.

The cost is still at its lifetime minimum, and it is the same cost as
ADR-0024's: v1alpha1 APIs, no published bundles, no external
consumers. The GitLab project renames have not been executed yet, so
both renames land in the same #28 MRs as the group move — one
breaking change instead of two.

## Decision

**Kinds.** In `etcd-multicluster.managed.openshift.io/v1alpha1`:

| Was | Now | Resource | shortName |
|---|---|---|---|
| `EtcdQuorum` | `EtcdCluster` | `etcdclusters` | `ec` |
| `QuorumMember` | `Member` | `members` | `em` |

The Go types follow (`EtcdClusterSpec`/`Status`/`List`,
`EtcdClusterReconciler`; `MemberSpec`/`Status`/`TLS`/`List`,
`MemberReconciler`), as do the CRD files, RBAC roles and markers, and
the samples. The validating webhook is `EtcdClusterCustomValidator`
at `/validate-etcd-multicluster-managed-openshift-io-v1alpha1-etcdcluster`
(`vetcdcluster-v1alpha1.kb.io`).

**Labels.** The member pod label
`etcd-multicluster.managed.openshift.io/quorum` becomes
`etcd-multicluster.managed.openshift.io/cluster`, matching the kind
that owns it. The other label and annotation keys already named
their subject and are unchanged.

**Submodule directories.** `control/` → `control-operator/`,
`operator/` → `member-operator/`, with `.gitmodules` section names
matching the paths. The control operator's `go.mod` replace for the
member module points at `../member-operator`.

**Harness.** The fleet CR is `cluster1` (template
`harness/manifests/cluster1.yaml.tpl`); the operator images are
`etcd-multicluster-control-operator` and
`etcd-multicluster-member-operator`.

**Unchanged.** Spec and status field names (`spec.quorumName`,
`initialClusterToken` "by convention the quorum name"), condition
types (`QuorumHealthy`), the operator and fleet namespaces
(`quorum-system`, `quorum-*-operator-system`), the hostPath data root
(`/var/lib/etcd-quorum` at the time; moved by #7, see ADR-0016), and the
VIP/oracle image names. These name
the etcd quorum itself or harness-internal resources, not the API
objects.

## Consequences

+ Repository, directory, API group, and kind now say the same thing:
  an etcd cluster spanning clusters, made of members.
+ The rename shares #28's single breaking-change window with the
  group move; no consumer ever sees `EtcdQuorum` in the new group.
− `EtcdCluster` is also the kind of the archived CoreOS etcd-operator
  (`etcd.database.coreos.com`). The groups differ, so the API server
  keeps them apart, but bare `kubectl get etcdclusters` is ambiguous on
  a cluster carrying both CRDs; group-qualified names are not.
− `members` is a generic plural with the same exposure on clusters
  that install another CRD with that plural. The harness uses bare
  resource names because its kind fleet installs no such CRD.
− DESIGN.md's hub registration object (`MemberCluster`) and this
  `Member` share a prefix while naming different things — a member
  cluster hosts zero or more members.
− Every in-flight branch and local checkout breaks on the kind names
  as well as on the group (ADR-0024's consequence, widened); the
  submodule move requires `git submodule sync` in existing clones.

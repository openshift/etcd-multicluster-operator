# ADR-0024: Repository renames and API group move — etcd-multicluster

- **Status:** Accepted; the kind names and submodule directories it
  kept unchanged are superseded by ADR-0026
- **Date:** 2026-11-08

## Context

The repositories carry `etcd-quorum-operator-*` names chosen at project
start. Two forces push a rename now rather than later:

1. **"Quorum" is the mechanism, not the differentiator.** Every etcd
   deployment is a quorum. The value proposition — the reason this
   project exists — is that the quorum spans multiple independent
   OpenShift/Kubernetes clusters, serving hosted control planes that
   move between management clusters (ADR-0012). The name should say
   that.
2. **The API group `quorum.io` squats a DNS domain this project does
   not own.** OpenShift API conventions require the group suffix to be
   a DNS name controlled by the owning organization, and the likely
   destination org (openshift-online on GitHub) uses
   `*.managed.openshift.io` throughout. A survey of service operators
   in the `openshift` and `openshift-online` organizations found one
   dominant pattern — component-first groups under
   `managed.openshift.io`:

   | Repo | API group |
   |---|---|
   | openshift/aws-efs-operator | `aws-efs.managed.openshift.io` |
   | openshift/certman-operator | `certman.managed.openshift.io` |
   | aws-account-operator | `aws.managed.openshift.io` |
   | openshift-online/gecko platform-api | `gcp.managed.openshift.io` |
   | hive | `hive.openshift.io` |

3. **The operand repo is a placeholder.** With work item #16 switching
   the member image to digest-pinned `quay.io/openshift/origin-etcd`
   used directly, `etcd-quorum-operator-member-operand` owns nothing
   but a `FROM gcr.io/etcd-development/etcd` wrapper. The durable
   content — the digest↔etcd-version pin map — belongs in one place in
   the harness.

The cost is at its lifetime minimum: v1alpha1 APIs, a personal
namespace, no OLM bundles or published image references. `grep -r
'etcd-quorum-operator' .` currently hits ~1,100 lines across 53 files,
almost all mechanical (Go module paths, `.gitmodules`, harness
scripts, docs); the API group hits 34 files (CRDs, RBAC, webhooks,
tests).

## Decision

**Repositories.** GitLab projects are renamed (redirects keep old
clone and web URLs working):

| Now | New |
|---|---|
| `etcd-quorum-operator` | `etcd-multicluster-operator` |
| `etcd-quorum-operator-control` | `etcd-multicluster-control-operator` |
| `etcd-quorum-operator-member` | `etcd-multicluster-member-operator` |
| `etcd-quorum-operator-member-operand` | archived, superseded by #16 |

All three surviving code repos end in `-operator` — one naming axis,
no exceptions. Submodule directories (`control/`, `operator/`,
`operand/` until #16 removes the last) are unchanged; only
`.gitmodules` URLs change.

**API group.** `quorum.io` → `etcd-multicluster.managed.openshift.io`.
Kinds are unchanged: `EtcdQuorum`, `QuorumMember`.

- Component-first under `managed.openshift.io` follows the org's
  dominant pattern (hyphenated precedent: `aws-efs`).
- The group matches the new repository name exactly.
- Cloud-neutral: per-cloud variants (`etcd.aws.…`, `etcd.gcp.…`)
  remain available if this ever forks per provider.

**Ordering.** #16 lands first, then the rename, so the sweep covers
two Go modules instead of three and the submodule removal lands with
the image switch rather than as a separate change. The rename is one
atomic MR per repo plus a superproject MR, gated on `make e2e` green
from a clean slate.

## Consequences

+ Names carry the differentiator (multicluster) and the org
  convention (`managed.openshift.io`); the API group no longer claims
  an unowned domain, which would have failed review in the
  destination organization.
+ The digest↔etcd-version pin map moves to a single harness location,
  making the future downstream `ose-etcd-rhel9` swap a one-line
  change (#16).
− Renamed URLs, module paths, and the API group break every local
  checkout, bookmark, and in-flight branch; GitLab redirects cover web
  and clone URLs but not Go module paths or API references. The
  mechanical sweep (~1,100 + 34 file hits) is owned by #28.
− The repo-name/API-name pair diverges from the kind names
  (`EtcdQuorum`, `QuorumMember`); this is normal (etcd-druid's APIs do
  not say "druid") and keeps the CRD surface stable while the project
  is pre-GA.
− `spec.etcdVersion` is still required alongside the group move:
  origin-etcd tags are OCP-versioned, so tag-parsing version guards
  break (#16, #27).

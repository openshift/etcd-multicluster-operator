# ADR-0018: Reject etcd version downgrades at admission

- **Status:** Accepted
- **Date:** 2026-11-07

## Context

etcd supports rolling **upgrades only**. Booting a lower-version etcd
binary against newer data or a newer determined cluster version is fatal
(`invalid downgrade; server version is lower than determined cluster
version`) — observed directly in this harness when an unguarded
3.6 → 3.5 image change crashlooped every member of a quorum. Before this
ADR nothing guarded `EtcdQuorum.spec.image` transitions: any change was
admitted and the rolling-update logic would faithfully roll the fleet
onto it. Enforcement belongs at admission, before any member restarts —
a rejected patch costs one kubectl error; an admitted downgrade costs the
quorum.

## Decision

A validating webhook on `EtcdQuorum` (management cluster, failurePolicy
`fail` — if the webhook is down, updates fail closed) enforces:

- **Any core-version decrease is rejected** — major, minor, or patch,
  on updates of `spec.image`. The comparison uses the **core** `x.y.z`
  of the image tag: build suffixes after the first hyphen (`-dev`,
  `-hotfix1`, `-sha1…`) are tolerated and truncated, so customer-fix
  image swaps with an equal core never trip the guard.
- **Every admitted image must carry a parseable `vX.Y.Z[-suffix]` tag**
  (create and update). A tag with no numeric core (`:latest`, digest
  pinning) is rejected: the guard is only total when every admitted
  image participates in ordering.
- Objects predating the webhook whose current image has no parseable
  core skip the comparison on their first update (the new tag itself
  must still parse).

The same core-only parser backs the rolling-update gate, so suffixed
tags match etcd's reported server version correctly.

### Testing (design attribute)

Three layers, per the project's kubebuilder testing convention:

1. **Ginkgo/Gomega unit specs** validate individual functions in
   isolation: `internal/version` (Parse, Before, String — 100%
   coverage) and the validator methods called directly.
2. **Envtest admission matrix** exercises the real API server plus the
   webhook server: create/update accept-and-reject cases including the
   message content.
3. **Harness e2e** proves denial on the live fleet: after the
   3.5.35 → 3.6.16 roll, minor and major downgrade patches are denied
   and `spec.image` is unchanged. The major case is testable without an
   etcd 4 existing because rejection happens at admission, before any
   image pull.

## Consequences

+ The upgrade-only invariant is enforced ahead of any member restart;
  the hotfix-suffix workflow is preserved.
+ One shared version model across admission and the roll gate.
− kubectl rejections are the UX (no partial-accept); pre-webhook objects
  with unparseable images are incomparable on first update.
− `QuorumMember` on the data planes stays unguarded by webhooks — the
  data planes do not run cert-manager for the webhook cert machinery,
  and control owns those CRs. Whether the agent-based transport (ADR-0001)
  changes this is tracked as work item #18.

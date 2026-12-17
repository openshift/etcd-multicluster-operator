# ADR-0025: OKD origin-etcd operand and explicit spec.etcdVersion

- **Status:** Accepted — amended by
  [ADR-0040](0040-version-handling-consolidated.md) (#42; first by
  [ADR-0038](0038-version-handling-and-update-mechanics.md)):
  `spec.etcdVersion` is optional, the second dimension of the version model
  — image source (decision 1) superseded in part by
  [ADR-0053](0053-official-ocp-payload-operand.md) (#71): the operand is the
  official OCP payload etcd as a composed multi-arch index, not `origin-etcd`
- **Date:** 2026-11-08
- **Amends:** [ADR-0018](0018-reject-etcd-version-downgrades-at-admission.md)
- **Work item:** #16

## Context

Every image the system runs must be an official Red Hat build. The MVP
operand was a thin wrapper `FROM gcr.io/etcd-development/etcd`, and the
stale-data cleaner was `docker.io/library/busybox` — two upstream
images in the supply chain. OpenShift ships its own etcd: the OKD build
`quay.io/openshift/origin-etcd` (anonymous pull, CentOS Stream 10 base,
`etcd`/`etcdctl`/`etcdutl` at `/usr/bin`, runs as root, strict-FIPS Go
runtime), with the productized `registry.redhat.io/openshift4/ose-etcd-rhel9`
as its RHEL equivalent. Consuming that image directly removes the
wrapper repository entirely — but it breaks ADR-0018's admission guard,
which parses the etcd version out of a `vX.Y.Z` image tag. OpenShift
etcd images are tagged by *OCP* version (`4.22`, `5.1`), and production
pins by digest; neither form carries a parseable etcd version.

## Decision

1. **Members run the OpenShift etcd image directly, digest-pinned.**
   The tag → digest and tag → etcd-version pin map is single-sourced in
   the harness (`harness/lib.sh`); dev/CI uses `origin-etcd`, real
   environments `ose-etcd-rhel9` by digest. The operand submodule is
   removed; a wrapper repository returns only if the druid-shaped
   operand work (ADR-0006) needs one, on the FIPS builder/runtime bases
   of #14. The ladder stops at `origin-etcd:5.1` (etcd 3.6.16) per #27
   — no 3.7.x rung. Binary paths in the member pod, probes and etcdctl
   calls move to `/usr/bin` (the OpenShift layout).
2. **`spec.etcdVersion` states the version explicitly** (required,
   validated `X.Y.Z`). The ADR-0018 downgrade guard compares this field
   instead of parsing the image tag; `spec.image` may be digest-pinned,
   and a same-version image re-pin remains admissible (the hotfix-swap
   workflow ADR-0018 preserved through suffix truncation). Objects
   predating the field skip the comparison on first update, as
   pre-webhook objects did before. The rolling-update gate keeps keying
   on the *reported* server version, now normalized from
   `spec.etcdVersion`.
3. **The busybox cleaner is gone.** Stale member data before a join is
   wiped by a one-shot init container on the member pod itself, using
   the operand image (it ships `sh`/`find` and runs as root), rendered
   by the data-plane operator. The wipe fires only for the first pod
   created for a `QuorumMember`: the decision rides the
   `quorum.io/data-wiped` pod annotation through the downward API, so
   the rendered pod spec — and its drift hash — never depends on it,
   and restarts, image rolls and node reboots of an initialized member
   keep its data. The control plane no longer schedules root pods on
   the data planes, closing the #4 shape.
4. **A grep gate enforces the image policy** (`harness/image-gate.sh`,
   `make image-gate`, wired into the e2e chain): no `gcr.io`,
   `docker.io` or upstream etcd image references in the harness,
   manifests or code. Each of its documented exceptions cites the work
   item that owns it (the operator runtime/builder bases belong to
   #14).

## Consequences

+ One image leaves the supply chain entirely (the cleaner) and the
  operand becomes Red Hat content end to end, FIPS-capable.
+ Downgrade protection works with digest pins and OCP-version tags;
  the version the guard compares is stated, not parsed.
+ The digest↔version pin map is a harness concern; swapping in
  `ose-etcd-rhel9` digests for real environments is a map edit.
− `spec.image` and `spec.etcdVersion` must be switched together — an
  image change without a version change is only safe when the new
  image really delivers the stated version; nothing validates that
  mapping at admission (the pin map is the operational control).
− The one-shot wipe trusts the data-plane operator's own status for
  "first pod" tracking; a foreign pod recreated outside the operator
  would re-wipe. The operator owns the pod, so this is theoretical.
− The dev-harness local registry container itself
  (`docker.io/library/registry:3`) remains non-Red Hat infrastructure;
  the gate documents it as an exception owned by #16.

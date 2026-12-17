# ADR-0053: Official OCP release-payload operand — a composed multi-arch index, an X.Y channel registry, graph-resolved test pairs

- **Status:** Accepted (#71) — witnessed by the kind chain (2026-12-16: all
  ten Tier-2 suites, the `source=live` pairs chain) and the AWS merge-batch
  chain with the `mixed-arch` witness (2026-12-17: `CHAIN_RESULT: PASS 818
  FAIL 0 rc=0`); see Verification
- **Date:** 2026-12-16 (Accepted 2026-12-17)
- **Work items:** #71 (gates #63's Graviton legs)
- **Supersedes in part:** [ADR-0025](0025-origin-etcd-operand-and-explicit-etcdversion.md)
  — decision 1's image source (the OKD `origin-etcd` tags) and its "pin map is a
  harness concern" ladder. Everything else in ADR-0025 stands: the operand is
  Red Hat content, pinned by digest, its version delivered explicitly and its
  etcd line measured ([ADR-0040](0040-version-handling-consolidated.md),
  [ADR-0042](0042-measured-etcd-versions.md)), the image gate
  (`harness/image-gate.sh`) enforces the policy
- **Amends:** [ADR-0038](0038-version-handling-and-update-mechanics.md) /
  [ADR-0040](0040-version-handling-consolidated.md) V11's premise for the
  update suite's patch act (a real same-channel pair now exists)

## Context

**The OKD source was single-arch and mutable.** ADR-0025 pinned
`quay.io/openshift/origin-etcd` by digest, keyed off tags. Three facts, all
measured on 2026-12-16 and re-checkable with `skopeo inspect --raw`:

- Every `origin-etcd` tag is a manifest list whose only child is
  `linux/amd64`. The builds never opted in to arm64
  (`additional_architectures`), so a Graviton member node could not run the
  operand and #63 (Graviton member pools) carried an arch gate. Its proposed
  unblocking paths were an `openshift/release` governance change (A), a
  fleet-local multi-arch rebuild (B) and upstream etcd (C).
- The tags are mutable. A pinned digest went `manifest unknown` after a
  repush three times (2026-11-09, 11-26, 12-04); each time a pin refresh was
  escalated to the owner.
- The tag set did not follow the product. GA 4.22 ships etcd 3.6.16, 5.0 GA
  ships 3.6.16, and the 5.1 candidate ships 3.6.13 — lower than 5.0 GA,
  which would break the forward-only `deliveredVersion` gate and the
  trailing-edge floor if a rung simply followed a channel.

**Official OCP release payloads already carry what is missing.** Every
payload (`quay.io/openshift-release-dev/ocp-release:<ver>-<arch>`) references
an `etcd` component image — the productized OCP etcd, Red Hat strictfips Go,
the same builder family as the OKD image — as a per-arch single manifest in
`ocp-v4.0-art-dev` / `ocp-v5.0-art-dev`. The amd64 and arm64 payloads of one
release carry different component digests, and neither the payload metadata
nor the update graph carries the etcd version; the labels carry only the OCP
version. Component pulls need the OpenShift pull secret (payloads are public,
components are not). No productized standalone etcd exists on
`registry.redhat.io` (`openshift4/ose-etcd`, `rhel9/etcd` and kin are 404).

**Linkage across arches is measured, not inferred.** Running both
arches' components (arm64 under qemu on an amd64 host) reports the same etcd
version and the same Git SHA for one release: 4.20.49 → 3.5.26 `ededd4b7d`
(go1.24.13, X:strictfipsruntime), 4.22.25 → 3.6.16 `17e2f911f`, 5.0.4 → 3.6.16
`bf7b78cc7`.

## Decision

**D1. The operand source is the official OCP release-payload etcd.** The
OKD `origin-etcd` tags are retired. ADR-0025's invariants are unchanged and
restated here because they are what the new source must satisfy: the
version a member runs is **measured** by running it (the graph and the
payload name the OCP release, never etcd); every `spec.image` is a
**digest** pin; every byte the operand runs is **Red Hat-built** content;
versions move **forward only** (`spec.deliveredVersion` admission, the
trailing-edge measured floor, canary preflight — ADR-0040/0042/0044 are
untouched).

**D2. The operand a quorum pins is a composed multi-arch index.** There is
no multi-arch etcd digest upstream, so the harness composes one per
resolved release: a Docker v2 manifest list (`--format v2s2`) whose two
children are the SAME release's amd64 and arm64 component digests, verbatim —
provenance stays verifiable per child, and the index is the only artifact the
project authors. `spec.image` pins the index digest once; the node's
container runtime selects the child for its own architecture, so a quorum
may mix amd64 and arm64 members on any plane with no placement, API or
member-operator change (the CEL rule and `Member.spec` immutability are
unchanged: still one digest-pinned ref per quorum).

- **The index digest is the same in every registry.** It is published to the
  **private fleet ECR** (repo `<prefix>-etcd-payload`, derived from the one
  literal `ETCD_IMAGE_REPO` in `scripts/lib.sh`) and copied digest-preserving
  (`skopeo copy --all --preserve-digests`) into the ROSA internal registry and
  the kind local registry. Every copy is read back: the served bytes hash to
  the digest, it is a list, both arch children are present and retrievable,
  and each child's config reports its arch (`index_verify`,
  `scripts/lib.sh`). A mirror that served one arch only would break a
  mixed-arch member at pull time; the read-back refuses it.
- **`v2s2` is load-bearing.** An OCI-format push converts the children and
  changes their digests, so an OCI index would no longer carry the official
  digests. The publisher asserts the pushed digest equals the resolver's
  locally computed digest.
- Public publication (a quay repo) was rejected: the fleet runs private
  registries, and ECR publication needs no third-party push credential.

**D3. The codebase carries only an X.Y channel registry; z-versions are
data.** `scripts/lib.sh` holds one entry per supported channel — 4.20, 4.22,
5.0 — with its Cincinnati channel, expected etcd class and per-major art
repo. The quorum creator names the full version at create time;
`scripts/operand-pin.sh resolve <X.Y.Z>` (graph node → payload → per-arch
component digests → composed index → both arches measured) emits the
`spec.image` / `spec.deliveredVersion` pair to apply, and the creator moves
it forward by editing the spec under the existing rules. `resolve` fails
closed when the version is absent from the channel, when the two arches
disagree on version or build, when the composed index does not carry the
components verbatim, or when the measurement contradicts the registry's
expected class. Digests committed in `scripts/lib.sh` are a **last-resolved
cache**: the kind and AWS suites and the other callers read them, and
`operand-pin.sh verify-cache` re-resolves every cached entry live. Only
`resolve` is a fresh resolution; a run that falls back to the cache labels
itself (`operand.source=cache`, a stderr warning).

**D4. The update graphs are test tooling only.** `operand-pin.sh` and the
suites consult the public update graphs (`api.openshift.com`) to bind a
version to a payload and to pick compatible upgrade endpoints. Runtime
operator code never reads them: no controller, webhook or manifest has a
graph dependency, so the operators receive a digest-pinned image and a
declared version, measure etcd themselves, and apply the existing
classification and canary rules.

**D5. The update suites walk ONE resolved chain of act pairs.**
`operand-pin.sh pairs` resolves, from graph nodes and edges, a chain whose
every endpoint is fully resolved and measured on both arches:

```
v0 4.20.46 --replace--> pf 4.22.22 --patch--> v1 4.22.25 --delivered--> v2 5.0.4
```

The mechanic of a pair is a function of the measured etcd delta
(`etcd_delta`/`etcd_mechanic`: minor → replace, patch → in-place, same →
delivered-only in-place, downgrade → refused). The resolver applies it and
every suite recomputes it independently, then asserts the classification
outcome against the resolved values; hardcoded version numbers a z-bump
could invalidate do not exist. No pair for a required act fails the run
closed and names the act. The chain is data-driven, so its endpoints are
graph-compatible rather than channel tops: v0 is 4.20.46, because 4.20.49
reaches only 4.22.25 in the graph. `--offline` emits the committed chain
(`scripts/operand-pairs.cache.env`) labelled `pairs.source=cache`; suites
print that label at the start and again at the end, and reject a pairs file
older than `OPERAND_PAIRS_MAX_AGE_H` (24 h). The previously synthetic patch
act (a respin of one digest called a patch rung) is now a real same-channel
pair.

**D6. The pull secret is a private env-file prerequisite.** Composition
pulls the art-dev components with `--authfile "$OCP_PULL_SECRET_FILE"`
(default `~/.docker/openshift.json`, obtained at console.redhat.com → Pull
Secret). The variable is carried only by the gitignored site bindings; the
file is never committed and never copied into the tree or into run-state
directories. Every skill that composes or mirrors states the prerequisite
with obtain-the-secret instructions and fails closed when the variable is
unset or the file unreadable (`PULL-SECRET-MISSING`). Cluster nodes never
need it: they pull the index from ECR (node IAM) or the internal-registry
copy. Personal registry push credentials stay in the runtime `auth.json`
and are never ambient inputs.

**D7. A secret-hygiene gate guards the prerequisite.** `harness/image-gate.sh`
fails when a pull-secret-shaped file (docker `auths` JSON carrying a
`cloud.openshift.com` or `registry.redhat.io` entry) exists anywhere in the
worktree, tracked or under the gitignored state and build dirs. It also bans
the retired `quay.io/openshift/origin-etcd` source across the first-party
surface; the Red Hat composition sources are allowed. `docs/` is not
scanned, so ADRs name what they retire.

**D8. What this retires.** The rotted-pin escalation class (mutable tags);
#63's paths A and B and the `additional_architectures` upstream ask (the
payload etcd is arm64 at every rung already); the ROSA arm64-worker cordon
workaround (`mco-rosa-verify` pilot A asserts that the index serves both
arches and cordons nothing; `mco-rosa-teardown` still uncordons a list a
pre-#71 run recorded); the origin ladder's fourth rung (a 5.1 channel has no GA
release and its candidate measures below 5.0 GA, so the registry carries
three rungs); and the "no same-minor pair exists"
premise behind ADR-0038 ND7 / ADR-0040 V11.

## Consequences

+ The operand is multi-arch at every rung and mutable tags are out of the
  supply chain; refreshing a pin is `operand-pin.sh resolve`, not an
  escalation.
+ Graviton member nodes need no operand work; the only open Graviton
  question is the member NodePool shape (#63).
+ Version linkage is evidence-based: both arches measured per release.
+ The act coverage tracks the product's real releases (replace, patch,
  delivered-only) without version literals.
+ Provenance is checkable end to end: each child is a Red Hat payload
  digest; only the index is ours.
− Composition and measurement are host-side and heavy: an OpenShift pull
  secret, qemu for the arm64 probe, access to `api.openshift.com` and the
  payload repos at resolution time. Offline and kind-local runs use the
  committed cache and say so.
− **Cross-plane mixed quorum is not supported.** The index lives in private
  registries, so no single ref pulls on both plane types: EKS planes pull
  the ECR index through node IAM, ROSA-only quorums pin the internal-registry
  copy of the same digest. A quorum with a ROSA member AND EKS members needs
  an ECR-token pull secret on ROSA consumers (12 h refresh) or a per-plane
  ref rewrite. `mco-rosa-verify`'s cross-plane pilot is gated on
  `CROSS_PLANE_OPERAND` (#71).
− **Local-storage composition cannot reproduce older ART releases.** Pulling
  a component into podman storage and repushing it in `v2s2` re-compresses
  the layers of older ART builds, so the children change digests and the
  verbatim check rejects the index (every 4.20 release with 3.5.21/3.5.24 etcd,
  4.20.0–4.20.14, fails this way). The patch pair is therefore hosted by the
  4.22 channel (4.22.22 → 4.22.25); 4.20 z-pairs and 5.0.1 → 5.0.3 wait on
  registry-to-registry composition (`skopeo copy` of the children plus a
  hand-built list, no recompression) (#71).
− The pull-secret token is personal (an `openshift-release-dev+<user>`
  quay robot) and acceptable for the dev fleet only. Rotation is one
  re-login with a new file; pins do not change. CI receives the file from a
  secret-store parameter with the same variable.
− A chain whose endpoints are graph-compatible tracks graph changes: a new
  release can move the resolved v0/pf, and a live `pairs` run that differs
  from the cache requires `pairs --publish` before the AWS update suite
  runs.
− The submodule samples and test fixtures are static examples pinned to the
  committed cache's V2 rung (the composed 5.0 index), not a live
  resolution; they move only when the cache is refreshed deliberately (#71).
− The `mixed-arch` witness is opt-in in the AWS merge-batch
  (`MIXED_ARCH=1`): it fails closed on a fleet without Graviton member
  capacity, and member pods set no `nodeSelector`, so it gates on the fleet
  offering both arches rather than forcing placement (#63 owns the NodePool).

## Verification

Where the witnesses live, and what has run:

- **Measured on 2026-12-16** (live, both arches): the three channel tops
  above, the chain `4.20.46 (3.5.26) → 4.22.22 (3.6.13) → 4.22.25 (3.6.16)
  → 5.0.4 (3.6.16)`, `verify-cache` re-resolving all five release entries
  to the committed digests, and the published-index digest equality proof
  against a throwaway local registry (resolver digest = pushed digest =
  cache = independently re-hashed served bytes).
- **Offline guards:** `harness/image-gate.sh` (the retired-source ban and the
  secret-hygiene check), `harness/meta-test.sh`, `harness/select-suites-test.sh`,
  `scripts/sop-control/guard-test.sh` and the skills-gate replay.
- **Kind chain, 2026-12-16** (fresh five-cluster lab on the merged tree):
  `make images`, `make deploy`, `make update-pairs` (`source=live`: the chain
  4.20.46 → replace → 4.22.22 → patch → 4.22.25 → delivered → 5.0.4, every
  rung composed and published with both-arch read-back), `make warm-ladder`,
  then all ten Tier-2 suites green (create, admission, scale, readvertise,
  consumer, replace, update, destroy, multi, pvc). The update suite ended with
  `appliedImage` the V2 digest pin and `appliedVersion` 5.0.4.
- **AWS merge-batch chain, 2026-12-17** (`MIXED_ARCH=1`, commit `4e055c5`):
  `CHAIN_RESULT: PASS 818 FAIL 0 rc=0`, certified from the chain's own exit
  file, zero state clean afterwards. The update suite ran `source=live` with
  every rung served from the private ECR.
- **`mixed-arch` witness, same chain:** quorum `eqo-mixed`, three members on
  two amd64 nodes (dp1, dp2) and one Graviton4 arm64 node (dp3), all pinning
  the same composed ref `etcd-multicluster-etcd-payload@sha256:35ff01f4…`,
  each running its own arch's child, all reporting etcd 3.6.16;
  `QuorumHealthy=True` 113 s after apply.

## Residual / unwitnessed boundaries

- The ECR → ROSA internal-registry copy and the ROSA pilots with the composed
  index are code-complete and not witnessed by this item's chains.
- Operator and VIP images build multi-arch in code; the arm64 legs run
  under emulation and have not been run end to end.
- Nothing here claims FIPS posture beyond the build family: the measured
  Go toolchain is a Red Hat strictfips build, the operand's runtime FIPS
  mode is the node's.

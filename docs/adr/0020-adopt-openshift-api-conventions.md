# ADR-0020: Adopt OpenShift API conventions

- **Status:** Accepted — one documented exception to the no-booleans rule:
  `Member.spec.retainData`, a one-way latch
  ([ADR-0040](0040-version-handling-consolidated.md) V6, #42)
- **Date:** 2026-11-07

## Context

The etcd-quorum-operator's APIs (`quorum.io/v1alpha1`: `EtcdQuorum`,
`QuorumMember`) were built quickly through the MVP milestones with
kubebuilder defaults and ad-hoc discipline. The project targets
OpenShift as a first-class platform, and the OpenShift core team
maintains an explicit API review bar. The owner directed that all APIs
adhere to the API review criteria of `github.com/openshift/api`, that
the requirement be recorded, and that every deviation be remediated.

**Source note (verified 2026-11-07):** the historical root-level
`guidelines.md` no longer exists in openshift/api. The criteria today
are:

- `openshift/enhancements/dev-guide/api-conventions.md` — the
  conventions document (successor of guidelines.md)
- the `openshift/api` repository's README, AGENTS.md, and
  `.claude/skills/api-review` — the process and the seven review rules
- **kube-api-linter** (`kubernetes-sigs/kube-api-linter`), wired into
  openshift/api's `.golangci.yaml` — the enforced mechanical criteria;
  API review starts and stops on lint results
- `openshift/enhancements/dev-guide/breaking-changes.md` — the
  compatibility policy

## Decision

The OpenShift API conventions are the project's API review bar. All
existing deviations are remediated in this milestone, and every future
API change must pass `make api-lint` (kube-api-linter, configured with
the openshift/api rule set) plus the checklist in
[`docs/api-review-checklist.md`](../api-review-checklist.md).

### Adopted wholesale

- The api-conventions.md rules: no booleans in APIs (string enums
  instead); only `int32`/`int64` integers; bounded strings and arrays
  (`MaxLength`/`MaxItems` everywhere); no `Ref`/`Reference` words in
  field names; specific reference types over generic ones; avoid
  pointers unless distinguishing zero from unset; `omitzero` for
  optional structs; each struct has a required field or bounds;
  lists marked `+listType` (atomic for controller-owned arrays);
  conditions are `metav1.Condition`, optional, `listType=map` keyed by
  type, first field in status; status field ⇔ status subresource
  marker; defaults either frozen in the schema (`+kubebuilder:default`
  on optional fields only) or controller-chosen with subject-to-change
  godoc; documented field relationships enforced with CEL
  `XValidation`; godoc written for end users (JSON field name first,
  complete sentences, all constraints documented, enum values explained
  per-value with "When set to X, ...", optional fields explain
  "When omitted, ..." behavior); developer-only notes below
  `// + ---` separators; printcolumns carry descriptions.
- The seven api-review rules (new fields documented; omitted-behavior
  explained; per-value enum explanations in the field comment;
  validation/documentation agreement in both directions; documented
  relationships enforced with `XValidation`; all constraint markers
  documented; CEL reviewed for correctness).
- kube-api-linter as the mechanical gate, with openshift/api's rule
  selection (nobools, nophase, notimestamp, integers, maxlength,
  minlength, ssatags, noreferences with policy NoReferences,
  nodurations, nofloats, commentstart, jsontags, namingconventions,
  statussubresource, conditions, defaults, arrayofstruct, nomaps,
  optionalorrequired, optionalfields/requiredfields policies).

### Adapted, with rationale

- **Breaking fixes in place in v1alpha1** rather than bumping to
  v1alpha2: the conventions bump the alpha version to protect
  generated external clients; this project has none — every consumer
  (controllers, e2e suites) is ours and is recreated per test run, and
  nothing has shipped. When the API is promoted toward v1, the
  convention's full weight applies ("do not make changes when
  promoting to v1").
- **Explicit per-field markers** (`+optional` /
  `+kubebuilder:validation:Required` on every field) rather than
  openshift/api's doc.go `+kubebuilder:validation:Optional`
  optional-by-default schema mode: both satisfy "every field explicitly
  optional or required"; explicit markers work with our kubebuilder
  codegen unchanged.

### Consciously not adopted (openshift/api repository process artifacts)

Not applicable to this project, which ships outside the OpenShift payload: FeatureGate markers
(`+openshift:enable:FeatureGate`), `+openshift:compatability-gen`
compatibility-level markers, `+openshift:api-approved` tracking
markers, CVO `file-pattern` metadata, FeatureGate promotion e2e
thresholds, and the tech-preview/Default FeatureGate release machinery.
Shortnames and categories are not required by the current conventions
and remain optional.

## Consequences

+ The API surface is reviewable against a published, mechanical bar;
  `make api-lint` in both component modules is the gate, and
  `kubectl explain` output becomes genuinely end-user documentation.
+ Schema-level CEL now enforces the `members == dataPlanes` shape rule
  at the apiserver, before any webhook or controller involvement.
− Status booleans (`pkiReady`, `ready`) and `podPhase` are removed and
  `clientSecretRef`/`status.members` renamed — breaking within
  v1alpha1 (accepted above); consumers updated in the same change.
− `clientPort`/`peerPort`/`key` defaults are now frozen API contract
  (`+kubebuilder:default`); changing them later requires a version
  bump. `dataDir` deliberately remains a controller-chosen default
  (computed from names) documented as subject to change.

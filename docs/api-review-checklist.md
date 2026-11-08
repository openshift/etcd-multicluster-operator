# API Review Checklist

The project's API bar is the OpenShift API conventions (ADR-0020).
Every API change — new field, new type, marker or godoc edit — must
pass this checklist and `make api-lint` (in `control/` and `operator/`).

## The seven review rules (from openshift/api's api-review process)

1. New struct fields have documentation comments.
2. New optional fields explain what happens when the field is omitted
   (omission, not empty values): "When omitted, this means the user has
   no opinion and the value is left to the platform to choose a good
   default, which is subject to change over time. The current default
   is X." — or, for frozen schema defaults, state the default and that
   it is part of the API contract.
3. `+kubebuilder:validation:Enum` fields list **and explain** every
   value in the field's own comment using "When set to X, ...".
   Explanations on the type definition do not count.
4. Validation and documentation agree in both directions: a marker that
   prevents documented behavior, or documentation claiming a constraint
   with no enforcing marker, is a finding.
5. Documented field relationships ("mutually exclusive with",
   "required when", "must equal") have a corresponding
   `+kubebuilder:validation:XValidation` CEL rule. Documentation alone
   is insufficient.
6. ALL constraint markers (MinLength, MaxLength, MinItems, MaxItems,
   Minimum, Maximum, Pattern) are documented in the field's comment —
   including `MinLength=1` on required fields. Exception:
   `MinProperties` (structural).
7. CEL rules are reviewed: reachable branches, correct enum references,
   `has()` guards for optional fields, no tautologies; prefer combined
   ternary expressions for related required/forbidden checks.

## Mechanical rules (kube-api-linter enforces; `make api-lint`)

- Every field is explicitly `+optional` or required
  (`+kubebuilder:validation:Required`); never both required and
  defaulted.
- **No booleans.** Use a string enum of action-describing values
  (empty string allowed for "no opinion").
- Integers are `int32` or `int64` only. No floats, no durations.
- No `Phase` or `Timestamp` in field names (use `*Time` for times).
- No `Ref`/`Refs`/`Reference`/`References` in field names; use specific
  reference types with `name`/`namespace`/`group`/`resource` fields.
- Strings bounded with `MaxLength`; arrays with `MinItems`/`MaxItems`;
  prefer CEL `XValidation` over `Pattern`.
- Every array carries `+listType` (`atomic` for controller-owned
  arrays; `map` requires `+listMapKey`; `set` only for primitives).
  Arrays of structs have at least one required field.
- Maps only `map[string]string` (labels/annotations shape).
- Conditions: `metav1.Condition`, `+optional`, `+listType=map` +
  `+listMapKey=type`, first field in the status struct; status field ⇔
  `+kubebuilder:subresource:status` marker.
- Comments start with the serialized (JSON) field name; JSON tags are
  camelCase; no `Kind` in field names.
- Optional fields use `omitempty` (or `omitzero` for structs); avoid
  pointers unless zero-vs-unset must be distinguished.

## Godoc style

- Complete sentences, US English, Oxford comma; start with the JSON
  field name ("members is the quorum size...").
- Describe purpose, interactions, and limitations; kubebuilder tags are
  not rendered — limitations must be in prose too.
- Developer-only notes (ADR references, implementation remarks) go
  below a `// + ---` separator, which ends the doc-visible portion.
- Printcolumns carry `description=`.

## Process

- Breaking changes within `v1alpha1` are acceptable only while no
  external clients exist (ADR-0020 rationale); from the first shipped
  release onward, breaking changes require a version bump, and the
  promotion to v1 changes nothing.
- Run `make manifests generate` after any marker change; for the
  control module, re-vendor the member API if it changed.

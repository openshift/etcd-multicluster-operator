# ADR-0037: Data-plane admission webhook for Member CRs

- **Status:** Accepted
- **Date:** 2026-11-13
- **Related:** closes the residual named in the consequences of
  [ADR-0035](0035-sts-assume-role-dataplane-access.md) (Member CRs on data
  planes unguarded by a validating webhook);
  [ADR-0018](0018-reject-etcd-version-downgrades-at-admission.md) (admission
  as the enforcement point);
  [ADR-0021](0021-member-replacement-data-plane-swap.md) and
  [ADR-0032](0032-dataplane-volume-templates.md) (the replacement lifecycle
  the immutability rules lean on);
  [ADR-0036](0036-etcdcluster-failure-domain-policy.md) D16 (the
  advertisement semantics the grammar rule guards)

## Context

Every invariant that keeps a projected Member safe existed only as
control-operator discipline on the management cluster: `mergeMemberSpec`
(control-operator/internal/controller/project.go) preserves image, dataDir,
volumeClaimTemplates, zone, ports and TLS secret names on every reconcile,
and nothing on the data plane enforced it. ADR-0035 made data-plane access
an assume-role: the dp-admin role's Kubernetes identity is one audited
ClusterRole, and any authorized holder of the role can write Member CRs
directly on the plane. IAM answers **who** may write; it cannot answer
**what** may be written. ADR-0018 had already established admission as the
enforcement point on the management cluster (the EtcdCluster webhook), and
ADR-0035's consequences named the open residual this ADR closes.

A corrected premise from #41's investigation, recorded here because it
shaped the rules: the work item assumed a projected
`Member.spec.etcdVersion` was unguarded on the plane. The field does not
exist — the API type has no such field and control projects none. The etcd
version rides `spec.image`'s digest (ADR-0025).

## Decision

**D1 — The member operator serves a validating admission webhook on every
data plane.** One `ValidatingWebhookConfiguration`
(`etcd-multicluster-member-operator-validating-webhook-configuration`),
reached through the operator's own Service
(`etcd-multicluster-member-operator-webhook-service`), matching CREATE and
UPDATE of `members.etcd-multicluster.managed.openshift.io/v1alpha1`, with
`admissionReviewVersions: [v1]`, `timeoutSeconds: 10` and
`sideEffects: None`. The validator is pure — it reads no cluster state, so
an admission call costs one local round trip.

**D2 — Three rule families.**

- *Projection-contract shape on create:* `metadata.namespace ==
  spec.quorumName` (the Member is projected into its quorum's namespace),
  `metadata.name == spec.memberName`, non-empty `tls.caSecretName` and
  `tls.certSecretName`, non-zero ports (the CRD defaults 2379/2380). A
  Member violating this shape was not written by control and cannot run.
- *Identity and storage immutability on update:* `memberName`, `quorumName`,
  `image`, `dataDir`, `volumeClaimTemplates` (deep-equal), `zone`,
  `clientPort`, `peerPort`, `tls.caSecretName`, `tls.certSecretName`. The
  denial message names the field and the remedy: roll out through member
  replacement (ADR-0021/ADR-0032).
- *Advertisement grammar (ADR-0036 D16):* `spec.advertisement` may be
  replaced as a whole (re-advertise) but never cleared once set, and a
  present advertisement carries both `address` and `nodeName`.

**D3 — Deliberately mutable: the bootstrap fields.** `initialCluster`,
`initialClusterState` and `initialClusterToken` stay writable, as do
`status`, labels/annotations and finalizers. The control operator writes
the completed bootstrap list onto a pending Member after adoption
(`mergeMemberSpec`'s `refreshInitial` path); freezing those fields would
break bootstrap — the exact regression class the #5 chunk-1 bug hit.
Delete is unguarded (`ValidateDelete` always admits): deletion is the
replacement path's own operation, and blocking it would wedge every
teardown.

**D4 — Self-managed serving certificates.** The operator is its own CA: a
self-signed ECDSA P-256 **CA valid ten years** and a **leaf valid one
year** covering the webhook Service's DNS names (plus `localhost` /
`127.0.0.1` for envtest), persisted as `ca.crt`/`tls.crt`/`tls.key` in the
Secret `etcd-multicluster-member-operator-webhook-cert` in the operator's
namespace. The Secret is unowned — no stable owner object exists for an
operator's serving PKI — and the operator patches the configuration's
`caBundle` with the CA, idempotently (the write is skipped when equal).

REJECTED — cert-manager on the planes: the data planes run no cert-manager
(ADR-0015 put it on the hub, and that gap is what kept ADR-0018's
plane-side ambition unrealized); installing a PKI dependency on every
plane to serve one webhook is the tail wagging the dog. REJECTED — a
Cosign-signed static certificate shipped in the operator image: a static
artifact cannot rotate without re-issuing the image, and it pins the
planes' admission trust to an offline signing ceremony.

**D5 — Leaf-only rotation; the CA is fixed.** The leaf is re-issued when
less than 30 % of its lifetime remains (checked at startup and hourly) and
swapped atomically in the serving path; the CA is untouched, so a leaf roll
never changes the `caBundle`. CA rotation is out of the operator's scope
and is a runbook item on the ten-year horizon: delete the Secret
`etcd-multicluster-member-operator-webhook-cert` and restart the operator —
it mints a fresh CA and leaf together and re-patches the `caBundle` — done
deliberately, with the Member writes of one plane briefly failing closed
while the bundle rolls, never as background automation.

**D6 — Fail closed, with a self-exclusion and an escape hatch.**
`failurePolicy: Fail`: a broken webhook must reject, not admit, a
corrupting write. The `namespaceSelector` excludes the operator's own
namespace (`etcd-multicluster-member-operator`), so the webhook can never
block its own namespace's bookkeeping — its certificate Secret, its pods.
`--webhook-port=-1` is the documented escape hatch: it disables the
webhook server, the certificate management and the `caBundle` patching
entirely. Recovery runbook for a wedged webhook on a plane: delete the
`ValidatingWebhookConfiguration` (admission stops matching; the operator
re-creates and re-patches it at its next start or the next deploy), or
restart the operator with `--webhook-port=-1`.

**D7 — Deploy order closes the cold-start window.** The configuration is
applied with an empty `caBundle`, and `failurePolicy: Fail` rejects every
in-scope Member write until the operator patches the bundle. The harness
applies the member overlay, waits for the Deployment rollout, then waits
for a non-empty `caBundle` — the same wait shape as the control-side
cert-manager wait — before anything can project a Member
(`harness/deploy.sh` on kind, `harness/aws/deploy.sh` per plane on the
AWS fleet). The control-side wait is unchanged.

## Consequences

+ The invariants are enforced where the object lives: a holder of the
  dp-admin identity can still create and delete Members (both are
  legitimate control actions) but cannot corrupt a running one in place.
+ The plane-side downgrade guard is **image immutability**: the etcd
  version rides `spec.image`'s digest and `spec.image` is frozen, so a
  plane-side downgrade through the legitimate writer is impossible. The
  declared-version rule stays where the declared version lives — the
  EtcdCluster webhook on the management cluster (ADR-0018/0025). A
  plane-side declared-version guard would first require projecting
  `etcdVersion` onto Member: an API change, not an admission rule (the
  corrected premise above).
+ Nothing legitimate is blocked. Control's re-publish of an unchanged spec
  is admitted (an idempotent UPDATE still round-trips admission with
  old == new), re-advertise is a whole-advertisement replacement the
  grammar allows, and image changes roll out through member replacement
  (ADR-0021/ADR-0032) — so `PodRunning`, replace and re-advertise flows
  are unchanged.
+ The rules are proven three ways: table-driven unit tests, an envtest
  suite against a live API server (including that the webhook does not
  fire in the operator's own namespace), and the kind e2e suite
  `harness/e2e/admission.sh` — image and dataDir mutations denied with the
  field named, a digest change denied, the advertisement replaced
  (admitted) and cleared (denied), the unmodified live object re-applied,
  and a delete not blocked.
− Every projected Member write now round-trips the plane's webhook (10 s
  timeout). The validator is pure, so the cost is one local admission
  call.
− Fail-closed cold start: a fresh deploy rejects Member writes until the
  `caBundle` is patched (D7), and an operator down on a plane blocks that
  plane's Member writes — the deliberate trade of `failurePolicy: Fail`,
  with the namespace exclusion and the escape hatch as the bounds.
− The serving PKI is one unowned Secret (D4): deleting it forces a CA
  re-mint and a `caBundle` roll at the next operator start.
− CA rotation is manual (D5): the operator automates only the leaf.

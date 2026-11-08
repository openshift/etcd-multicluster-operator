# ADR-0015: cert-manager as the hub PKI mechanism

- **Status:** Accepted
- **Date:** 2026-11-07

## Context

ADR-0003 makes etcd peer and client mTLS mandatory and non-configurable-off,
and DESIGN §4 calls for a PKI/CA controller issuing per-quorum CAs with
correctly-SANed member certificates and staged rotation. Building a bespoke
CA controller is significant machinery; cert-manager already implements CA
lifecycle, issuance, and renewal, and is a familiar managed-service
component.

## Decision

cert-manager (installed on the management cluster only) provides the PKI
substrate. Per quorum, the control operator ensures: a self-signed CA
`Certificate` (`isCA: true`), a CA `Issuer` backed by it, one serving
`Certificate` per member carrying the member's stable endpoint SANs (node
IP, node name) with both `server auth` and `client auth` usages — one cert
serves etcd's client and peer listeners and the peer client-auth role — and
a client `Certificate` for consumers (control health checks, e2e). The
control operator copies issued Secrets to the data planes next to the
projected `QuorumMember`. Renewal is picked up by the copy's idempotent
reconcile; member pods are **not** restarted when certificates renew.
`--peer-auto-tls` remains prohibited (ADR-0003).

## Consequences

+ Issuance, renewal, and CA semantics are inherited rather than reimplemented;
  the quorum CA stays per-quorum (ADR-0009) as namespace-scoped resources.
+ The security posture of ADR-0003 is real from the first MVP demo — the e2e
  suite asserts unauthenticated and plain-HTTP clients are rejected.
− A hard dependency on cert-manager on the hub for any quorum to function.
− Renewal propagation is reconciliation-lag-based, and member pods are not
  restarted on renewal, so a running member does not serve a renewed
  certificate until it restarts (work item #19).

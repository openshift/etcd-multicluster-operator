# ADR-0015: cert-manager as the hub PKI mechanism

- **Status:** Accepted — amended by #36 (operator-owned quorum CA, below)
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

## Amendment (#36): the operator owns the quorum CA

**Decision.** The quorum CA is created by the control operator, not by a
cert-manager self-signed `Certificate`. On the quorum's first PKI pass the
operator generates an ECDSA P-256 key and a self-signed CA certificate
(ten-year life, `CertSign|CRLSign`) and stores them as the
`kubernetes.io/tls` Secret `<q>-ca-tls` (plus `ca.crt`), owner-referenced to
the `EtcdCluster`, with one `Create`. It never regenerates or overwrites it:
a later pass reads it, and a pass that loses a concurrent create adopts the
winner's. cert-manager keeps everything else — the CA `Issuer` backed by
`<q>-ca-tls` signs every member serving and client certificate, and renews
them. The `<q>-selfsigned` Issuer and the `<q>-ca` Certificate are gone.

Before PKI reports ready, every issued member and client certificate must
chain to the CA. A Secret signed by any other CA is deleted, so cert-manager
re-issues it from the current CA, and the quorum holds `PKIReady=False`
until it does.

**Why.** cert-manager generates a fresh private key whenever its cached view
of a Certificate's target Secret is missing. Under 8 concurrent reconciles at
70 quorums that happened to 62 CA Certificates, which were each issued twice
within about a second. In one quorum the member mounted its serving
certificate between the two issues. It kept serving a leaf from the discarded
CA while the quorum's clients trusted the new one, and failed with x509
`unknown authority` for 19 minutes with no path back: etcd does not reload
certificates, and nothing checked the chain. A self-signed CA `Certificate`
also renews at two thirds of its life with a new key (`rotationPolicy:
Always`), which would have re-rooted every quorum at day 60 without
restarting a member. An atomic create closes both: no second key can exist.

| Consequence | |
|---|---|
| + One root per quorum for its lifetime; the CA-split race is impossible, not narrowed | |
| + Issuance and renewal of leaves stay cert-manager's (the original decision stands) | |
| + A leaf from a foreign CA (a same-name quorum recreated before cleanup finished, a hand-edited Secret) self-heals instead of stranding the member | |
| − The operator holds CA key generation: one more piece of PKI code, kept to stdlib `crypto/x509` with a FIPS-approved curve (ADR-0033) | |
| − CA rotation remains future work (#19); it must be a staged trust-bundle rollout, never a key swap | |


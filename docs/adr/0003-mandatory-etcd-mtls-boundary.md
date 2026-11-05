# ADR-0003: Mandatory etcd peer and client mTLS as the security boundary

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

Members communicate over networks whose trust varies: intra-region VPC
peering is private but NOT transit-encrypted by default (only cross-region
peering and physical-layer encryption outside AWS facilities are documented
as encrypted); customer WANs (MPLS, dark fiber, VPN) vary per customer.
etcd TLS is off by default — an unsecured cluster exposes data to any
reachable client.

## Decision

etcd peer and client mTLS is mandatory and non-configurable-off in every
environment: `--peer-cert-file`/`--peer-key-file`,
`--peer-trusted-ca-file`, `--peer-client-cert-auth`, and the client
equivalents, with a per-quorum CA and certificates carrying SANs for the
members' stable endpoints. `--peer-auto-tls` is prohibited (encryption
without identity verification). Underlay encryption (AWS VPC Encryption
Controls, customer VPNs) is optional defense in depth. etcd does not
encrypt data at rest; LUKS/dm-crypt on the PV is documented as a deployment
requirement.

## Consequences

+ One uniform security posture across cloud, bare metal, and mixed fleets
  — what a managed service needs.
+ Independent of underlay trust; qualification does not depend on how the
  customer built their WAN.
+ FIPS story via RHEL/OpenShift FIPS-enabled nodes and etcd's Go TLS
  stack; the TLS layer is also the future hybrid-PQC insertion point.
− Certificate lifecycle (issuance with correct SANs, staged rotation that
  never drops quorum) becomes a first-class engineering responsibility.

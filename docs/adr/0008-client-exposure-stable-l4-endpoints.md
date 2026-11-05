# ADR-0008: Client exposure via stable L4 endpoints and client-side load balancing

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

The primary consumers are kube-apiservers of HyperShift hosted control
planes on management clusters. Verified constraints:

- kube-apiserver fails over automatically among the endpoints configured
  in `--etcd-servers` (etcd clientv3 balancer), but the endpoint LIST is
  restart-gated: changing it requires restarting the API servers.
- HyperShift supports unmanaged etcd (`spec.etcd.unmanaged`): provider
  supplies an HTTPS endpoint plus a clientSecret (`etcd-client.crt`,
  `etcd-client.key`, `etcd-client-ca.crt`); the provider owns certificate
  management and renewal; the CA bundle must span rotations.
- Client-certificate mTLS is the security boundary (ADR-0003), so TLS
  must not terminate at any load balancer — L7/ALB termination is ruled
  out; gRPC/HTTP-2 passes through L4 fine.
- AWS NLB `ip`-type targets may register addresses outside the NLB's VPC
  (peered VPCs, TGW, DX, VPN; RFC1918/RFC6598). `instance` targets are
  same-VPC only.

## Decision

- **Client-side load balancing** across all member endpoints (etcd's
  native balancer); load balancers are dumb L4 TCP pipes, never L7.
- **Stable per-member endpoint set:** one internal NLB (cloud) or
  nodeIP:NodePort DNS name (on-prem) per member, cross-zone load
  balancing disabled. Member replacement retargets the NLB under the same
  DNS name — the kube-apiserver endpoint list never changes, so no
  apiserver restart.
- Member serving certificates carry the client-facing DNS names as SANs.
- The operator acts as HyperShift's external etcd provider: it
  creates and renews the `etcd-client` clientSecret in each hosted-CP
  namespace, with dual-CA bundles during rotation.
- v1 exception: if HyperShift's unmanaged etcd accepts only a single
  endpoint (cardinality unverified), front each quorum with one stable
  VIP (NLB across all members) and contribute upstream support for
  endpoint lists; the per-member pattern remains the target state.

## Consequences

+ Member swaps are invisible to consuming API servers.
+ mTLS boundary intact; no TLS configuration exists at the LB layer.
+ NLB cross-VPC targets make peered management clusters trivially
  reachable without new ingress.
− HyperShift endpoint cardinality must be verified early; the single-VIP
  fallback adds a hop and an LB blast domain.
− NLB count and cost grow with fleet size; the documented scale path is a
  shared NLB per member cluster with one listener port per member
  endpoint, trading isolation for cost.
− Long-lived gRPC watch streams through NLBs (idle timeout vs client
  keepalives) must be covered in the spike.

# ADR-0007: Network topology defaults

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

Same-region cloud deployments get near-native raft latency (1–2ms RTT);
VPC peering within a region rides existing VPC infrastructure (AWS
documents it as neither a gateway nor a VPN, no single point of failure),
so peered VPCs match same-VPC latency. One shared VPC couples the
clusters' networks (blast radius, lifecycle coupling — Red Hat supports
shared customer BYO-VPCs only with dedicated subnets per cluster). On
prem, member networks may not be mutually routable (NAT, overlapping
RFC1918).

## Decision

- Cloud: same REGION is a hard requirement; one VPC per member cluster
  connected by full-mesh peering is the default (Transit Gateway when
  member clusters exceed three); a shared BYO-VPC is allowed only under
  subnet-planning or org constraints. Members in distinct AZs (per
  ADR-0002).
- On-prem: direct routable paths over the customer WAN are preferred;
  when the WAN cannot route between cluster CIDRs, the hub's Overlay
  Controller builds a WireGuard mesh, and its measured latency penalty
  must fit the SLO or the deployment fails qualification.
- Member endpoints are stable: node IP / hostNetwork (or internal
  load balancer on cloud), with certificates carrying matching IP/DNS
  SANs. An MTU check is part of on-prem qualification.

## Consequences

+ Peering gives equivalent latency to shared VPC with better isolation,
  matching the managed-service failure-domain story.
+ The overlay is a bounded fallback with an SLO gate, not a default.
− O(n²) peering management if member counts grow; mitigated by the TGW
  threshold.
− Overlay deployments carry a permanent latency tax that must be
  re-measured, not assumed stable.

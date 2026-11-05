# ADR-0001: Hub-and-spoke control plane with outbound agents

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

The primary operator runs on a control-plane cluster and must control etcd
members on remote member clusters, including bare-metal sites behind NAT and
firewalls, over potentially untrusted networks. Alternatives: bidirectional
API-server-to-API-server access (requires inbound openings and credential
federation), or a per-cluster operator with no central coordinator (no
global quorum view).

Prior art: OCM klusterlet (registration/work agents dial out to the hub),
Konnectivity / apiserver-network-proxy (agents in remote clusters dial the
control-plane server, mTLS reverse tunnels), k8ssandra-operator
(control-plane operator projects state to data-plane clusters).

## Decision

The control plane exposes a Member Agent Gateway; a Member Agent in each
member cluster dials OUT to it over mTLS with a per-cluster identity
(SPIFFE-style). The gateway routes projected desired state down and
status/telemetry up. Raft peer traffic never flows through the hub. No
inbound firewall openings are required on member clusters.

## Consequences

+ Works behind NAT and restrictive firewalls; member clusters stay closed.
+ Matches proven Red Hat-internal patterns (OCM, HyperShift).
+ Hub outage pauses management but never the running quorum.
− We own an agent protocol and gateway rather than reusing raw Kubernetes
  APIs across clusters.
− Secret distribution (member certificates) rides the agent channel and
  must be designed carefully (per-agent least-privilege projection).

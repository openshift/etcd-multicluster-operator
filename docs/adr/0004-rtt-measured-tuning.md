# ADR-0004: RTT-measured, per-deployment tuning

- **Status:** Accepted
- **Date:** 2026-11-05

## Context

etcd defaults (100ms heartbeat, 1s election) assume LAN. Guidance:
heartbeat ≈ 0.5–1.5× inter-member RTT, election ≥ 10× RTT, identical on
all members. Inter-member RTT varies per deployment: same-region cloud is
1–2ms; same-country customer DCs can be 20–70ms (US coast-to-coast).
Hardcoded timings are wrong for someone in every fleet.

## Decision

A Connectivity Prober measures the live inter-member RTT mesh and TLS
handshake health continuously. The operator derives heartbeat and election
timeouts from measured RTT (floored and capped, identical across members),
refuses to shrink below documented safety margins, and surfaces measured
RTT and derived timings as status conditions. Connectivity is a verified
precondition, never an assumed topology.

## Consequences

+ Per-deployment correctness without per-deployment manual tuning.
+ Live degradation (WAN trouble, overlay penalty) becomes observable and
  alertable, not a mystery.
− Tuning changes require a coordinated member restart; the operator must
  sequence them quorum-safely.
− The measurement itself must be robust against probes flapping (hysteresis
  required before re-deriving timings).

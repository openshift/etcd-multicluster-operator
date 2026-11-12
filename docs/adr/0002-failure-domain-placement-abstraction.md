# ADR-0002: Failure-domain placement abstraction

- **Status:** Accepted
- **Date:** 2026-11-05
- **Superseded in part by:** [ADR-0036](0036-etcdcluster-failure-domain-policy.md)
  (#8) — the cloud ZoneAware mode: zones are observed from the cloud
  account, assigned by the control operator and verified from the running
  pods, under `EtcdCluster.spec.failureDomain: clusterZone`. The on-prem
  Labeled and Degraded modes remain open, owned by #22.

## Context

Cloud deployments require each etcd member on a distinct availability
zone; on-prem bare-metal deployments have no zone awareness and may or may
not have labeling discipline. Hardcoding "zone" logic would fork the
operator per environment.

## Decision

Members pin to declared failure domains in the `EtcdQuorum` spec. A
Placement Resolver plugin resolves a failure domain to concrete scheduling
constraints per provider, in one of three modes:

- **ZoneAware** (cloud): `topologySpreadConstraints` on
  `topology.kubernetes.io/zone` + per-AZ machinepool/subnet pinning;
  operator verifies actual node zones and blocks on co-location.
- **Labeled** (on-prem with labels): user-assigned node labels
  (e.g. `quorum.io/failure-domain: site-b`); distinct values required,
  missing label blocks placement.
- **Degraded** (on-prem, no labels): no pinning; quorum runs but status
  carries a prominent warning that failure-domain isolation is NOT
  provided — a support boundary, not a log line.

Placement remains declarative constraints plus loud verification; no
bespoke scheduling logic.

## Consequences

+ One operator, one CRD, one reconcile loop for cloud and on-prem; only
  the placement policy differs.
+ Missing isolation is visible and supportable, never silent.
− Degraded mode ships a knowingly weaker posture; the warning must be
  surfaced in whatever UI/console fronts the service, not buried.
− Bare-metal `topology.kubernetes.io/zone` labels are manually assigned,
  so the operator must verify rather than trust them.

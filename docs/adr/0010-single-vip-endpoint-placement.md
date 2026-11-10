# ADR-0010: Single quorum VIP endpoint; endpoint tier placed with the members

- **Status:** Accepted (superseded in part by
  [ADR-0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md):
  the placement wording becomes a dedicated VIP VPC whose lifecycle is
  independent of mgmt and of every member, #35)
- **Date:** 2026-11-05

## Context

Verified from the HyperShift API (`api/hypershift/v1beta1/hostedcluster_types.go`):

- `UnmanagedEtcdSpec.Endpoint` is a **single string** (`^https://` pattern,
  MaxLength 255) — no endpoint list exists.
- `EtcdSpec.ManagementType` (Managed vs Unmanaged) is immutable after
  creation.
- The EtcdSharding feature gate adds 1–10 endpoint+TLS *shards* (built
  via `--etcd-servers-overrides`), but each shard is still a single
  endpoint, shards are immutable, and routing only applies to
  kube-apiserver built-in types — CRDs and aggregated APIs always stay
  in the default shard.

Reference topology: multiple management clusters (each running the
operator and hosting guest control planes), data member fleets, all
interconnected via Transit Gateway. A prior assumption placed NLBs in the
management-cluster area.

## Decision

- Each quorum is fronted by **one stable VIP**: an internal NLB
  (TCP 2379, L4 passthrough) whose `ip` targets are all member
  endpoints (cross-VPC targets over TGW are supported for RFC1918
  addresses). Failover is NLB health checks + etcd client reconnect.
- **Endpoint tier durability rule:** load balancers live in the member
  cluster VPCs or a dedicated shared-services VPC attached to the TGW —
  never exclusively in a management cluster's VPC. An endpoint that dies
  with a management cluster would take down hosted CPs that live
  elsewhere, defeating the resiliency goal.
- Per-management-cluster NLBs are acceptable only when each management
  cluster fronts the quorums consumed by its own hosted CPs, accepting
  endpoint churn and fan-out retargeting on moves.
- An upstream contribution adding endpoint-list support to unmanaged
  etcd remains the path to the per-member endpoint pattern (ADR-0008's
  target state).
- The consumer validation of this design — including the deliberate
  kind-harness deviation from the durability rule above and the
  measured cost of the VIP as a single point of unavailability — is
  recorded in [ADR-0022](0022-endpoint-tier-and-consumer-validation.md).

## Consequences

+ Works with HyperShift as-is; no upstream dependency for v1.
+ Endpoints never change across management-cluster moves or member
  replacements (retarget the NLB, not the config).
− One VIP per quorum is a shared component and a hop in the data path;
  its AZ placement and health-check tuning are spike items.
− NLB count scales with quorum count; the shared-NLB port-multiplexing
  scale path (ADR-0008) applies.

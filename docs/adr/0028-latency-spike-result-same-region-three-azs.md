# ADR-0028: Latency spike result — same-region three-AZ quorum passes the write SLO on stock etcd tuning

- **Status:** Accepted
- **Date:** 2026-11-09

## Context

ADR-0004 derives heartbeat/election guidance from inter-member round-trip
time, and the project's original gate said no operator code before the
latency spike passed. The spike had never run on real infrastructure:
single-host kind says nothing about TGW hop cost or fsync behaviour on
cloud disks, so the go/no-go gate stayed open (work item #2).

The multi-EKS fleet now exists (work item #7): one management cluster and
four data-plane clusters in us-east-2, one VPC each, joined by a single
Transit Gateway, EKS Auto Mode with one `i4i.large` (local NVMe) per data
plane. Member data lives on that NVMe under `/var/lib/kubelet`, not on the
EBS-backed volume (measured 172 µs vs 1792 µs per 2300-byte synced write).

## Decision

**Profile A — same region, three AZs — passes, and etcd keeps stock
tuning.** The write SLO is:

| Metric | SLO |
|---|---|
| `etcd_disk_wal_fsync_duration_seconds` p99 | ≤ 10 ms |
| `etcd_network_peer_round_trip_time_seconds` p99 | ≤ 10 ms |
| client-observed write p99 | ≤ 50 ms at ≥ 100 writes/s |

Measured on `eqo-three` (three members, dp1 us-east-2a / dp2 us-east-2b /
dp3 us-east-2c, etcd 3.6.16), 0% packet loss:

| Signal | Measured |
|---|---|
| TCP RTT, same AZ cross-VPC | 677–703 µs median, 897 µs p95 |
| TCP RTT, cross-AZ | 846–1514 µs median, 1774 µs worst p95 |
| WAL fsync | 50–290 µs average; p99 ≤ 1 ms on two members, ≤ 4 ms on the one hosting the writers |
| Backend commit | 180–1180 µs average; p99 ≤ 1 ms to ≤ 16 ms (same writer-host caveat) |
| etcd peer RTT under load | 3.40–4.01 ms average per direction, p50 ≤ 1.6 ms |
| Leader changes across 2000 writes | 1 (the initial election only) |

Every SLO is met with at least an order of magnitude of headroom, so no
deviation from etcd's defaults (100 ms heartbeat, 1000 ms election) is
justified by this data. The disk is the dominant term, not the network:
the network adds about 4 ms to a raft round trip while a local commit
costs tens to hundreds of microseconds, and the same-AZ cross-VPC path is
not free either — its ~0.7 ms floor is the TGW encapsulation hop, not
distance.

## Consequences

+ The gate is satisfied for the cloud profile the operator is being built
  against; ADR-0004's derived values resolve to the etcd defaults.
+ Members can be placed across three AZs of one region without tuning.
− The measured path is member-to-member direct. It is a **lower bound**:
  the consumer path through the internal NLB VIP (ADR-0010) adds one L4
  hop and has not been measured. That measurement belongs to the endpoint
  tier work in #7.
− The on-prem / same-country profile is not measured; there is no test
  site, and this record says nothing about it.
− The load was 2000 puts at low concurrency. This record supports a
  latency decision, not a throughput claim: saturation behaviour is out of
  scope here.

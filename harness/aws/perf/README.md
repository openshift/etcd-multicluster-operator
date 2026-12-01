# harness/aws/perf — density and throughput (#36, #37, #43)

Perf suite for the NLB pool and the one-member-per-pass in-place roll
(ADR-0043, ADR-0044). It is **separate from the regression chain**: it is
not in `make e2e`, it costs real money (about six extra `i4i.large`
node-hours, 110 x 8Gi gp3 for ~2h, three NLBs), and it runs once, after the
AWS full regression (CP-B) is green. The supervisor drives it (CP-C); these
scripts run on the **host** like every AWS script.

| Script | What it does |
|---|---|
| `lib.sh` | shared helpers: perf manifests, batch readiness, pool shape, operator metrics scrape, histogram quantiles |
| `sample.sh <outdir>` | background sampler (every 15 s; AWS described every 60 s): quorum conditions, pool, operator and cert-manager `top`, per-member `top`, node counts, the operator's metrics |
| `density.sh [--drain]` | 110 one-member quorums over the pool, slot reuse, 10-minute steady state; `--drain` removes everything |
| `throughput.sh` | waves of in-place patch moves on the standing fleet, plus the K=25 A/B comparison |

`harness/perf/throughput-smoke.sh` (`make perf-smoke`) is the same wave
shape at 8 quorums on kind: it proves the mechanics for free before AWS.

## Order of a run (CP-C)

1. The supervisor confirms `kubectl top` answers on every plane
   (metrics-server is known live on mgmt and dp1; the rest are
   unconfirmed). No NodePool cap change: the load-aware spread (#53)
   keeps every plane under the standing `MEMBER_DYNAMIC_MAX_NODES=8`
   (the temporary dp1 cap bump to 12 that #43's density run needed is
   retired — the even plane spread is now gated).
2. The operator is deployed with the default range (`ENDPOINT_PORT_RANGE`
   unset: 2379-2428, 50 listeners per NLB) and 8 workers.
3. `sample.sh "$PERF_OUT/run" &`
4. `density.sh` — leaves 110 quorums standing.
5. `throughput.sh` (waves 10, 25, 50, 110 + the six three-member quorums with
   K=25), label `w8`.
6. A/B: redeploy the operator step with `MAX_CONCURRENT_RECONCILES=1`, then
   `throughput.sh --waves 25 --label w1`, then `throughput.sh --ab w8 w1`.
7. `density.sh --drain`; stop the sampler.

Everything lands under `PERF_OUT` (default `state/aws-deploy/perf`):
`density.md`, `throughput.md`, `throughput-results.tsv`, one
`throughput-<label>-K<k>.csv` per wave and the sampler's CSVs.

## What is gated and what is only recorded

Every GATED line is an `assert` that can fail; a failing gate fails the run.

- **density**: the pool shape after every batch (eqo-vip-1 appears with quorum
  #51 and eqo-vip-2 with #101; 50/50/10 at the end); all 110 EndpointReady and
  QuorumHealthy with distinct in-range `(NLB, port)` endpoints; the load-aware
  spread (#53): every Ready Dataplane's `status.members` within
  `floor(110/N_DP)-1 .. ceil(110/N_DP)+1` (26..29 over 4 planes), per-zone
  counts non-null and summing to `status.members` on Ready STS planes, and
  each AZ's fleet-wide total within `floor(110/N_AZ)-2 .. ceil(110/N_AZ)+2`
  (34..39 over 3 AZs); the 10 reused
  quorums take exactly the freed `eqo-vip-0` ports and no other endpoint moves;
  zero `AWSNLBError` events and zero throttled ELB outcomes over the 10-minute
  hold; after `--drain`, zero pool NLBs and zero available EBS volumes.
  *Recorded*: the steady ELB calls/s (expect about quorums/30 = 3.7), the
  per-plane and per-AZ spread, and the
  reconcile / queue-duration percentiles.
- **throughput**: no quorum stuck past 15 minutes; every roll in place
  (placement member names unchanged, no `Updating=True/Replacing`, sampled
  etcd member IDs identical before and after); the control operator did not
  restart; zero `AWSNLBError` events. *Recorded*: per-roll p50/p95/max,
  peak concurrent `Updating=True`, applied -> EndpointReady lag (LBC
  re-registration of the new pod IP), operator CPU/memory peak, and the
  whole-run reconcile and queue-duration percentiles.
- **A/B**: the proposed gate (K=25 at 8 workers takes at most one third of the
  1-worker run) is the owner's to confirm at CP-C. `--ab` records the ratio;
  `AB_GATE=1` enforces it.

## Operator metrics

Readings come from `kubectl top` and from the operator's own `/metrics`
(`workqueue_depth`, `workqueue_queue_duration_seconds`,
`controller_runtime_reconcile_time_seconds`,
`controller_runtime_reconcile_errors_total`, `rest_client_requests_total` and
`etcd_multicluster_aws_elb_api_calls_total`). `lib.sh` tries the apiserver pod
proxy first, then a port-forward with a token for a ServiceAccount bound to
the operator's `metrics-reader` ClusterRole (created idempotently as
`eqo-perf-metrics`). **The scrape path is unverified** — this code was written
without a cluster — so confirm it at the first CP-C step; when neither path
reads the metrics every metrics-dependent gate fails instead of passing
unmeasured.

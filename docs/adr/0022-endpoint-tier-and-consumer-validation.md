# ADR-0022: Endpoint tier and consumer validation

- **Status:** Accepted
- **Date:** 2026-11-08

## Context

ADR-0010 fixed the endpoint shape — one stable VIP per quorum — because
HyperShift's `UnmanagedEtcdSpec.Endpoint` is a single string. What was
not known was whether a real kube-apiserver, holding a long-lived gRPC
watch through that one endpoint, actually survives member churn: every
existing e2e used `etcdctl`, whose one-shot unary RPCs reconnect cheaply
and prove nothing about watch continuity. #17 built the endpoint tier
and a kube-apiserver consumer to answer that question with measurements.

## Decision

### The endpoint tier

- `spec.endpoint` declares the VIP: `host` (a DNS name or an IP; a DNS
  name is required where the load balancer's address is
  provider-generated, and declaring it keeps certificate SANs stable
  across LB recreation), `port` (default 2379), and `provider`
  (`external` — the VIP is provisioned outside the operator, by the
  harness or IaC, and only declared and health-reported here;
  `aws-nlb` is the enum's other value).
- `status.endpoint` publishes the rendered `https://host:port` URL,
  ready for a consumer's `--etcd-servers`. `status.endpoints` (the
  per-member client URLs) stays alongside it for direct `etcdctl` use.
- The `EndpointReady` condition reports whether the VIP answered a TCP
  probe. It is reported, never required: `QuorumHealthy` describes the
  raft group, and a quorum whose VIP is down still has healthy members
  — conflating the two would fail the update and scale suites for the
  wrong reason.
- Every member serving certificate carries the declared VIP in its
  SANs. The SAN is issued from the declared `spec.endpoint.host`, not
  from anything discovered from the load balancer.

### The kind VIP and the ADR-0010 deviation

The kind VIP is a `hostNetwork` HAProxy deployment on the mgmt node:
TCP mode, L4 passthrough, no TLS termination (client mTLS passes
through, ADR-0003), port 22379 because the node's own kubelet etcd
owns 2379 (ADR-0016). A harness loop retargets its backends from
`status.endpoints` the way a target-group controller drives an NLB.
This deliberately deviates from ADR-0010's durability rule (never
exclusively in a management cluster) because the mgmt node is the only
shared node on a single-host harness; the suite compensates with the
VIP-death drill (act D below), which measures exactly the property the
durability rule protects. The EKS profile — NLB in a shared-services
VPC — is what actually satisfies the rule.

### Two defects that silently corrupt a measurement

Both were found by the consumer suite and are recorded because they
are the kind that produce confident, wrong numbers:

- **The oracle measured its own rate limiter.** client-go's
  `rest.Config` defaults to 5 QPS / burst 10 when unset; the oracle's
  ConfigMap writes therefore landed at one token per ~200ms and showed
  a flat ~599.9ms p50 in every act (create + get + update = three
  tokens), including the clean ones. Fixed by setting QPS 200 / burst
  400 — saturate the VIP, not the client.
- **HAProxy considered a dead pinned session healthy.** `option
  redispatch` and `retries 1` only act at connect time; once a
  connection is pinned to a member, `timeout server 3600s` means the
  proxy never notices the backend died. A kube-apiserver whose
  connection rode a restarting member sat with a failing etcd
  readiness check for 6850ms (reproducible mid-chain: 6916ms, then
  6850ms in consecutive runs) while writes and watches through other
  connections continued unaffected. Fixed with `on-marked-down
  shutdown-sessions` plus `check inter 1s fall 2`: a member failing
  two 1s checks is marked down in ~2s and its established sessions are
  reset, forcing the client to reconnect and redispatch. The same
  rolling update then measured `max_unready_ms=0`.

### Measured numbers

Final clean-slate chain run (kind, single host; oracle: ConfigMap
writes every 100ms with no retry, bookmarked watch, authenticated
`/readyz` at 1Hz; full per-act data in that run's
`e2e-artifacts/consumer-findings.md`):

| Act | writes | failures | data gaps | p50 | p99 | max unready | max watch restart |
|---|---|---|---|---|---|---|---|
| A — rolling update (3.5.35 → 3.6.16) | 305 | 0 | 0 | 4.2ms | 17.5ms | 0ms | 0 |
| B — healthy replace (retire onto 4th plane) | 267 | 0 | 0 | 4.5ms | 6.4ms | 0ms | 0 |
| C — dead member + dead-plane replace | 258 | 0 | 0 | 4.3ms | 5.7ms | 0ms | 0 |
| D — VIP death (sole endpoint held down 15s) | 142 | 0 | 0 | 4.3ms | 9.3ms | 12875ms | 0 |

Act D's tail is honest and structural: with one VIP the endpoint is a
single point of unavailability by design, and the consumer is unready
for roughly the duration the endpoint is absent — 12875ms here (the
outage window as the readiness poller saw it; restore → ready 2951ms)
— while in-flight writes block and then complete (zero failures, zero
data gaps) once the endpoint returns. This is precisely why
ADR-0010's durability rule matters and why the EKS endpoint tier must
place the NLB in a shared-services VPC rather than anywhere it can die
with a management cluster.

### Verdict

One VIP is sufficient for a real kube-apiserver. Across rolling
updates, healthy replacement, member death and VIP death the consumer
served with zero failed writes and zero watch data gaps. Per-member
endpoint lists are therefore not required for v1.

### The upstream endpoint-list contribution (#25): rejected

The HyperShift endpoint-list contribution (#25) is rejected, not
deferred. #17 measured a single VIP meeting the requirement in every
churn case, so endpoint lists buy neither correctness nor
availability, and the one real failure mode — act D, the VIP itself
gone — is an endpoint availability problem that endpoint cardinality
does not fix. The contribution remains a possible future optimisation
for connection diversity, with no measured problem behind it; it is
reopenable with evidence.

## Consequences

+ HyperShift's unmanaged-etcd shape works as-is; no upstream
  dependency for v1.
+ Watch continuity is measured, not assumed: the oracle distinguishes
  a watch resumed from the last-seen revision (replay) from a full
  relist, and counts durable gaps directly from acked writes.
− One VIP is a single point of unavailability: act D's unready window
  spans the outage by construction. The durability rule (ADR-0010) and
  the EKS shared-services placement carry that risk on real profiles.
− The kind VIP lives on the mgmt node (ADR-0010 deviation); the
  VIP-death drill is the compensating test, not a substitute.
− A TCP health check cannot see a wedged member (answers TCP, cannot
  serve); that blackhole window is absorbed by client reconnect and
  measured, not prevented (#17).
− The operand image ladder stops at v3.6.16: an in-place roll onto
  3.7.0 panics on members whose WAL crosses a version line, and
  downgrades are denied at admission (ADR-0018). Replace-based updates
  that remove the WAL-across-versions exposure are #27.
− kube-apiserver under `--authorization-mode=AlwaysAllow` has anonymous
  auth force-disabled (the apiserver resets it at startup), so health
  endpoints require authenticated clients and kubelet probes cannot be
  used on such a consumer.

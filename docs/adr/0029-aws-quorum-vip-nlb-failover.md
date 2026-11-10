# ADR-0029: AWS quorum VIP — a harness-owned NLB and the measured failover exposure

- **Status:** Accepted (superseded in part by
  [ADR-0031](0031-aws-nlb-operator-provider-lbc-targetgroupbindings.md):
  the control operator owns the NLB, target groups and listeners, and the
  data planes' LBCs own target membership; the measured failover exposure
  stands, #35)
- **Date:** 2026-11-09

## Context

ADR-0010 fixed the endpoint shape — one stable VIP per quorum, an internal
NLB with `ip` targets, failover by health checks plus etcd client
reconnect — and ADR-0022 built and measured that tier on kind. Two things
were left open for the real-cloud profile:

- ADR-0022 validated a `hostNetwork` HAProxy VIP with 1 s × 2 health
  checks, and said the EKS profile (an NLB, which satisfies ADR-0010's
  durability rule) is what the real fleet must be measured on.
- ADR-0028 measured only member-to-member paths and called the consumer
  path through the internal NLB VIP a lower-bound caveat: "the consumer
  path through the internal NLB VIP (ADR-0010) adds one L4 hop and has
  not been measured. That measurement belongs to the endpoint tier work
  in #7."

The fleet now exists (#7): one management cluster and four data planes in
us-east-2, one VPC each, joined by a Transit Gateway. `eqo-three` places
one member each on dp1 (us-east-2a), dp2 (us-east-2b) and dp3
(us-east-2c), hostNetwork on i4i.large. The operator's endpoint tier
declares a VIP (`provider: external`; `aws-nlb` is the enum's other value
and has no implementation), so the NLB itself belongs to the harness on
this profile: `harness/aws/nlb.sh` creates it, and the declared name is
part of the cluster spec.

## Decision

### The NLB shape

- **One internal NLB per EtcdCluster**, TCP 2379, L4 passthrough — no TLS
  termination, so client mTLS stays the boundary (ADR-0003, ADR-0008).
- **Placed in dp1's VPC**, the first data plane, because ADR-0010 requires
  the endpoint tier to live with the members rather than in a management
  cluster's VPC. dp1's own member registers as a same-VPC IP target;
  dp2/dp3 addresses are outside the VPC and register with
  `AvailabilityZone=all`, reached over the TGW.
- **Cross-zone load balancing enabled**, one IP target per member, synced
  from `status.endpoints`. `nlb.sh sync` is re-run after a member move.
- **The name is declared before the cluster exists.** `launch.sh` creates
  the NLB first and sets `spec.endpoint.host` to its DNS name, so the name
  is a SAN on every member serving certificate from first issuance
  (verified on `eqo-three-dp2`). Declaring an endpoint later would make the
  operator re-issue every member certificate.
- **Health checks are the NLB minimum**: TCP, 5 s interval, 2 consecutive
  failures. NLB's interval floor is 5 s and its unhealthy threshold floor
  is 2, so the ~10–12 s removal window below is a product limit, not a
  tuning choice.

### The failover method

`harness/aws/e2e/failover.sh` kills a **follower** on `eqo-three` with
SIGKILL (no graceful drain, so the port refuses rather than hangs) and
holds it down for 40 s. A prober pod on dp4 (no member there) issues a PUT
on a **fresh connection every 200 ms** through the NLB DNS name, and a host
poll at 1 s resolution records when the NLB marks the victim not-healthy.
The suite reports:

- **exposure** — kill to the last failed new connection;
- **longest consecutive-failure streak** — what a client that retries on a
  fresh connection actually sees;
- baseline and post-recovery samples, the set of members that served, and
  whether the victim answered at all after the kill.

### The result

Two samples, `eqo-three`, victim dp3 (follower), 40 s hold:

| | sample 1 | sample 2 |
|---|---|---|
| baseline | 84 ok, 0 failed, 3 members served | 84 ok, 0 failed, 3 members served |
| failed during hold | 0 of 192 | 2 of 188 (+6683 ms, +9410 ms; code 000, ~18 ms each = refused/reset) |
| victim answered after kill | never | never |
| NLB marked victim unhealthy | +12171 ms | +11358 ms |
| longest consecutive-failure streak | 0 ms | 19 ms |
| suite result | 11/2 (assertions then wrongly required a failure; fixed) | 14/0 |

The NLB **never re-routes a connection a target refuses**: until it has
marked the target unhealthy, a new connection can still be placed on the
dead member and is reset. Sample 1 simply had no fresh connection land
there; sample 2 did, twice. The failure is a refusal at ~18 ms, not a
timeout. AWS documents no transparent retry when an NLB target refuses a
connection (ELB network load balancer troubleshooting guide), so the reset
reaches the client as-is.

### Verdict on the 5000 ms bound

#17's bound is 5000 ms for a **single, non-retrying connection**.
Observed exposure reached **9410 ms**, over the bound, and the window is
bounded only by the NLB health-check floor. A client that retries on a
fresh connection saw at most **19 ms** of consecutive failure.

Per the #2 decision, the 5000 ms bound stays where it is; this record
records the gap rather than moving the target. kube-apiserver's etcd
client is the real consumer and retries the dial, so the retrying number —
19 ms — is the one that applies to it; the non-retrying number is what the
NLB can do with a single attempt.

## Consequences

+ The EKS endpoint tier is measured on real infrastructure: the VIP's
  single-hop cost and its failure behaviour are no longer an unmeasured
  caveat beneath ADR-0028's SLO work.
+ The NLB is invisible to clients across member moves: target-group sync
  retargets it under a DNS name that is already a certificate SAN.
+ The retrying consumer — kube-apiserver — is bounded at 19 ms, two orders
  of magnitude inside the 5000 ms bound.
− **A non-retrying new connection can be reset for up to the NLB's
  health-check floor** (5 s interval × 2 failures ≈ 10–12 s); 9410 ms was
  observed. This exceeds #17's 5000 ms bound for that client class.
− The 5 s / 2-failure floor is an NLB product limit (the interval and
  threshold minimums), so this window cannot be tuned away.
− The NLB name is a certificate SAN and is chosen at cluster creation;
  replacing the VIP under a different DNS name re-issues every member
  certificate.
− Only a follower kill was measured. A leader kill adds an election and a
  write stall on top of the same NLB exposure, and that total is not
  measured here.
− Measured with the NLB in dp1's VPC. A shared-services VPC placement
  moves one TGW hop between members but does not change the NLB's own
  health-check floor.
− Dropping the NLB from the failure path requires per-member endpoint
  lists; ADR-0022 rejected that contribution for v1 on the measured
  evidence for a single VIP. This record quantifies the residual exposure
  and does not reopen that decision.

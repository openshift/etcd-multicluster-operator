# The AWS e2e suites, per suite (#45 / #49)

One section per suite the chain runner (`harness/aws/e2e/run.sh`) can
run, then the mode table, the fix-forward classification, the
suite-selection policy (#49: three tiers, then the change-class table) and the witness re-run scoping. The chain
counts a suite's `PASS`/`FAIL` lines into its whole-log tally and reads
each suite's own `== <suite>: N passed, M failed` summary line; a
suite's exit code stops the chain. All budgets assume the fleet's
`NODE_LAUNCH_S` (about three minutes per Karpenter node launch; waits
that can include one are budgeted in multiples of it).

## The mode table

| Mode | Steps | Duration budget |
|---|---|---|
| `smoke` | launch one → operate one → stop one | ~30–45 min |
| `merge-batch` | launch one → verify → operate one → stop one → launch three → operate three → failover → stop three → move → multi → readvertise → samename → operators@2379-2381 → pool → operators restored → update → [mixed-arch when `MIXED_ARCH=1`] → assert-fleet-zero → verify (18 steps; 19 with the witness) | ~2.5–3.5 h (update alone is ~45–55 min) — see the measured baseline below |
| explicit `<suite[:arg]>...` | the named suites, in order (pool is bracketed by the operator redeploy and its restore, as in merge-batch) | the sum of the suites' budgets |

The runner prints `CHAIN_STEP: <n>/<total> <name> start=<UTC ISO-8601>`
before each step, `CHAIN_STEP_DONE: <name> elapsed=<n>s end=<UTC
ISO-8601>` after it, `CHAIN_STOPPED_AT: <name> rc=<rc>` on failure, and
`CHAIN_RESULT: PASS <n> FAIL <n> rc=<rc>` at the end (the timestamps and
elapsed seconds are appended after the original marker text, so
prefix-matching parsers still work); its EXIT trap
clears the harness quorums, asserts the zero state, restores the
operator's flags if the pool bracket changed them, and writes
`chain-<ts>.exit` — rc, stopped_at, pass, fail, the chain's total
`elapsed=<n>s` and the `CHAIN_RESULT:` line itself (the file is
self-certifying: `scripts/sop-control/aws-verify-chain.sh` requires
`CHAIN_RESULT: PASS <n≥1> FAIL 0 rc=0` and `stopped_at=-` in it). `TEARDOWN=0` in the environment skips the trap's
clear-and-assert (debugging only).

### The measured baseline (2026-12-02)

The budgets above this line were written before the fleet kept its
member nodes warm; they are replaced by the first timestamped runs
(`CHAIN_STEP`/`CHAIN_STEP_DONE` carry the start/end/elapsed that make the
numbers measurable at all):

- **`update`: ~45–55 min** (was budgeted 3–5 h).
- **The 9-step verification chain** (`launch:one -> operate:one -> stop:one
  -> launch:three -> operate:three -> stop:three -> move -> update -> verify`,
  including `update`): **83 min (`1h 23m 18s`) measured.**
- **Full `merge-batch`: ~2.5–3.5 h** (was ~8–11 h).

Why it got faster without a suite changing: the member operator and the
load-balancer controller (LBC) already keep the `eqo-member` nodes warm
on the data planes — alongside the #43 (throughput/density) and #36 (NLB
pool) work — so members land on nodes that are already up instead of
paying a Karpenter node launch (the ~3 min `NODE_LAUNCH_S` the older
budgets multiplied in per member and per act). Per-suite budgets in the sections below are
upper bounds from the cold-node era unless they say otherwise; a cold
fleet (right after `clusters.sh`/`fleet.sh up`) still pays the launches
on its first suites.

## The suites

### launch `<one|three> [cluster|clusterZone]`

- **Proves:** a clean-slate create converges end to end: the
  failure-domain policy is satisfied as the cluster actually runs
  (`PlacementVerified=True` for the current generation, distinct planes
  — and distinct zones under `clusterZone`), every member pod runs on
  an ordinary worker behind a Local Service publishing its status
  NodePorts, advertises its pod's node IP, keeps the peer SAN check on,
  runs the ECR operand by digest on the fleet's gp3 claim, and the
  endpoint tier holds (`status.endpoint` is the pool slot AWS holds
  tagged with the quorum, port in the operator's range; the target
  group equals the member pod IPs on :2379).
- **Preconditions:** fleet launched; every Dataplane Ready. Producer of
  the quorums `operate`/`failover`/`stop` consume. Self-contained
  (clears every harness quorum first).
- **Args:** `one` (eqo-one, 1 member) or `three` (eqo-three, 3
  members) — REQUIRED; the optional second argument (or
  `FAILURE_DOMAIN`) picks the policy, default `cluster`.
- **Duration budget:** ~15–25 min per profile (a 15-min QuorumHealthy
  budget that includes one node launch per member in parallel, plus a
  10-min endpoint budget; a brand-new pool NLB adds 2–5 min).
- **Tally:** ~40 (one) / ~70 (three) asserts.
- **Judgment boundary:** the placement invariants are asserted AFTER
  convergence, never polled mid-flight; the NodePort rows compare the
  Service against the operator's own status (never a fixed port); a
  member created before the storage rollout keeps hostPath and fails
  the PVC rows by design.

### operate `<one|three>`

- **Proves:** a consumer on the spare plane (dp4, hosting no member)
  uses the quorum across the TGW the way a hosted kube-apiserver
  would: mTLS with the quorum's client Secret, put/get through the
  published `status.endpoint`, per-member linearizable reads, txn CAS,
  delete, and the negative TLS rows (no certificate, plain HTTP
  rejected).
- **Preconditions:** the matching `launch` profile's quorum healthy.
- **Args:** `one` or `three` — REQUIRED (must match the launched
  profile).
- **Duration budget:** ~8–12 min (the client pod may launch a node on
  the spare plane).
- **Tally:** ~14 (one) / ~18 (three) asserts.
- **Judgment boundary:** the VIP rows prove the ENDPOINT tier, the
  per-member read rows prove replication; a linearizable read failing
  on ONE member only is a replication or endpoint lag (retry once), all
  of them failing is the write path.

### stop `<one|three>`

- **Proves:** the delete path: pods, Member objects, per-plane
  namespaces, mgmt Secrets/Certificates/Issuers and the member data
  dirs all go with the EtcdCluster; no data claim or PV of the quorum
  survives.
- **Preconditions:** the matching profile's quorum (or nothing — it
  checks for leftovers only).
- **Args:** `one` or `three` — REQUIRED.
- **Duration budget:** ~5–10 min (the finalizer's cleanup can take
  minutes).
- **Tally:** ~15 (one) / ~25 (three) asserts.
- **Judgment boundary:** on a PVC-backed plane (the AWS default) the
  member's data is its claim, deleted with the Member — a hostPath data
  directory for the quorum on such a plane is hostPath leakage and a
  FAIL. On a hostPath plane no deletion cleaner runs (retired by
  ADR-0050, #4): the directory legitimately survives the stop, the
  suite clears it with the `wipe_data_dir` backstop and asserts the
  backstop left it absent.

### failover

- **Proves:** what a consumer sees through the NLB when a FOLLOWER's
  etcd is SIGKILLed in a loop for 40 s: the exposure window (how long a
  NEW connection can still land on the dead member) is RECORDED, not
  gated; the longest run of consecutive failed attempts a retrying
  client sees is asserted < 5000 ms (#17's bound).
- **Preconditions:** `launch three` (the suite is hard-wired to the
  three profile's quorum).
- **Args:** none.
- **Duration budget:** ~20–30 min (15 s baseline + 40 s hold + 60 s
  tail of fresh-connection PUTs, a prober node launch, and the recovery
  waits).
- **Tally:** ~15 asserts.
- **Judgment boundary:** failures during the hold are NOT required — a
  fresh connection to a dead member may never surface as one; the
  baseline rows (zero failures before the kill, all three members
  served) and the recovery rows (no failures from release+30 s, the
  victim a voter again) are the gates. The victim is chosen as a
  follower so no election mixes into the window.

### move

- **Proves:** the ADR-0027/0039 evacuation: deleting dp1's Dataplane
  moves its member onto the spare plane join-first (a continuous writer
  across both acts: no failed writes, no lost writes), the vacated
  Dataplane object is released, and the plane is restored Ready in the
  fleet's AWS shape. Act B (evacuating back) is SKIPPED with a report
  when the spare hosts another quorum's members — a Dataplane deletion
  would evacuate them too, and placement is control-owned.
- **Preconditions:** every Dataplane Ready; self-contained (builds its
  own `eqo-move` quorum).
- **Args:** none (`FAILURE_DOMAIN` env picks the policy).
- **Duration budget:** ~45–75 min.
- **Tally:** ~35 asserts.
- **Judgment boundary:** `status.endpoint` must be UNCHANGED across
  both acts (the allocator is sticky) — a moved endpoint is a finding
  even with a healthy quorum; the writer's zero-failure budget is
  asserted per act, and the etcd member list (not the status) is the
  authority for which node IPs are voters.

### multi

- **Proves:** K independent quorums (default 3) through the ONE shared
  NLB pool: distinct (NLB, port) slots, no NodePort collisions on any
  plane, lifecycle isolation (q1's pod killed and healed while the
  others serve, zero failed writes and zero data gaps on them), the
  shared evacuation (one Dataplane deletion moves EVERY quorum's member
  on the plane), and failover on one quorum not disturbing another's
  writer through the shared NLB.
- **Preconditions:** every Dataplane Ready; self-contained.
- **Args:** none (`QUORUM_COUNT` env, default 3).
- **Duration budget:** ~75–120 min (K sequential quorum creates, each
  with a node-launch budget; a brand-new pool NLB adds 2–5 min).
- **Tally:** ~60 asserts at K=3.
- **Judgment boundary:** failed writes are budgeted at 3 per
  member-restart window for acts that replace a member (the
  dead-target window is recorded, not gated — ADR-0029), zero for acts
  that do not touch the quorum's members; NodePort-distinctness is
  scoped to THIS suite's quorums (a shared fleet's foreign Members
  never enter the assertion).

### readvertise

- **Proves:** a PVC-backed member whose NODE is destroyed (its
  NodeClaim deleted — Karpenter drains and terminates) re-advertises on
  the replacement node's new IP in the SAME zone without being
  replaced: same Member uid, same etcd member ID, same volume, the peer
  URL MemberUpdated through the quorum, the certificate re-issued with
  the new IP, and zero data loss under a continuous writer (write
  failures across the outage are recorded and bounded, not zero).
- **Preconditions:** every Dataplane Ready and the victim plane carries
  the gp3 claim template; self-contained (builds `eqo-readv`).
- **Args:** none (`FAILURE_DOMAIN` env, default `clusterZone` — the
  act's zone assertions need it).
- **Duration budget:** ~45–60 min (the rejoin budget is six node
  launches).
- **Tally:** ~30 asserts.
- **Judgment boundary:** the SAME-zone row, the same-volume row and the
  same-member-ID row are the act — any of them failing with a healthy
  quorum means the member was replaced instead of re-advertised; the
  writer's integrity gate is `keys >= acknowledged writes`, never
  `keys == writes`.

### samename

- **Proves:** #54 (ADR-0049): two EtcdClusters with the SAME name in
  two DIFFERENT management namespaces coexist on the one shared fleet.
  The fleet identity — (management cluster, management namespace, name)
  — keys the plane namespace, the target group and the listener tag, so
  the second quorum can no longer take the first one's target group and
  listener over. Asserted: both quorums healthy with distinct
  endpoints, distinct fleet identities and per-identity plane
  namespaces, distinct target groups and listener slots, and deleting
  one leaves the other's members, target group, listener and health
  untouched (the takeover that motivated #54, witnessed absent).
- **Preconditions:** every Dataplane Ready, the pool not full; builds
  and removes its own quorums and the second management namespace.
- **Args:** none (`FAILURE_DOMAIN` env, default `cluster`).
- **Duration budget:** ~10–20 min (two one-member creates, a 5-node-launch
  QuorumHealthy budget each, and two removals; estimate until a measured
  chain records its `elapsed=`).
- **Tally:** ~18 asserts.
- **Judgment boundary:** the distinct-target-group and distinct-slot
  rows are the act — a shared target group or listener means the name,
  not the identity, keys an AWS object again (a product regression, not
  a flake); the survivor-untouched rows after the first deletion are the
  takeover witness, never relaxed to "eventually healthy". The suite
  runs inside `merge-batch` right after `readvertise` and is a
  valid explicit-list word (`samename`). Note the label overlap: this suite's header calls
  itself "the W2 witness for #54", while ADR-0050's W1/W2 (#56/#4) are
  the two kind witnesses described under *Witness re-run scoping*.

### pool (bracketed: operators@`ENDPOINT_PORT_RANGE=2379-2381` → pool → operators restored)

- **Proves:** the NLB pool mechanics (#36, ADR-0043) on a three-port
  range: seven one-member quorums pack 3/3/1 across
  `<fleet>-vip-0/1/2`, freed slots are reused at exactly the freed
  ports with no rebalancing, and an NLB is deleted with its last
  listener.
- **Preconditions:** the control operator redeployed with the narrowed
  three-port range (the bracket's first step; the chain's EXIT trap
  restores the default range if the bracket is interrupted), every
  Dataplane Ready, the pool empty.
- **Args:** none.
- **Duration budget:** the bracket is ~45–75 min (two operator
  redeploys at ~5 min; nine one-member quorum creates with a 20-min
  endpoint budget each — a new NLB provisions for 2–5 min).
- **Tally:** ~40 asserts.
- **Judgment boundary:** the 3/3/1 arithmetic is the SUITE's own
  precondition (a three-port range); a quorum reporting
  `TargetsUnhealthy/NoTargets` while its NLB is minutes old is expected
  and budgeted, not a finding; every slot row is read from AWS's own
  tags (the allocator's store), never from status alone.

### update

- **Proves:** the version ladder (#42/#44, ADR-0040/0042; #71) under
  one continuous writer, walking ONE chain of RESOLVED act pairs
  (`scripts/operand-pin.sh pairs`: the update graphs' nodes + edges pick
  compatible endpoints, etcd is measured on every release): the
  synthetic respin acts A1/A2 (same digest, new reference), the REPLACE
  pair A3 (a cross-channel step whose measured etcd crosses a minor —
  join-first, `-a/-b` suffix flip, placement UNCHANGED, promotions
  before removals), the PATCH pair A4 (a real in-channel z-edge with a
  measured patch delta, in place: member IDs unchanged, successor
  Member uids on the SAME claims — the retention contract) and the
  DELIVERED-ONLY pair A5 (same measured etcd, another release), each
  asserting its classification outcome from the measured delta; plus
  the S1 gap path (Dataplane deletion → re-selection), the admission
  matrix, the L2 floor refusal, the #48 T0/T1 operator-roll and drift
  witnesses, and the R1/R3 conservative-wins witnesses.
- **Preconditions:** `registry.sh all` (rungs, respins, operators) and
  `deploy.sh all`, every Dataplane Ready; the suite resolves its act
  pairs at run start on the host (live graph + pull secret + qemu) and
  fails closed when a required act has no pair or a resolved rung is
  not served by ECR (`operand-pin.sh pairs --publish ecr`, a
  supervisor-owned AWS-phase act; `registry.sh mirror` covers the
  committed cache's rungs). `OPERAND_PIN_OFFLINE=1` runs on the
  labelled committed cache (`ACT PAIRS: source=CACHE` at the start and
  the end of the output — a cache run never passes for a fresh
  resolution); `OPERAND_PAIRS_REUSE=1` reuses a still-fresh
  `state/operand-pairs.env`. Self-contained.
- **Args:** none.
- **Duration budget:** ~45–55 min measured (2026-12-02 baseline; the old
  3–5 h figure assumed a cold node launch per act member — see the
  measured baseline under the mode table). Keep the per-act waits at
  their cold-fleet budgets so a rebuilt fleet still passes.
- **Tally:** ~150 asserts plus the L0 notes.
- **Judgment boundary (#52):** **L0 is a kind-only witness** — on AWS
  it is recorded opportunistically as NOTE lines and gates nothing (the
  kind act, `make e2e-update`, is the gating evidence); everything else
  in the suite gates. The writer budget is 3 hard failures per
  member-restart window, asserted per act. The replace-vs-in-place
  verdict is read from member IDs and the reasons poller, never from
  images. What still gates on the L0 act: suite integrity only (the
  member returns running, the quorum healthy, the write path recovers).
- **Teardown:** the suite deletes its own quorums and ends with the
  shared zero-state assert.

### mixed-arch

- **Proves:** the #71 witness that ONE quorum runs on BOTH
  architectures from ONE composed index: three members, at least one on
  an amd64 node and one on an arm64 (Graviton) node, every member pod
  pinning the SAME index digest (`ECR_ETCD_IMAGE_V2`), the quorum
  healthy, each member's resolved image the index or its own
  architecture's child (never the other's), every member reporting the
  SAME measured etcd line, and a write on one member read back through
  another across the architecture boundary.
- **Preconditions:** the operand rung mirrored as the composed index (ECR
  serves it whole, both arches read back — checked first), every
  Dataplane Ready, and member capacity of BOTH architectures on the data
  planes (a Graviton NodePool, #63). The suite creates no node pool.
- **Args:** none. Opt-in inside `merge-batch` with `MIXED_ARCH=1`; name it
  explicitly otherwise.
- **Duration budget:** ~15–25 min (one quorum launch, possibly a node
  launch per member).
- **Judgment boundary:** the placement is the control operator's
  (load-aware, no nodeSelector on member pods), so the mix is a property
  of the fleet's NodePool shape: a run whose members all land on one
  architecture FAILS (and names each member's plane, node and
  architecture) — fix the NodePools, never relax the assertion. A fleet
  offering only one architecture fails the precondition before any
  quorum is created.
- **Teardown:** the suite deletes its own quorum and ends with the shared
  zero-state assert.

### verify

- **Proves:** the fleet's paths and policies as PASS/FAIL rows (the
  same checks `mco-verify-fleet` walks step by step): cluster SGs,
  mgmt → every data-plane API both ways, the live member rows, the
  aws-nlb endpoint tier, NAT egress, the STS identity chain, the #38
  IAM smoke, member pods IAM-free, zones/pools/placement, and the
  zero-residue rows when no quorum stands.
- **Preconditions:** fleet launched; runnable at every layer boundary
  (member rows skip with no quorum).
- **Args:** none.
- **Duration budget:** ~10–15 min (probe pods; an empty plane launches
  a node).
- **Tally:** ~99 rows on a launched fleet with quorums live.
- **Judgment boundary:** every row retries 3× (a fresh allowlist or
  endpoint change flaps briefly and shows `(try N)`); a FAIL naming an
  empty host/port or a shifted column is a parsing defect in the check,
  not a network failure — compare against a sibling row that reads the
  same data correctly.

### assert-fleet-zero (merge-batch step, not a standalone suite)

The shared zero state (#39): no harness EtcdCluster, no canary pod, no
PVC/PV per plane, no available EBS orphan, no pool NLB. Fleet-wide, not
label-scoped — a foreign quorum hosting members fails it by design.
The chain's EXIT trap runs the same assert however the chain ends.

## The fix-forward classification (read before fixing anything)

- **product defect** — the system under test misbehaved. Fix the
  operator code (member before control when both moved), rebuild and
  redeploy the image, re-run the suite that found it. A fix is only
  proven by the rerun, and the chain validates the image built when it
  started — rebuild first, never merge on the earlier chain's green.
- **harness-shape defect** — a suite (or this skill) still asserts the
  old model. Stop the chain before editing; fix the suite and say in
  the commit body what it used to assert and what the design asserts
  now. The kind and AWS twins of a suite drift the same way — grep both
  for the defective assertion and fix both.
- **flake** — a transient AWS/API error, an allowlist flap, an LBC
  registration lagging EndpointSlice churn. Re-run the chain (or the
  explicit suite list from the failed suite); do not "fix" code for it.
- **environment blip** — credentials, egress IP off the clusters'
  publicAccessCidrs (every context timing out at once — compare
  `curl -s https://checkip.amazonaws.com` with the allowlist and let
  the owner update `EKS_ADMIN_CIDRS` with old and new together), VPN.
  Resume from the failed step after the owner re-auths.

**Never edit a suite while an instance of it is running** — bash reads
scripts incrementally, so an in-place edit corrupts the live execution.
Stop the chain (or let the failing suite exit) first. And **never
weaken an assertion to get green**: an availability budget is stated
per window and attributed per act; a witness must fail on one bad
sample; a FAIL that becomes PASS after only harness edits is reported
as a harness fix.

## Suite selection (#49): three tiers

Verification is owed in three tiers, each with a cadence and one
command. "Item" is a work-item branch; "merge batch" is the gate before
merge.

| Tier | Cadence | Command | What it runs |
|---|---|---|---|
| **1** | every commit / branch | `make gates` | both submodules' `test lint api-lint` (unconditionally — the sibling operator consumes naming schemes as admission invariants, so "the other repo did not change" is tested, never assumed; #61), then the superproject's `lint meta-test image-gate` |
| **2** | per work-item branch | `scripts/select-suites.sh` (`make verify-plan`), then the `make` targets it prints | the kind suites the diff's change classes owe, producers included, in producer order |
| **3** | once per merge batch | `scripts/sop-control/aws-verify-chain.sh --mode merge-batch`, plus the full kind `make e2e e2e-multi e2e-pvc` | `gates` → `registry` → `deploy` → `verify-fleet` → `e2e`, the chain result certified from its own `chain-*.exit` |

`scripts/select-suites.sh [--base <ref>] [--stdin] [--format
markdown|env|targets]` reads the files changed in all three repositories
(against `origin/main` by default; `--stdin` takes repo-qualified paths
for deterministic tests) and prints what is owed; its table test is
`harness/select-suites-test.sh`, part of `make lint`. Selection is a
floor: any path no rule recognizes owes the full kind hostPath + PVC set
(`e2e-create e2e-admission e2e-scale e2e-readvertise e2e-consumer
e2e-replace e2e-update e2e-destroy e2e-pvc`).

Tier 2 kind suites run in producer order — `e2e-create` →
`e2e-admission` → `e2e-scale` → `e2e-readvertise` → `e2e-consumer` →
`e2e-replace` → `e2e-update` → `e2e-destroy` — with the self-contained
`e2e-multi`, `e2e-pvc` and `perf-smoke` after them. `make warm-ladder`
pre-pulls the update ladder's rungs onto the kind nodes first so
`e2e-update` never meets a cold registry pull (`CanaryTimedOut`); run
`make update-pairs` on the host before it (the update suite's replace /
patch / delivered-only pairs are resolved from the update graphs there
and the suite fails closed without them).

### The change-class table

| Change class | Tier 2 kind suites | Witnesses | AWS (Tier 3) |
|---|---|---|---|
| docs / contributor agent infra (`AGENTS.md`, `docs/**`, `.agents/**`, `.claude/**`, `.github/**` …) | none — covered by Tier-1 lint, skills-gate, portability-gate | — | unchanged |
| `skills/mco-*`, `scripts/sop-control/*` | none — Tier-1 skills-gate + guard-test validate them | — | the live SOP witness runs when cloud scripts/SOPs change |
| `harness/e2e/<suite>.sh` | that suite and its kind producers (`admission.sh` → create + admission; `readvertise.sh` → create + scale + readvertise; `replace.sh` → create + scale + replace; `destroy.sh` → create + destroy; `update.sh`, `multi.sh`, `pvc.sh` are self-contained) | per suite | merge-batch |
| API types or admission webhook (`member:`/`control:` `api/**`, `internal/webhook/**`) | `e2e-create e2e-admission e2e-update e2e-destroy` | — | merge-batch |
| placement / failure-domain / zone / dataplane selection | `e2e-create e2e-scale e2e-replace e2e-destroy e2e-multi` | perf (density headroom) | merge-batch |
| update / version classifier / drift / in-place intent | `e2e-update`, `e2e-pvc` | L0, W1 | merge-batch (the T0/T1/R1/R3 witnesses live in `update`) |
| storage / PVC / data hygiene / member pod template (`member:internal/**`, `member:pkg/**`, `control:internal/controller/*project*`, `*pvc*`, `*claim*`) | `e2e-create e2e-scale e2e-readvertise e2e-replace e2e-update e2e-destroy e2e-pvc` | W1, W2, readvertise-1voter | `readvertise` (PVC-backed node loss), merge-batch |
| endpoint / VIP / NLB / IAM / AWS or OpenShift scripts (`control:internal/endpoint/**`, `control:config/aws/iam/**`, `aws/**`, `scripts/aws/**`, `scripts/openshift/**`, `harness/aws/**`) | `e2e-create e2e-consumer e2e-destroy e2e-multi`; the selector flags `aws-touching=true` | failover (endpoint tier) | **owes live AWS/ROSA verification:** `verify`, `launch:one operate:one stop:one`, `pool`, then merge-batch |
| CRD shape (a spec field added/removed) | kind reset (`clusters-down/up`, `make images deploy`) then the full set — a rebuilt fleet has no stale CRD | — | `deploy.sh fleet-reset --confirm-fleet-reset`, then merge-batch |
| anything unclassified (Go, Dockerfile, Makefile, `kind/`, `kustomize/`) | the full kind hostPath + PVC set | L0, W1, W2 | merge-batch |

Tier 3 is once per merge batch (the #39 acceptance is two merge-batch
chains back to back on a fleet that is already green, run through
`aws-verify-chain.sh` so the second run's certification is read from the
runner's own exit file). Read every row as a floor, not a menu: a
targeted tier is a dependency graph — several suites precondition the
quorum an earlier suite leaves standing, and the chain's creator suites
clear the slate, so an explicit chain runs them in the merge-batch order.

## Witness re-run scoping (#49)

A one-time witness's last recorded evidence holds until the machinery
it witnessed changes; re-run it when that machinery moves, and record
the re-run's evidence with the change that triggered it. The selector
prints the witnesses a diff triggers.

- **L0 (the empty-version window)** — kind-only witness (#52): the kind
  `e2e-update` act gates it; the AWS suite records NOTE lines
  opportunistically and gates nothing. Re-run the kind act when the
  member operator's stamp/version path changes; the AWS notes refresh
  with every merge-batch at no cost.
- **W1 — single-voter PVC in-place crash** (#56, ADR-0050; kind
  `e2e-pvc`) — re-run when the in-place intent, the claim retention or
  the version classifier changes.
- **W2 — founder data hygiene, no cleaner pods** (#4, ADR-0050; kind
  `e2e-create`) — re-run when member projection, the pod template or the
  data-dir/hostPath handling changes (the W2 quorum is built and removed
  inside `create.sh`).
- **#54 cross-management-cluster same-name resolution** — proven by
  construction plus a unit test, not by a second management cluster: the
  fleet identity is `(clusterID, namespace, name)` (ADR-0049), the
  cross-*namespace* case is exercised live by the AWS `samename` suite
  every merge-batch, and the unit test on the identity tuple covers the
  cross-`clusterID` case. Re-run the suite and re-run that test when the identity derivation, the
  plane-namespace naming or the target-group/listener tagging changes.
- **Readvertise single-voter offline re-adoption** (kind) — re-run when
  the re-advertise/`MemberUpdate` path or the single-voter move
  conditions change; the AWS `readvertise` suite (three members) covers
  the multi-voter path every merge-batch.
- **Failover streak** (AWS `failover`) — the asserted bound is the
  retrying client's longest failure streak (< 5000 ms); the exposure
  window is recorded. Re-run when the NLB health-check/deregistration
  configuration or the aws-nlb provider changes (ADR-0029's floor);
  otherwise the merge-batch's own run is the standing evidence.
- **Density / placement headroom** (the perf suite, `aws/perf`) —
  re-run when the placement engine, the member anti-affinity, the
  NodePool caps or the perf suite itself changes; the last recorded
  density table holds while those are untouched.
- **R1/R3 conservative-wins** (inside `update`) — re-run when the
  measured-line classifier or the replacement engine changes; they run
  as part of every merge-batch's `update` step regardless.

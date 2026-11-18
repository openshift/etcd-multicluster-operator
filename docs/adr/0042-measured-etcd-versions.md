# ADR-0042: Measured etcd versions — canary preflight and pod-start stamps

- **Status:** Accepted — kind merge-batch 637 PASS / 0 FAIL and the AWS cue point 261 PASS / 0 FAIL on #44's gates (2026-11-17)
- **Date:** 2026-11-15
- **Work items:** #44 (this item); #48 closes with it, no residual
- **Supersedes:** [ADR-0040](0040-version-handling-consolidated.md)'s
  two-declared-dimension model — V1 (two declared dimensions), V2's
  `status.appliedEtcdVersion` and the `EtcdVersionMismatch` condition,
  V3's etcd-line admission rules, V4's two-dimension classification and
  the etcd-only corrective roll, and V10 (the operator does not verify a
  declared version against an image). There is one **measured** etcd
  dimension; the delivered dimension is admission-ordering only and
  never triggers replacement. This ADR is the single home of the version
  model from here; ADR-0040 remains the record of the mechanics that
  carry forward unchanged (see the end of the Decision).
- **Amends:**
  [ADR-0017](0017-mvp-membership-update-model.md) (restart-on-drift is
  replaced — init-container churn is excluded from `podTemplateHash` and
  restarts nothing; process-shaping drift is reported and resolved by
  control's coordinated drift roll, M9),
  [ADR-0018](0018-reject-etcd-version-downgrades-at-admission.md) and
  [ADR-0025](0025-origin-etcd-operand-and-explicit-etcdversion.md) (the
  etcd line is measured, not declared; forward-only is enforced by the
  roll-gate floor, not at admission),
  [ADR-0037](0037-dataplane-admission-webhook.md) (the member pod gains
  an init container; the Member spec and the webhook's rule families are
  unchanged),
  [ADR-0035](0035-sts-assume-role-dataplane-access.md) (the stated
  purpose of the plane `pods` grant: etcd-version canary pods and
  coordinated drift-roll pod deletions — control's ClusterRole on the
  planes already carries `pods get/list/watch/create/delete` on both
  fleets; no new RBAC)
- **Related:** [ADR-0034](0034-declarative-lifecycle-no-operation-objects.md)
  (why verification is a controller-internal canary, not an operation
  object),
  [ADR-0039](0039-control-owned-placement.md) (the placement whose
  `current` planes the canary runs on)

## Context

ADR-0040 left the operator holding a **declaration** of the etcd line
(`spec.etcdVersion`) and, by its own V10, no way to check it: a plane
cannot inspect a digest-pinned image, so the tag → digest → version pin
map stayed a harness concern and a declaration could lie. The model
needed fail-closed special cases exactly where the declaration was
absent or silent — the D10 branch that replaced any move on an
undeclared line, the admission floor that skipped members reporting
nothing, the mismatch condition that decided nothing. And there was a
hole the declaration could not close: a respin to an older binary was
**admitted and rolled in place**, because the one fact that would refuse
it — what the binary actually is — was nobody's job to know.

#48's complaint is the same shape one level down. `podTemplateHash`
covers the whole rendered pod spec including init containers, so any
orchestration-level init change — the #42 join-wipe class — restarts
every member when the member operator rolls out; and ADR-0017's
restart-on-drift contract answers a hand-tampered pod with an immediate,
uncoordinated restart.

The move this ADR makes is to stop declaring and start **measuring**.
The etcd version is a property of the binary, and the binary reports it
itself: `etcd --version`, executed from the exact image reference,
prints one parseable line. One fact, one source. Once the version is
measured, the declaration has nothing to add, the fail-closed special
cases lose their inputs, and the floor has data before any restart
begins.

## Decision

### M1 — Versions are measured by executing the image

`etcd --version` runs from the exact image reference; the single
`etcd Version: X.Y.Z` line in its output is parsed by one parser. The
command and the parser live once, in the member operator's
`pkg/etcdbinary`, imported by both operators — the same single-source
pattern as `AnnotationReplacedFrom`. Anything else — empty output,
garbage, a pre-release string, a `v` prefix — fails closed.

### M2 — The pod-start stamp is the observed version

Every member pod gains a first init container, `etcd-version`, that
runs the measurement command and writes its output to its termination
message. The member operator parses it into
`Member.status.etcdVersion`, with the same lifecycle as
`status.podIP`: empty when there is no pod or the init container has
not finished, never carried forward from an old value. It is the source
of `status.memberStatuses[*].serverVersion` — a member's version is
known as soon as its pod has started, whether or not the client
endpoint answers, which closes the empty-report window ADR-0040's
admission floor skipped over. If the init container fails, it
crash-loops and the member never starts: fail-closed. The Member spec
is unchanged (ADR-0037); the member webhook's rules are unchanged.

### M3 — A canary preflight measures `spec.image` on every plane

Control runs a short-lived canary pod on each plane in
`status.placement.current`, in the quorum's namespace on that plane,
under its existing plane identity (ADR-0035), executing `spec.image` —
the exact digest — on the plane that will run it. Every plane's canary
must succeed and agree. The result is recorded in
`status.measuredImage{image, etcdVersion}` and the condition
`ImageVerified`. The measurement cache is keyed by **digest**, not just
by `spec.image`: a member whose pod predates the stamp has no stamp,
but its image is known (`Member.status.image`), and measurement is a
pure function of the digest — so the observed floor is fully populated
from the moment the new operator deploys, through migration windows,
mid-roll predecessors and drift rolls. The stamp stays primary
(in-situ proof the binary executes and reports); a stamp that disagrees
with the measured digest fails closed — refuse the roll, report, emit
an event.

### M4 — No restart or replacement without `ImageVerified=True`

The roll gate runs in the controller before the mechanic is chosen, on
every in-flight pass, and is a cache hit once the image has been
measured. `True` requires that the measured version parses and is not
below the **observed floor**: the highest
`memberStatuses[*].serverVersion` across settled members — the stamp
where there is one, else the digest-keyed measurement of that member's
own image. The comparison is strict, so a patch-level regression counts
(M5 removes the admission rules; the floor is the enforcement point
now, and it has measurement data where the old rule skipped empty
reports). An unknown floor refuses — a safety net, unreachable once
members are placed. Failure is closed and retried under
controller-runtime backoff: the V7 model, nothing holds the roll. A
failure while a replacement is in flight holds the record; it does not
abort it. `ImageVerified` reports `Unknown/Measuring` while canaries
run, and `False` with reason `BelowObservedVersion`, `CanaryFailed`,
`CanaryTimedOut`, `ImagePullFailed`, `Unschedulable` or
`OutputUnparseable`. The canary deadline reuses `updateGateTimeout`
(180 s); there is no new setting, so the kind and AWS deploys do not
diverge.

### M5 — The declared etcd dimension is retired

`spec.etcdVersion`, `status.appliedEtcdVersion`, the `etcd-version`
annotation, the V4 etcd-only corrective roll, and all three etcd-line
admission rules (set→set forward-only, the observed floor, the
set-from-empty shape rule) are deleted. The measurement is the etcd
line: there is no declaration to lie about, no declaration to clear,
and the canary's measurement is always available before a roll starts.
What remains at admission: delivered forward-only, the
delivered-image move rule, pre-release shape, and the digest-pin rule
(M8). Migration is a pre-GA fleet reset, not a backfill — nothing is
deployed for real, and there is no digest→version table to reconstruct.

### M6 — Classification keys on the measured etcd line

One rule, two known inputs: the from-side is the observed trailing
edge (stamps plus digest fallback), the to-side is the canary's
measurement — both known before the roll starts, so the D3 fail-open
window and the undeclared-respin hole close by construction.
**Replacement iff the etcd version crosses a major or minor; etcd
patch moves and delivered-only moves are in place.** The delivered
dimension never triggers replacement: a delivered-only spec edit with
an unchanged image converges `status.appliedVersion` without
restarting any member. The D10 undeclared-line branch and both
delivered-dimension classification triggers are deleted; the
trailing-edge rule and the successor-in-flight hold carry forward
unchanged. The delivered-minor entropy-clearing cadence is retired
with them.

### M7 — `EtcdVersionMismatch` is retired

There is no declared line to disagree with. `ImageVerified` reports
the same fact earlier — before any restart, not after — and its
polarity is not inverted.

### M8 — `spec.image` must be pinned by digest

Enforced at admission by a CEL rule on the CRD. Measurement is keyed
by digest; a moving tag is a moving fact (quay's `5.0` tag was
repointed on 2026-11-09 — the operational incident behind the rule).

### M9 — Template drift is resolved coordinately, never by an uncoordinated restart

Closes #48 completely, in two parts matching the two drift classes.

**Init-only churn restarts nothing.** `podTemplateHash` is computed
over the pod spec **excluding `initContainers`**. The stamp's init
container lands without restarting any running member, and so does any
future orchestration-level init change (the #42 join-wipe class,
#48's original complaint).

**Process-shaping drift is reported and rolled coordinately.** For
drift that shapes the running process (etcd container, volumes,
flags), the member operator no longer restarts in place: it sets the
`Member.status` condition `PodTemplateStale=True` — reason naming the
drifted area — plus an event, and keeps the pod serving; the condition
clears when the rendered spec matches the live pod again. Control's
drift roll resolves it: collect the quorum's `PodTemplateStale`
members, gate on quorum healthy and no version roll in flight (a roll
restarts or replaces members anyway, which resolves drift — coalesce,
never double-restart), then restart **one member per pass** by deleting
its pod through the plane client — the member operator's existing
pod-recreation reconcile lands the new template — **leader last**,
health-gated, each member waited for before the next. The restart is
the same Member (raft ID, claim, Service, NodePorts unchanged);
lighter than a learner-join replacement, which a template refresh does
not need. Quorums roll in parallel, members within one strictly in
series; an unhealthy quorum is not restarted (a restart can only
worsen it) — drift is reported and waits.

Accepted tradeoffs, recorded as behavior, not residuals: a drifted or
hand-tampered pod serves until control's coordinated pass — the
condition and event surface it at once, and the response is bounded by
control's pass cadence; if control is down, drift is reported but
unaddressed until it returns; a member still stale after its restart
backs off per member rather than looping. The ADR-0017 contract's
safety goal — rendered equals live — is preserved with bounded delay.

### Carried forward from ADR-0040 unchanged

V5 (progress derived from the `Member` objects; a mid-update operator
restart resumes from them), V6 (patch = in-place restart on retained
data, the retention latch, the replaced-from contract), V7 (a failed
gate stops the pass and retries under backoff — M4 reuses the model),
V8 (major/minor = join-first replacement, one member per pass, leader
last, single-voter cross-plane placement), V9 (leadership), V11 (the
live patch act's respin reference), the trailing-edge rule and the
successor-in-flight hold. This ADR changes what those mechanics are
**keyed on** — one measured dimension instead of two declared ones —
not the mechanics themselves.

### Rejected options

- **A synchronous canary inside the webhook.** The webhook is
  synchronous, stateless and has no plane credentials; a canary needs
  scheduling and an image pull. Refusing at admission would need a
  pre-verification object — rejected below.
- **A verification CR (an operation object).** Rejected on
  ADR-0034's rule: the lifecycle stays declarative; the canary is
  controller-internal and rebuildable at any time.
- **A canary on the management cluster.** It would need new RBAC and
  would prove nothing about the plane that must pull and execute the
  image.
- **Reading pod logs.** It would need a `pods/log` grant; the
  termination message carries the result with the grants control
  already holds.
- **A wrapper in the gate script.** The harness has no way to report
  a result back into `status`; verification is the operator's job.
- **Relying on the probe alone.** The endpoint probe answers only
  once etcd serves, leaves the `!allReady` window empty, and cannot
  run before a roll starts.
- **Keeping the declared line alongside the measurement.** One fact,
  one source: a declaration that can disagree with the measurement
  re-creates the special cases this ADR deletes.

## Consequences

+ Regressions that come in through the image — a respin to an older
  binary, a delivered raise onto an older binary — are refused before
  any restart, with the reason on `ImageVerified`.
+ The D3 window, the D10 undeclared branch and the declared-line
  machinery (field, annotation, corrective roll, three admission
  rules, mismatch condition) all close.
+ The classifier becomes one rule with two known inputs, both
  available before the roll starts.
+ Operator rollouts with init-only changes restart nothing, and
  process-shaping drift rolls coordinately — #48 closes completely,
  with no residual.
− The canary adds latency to every roll (bounded by the 180 s gate
  budget; a cache hit once a digest is measured).
− The replacement path is exercised only by real etcd line crossings;
  the delivered-minor entropy-clearing cadence is retired with the
  delivered dimension's classification role.
− FIPS parity holds by construction — the canary uses the same image
  on the same plane, preferring nodes already running this quorum's
  members — not by test; neither fleet can prove it.
− A drifted or tampered pod serves until control's coordinated pass,
  and if control is down, drift is reported but unaddressed (M9's
  accepted tradeoff).

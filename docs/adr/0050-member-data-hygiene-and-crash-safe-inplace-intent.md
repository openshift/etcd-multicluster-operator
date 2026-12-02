# ADR-0050: Member data hygiene and crash-safe in-place replacement — one member-scoped wipe, no cleaner pods, durable in-place intent

- **Status:** Accepted (2026-12-02)
- **Date:** 2026-12-02
- **Work items:** #4 (member data hygiene, OpenShift SCC/PSA posture), #56
  (operator restart between an in-place delete and its successor's create)
- **Supersedes in part:** [ADR-0016](0016-mvp-operand-shape.md) — Update
  2026-11-09 (#7)'s deletion-time root hostPath cleaner pod;
  [ADR-0044](0044-in-place-step-machine-and-concurrent-reconciles.md) — D3's
  single-pass atomicity as a load-bearing requirement, and the #56 limitation
  in its Consequences
- **Amends:** [ADR-0035](0035-sts-assume-role-dataplane-access.md) D3 (the
  data-plane rule inventory named "cleaner pods" the control operator never
  creates); the join-time wipe of ADR-0019 / ADR-0025 / ADR-0036 D12 /
  ADR-0040, which now runs for founders as well as joiners

## Context

**#4's premise predates three changes.** It describes a control-scheduled root
busybox join-cleaner pod on every data plane that needs a privileged SCC on
OpenShift and broad control write access. That pod is gone: #16
([ADR-0025](0025-origin-etcd-operand-and-explicit-etcdversion.md)) moved the
join wipe into the member pod's own `wipe-stale-data` init container (operand
image, no `securityContext`); the control operator creates no cleaner pod —
its data-plane `pods` permission covers only the #44 etcd-version canaries and
the #48 coordinated drift-roll deletions
(`member-operator/config/rbac/control_role.yaml`); and PVC-backed member pods
already admit under OpenShift's default `restricted-v2` SCC (#13
[ADR-0032](0032-dataplane-volume-templates.md), #9
[ADR-0047](0047-openshift-launch-path-rosa-hcp-site-binding-mixed-control-fleet.md)).

**What actually remained for #4:**

1. The member operator's **deletion-time hostPath cleaner pod** (#7,
   [ADR-0016](0016-mvp-operand-shape.md) Update 2026-11-09): when a hostPath
   `Member` was deleted without `spec.retainData`, the finalizer read the
   `Node`, created a pod in the operator namespace (`CleanupNamespace`) with an
   explicit `runAsUser: 0`, mounted the **shared parent**
   `/var/lib/kubelet/etcd-multicluster` — every quorum's data on that node —
   and polled it for up to five minutes before abandoning it with a warning.
   It was the only reason the member operator held `nodes` read access, the
   only root pod in either operator, and it could not admit under
   `restricted-v2`.
2. **Founders were unprotected.** `wipe-stale-data` rendered only for
   `initialClusterState: existing`: a founding member on a stale hostPath
   directory booted onto it (etcd ignores the `--initial-*` flags whenever a
   data dir exists and resumes the dead cluster), and founders never wrote the
   `.member-uid` marker the joiner rules key on.
3. The OpenShift **SCC and Pod Security Admission posture** was nowhere written
   down.

**#56: the in-place step was atomic only inside one pass.** An in-place step
([ADR-0044](0044-in-place-step-machine-and-concurrent-reconciles.md) D3) latches
`spec.retainData`, deletes the `Member`, waits for it to go and creates a
successor of the same name carrying `replaced-from`. Nothing durable recorded
the step. An operator restart (or a lost API call, or an expired context)
between the delete and the create handed the member to the next pass's
projection, which recreated a plain shell without `replaced-from` — and the
join wipe deleted the retained WAL. A member-side fix alone (the retained claim
remembering its predecessor) cannot close the window, because four gaps sit on
the control side:

- a **hostPath** member has no claim object, and the projection also drops
  `spec.advertisement.nodeName` — the node pin that keeps the successor on its
  data;
- a crash mid-**rollback** lets the projection recreate on the broken
  `spec.image` instead of `status.appliedImage`;
- a successor without `replaced-from` disables the gate deadline (ADR-0044 D4
  recognises a step's successor by it) and the `MemberUpdated` record;
- a crash while the predecessor is still **terminating** races the projection
  against the finalizer.

## Decision

### H1 — The deletion-time hostPath cleaner is retired (#4)

The member operator's `cleanupPod`, its `CleanupNamespace` field and flag
wiring, and its `nodes` ClusterRole rule are deleted. The `Member` finalizer
now does exactly this:

1. stop the member pod and Service (unchanged — nothing may write the data while
   its fate is decided);
2. `spec.retainData` set: a PVC-backed member's claims are **retained** —
   owner references stripped, `retained-for` / `retained-at` stamped, and
   `retained-from-uid` (H3) recorded; a hostPath member records `DataRetained`;
3. `spec.retainData` unset: a PVC-backed member's claims are **deleted** (the
   class's reclaim policy deletes the volume, unchanged); a hostPath member
   records `Normal/DataCleanupSkipped` ("HostPath data left on node; next
   member pod wipes stale data on start") and the finalizer releases at once —
   no `Node` read, no pod, no five-minute abandonment budget.

hostPath data is a dev-harness backing ([ADR-0016](0016-mvp-operand-shape.md),
[ADR-0032](0032-dataplane-volume-templates.md)). Data a hostPath member leaves
behind is cleared by the next member pod that mounts that directory (H2) and,
for a clean slate, by the harness backstops (`clean_member_data` on kind,
`wipe_data_dir` on AWS).

### H2 — One member-scoped data-hygiene init container on every member pod (#4)

`wipe-stale-data` renders on **every** member pod — founders
(`initialClusterState: new`) and joiners (`existing`) alike — as the second
init container, after `etcd-version`. It runs on the operand image, sets **no
`securityContext`** (it runs as whatever UID the pod's admission assigns), and
mounts **only** the member's own data volume at `/var/lib/etcd-member` — never
a parent directory. Its decision is deterministic; it keeps the directory when
any of four conditions holds, and otherwise empties it
(`find … -mindepth 1 -delete`):

| # | Keep when | Why |
|---|---|---|
| 1 | `MEMBER_DATA_WIPED=true` | a later pod of the same `Member` (the first pod already ran the decision) |
| 2 | `.member-uid` equals this `Member`'s UID | the same pod's init containers re-running after a node reboot or sandbox recreate |
| 3 | `replaced-from` is set and `.member-uid` equals it | an in-place successor on its predecessor's retained data |
| 4 | `replaced-from` is set, there is no `.member-uid`, and `member/` exists | the **pre-upgrade founder guard**: the predecessor was a founder born before founders wrote markers, so its retained WAL carries no marker |

Either way it then writes this `Member`'s UID to `.member-uid`. The effective
`replaced-from` is the `Member`'s own annotation, or — when the `Member`
carries none — the retained claim's `retained-from-uid` (H3). Init containers
are excluded from the pod-template hash (ADR-0042, #48), so rolling out this
member operator restarts no running member; the container applies at each
member's next pod creation.

### H3 — Two-layer crash-safe in-place replacement (#56)

**Control side — durable intent before the first destructive write.**
`replaceMemberForPatch` persists an `in-place-intent` record on the
`EtcdCluster` (annotation
`etcd-multicluster.managed.openshift.io/in-place-intent`, JSON
`{dataPlane, namespace, member, predecessorUID, targetImage, spec}`) **before**
it latches `spec.retainData` or deletes the predecessor. `spec` is the
predecessor's whole spec on the target image — `spec.image` on a forward step,
`status.appliedImage` on a rollback — with `retainData` false and the bootstrap
list empty (it is refreshed from the live membership before the gate opens),
so it preserves the advertisement (the hostPath node pin), the data dir, the
zone, the claim templates the member was born with (which its Dataplane may no
longer carry), the TLS names and the owner. The annotation is written with a
JSON merge patch of that one key, carries no `resourceVersion` precondition,
and leaves the pass's unsaved status untouched. The step is then: persist
intent → latch → delete → await gone → create the successor (one constructor,
`successorMemberFromIntent`, carrying `replaced-from`) → clear the intent →
record `MemberReplacedInPlace`.

`recoverInPlaceIntent` runs in every pass right after `rememberDataplanes` and
**before** `resolvePlacements`, so neither the projection nor any later phase
sees a half-done step. What the plane holds under the member's name decides:

| State | Plane holds | Recovery |
|---|---|---|
| 1 | the predecessor, neither latched nor deleting | the step never reached its first destructive write: clear the intent; the roll retries the step on its own terms |
| 2 | the predecessor, latched or terminating | finish the delete if needed and **end the pass** (requeue) — the projection must not race a terminating predecessor |
| 3 | nothing — **the #56 window** | create the successor from the intent (exact preserved spec, target image, `replaced-from`), record `MemberReplacedInPlace`, clear the intent, continue the pass |
| 4 | a `Member` with another UID | the successor already exists: clear the spent intent |

An unreadable intent is discarded with `Warning/InPlaceIntentInvalid`; an
intent whose Dataplane is gone is discarded. The Dataplane is read directly,
so a transient failure to build its client (a missing auth Secret) is an error
that retries, never a reason to drop the intent. With this, the delete → create
inside one pass is a **fast path**, not a correctness requirement: ADR-0044
D3's single-pass atomicity is retired, and its "one member acted on per pass"
stands.

**Member side — retained-claim provenance.** `retainMemberPVCs` also stamps
`etcd-multicluster.managed.openshift.io/retained-from-uid: <predecessor UID>`.
A successor's `ensurePVCs` takes the claim's controller owner reference
immediately but **keeps** `retained-for` / `retained-at` / `retained-from-uid`
until the successor's pod exists; the pod is created with `replaced-from`
falling back to `retained-from-uid`, and the annotations are cleared after the
create succeeds — and on every later pass that finds the pod while any remain.
A failed pod create therefore never loses the provenance, and even a successor
recreated without `replaced-from` keeps the retained WAL. The retained-claim
sweep is unchanged: it never collects a claim whose `Member` exists.

**Single-voter recovery.** A one-member quorum's in-place successor waits at
its bootstrap gate, and with the lone voter down nothing answers a member list,
so the online bootstrap-list refresh (ADR-0044 D5) can never run — and a
successor in state `existing` is no founder to the projection either. The
pre-gate hook (`refreshLoneVoterOffline`) writes such a successor's list
offline: when `spec.members` is 1, exactly one settled placement exists, no
successor is in flight, and the `Member` carries `replaced-from` with an empty
`spec.initialCluster`, its list becomes its own entry at its advertised address
and published peer port, with its `initialClusterState` kept. A fresh
single-member bootstrap (no `replaced-from`) stays the projection's, and a
three-member quorum can always be asked.

The two layers together close every crash point:

| Crash case | Closed by |
|---|---|
| PVC member, restart between delete and create | intent State 3 (control); `retained-from-uid` fallback (member) |
| hostPath member, same window | intent State 3 — the preserved advertisement re-pins the node |
| crash mid-rollback | intent records `status.appliedImage` as the target |
| successor recreated without `replaced-from` | intent State 3 recreates it with the annotation; `retained-from-uid` covers a PVC successor regardless |
| predecessor still terminating | intent State 2 ends the pass before the projection |
| member-operator crash between successor pod create and annotation clear | annotations kept until the pod exists, cleared idempotently on the next pass |
| one-member quorum, successor in state `existing` | offline bootstrap-list refresh |

### H4 — OpenShift SCC and Pod Security Admission posture (#4)

| Workload | Shape | OpenShift SCC | PSA level |
|---|---|---|---|
| **Member pod, PVC-backed** (production: EKS, OpenShift/ROSA) — `etcd-version`, `wipe-stale-data`, `etcd` | no `securityContext` on any container, no `hostPath`, no `hostNetwork`, no host ports; the data volume is the claim | default **`restricted-v2`** (the SCC assigns UID and fsGroup); **no custom SCC, no `anyuid`** | `restricted`-compatible (OpenShift namespaces default to audit/warn; nothing is exempted) |
| **Operator Deployments** (control and member) | pod `runAsNonRoot: true`, `seccompProfile: RuntimeDefault`; container `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `readOnlyRootFilesystem: true` | `restricted-v2` | `restricted` |
| **etcd-version canary** (control, #44) | the operand image's version probe; no `securityContext`, no host access | `restricted-v2` | `restricted`-compatible |
| **Member pod, hostPath-backed** (dev/kind harness only, ADR-0016/0032) | mounts the member's own host directory; no `securityContext` | needs `hostPath` volume access — `hostmount-anyuid`, `privileged`, or a custom SCC allowing `hostPath` | `privileged` |

No pod in either operator sets `runAsUser`, and none mounts a directory shared
across quorums. Operator RBAC after this decision:

- **Member operator** (on each plane): Members and their status/finalizers;
  the member's pods, Services, ConfigMaps and claims; events; namespace read;
  its own validating webhook configuration. **No `nodes` access** (H1).
- **Control operator on a plane** (`etcd-multicluster-control`, ADR-0035 D3):
  Members, TargetGroupBindings, namespaces (get/list/create/delete), nodes
  (read — zones and adoption), pods (the #44 canaries and the #48 coordinated
  drift-roll deletions only — never a cleaner), and PKI Secrets. Unchanged.
- **Control operator on the management cluster:** the `in-place-intent`
  annotation uses the existing `etcdclusters` patch permission. No new rule.

## Rejected options

- **Keep a narrowed hostPath deletion cleaner** (member directory only, no
  `runAsUser: 0`). It would still be a hostPath pod in the operator namespace
  that cannot admit under `restricted-v2`, still need the `Node` read to find
  the node, still hold a namespace hostage while it ran, and would leave two
  cleaning mechanisms where one suffices — the member pod already has to decide
  about stale data at start.
- **Member-side retained-claim provenance only.** It saves a PVC member's WAL
  but leaves the hostPath node pin, the rollback image, the gate deadline and
  the terminating-predecessor race open (Context).
- **Persist the step in `status`.** Status is rewritten wholesale by every
  pass's three-way merge and is the field a restart most easily leaves
  inconsistent; one metadata key written before the destructive write and
  removed after the create is the narrowest durable record, and needs no CRD
  change.
- **Snapshot the data before the step.** A replacement that restores a
  snapshot is the replace mechanic, not the in-place one (ADR-0040), and costs
  a full copy per member per patch roll.

## Consequences

- Neither operator runs a root pod or a pod with a shared-parent hostPath
  mount, and the member operator loses its `nodes` rule. The PVC-backed member
  pod is the whole production footprint and admits under `restricted-v2` with
  no custom SCC.
- Founders are protected against stale hostPath data and carry the
  `.member-uid` marker, so every member's data directory names its owner.
- An in-place roll survives an operator restart at any point: the successor is
  recreated on the right image, with `replaced-from`, on its retained data, and
  the quorum keeps its etcd member IDs and its WAL.
- No CRD schema change, no API constant beyond the existing `replaced-from`,
  and no RBAC addition.
- A deleted hostPath member's data stays on the node until the next member pod
  at that path wipes it or a harness backstop removes it. On a dev fleet that
  is disk the harness reclaims; hostPath remains unsupported for production
  (ADR-0016, ADR-0032).
- Limitation: the blocking 180 s gates in `growMember`, `shrinkMember` and the
  replace engine still hold a worker (#55); this decision does not change them.

## Verification

Live verification completed on 2026-12-02 (**1,001 PASS / 0 FAIL** across both
tiers, plus unit/envtest/lint gates):

- **Unit & envtest:** `member-operator` (`make test lint api-lint` green: 91/91
  controller specs at 78.8% coverage + 21/21 webhook specs; zero references to
  `cleanupPod`, `CleanupNamespace`, `RunAsUser`, or `nodes` RBAC);
  `control-operator` (`make test lint api-lint` green: 324/324 controller specs
  at 76.3% coverage, incl. 20 mutation-checked intent-recovery specs).
- **Kind tier (`500 PASS / 0 FAIL` across 6 suites):** clean-slate
  `clusters-up`, `images`, `deploy`, `fips-check` (`rc=0`); `e2e-create` 63/0
  (**W2**), `e2e-scale` 24/0, `e2e-replace` 52/0, `e2e-update` 214/0,
  `e2e-destroy` 16/0, `e2e-pvc` 131/0 (**W1**).
- **AWS EKS tier on `eqo-usw2` (`us-west-2`, `501 PASS / 0 FAIL`, first shot):**
  `registry.sh all` and `deploy.sh all` (`rc=0`; live ClusterRole check
  confirmed 0 `nodes` rules on `dp1` and 0 cleaner pods across `dp1..dp4`);
  `mco-verify-fleet` (`SOP-DONE`) and `mco-suite-run` (`SOP-DONE`,
  `chain-20261202T160806Z.log`): `launch-one` 26/0, `operate-one` 12/0,
  `stop-one` 22/0, `launch-three` 52/0, `operate-three` 14/0, `stop-three`
  30/0, `move` 28/0, `update` 192/0, `verify` `rc=0`; zero state holds
  (`dp1..dp4 Ready=True, MEMBERS=0`, 0 pool NLBs, 0 available EBS volumes).

Witness definitions:

- **W1 — `harness/e2e/pvc.sh`, single-voter PVC in-place crash (#56).** A
  one-member PVC-backed quorum takes an acknowledged sentinel write, is patched
  to the respin reference (a patch-class, in-place move), and the control
  operator pod is force-deleted the moment the step is observed in flight
  (intent annotation, `retainData` latch, or predecessor deletion). After the
  restart the quorum converges on the respin image, and the suite asserts a new
  `Member` UID carrying `replaced-from` = the predecessor UID, no intent left
  on the `EtcdCluster`, the same claim UID owned by the new `Member` with no
  retention annotations, the same etcd member ID, the sentinel readable (the
  lone voter replayed its own WAL — no peer existed to recover from), and a
  member pod with no `hostPath` volume and no `runAsUser` on any container.
- **W2 — `harness/e2e/create.sh`, founder hygiene and no cleaner pods (#4).**
  Founding member pods carry `etcd-version` then `wipe-stale-data` with no
  `runAsUser`; each founder's hostPath directory carries its own `Member` UID
  in `.member-uid`; no `wipe-*` or data-cleanup pod exists in the member
  operator namespace on any plane. A one-member quorum is deleted (its hostPath
  data must survive — no deletion cleaner ran), foreign stale data is seeded at
  every plane's founder path for its name, and the recreated quorum's founder
  wipes it: the seeded files and the previous incarnation's key are gone and
  `.member-uid` names the new `Member`.
- **AWS stop/move suites.** On a PVC-backed plane, no hostPath data directory
  exists for the quorum after a stop or move (no hostPath leakage); a
  hostPath plane's directory is cleared by the `wipe_data_dir` backstop.
- **Unit and envtest** (member-operator, control-operator): the eight-row
  `wipe-stale-data` truth table against a real `sh`; claim retention with
  `retained-from-uid` and post-pod-create clearing, including a failed pod
  create; the four intent states, the injected crash between delete and create
  (forward, rollback, hostPath node pin, PVC templates the Dataplane no longer
  carries), the single-voter `existing`-state offline refresh, and the deleted
  Dataplane / unreadable intent paths.

## References

- [ADR-0016](0016-mvp-operand-shape.md) Update 2026-11-09 (#7) — the cleaner
  pod this retires
- [ADR-0025](0025-origin-etcd-operand-and-explicit-etcdversion.md) — the join
  wipe moved into the member pod
- [ADR-0032](0032-dataplane-volume-templates.md) — PVC-backed members
- [ADR-0035](0035-sts-assume-role-dataplane-access.md) D3 — the data-plane rule
  inventory
- [ADR-0040](0040-version-handling-consolidated.md) V6/V7 — in-place successor
  on retained data, rollback to `status.appliedImage`
- [ADR-0042](0042-measured-etcd-versions.md) — init containers outside the
  pod-template hash
- [ADR-0044](0044-in-place-step-machine-and-concurrent-reconciles.md) D3/D4/D5
  — the step machine this makes crash-safe
- [ADR-0047](0047-openshift-launch-path-rosa-hcp-site-binding-mixed-control-fleet.md)
  — the OpenShift launch path and `restricted-v2` admission

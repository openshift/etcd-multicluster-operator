# ADR-0040: Version handling and update mechanics — one classification rule, two mechanics, as built

- **Status:** Accepted
- **Date:** 2026-11-15
- **Work item:** #42
- **Superseded in part:** [ADR-0044](0044-in-place-step-machine-and-concurrent-reconciles.md)
  (#43) — V6's loop that rolls every member inside one pass with a blocking
  gate per member, and V7's in-pass gate: the in-place roll is now one member
  acted on per reconcile pass, gated by one observation per pass against a
  stateless deadline, with a watchdog before the `MembersStarting` gate.
  V6's same-identity successor on retained data and leader-last order, and
  V7's rollback to `status.appliedImage`, `HealthGateFailed`, returned error
  and backoff, stand
- **Amended by:** [ADR-0042](0042-measured-etcd-versions.md) (#44, 2026-11-15):
  the two-declared-dimension model is superseded — there is one
  **measured** etcd dimension (canary preflight + pod-start stamp), the
  delivered dimension is admission-ordering only and never triggers
  replacement, and the mechanics this ADR's step-back review recorded
  (trailing-edge classification, successor-in-flight hold, the V7
  backoff model, join-first replacement) carry forward unchanged on top
  of the measured inputs
- **Supersedes:** [ADR-0038](0038-version-handling-and-update-mechanics.md)
  in full (it carried ADR-0017's supersession; this ADR carries it on), and
  [ADR-0017](0017-mvp-membership-update-model.md)'s restart-in-place update
  model (patching `Member.spec.image` in place)
- **Amends:**
  [ADR-0025](0025-origin-etcd-operand-and-explicit-etcdversion.md)
  (`spec.etcdVersion` is the optional second dimension of a two-dimension
  model; the ladder gains a 4.20 rung below 4.22),
  [ADR-0036](0036-etcdcluster-failure-domain-policy.md) (the join wipe's
  marker rule gains a keep case for retained data, V6),
  [ADR-0039](0039-control-owned-placement.md) (a single-voter quorum's
  version update moves placement, V8 — recorded there as amendment A1),
  [ADR-0020](0020-adopt-openshift-api-conventions.md) (one documented
  exception to the no-booleans rule, V6)
- **Related:** [ADR-0018](0018-reject-etcd-version-downgrades-at-admission.md)
  (admission as the enforcement point),
  [ADR-0032](0032-dataplane-volume-templates.md) (storage immutability the
  retention contract respects),
  [ADR-0037](0037-dataplane-admission-webhook.md) (the `spec.image` freeze
  the patch mechanic never relaxes),
  [ADR-0041](0041-peer-address-model-pod-ip-sans.md) (pod-IP SANs, which make
  same-plane replacement possible)

## Context

ADR-0038 recorded #42's version model on 2026-11-14, before the mechanics
ran live. The kind gauntlet (CP1, 2026-11-14/15) then found thirteen product
defects, all fixed forward, and a step-back review of those fixes
(2026-11-15) found that three of them had been patched as local guards over
one wrong input, and that several of ADR-0038's statements now contradicted
the code rather than merely omitting it:

- D1 named only an *unparseable* side as failing closed; the code also fails
  closed on a declared line no member reports.
- D5 said the mechanic "is recomputed from (applied, declared) on every
  reconcile"; the code deliberately did not recompute while a replacement
  was in flight.
- D9 said "classification reads the declarations and the applied state";
  the classifier read the members' *observed* leading edge, and `noUpdate`
  compared that observation to a declaration.
- ND2 said the in-place successor keeps its bootstrap list and re-adopts its
  ports through the ADR-0030/0036 re-advertise path; neither is true.
- D6/ND6 said a failed gate "stops the roll"; it stopped one pass.
- D8/ND8 said a version update never moves placement and needs no fourth
  plane; a single-voter quorum's update does both.

The review's central finding was a correctness gap no test exercised. The
classifier took the etcd "from" side from the highest version any member
reported — the least conservative input available, because admission is
forward-only. In a **3-member** quorum moving with a patch-only delivered
version and a minor etcd crossing, once the first member was replaced its
report made the etcd dimension "Same", and the rest of the quorum
classified **in place**: a patch restart across the WAL line, with a
rollback that would put the older binary back on data the newer one wrote.
"Conservative wins" held only for the first replacement of a roll.

This ADR replaces ADR-0038 with the model as it is now built. Where a
decision is unchanged it is restated so this record stands alone; the
mapping from ADR-0038's numbering is at the end.

The measured ladder (2026-11-14, `quay.io/openshift/origin-etcd`, `etcd
--version` inside each pinned image):

| tag | digest | `etcd --version` |
|---|---|---|
| 4.20 | `sha256:3ecd805fb196c13db09f4c203101449bf632683ca037c8a293705eaedc150415` | 3.5.26 |
| 4.22 | `sha256:8e2ec5973ea5bec500b2652e69eeb3a6a94fe6fd2ef4ac9aadcacf562e887722` | 3.6.5 |
| 5.0 | `sha256:330bdb7c6abfc7d9a06bf1f198ccffa7cb54e809f5b4fe095c7e66c66502e915` | 3.6.16 |
| 5.1 | `sha256:b525b63b604620a2b6c851917f220c12d3dfe46f35fe8d98ed86e89d2abbf8e5` | 3.6.16 |

Two further measured facts shape the mechanics. **No same-minor image pair
exists upstream** (`4.22` and `4.22.0` are one digest, likewise 5.0 and 5.1),
so a live patch-level move needs a respin reference (V11). **Patch-level
rollback is safe**: data written by etcd 3.6.16 starts and serves reads under
3.6.13 and 3.6.5 (podman probe, one data dir, `put` before, `get` after). The
WAL-format line crossing (3.5 → 3.6) is what is not safe, which is why 4.20
is the ladder's bottom rung.

## Decision

### V1 — Two declared dimensions

`spec.deliveredVersion` (required, `X.Y.Z`, pre-release strings rejected) is
the version the operator is asked to deliver: the OpenShift/container rung.
`spec.etcdVersion` (optional, `X.Y.Z` when present) declares the etcd line
the image runs. Both participate in classification (V4).

### V2 — Status records what was applied, and reports what members run

`status.appliedImage`, `status.appliedVersion` and
`status.appliedEtcdVersion` record the declaration last rolled successfully.
They advance together, only on the success path of a roll (every member
gated in one pass) or on a pass that finds nothing to roll; never by
fall-through. `appliedEtcdVersion` is new: it records the *declaration*, not
an observation, and is what lets an etcd-only roll settle (V4). The versions
the members actually run are reported in
`status.memberStatuses[*].serverVersion`; a disagreement with
`spec.etcdVersion` is reported through the `EtcdVersionMismatch` condition.

After a roll, the published member state is rebuilt from the members' live
`Member` objects: every member status takes its current client and peer
URL, `status.endpoints` is rebuilt from them, and health and versions are
probed there. Every replacement moves both NodePorts, so keyed by the
pre-roll ports the pass would publish dead endpoints, `Health=Unknown` and
an empty `serverVersion` until the next pass — a window in which admission's
D3 floor (V3) finds no observed version.

### V3 — Forward-only admission; a declaration may not run ahead of its delivery

`deliveredVersion` may never move below `max(old spec, appliedVersion)`.
`etcdVersion` may be cleared, may be set from empty only at or above the
highest version a member reports, and otherwise only moves forward. A write
that raises `deliveredVersion` must also change `spec.image`; a respin (new
image reference, delivered version unchanged) stays legal. These are
ADR-0038's D3 and D4, unchanged.

### V4 — One classification rule

1. **An update is in flight iff the applied state differs from the
   declaration:** image, delivered version and — when `spec.etcdVersion` is
   declared — the etcd line last rolled (`appliedEtcdVersion`). What the
   members report decides nothing here (V10). An undeclared etcd line is not
   part of the applied state: clearing `spec.etcdVersion` rolls nothing, and
   a steady quorum with the line undeclared, or whose members report another
   line than declared, is `noUpdate`.
2. **In flight, two dimensions are classified and the most conservative
   verdict wins:** `deliveredVersion` from applied to declared, always; and
   `etcdVersion`, when declared, from the **trailing edge** — the lowest
   version the *settled* members report — to the declaration. Any Minor or
   Major dimension is a **replacement**; everything at or below Patch is
   **in place**. Admission is forward-only, so the trailing edge gives the
   largest distance the quorum still has to travel: a member not yet moved
   is never patch-restarted across a line its moved peers already crossed.
3. **Unknown fails closed to a replacement:** an unparseable side, or a
   declared etcd line some settled member reports nothing (or something
   unparseable) for.
4. **With the etcd line undeclared** only a pure image respin (delivered
   version unchanged) rolls in place; any other move replaces, because its
   etcd distance cannot be verified.
5. **A live replacement record holds the replace mechanic** (V5): the
   classifier is not consulted while a successor is pre- or post-flip.
   Mid-replacement the settled set is in motion, and the pass after the
   *last* flip sees only new-line members, so its leftover distance can
   classify in place.

**An edit to `spec.etcdVersion` alone rolls every member once** (owner
decision, 2026-11-15): in place for a patch-class distance, join-first for a
line crossing, on the same image. A line declared wrongly at creation may
leave a quorum wedged, and a corrective edit must be able to restart the
fleet; a report-only mismatch cannot. The roll settles by construction: its
success path records `appliedEtcdVersion`, after which the pass is
`noUpdate` whatever the members report — so a declared line the image never
reports does not loop rolls.

### V5 — Progress is derived, per member

No update-progress status sub-struct. Per-member progress is read from the
`Member` objects:

- **At target** means the member runs `spec.image` and — when an etcd line is
  declared — was created under it. Every `Member` carries the
  `spec.etcdVersion` it was created under (started, restarted in place, or
  joined as a successor) in the control-owned annotation
  `etcd-multicluster.managed.openshift.io/etcd-version`, written on create
  only. Both mechanics restart or replace only members not at target and
  re-gate the rest, so a resumed or retried roll never restarts a member
  twice. The member operator ignores the annotation; nothing reaches the pod.
- **The replacement record** is the successor `Member`'s
  `etcd-multicluster.managed.openshift.io/successor-of` annotation, naming
  its predecessor. It has three states, all derived in one place (the
  placement resolver): **pre-flip** (the successor is not in
  `status.placement.current` yet); **post-flip** (current names the
  successor and the predecessor's `Member` still exists: it must leave raft
  and be deleted); **spent** (the predecessor is gone, or the record sits on
  a settled member that is not at target — a roll's own successor always
  is, so such a record finished an earlier roll and the `-a/-b` alternation
  makes the name it points at exist again as this roll's successor). The
  record is cleared when its replacement completes; a predecessor that
  cannot be read fails closed to "in flight".

A mid-update operator restart therefore resumes from the objects: the
classifier re-derives the mechanic, a live record resumes its replacement,
and members at target are re-gated rather than moved again.

### V6 — Patch = in-place restart on retained data

Each member not at target is replaced by a **successor of the same
identity** that restarts etcd on the predecessor's retained data, same
member ID, replayed WAL. Leader last; every member gated before the roll
moves on, including members already at target (#27).

- **Retention is a one-way latch (ND1).** Control patches
  `Member.spec.retainData: true`, then deletes the member. While true the
  finalizer retains the data — a PVC-backed member's claims are stripped of
  their owner references and annotated, a hostPath member's directory is
  left on its node — and records `DataRetained`; the successor adopts the
  claim. Clearing the latch is rejected at admission; a GC sweep deletes
  retained claims whose member never came back. **`retainData` is a bool**,
  the one documented exception to ADR-0020's no-booleans rule: it is a
  latch with exactly two states and admission rejects the transition back,
  so no third state can ever be needed (`//nolint:kubeapilinter` on the
  field).
- **The successor (ND2, corrected).** Same namespace, name/`memberName`,
  `volumeClaimTemplates`, `dataDir`, zone, TLS secret names, ports and
  advertisement; new `spec.image`; `retainData` false. Two things are
  deliberately **not** carried over. The **Service** is recreated, so both
  NodePorts change. The **bootstrap list** is emptied: etcd validates
  `--initial-cluster` against the membership the retained WAL restores, and
  a list saved at the member's join time names members that later
  replacements retired (observed live: "member count is unequal"). The roll
  rewrites it from the live voters before gating.
- **Port re-adoption runs inside the roll.** The roll replaces every member
  in one reconcile pass, so the re-advertise phase (ADR-0030/0036), which
  runs at the start of a pass, cannot re-adopt a successor's new peer port
  before the next member moves. The roll therefore re-adopts it itself: it
  waits for the successor's Service to publish the port and commits
  `MemberUpdate` while the members not yet rolled form the majority
  (ADR-0036's one-of-three rule). A single voter cannot commit that change
  with its only member down; there the re-advertise phase's lag repair
  updates the URL once the member answers. The roll's probe is repinned to
  the members' live client endpoints after each replacement.
- **The join wipe keeps retained data.** A member that originally joined
  carries `initialClusterState: existing`, so its successor's pod runs the
  join-time stale-data wipe (ADR-0036). The wipe keeps a data dir marked
  with the member's own UID **or with the UID of the Member it replaced**:
  control stamps the successor with
  `etcd-multicluster.managed.openshift.io/replaced-from: <predecessor UID>`
  and the member operator hands it to the wipe. This annotation is a
  contract between the two operators. Its key is defined once, as
  `AnnotationReplacedFrom` in the member operator's `api/v1alpha1`, and
  both operators reference that constant: a key that drifted on either side
  would turn the keep into a wipe of retained data (observed live before the
  keep rule existed: act A4's successor lost its WAL).
- `spec.image` is never mutated in place: member-side admission freezes it
  (ADR-0037). Retention is a deletion-time contract, not an immutability
  carve-out.

### V7 — A failed in-place gate stops the pass and retries under backoff

The member that failed its gate is rolled back to `status.appliedImage`
through the same retention path (measured safe within one etcd line) and
gated once; `Updating` reads `False/HealthGateFailed` naming the member; the
applied state is untouched; the error is returned. **Nothing holds the
roll** (owner decision, 2026-11-15): controller-runtime requeues the quorum
under its default per-object exponential backoff — 5 ms doubling to a
1000 s ceiling, reset by the next successful pass — and the next pass
classifies afresh and retries, re-gating members already at target. A
failed attempt spans at least two gate budgets (180 s each), so retries are
minutes apart from the start. A spec change takes effect on the next pass
like any other. A failed replacement gate behaves the same way, without a
rollback: the predecessor still votes and the successor is retried.

### V8 — Major/minor = join-first replacement, on the member's own plane

One member per reconcile pass, leader last, never a second replacement
while a record is live. The successor is a `Member` of the same quorum,
annotated `successor-of`, on the **same Dataplane, in the same zone**, under
the other member name of that plane (`-a`/`-b`, ADR-0039). The membership
engine adds it as a learner, it catches up over the plane's own network and
is promoted; the roll gates it against the overlap membership and then
**flips** `status.placement.current` to name it. The engine's shrink path
removes the predecessor from raft on a later pass, the roll re-gates the
successor against exactly `spec.members` voters, deletes the predecessor's
`Member` (its finalizer destroys the data; a replacement never retains it)
and clears the record. The successor starts on a fresh WAL in the new
format line. The plane's placement entry does not move: only the member-name
suffix flips, and `status.placement.target` never changes.

**A single-voter quorum's replacement lands on another plane.** The quorum's
only member and its successor must not share a failure domain for the
duration of the roll: losing that plane mid-roll would take the sole voter
and its replacement together. Same-plane peers are reachable (ADR-0041), so
this is a placement choice, not a reachability workaround. The flip then
moves `status.placement.current` to the successor's plane, and when no other
eligible plane exists the update is refused with
`Updating=False/SpareDataplaneRequired` (ADR-0039, amendment A1).

The cross-plane path for a multi-voter quorum remains the gap/DR path only:
a plane that was deleted, is not `Ready` or is unavailable. There the
selector admits another `Ready` plane into `status.placement.target`
(ADR-0039) and the same join-first replacement runs there; with no eligible
plane the update is refused the same way.

### V9 — Leadership

The leader is identified by the leader ID its peers report, matched against
the member list — never by matching endpoint strings, which go stale the
moment a roll moves a NodePort. One transfer routine moves leadership to the
first started voter a caller accepts. etcd serves `MoveLeader` only on the
leader, and the quorum client dials this pass's settled members — the member
losing the leadership is often one being retired, in no endpoint list — so
the routine pins the client to the leader's own client URL for the transfer
and restores it afterwards; three attempts, a second apart, cover a
leadership that changes underneath. Leadership moves at exactly three
points:

- before a replacement successor is created for the member that leads;
- off a leading predecessor while its successor is still a learner;
- off a member the membership engine is about to remove (etcd refuses to
  remove a leader), to a voter the placements still carry.

The learner join (`growMember`) moves no leadership. It used to move it off
a leader sharing the learner's plane, on every gate poll, citing ADR-0036's
node-IP address model ("peers on one node cannot reach each other"). ADR-0041
made that false, and the replacement roll already moves leadership off a
leading predecessor before and during its successor's catch-up. The move
also never executed live: the update engine's transfers type-asserted the
probe to a `MoveLeader` signature `*clientv3.Client` does not have, so
every one of them silently reported success without moving anything until
the routine was consolidated (2026-11-15). Only the membership engine's
removal move ran during the CP1 gauntlet, and it reached a retiring leader
only because the persisted endpoint list it dialled lagged one pass behind
the re-selection (found when that list was retired: an evacuation answered
"not leader" on every attempt until the transfer pinned the leader).

### V10 — The operator does not verify a declared version against an image

A plane cannot inspect a digest-pinned image; the tag → digest → version pin
map stays an operational control (the harness ladder). A disagreement
between the members' reported version and `spec.etcdVersion` is reported
through `EtcdVersionMismatch` and decides nothing — not the gate, not
`noUpdate`. Changing the *declaration* does decide something: it is part of
the applied state (V4), so an edit rolls every member once. The gate's own
version check is between members (every member a roll touches must report
the version the first gated member reported), never against a spec field.

### V11 — The live patch act uses a respin reference

The harness pushes an existing rung to a second repository (`skopeo copy`,
identical digest, different reference) and declares the patch move on it;
the suite labels the rung synthetic in its log. Without it the in-place
mechanic has no live coverage, because no same-minor upstream pair exists.

### Carried by ADR-0039

ADR-0038's ND3' and ND9–ND11 — placement in status, the refusal being about
planes rather than capacity, Dataplanes as shared hosting, and a member's
name not being its plane — are ADR-0039's decisions and are not restated
here.

### Rejected options

- **A webhook carve-out relaxing the member `spec.image` freeze for
  patch-only moves.** The plane cannot verify a digest-pinned image's
  version, which is why the freeze exists (ADR-0037).
- **Treat every update as a replacement.** Correct but wasteful: a patch
  restart needs no data copy, and etcd's own upgrade guidance draws the line
  at format compatibility — the Patch/Minor boundary.
- **The leading edge as the etcd from-side** (ADR-0038 ND5's "re-classify
  from the leading edge of the roll"). The least conservative input
  available; it produced F5.1 above.
- **A guard per observed symptom** (fail closed on a declared-but-unreported
  line; never re-classify while a successor is in flight). Each was correct
  locally; together they hid that the classifier's input did not mean what
  the decisions said, and left the post-flip window uncovered. Both survive
  as clauses of V4.
- **An etcd-only edit as a no-op that only reports a mismatch.** Considered
  2026-11-15 and reversed by the owner the same day: a quorum created with a
  wrong declaration could not then be restarted onto a corrected one.
- **An etcd-only roll without a per-member record**, restarting every member
  on every attempt. Under V7's retries each attempt would restart members
  already rolled under the new declaration.
- **Holding a failed in-place roll until the spec changes.** Considered and
  rejected by the owner 2026-11-15 in favour of V7's backoff retry.
- **Owner-driven plane swaps** (the owner names each member's move).
  Rejected: the operator must refuse with a named condition, not require
  hand-written patches per update.

## Consequences

+ "Most conservative verdict wins" holds through the whole roll, not only
  its first replacement: the from-side is the slowest settled member, and a
  live replacement record holds the replace mechanic through the post-flip
  pass.
+ A steady quorum classifies `noUpdate` whether its etcd line is undeclared
  or its members report another line than declared; neither runs a no-op
  roll every pass any more.
+ An update in flight is literally `applied ≠ declared`, and every input
  that decides it lives in the API object or the `Member` objects, so a
  mid-update operator restart resumes from them.
+ The replaced-from contract between the operators is compiler-checked.
+ The status the pass that completes a roll persists is current: live
  endpoints, health and versions.
− An etcd-only edit restarts or replaces every member, even when the image
  — and so the binary — is unchanged.
− A member without the etcd-version record under a declared line counts as
  not rolled: introducing the record restarts such members once. Nothing was
  deployed before it existed (#42; the AWS fleet is reset at CP2).
− The in-place roll replaces every member in one reconcile pass. It blocks
  the operator's single reconcile worker for up to N × (deletion wait +
  port wait + gate), plus a rollback, and it is why port re-adoption,
  endpoint repinning and the post-roll refresh live inside the roll. One
  member per pass is owned by #43.
− An in-place member's Service is recreated, so its NodePorts change and
  peers see it down for the restart window; a 1-member quorum's in-place
  update is a full outage for that window — documented, not gated.
− A 3-member line-crossing update transfers the whole data set three times,
  once per replacement. Accepted: it is the cost of never replaying a new
  WAL format line in place.
− A failed gate is retried indefinitely under backoff; each in-place retry
  costs a restart window and a rollback until the spec changes or the gate
  passes.
− `spec.deliveredVersion` is required: pre-existing objects must declare it
  before any spec write. Nothing was deployed, so there is no migration; the
  kind fleet is rebuilt and the AWS fleet reset (ADR-0039).

## Mapping from ADR-0038

| ADR-0038 | Here |
|---|---|
| D1 | V1, V4 |
| D2 | V2 (adds `appliedEtcdVersion` and the post-roll rebuild) |
| D3, D4 / ND4 | V3 |
| D5 / ND5 | V4 (5), V5 |
| D6 / ND6 | V7 (corrected: per-pass stop, backoff retry) |
| D7, ND1, ND2 | V6 (ND2 corrected) |
| D8 / ND8 | V8 (adds single-voter cross-plane replacement) |
| D9 | V10 (corrected: the declared line is applied state) |
| D10 | V4 (4) |
| ND3, ND9, ND10, ND11 | ADR-0039 |
| ND7 | V11 |
| — | V9 (leadership, previously unrecorded) |

# ADR-0038: Version handling and update mechanics — forward only, minor = replace, patch = in-place

- **Status:** Superseded by [ADR-0040](0040-version-handling-consolidated.md)
  (2026-11-15: the model as built after the CP1 gauntlet and the step-back
  review — one classification rule, the trailing etcd edge, per-member
  progress records; D1, D5, D6, D8, D9 and ND2 below are corrected there)
- **Date:** 2026-11-14
- **Work item:** #42
- **Supersedes:** [ADR-0017](0017-mvp-membership-update-model.md) (its
  restart-in-place update model — patching `Member.spec.image` in place)
- **Amends:** [ADR-0025](0025-origin-etcd-operand-and-explicit-etcdversion.md)
  (`spec.etcdVersion` becomes the optional second dimension of a two-dimension
  model; the ladder gains a 4.20 rung below 4.22)
- **Related:** [ADR-0018](0018-reject-etcd-version-downgrades-at-admission.md)
  (admission as the enforcement point),
  [ADR-0021](0021-member-replacement-data-plane-swap.md) (the replacement
  engine this ADR reuses),
  [ADR-0032](0032-dataplane-volume-templates.md) (storage immutability the
  retention contract must respect),
  [ADR-0037](0037-dataplane-admission-webhook.md) (the `spec.image` freeze the
  patch mechanic must not relax),
  [ADR-0039](0039-control-owned-placement.md) (placement ownership — this
  ADR's D8/ND3 originally described a `spec.dataplanes` swap; ND8–ND11 below
  are the amended text)

## Context

ADR-0025 made members run digest-pinned OKD origin-etcd images and moved the
declared version into a required `spec.etcdVersion`; ADR-0017's update model
patched `Member.spec.image` in place, one member at a time, leader last. Three
facts broke that combination:

1. **The member admission webhook (ADR-0037) freezes `spec.image`.** A
   projected Member can no longer be patched onto a new image in place — by
   design, because a plane cannot verify what a digest-pinned image runs.
2. **The ladder's middle rung lied.** Measured 2026-11-14 (`etcd --version`
   inside each pinned image): the `origin-etcd:5.0` digest pinned as
   `ETCD_VERSION_V2="3.6.13"` actually runs etcd **3.6.16** — the declared and
   delivered versions had diverged exactly the way ADR-0025's consequences
   warned nothing validated.
3. **The update engine had a silent-skip defect.** A member already on the
   target image was never re-gated (`update.go` skipped on image equality), so
   `status.appliedImage` advanced even when a member had failed its gate —
   the carried-over shape of #27.

The measured ladder (2026-11-14, `quay.io/openshift/origin-etcd`):

| tag | digest | `etcd --version` |
|---|---|---|
| 4.20 | `sha256:3ecd805fb196c13db09f4c203101449bf632683ca037c8a293705eaedc150415` | 3.5.26 |
| 4.22 | `sha256:8e2ec5973ea5bec500b2652e69eeb3a6a94fe6fd2ef4ac9aadcacf562e887722` | 3.6.5 |
| 5.0 | `sha256:330bdb7c6abfc7d9a06bf1f198ccffa7cb54e809f5b4fe095c7e66c66502e915` | 3.6.16 |
| 5.1 | `sha256:b525b63b604620a2b6c851917f220c12d3dfe46f35fe8d98ed86e89d2abbf8e5` | 3.6.16 |

Two more measured facts shape the mechanics:

- **No same-minor image pair exists upstream.** `4.22` and `4.22.0` are the
  same digest (likewise `5.0`/`5.0.0`, `5.1`/`5.1.0`), so a live patch-level
  move needs a *respin reference* — the same digest published under a second
  repository name (ND7).
- **Patch-level rollback is safe (measured, not assumed).** Data written by
  etcd 3.6.16 starts and serves reads under 3.6.13 and under 3.6.5 (podman
  probe, same data dir, `put k v1` before, `get k` after). Reverting a member
  to `status.appliedImage` after a failed patch gate is therefore a supported
  action. The WAL-format line crossing (3.5 → 3.6) is what is not safe —
  which is why 4.20 (etcd 3.5.26) joins the ladder as its bottom rung: the
  etcd-dimension rule is witnessed on real images, not asserted.

## Decision

### D1 — Two declared dimensions, most conservative verdict wins

`spec.deliveredVersion` (required, `X.Y.Z`, pre-release strings rejected) is
the version the operator is asked to deliver — the OpenShift/container rung.
`spec.etcdVersion` (optional, `X.Y.Z` when present) declares the internal
etcd line the image runs. A classifier turns (applied, declared) into a
mechanic per dimension: any present dimension classified Minor or Major
forces **replacement**; an unparseable side fails closed to replacement; only
Same/Patch dimensions (or an image-reference-only move, D10) roll **in place**.

### D2 — Status reports observation, not declaration

`status.appliedVersion` and `status.appliedImage` record what was last rolled
successfully; they advance only after every member passed its gate in one
pass. The observed etcd version already rides
`status.memberStatuses[*].serverVersion` — no new status field.

### D3 — Forward-only admission on both dimensions

`deliveredVersion` may never move below `max(old spec, appliedVersion)`;
`etcdVersion` may be cleared, and set from empty only at or above the highest
observed member version; the existing old→new ordering rule stays for the
set→set case.

### D4 — A declaration may not run ahead of its delivery

A write that raises `spec.deliveredVersion` must also change `spec.image`. A
respin (image reference changes, delivered version unchanged) stays legal.
This keeps `status.appliedVersion` honest and prevents "declare now, deliver
later" hiding a later image move behind the respin rule.

### D5 — Progress is derived, not stored

No update-progress status sub-struct. The update is in flight when
`appliedImage`/`appliedVersion` differ from spec; per-member progress is each
Member's `status.image`; the mechanic is recomputed from (applied, declared)
on every reconcile. This is what makes a mid-update operator restart safe.
**Accepted inefficiency:** the recomputation (and the per-replacement snapshot
transfer, below) is repeated work bought for crash-safety and honesty.

### D6 — A failed in-place gate rolls that member back, then stops the roll

Revert the member to `status.appliedImage` through the same retention path,
gate it once, set `Updating=False/HealthGateFailed` naming the member, and
leave `appliedImage`/`appliedVersion` untouched. Measured safe above —
patch-level rollback within one etcd line replays the older binary over the
same WAL.

### D7 — Patch = in-place restart on retained data

The member operator grows a one-way retention contract (ND1): control sets
`Member.spec.retainData` immediately before deleting the member, the
finalizer retains its data (claim or host path) instead of destroying it, and
a successor Member of the **same identity** (name, namespace, templates,
dataDir, zone, TLS, advertisement) starts under the new image on the retained
WAL. The etcd member ID is unchanged; the pod's Service is recreated (its
NodePorts may change) and control re-adopts address and ports through the
existing ADR-0030/0036 re-advertise path before etcd starts.

### D8 — Major/minor = join-first member replacement, on the member's own plane

One member at a time, leader last: control creates a successor `Member` of
the same quorum **on the same Dataplane, in the same zone** under a distinct
member name (ND11), lets the existing membership engine run add-learner →
join → catch up → promote → remove-retiree, then deletes the predecessor's
projections. The new member is created with the target image and starts on a
fresh WAL in the new format line — data arrives by learner catch-up over the
plane's own network, which is the point. Placement is control's and is
**never** written by this mechanic (ADR-0039): `status.placement` does not
change across a version update, and no fourth plane is involved. The
cross-plane path is the gap/DR path only — a plane that was deleted, is not
`Ready` or is unavailable — and there the selector admits another `Ready`
plane into `status.placement.target` (ADR-0039). With no eligible plane,
control refuses: `Updating=False/SpareDataplaneRequired`, message naming the
member and the remedy.

### D9 — The operator does not verify a declared version against an image

A plane cannot inspect a digest-pinned image; the tag→digest→version pin map
stays an operational control (the harness ladder). A member whose observed
version disagrees with a declared `spec.etcdVersion` sets an
`EtcdVersionMismatch` condition, but that disagreement changes no update
decision — classification reads the declarations and the applied state.

### D10 — An image-reference-only change is in-place

A respin (delivered version unchanged, etcd line unchanged, image reference
changed) classifies as a patch-level move and rolls in place under D7.

### ND1 — Retention is a one-way spec latch

`Member.spec.retainData` (bool, default false). Setting it true is admitted;
clearing it is rejected ("data retention is a one-way latch; the successor
member adopts the data"). While true, deletion retains the data (claim: strip
owner references and annotate; hostPath: skip the cleaner pod) and records a
`DataRetained` event; the successor adopts the claim. A GC sweep deletes
retained claims whose member is genuinely gone.

### ND2 — The in-place successor is a create-path replacement with the same identity

Same namespace, `metadata.name`/`memberName`, `volumeClaimTemplates`,
`dataDir`, `zone`, TLS secret names and `advertisement`; new `spec.image`.
No Service retention — the re-advertise path already exists and is proven in
`e2e-readvertise`.

### ND3 — superseded by ADR-0039 (placement is control-owned)

The original text of this decision — "`spec.dataplanes` is the second
control-mutable spec surface, written only during a major/minor update" —
was wrong on principle: a controller must not write the spec of the resource
it reconciles. `spec.dataplanes` is removed; placement is selected by the
control operator and reported in `status.placement.{current,target}`
([ADR-0039](0039-control-owned-placement.md)). ND8–ND11 below are the
amended mechanics that replace the spec-swap text.

### ND8 — A line-crossing update replaces a member in place of its plane

A major/minor update is a join-first replacement *on the same Dataplane, in
the same zone* (see D8): the successor joins as a learner against the
running quorum over the plane's own network (intra-plane snapshot
transfer), is promoted, and only then is its predecessor removed. One member
at a time, leader last, health-gated. Consequence: `status.placement` does
**not** change across a version update — no rotation, no churn, no fourth
plane — and cross-plane placement is reserved for a real gap (the plane was
deleted, is not `Ready`, or is unavailable): the DR path.

### ND9 — The refusal is about planes, not about spare capacity

With same-plane replacement a routine version move needs no spare plane at
all. `Updating=False/SpareDataplaneRequired` fires only on the gap path: a
plane is gone/unavailable and no other `Ready` plane can take the member.

### ND10 — Dataplanes are shared hosting, never exclusively owned

A `Dataplane` hosts members of *many* quorums; three planes must carry
hundreds of members from distinct `EtcdCluster`s at once. The selector's
only per-quorum constraints are distinct planes, distinct zones under
`clusterZone`, the plane `Ready` and not deleting, and never the plane being
retired. Never exclude a plane because another quorum already has a member
there, and never impose a per-plane member cap — density is the plane's
scheduling problem, not a placement precondition (ADR-0039).

### ND11 — A member's name is not its plane

The successor in a same-plane replacement gets a distinct name on the same
plane: `<quorum>-<plane>-a` / `-b`, alternating per plane. The member name
drives the data dir and the claim name, so the successor starts on a fresh
directory or claim, and the join-time wipe clears a directory left by an
earlier incarnation of that suffix. `status.placement[].member` is the
authoritative name: the projection contract becomes
`metadata.name == spec.memberName == status.placement[].member`
(ADR-0039).

### ND4 — see D4 (declaration may not run ahead of delivery).

### ND5 — see D5 (progress is derived, not stored).

### ND6 — see D6 (failed gate: roll back one member, stop, report).

### ND7 — The live patch act uses a respin reference

The harness pushes an existing rung to a second repository (`skopeo copy`,
identical digest, different reference) and declares the patch move on it; the
suite labels the rung synthetic in its own log line. Without it the in-place
mechanic has no live coverage at all, because no same-minor upstream pair
exists.

### Rejected options

- **A webhook carve-out relaxing the member `spec.image` freeze for
  "patch-only" moves.** The plane cannot verify a digest-pinned image's
  version, which is the whole reason the freeze (ADR-0037) exists. The patch
  mechanic instead deletes and recreates the Member through the admission
  path — the retention contract is a deletion-time contract, not an
  immutability carve-out.
- **Treat every update as a replacement.** Correct but wasteful: a patch
  restart needs no data copy, and etcd's own upgrade guidance draws the line
  at format compatibility, which is exactly the Patch/Minor boundary.
- **Same-plane, generation-suffix replacement** (successor Member under a new
  name on the same plane). Originally rejected because it collided with the
  identity invariants the projection contract asserted (`metadata.name ==
  memberName`, member name = quorum-plane). **Superseded by
  [ADR-0039](0039-control-owned-placement.md) (ND8/ND11)**: that identity
  invariant itself was wrong — a member's name is not its plane, the
  suffix alternates (`-a`/`-b`), and the projection contract now reads
  `metadata.name == spec.memberName == status.placement[].member`. This is
  the accepted replacement mechanic; the ADR-0021 same-name rebuild hazard
  does not apply, because the successor never reuses its predecessor's name.
- **Owner-driven plane swaps** (the operator names the exact patch to apply
  per member). Rejected because the operator must *refuse with a named
  condition* based on spare availability, not require three hand-written
  patches per update.

## Consequences

+ One version model covers every move on the ladder: declaration shape and
  ordering are enforced at admission, the mechanic is derived, and the
  status tells the truth about what was applied.
+ The `appliedImage` silent-skip defect is closed by construction: every
  member is gated on every roll, including members already on the target
  image.
+ The ladder is honest again: every rung comment carries the measured
  `etcd --version`, and the 5.0 rung's declaration is corrected to 3.6.16.
− **Residual (amended by ADR-0039): a replacement leaves `status.placement`
  untouched.** The original residual here — control writes
  `spec.dataplanes` during a major/minor update, leaving the quorum on a
  rotated plane set — no longer holds: placement is control-owned and
  reported in `status.placement` (ADR-0039), a version update replaces
  members on their own planes, and only the member-name suffix flips.
− **Residual: `spec.deliveredVersion` is required.** Pre-existing objects
  must declare it before any spec write. Harness objects are backfilled by
  the deploy scripts (from the ladder's digest→delivered map) or recreated;
  foreign quorums on a shared fleet are *reported, never patched*.
− An in-place act recreates the member's Service, so its NodePorts may
  change; peers see the member down for the restart window either way. A
  1-member quorum's in-place update is a full outage for that window —
  documented, not gated.
− A 3-member minor update transfers the whole data set three times (once per
  replacement). Accepted: it is the cost of never replaying a new WAL format
  line in place.

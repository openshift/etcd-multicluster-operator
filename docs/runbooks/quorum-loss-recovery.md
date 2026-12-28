# Runbook: quorum-loss recovery (`--force-new-cluster`)

Release-blocking procedure for **#21**, decision record
[ADR-0052](../adr/0052-availability-probing-auto-replacement-and-quorum-loss-recovery.md).
Executed verbatim by the `make e2e-recovery` kind drill; any change here is a
change to that drill. The drill covers only the path with no drift-restart
record: it does not run Step 0a, Step 4 items 2a and 3a, or the standing-record
escalation. #66 tracks the live EKS/PVC drill for those branches.

This is the ONLY sanctioned use of etcd's `--force-new-cluster` in this
system. It rewrites the membership stored in one member's data so that member
becomes a single-member cluster holding every commit its WAL contains — the
commits of the OTHER members that this member had not yet applied are
discarded, and the discarded members' data is abandoned. There is no API
button for it (ADR-0005, ADR-0034): the decision is human, informed by the
operator's telemetry, and the operator's role stops at making that telemetry
complete and pausing every automatic response.

## Prerequisites

- The control operator runs and reports; you hold admin access to the
  management cluster and to the data plane hosting the survivor (`kubectl`
  contexts named `<mgmt>` and the plane below).
- `etcdctl` v3.x is available locally, and the quorum's client certificate
  material: the `<quorum>-client-tls` Secret in the management namespace
  (`ca.crt`, `tls.crt`, `tls.key`).

## Step 0 — Verify it IS quorum loss

Never start this runbook on a healthy quorum, and never on a quorum that has
merely lost ONE of three members: a 3-member quorum serves and heals with one
member down — that is ADR-0052's auto-replacement territory (#24), not this
runbook. A quorum that has never reached `QuorumHealthy=True` is still
bootstrapping, not lost.

```sh
kubectl -n <mgmt-namespace> get etcdcluster <quorum> -o json | jq '
  .status.conditions[] | select(.type == "QuorumLost" or .type == "QuorumHealthy")
  | {type, status, reason, message}'
```

Proceed only when `QuorumLost` is `True` (and Step 0a does not stop you). Its message names each answering
survivor (`<member>@<dp> term=<T> index=<I> rev=<R>`) and each unreachable
member; a `QuorumLost` Warning event accompanies the transition. Confirm the
automatic response stood down:

```sh
kubectl -n <mgmt-namespace> get etcdcluster <quorum> -o jsonpath='{.status.conditions[?(@.type=="AutoReplacement")].reason}'
# expected: PausedQuorumLost
# (Disabled when the quorum's effective auto-replace mode is Disabled:
#  that verdict is reported before the quorum-loss floor, so it never
#  says whether the quorum is lost — QuorumLost does)
```

### Step 0a — Check for a standing drift-restart record (#68)

This step only reads. A coordinated drift roll records the member restart
it is waiting on as an annotation on the `EtcdCluster` (ADR-0056):

```sh
kubectl -n <mgmt-namespace> get etcdcluster <quorum> \
  -o jsonpath='{.metadata.annotations.etcd-multicluster\.managed\.openshift\.io/drift-restart}'
kubectl -n <mgmt-namespace> get etcdcluster <quorum> -o json | jq '
  .status.conditions[] | select(.type == "DriftRolling") | {status, reason, message}'
```

**Empty annotation:** no drift restart is pending. Go on to Step 1; nothing
else in this runbook changes.

**Annotation present:** save its value verbatim with the incident
(`dataPlane`, `namespace`, `member`, `memberUID`, `podName`, `podUID`,
`clusterID`, `raftID`, `voters`). Do not edit or remove it. Each row below
is handled on its own. Read it together with Step 0's verdict:

| `QuorumLost` | Meaning with the record standing | Action |
|---|---|---|
| `True` / `QuorumLost` | measured loss: fewer than a majority of the recorded roster (or of a listing from its cluster) answer with a leader | continue to Step 1. Step 4 items 2a and 3a check the record before you unpause and before any wait for growth |
| `Unknown` / `QuorumEvidenceIncomplete` | the record has no measured roster (for example, it was adopted while the membership did not answer, including for a single-voter quorum) and no listing from the expected cluster answers. Neither loss nor health is established | **STOP.** This is not an entry condition. Do not start this runbook and do not touch the record; go to [Escalation](#escalation-standing-drift-restart-record). A real majority loss can hide in this state, and no documented recovery path exists for it today (ADR-0056 L2) |
| `False` / `QuorumIntact` | a serving majority with a leader, for example two of three while the recorded member is down | **Not quorum loss. Do not start this runbook**, even at two of three. If the record does not clear, alert and escalate ([serving majority](#serving-majority-quorumlostfalse)) |

Facts to keep in mind while a record stands:
- **`QuorumHealthy` is not refreshed while the roll waits out a member.**
  A `True` there can be stale from before the restart. It is not evidence
  of availability, of current health, or of the member's return.
- **Other `DriftRolling` reasons and events report holds, not quorum
  verdicts.** `DriftTargetUnobservable`, `DriftIntentInvalid`, and a
  `DriftTargetGone` or `DriftPodNotOwned` Warning event all mean the
  restart is held. None of them releases the record. When members are not
  all ready, the condition can show only a generic "waiting for member …
  to return" message.
- **Automatic replacement is held while the record stands**, including
  replacement of the recorded member. Under `QuorumIntact`, the
  `AutoReplacement` condition carries no reason that names this hold.
- **One-member quorum.** If the record names a one-member quorum's only
  member, the restart is that quorum's own outage and `--force-new-cluster`
  has nothing to recover:
  - a record with a measured one-voter roster reads `QuorumLost=True`
    while the pod is recreated;
  - an adopted record with no listing reads `Unknown`, which is the STOP
    row above.

  In both cases, if the member does not come back, escalate.

## Step 1 — Pick the recovery source (the freshest survivor)

Read the per-member telemetry the operator publishes from its per-endpoint
`Status()` probes (#21, Defect B of ADR-0052):

```sh
kubectl -n <mgmt-namespace> get etcdcluster <quorum> -o json | jq -r '
  .status.memberStatuses[]
  | "\(.name)  plane=\(.dataPlane)  health=\(.health)  \
     term=\(.raftTerm // "-")  index=\(.raftIndex // "-")  rev=\(.revision // "-")"'
```

The recovery source is the **answering member with the highest revision
(newest committed data)**; break ties by raft index, then raft term. Confirm
its data volume is really there before trusting it with the recovery:

- **PVC-backed member:** a Bound claim named `<member>-data` in the quorum's
  fleet namespace on that plane;
- **hostPath member:** the member's data directory on that plane's node
  (production quorums are PVC-backed; hostPath is a dev-harness shape,
  ADR-0032).

```sh
kubectl --context <survivor-plane> -n <fleet-namespace> get pvc <member>-data
# fleet-namespace: the quorum's fleet identity, status.fleet.id on the CR
kubectl -n <mgmt-namespace> get etcdcluster <quorum> -o jsonpath='{.status.fleet.id}'
```

Every step below runs against this one member: `<survivor-member>` on
`<survivor-plane>`, in the fleet namespace.

## Step 2 — Pause the quorum and the survivor. NEVER the plane's operator

```sh
kubectl -n <mgmt-namespace> annotate etcdcluster <quorum> \
  etcd-multicluster.managed.openshift.io/paused=true
kubectl --context <survivor-plane> -n <fleet-namespace> annotate member <survivor-member> \
  etcd-multicluster.managed.openshift.io/paused=true
```

The control operator stops touching the quorum (planes, PKI, endpoints,
membership) and reports `Paused=True`; the member operator stops managing the
survivor's pod, Service, PVC and config. Deletion still finalizes while
paused — pausing never wedges a delete.

**Why not scale down or stop the plane's `member-operator` instead:** a data
plane hosts members of MANY quorums (ADR-0030). Stopping it disrupts every
other quorum on the plane, and the control operators watching the fleet will
report `MemberOperatorUnavailable` for the plane (#59) and refuse new
placements fleet-wide. The pause annotation is per-object and per-quorum;
the plane keeps serving everyone else. There are no exceptions to this rule.

## Step 3 — One-shot `--force-new-cluster` recovery pod

**Render the recovery pod first — the survivor pod is about to be deleted.**
Read the survivor pod's own spec and save the render; inspect it before
proceeding (the exact digest-pinned operand image, the exact etcd flags, the
exact TLS and data volumes — the init containers dropped, because
`wipe-stale-data` must not run: this data IS the recovery; a distinct name;
`restartPolicy: Never`, one-shot; one flag added).

```sh
kubectl --context <survivor-plane> -n <fleet-namespace> get pod <survivor-member> -o json | jq '
  {
    apiVersion: "v1", kind: "Pod",
    metadata: {
      name: ("recovery-" + .metadata.name),
      namespace: .metadata.namespace,
      labels: .metadata.labels
    },
    spec: .spec
      | .initContainers = null                       # never wipe this data
      | .restartPolicy = "Never"                     # one-shot, human-owned
      # (the pod keeps the nodeName and node pin it was read with: the
      #  hostPath data directory lives on that node)
      | .containers |= map(if .name == "etcd" then
          (if (.args // []) | length > 0
           then .args += ["--force-new-cluster"]
           else .command += ["--force-new-cluster"] end)
          else . end)
  }' > recovery-<survivor-member>.json
```

Two etcd processes on one data directory corrupt it. The survivor is paused
(Step 2), so the member operator will NOT recreate its pod — delete it, and
start the recovery pod from the saved render:

```sh
kubectl --context <survivor-plane> -n <fleet-namespace> delete pod <survivor-member>
kubectl --context <survivor-plane> -n <fleet-namespace> create -f recovery-<survivor-member>.json
```

The recovery member rewrites its membership to a single voter while keeping
every commit its WAL holds, advertising the SAME peer and client URLs it
always did (cloned from its own flags), so the quorum's TLS SANs and the
endpoint tier keep matching.

Verify — with the quorum's client certificate against the survivor's client
URL (one of `status.endpoints`), and ONLY then move on:

```sh
ETCDCTL_API=3 etcdctl --command-timeout=10s \
  --cacert=ca.crt --cert=tls.crt --key=tls.key \
  --endpoints=https://<survivor-client-address> \
  member list                                        # exactly ONE voter: the survivor
ETCDCTL_API=3 etcdctl --command-timeout=10s \
  --cacert=ca.crt --cert=tls.crt --key=tls.key \
  --endpoints=https://<survivor-client-address> \
  endpoint status                                    # serving, db size sane
```

If `member list` shows more than the survivor, STOP: the quorum was not
actually lost (go back to Step 0), or you are probing the wrong member.

## Step 4 — Clean up and hand back to the operator

1. Remove the recovery pod: it has served its purpose.

   ```sh
   kubectl --context <survivor-plane> -n <fleet-namespace> delete pod recovery-<survivor-member>
   ```

2. Restore the lost planes: restart their nodes, or delete their Dataplane
   objects and register replacement planes — either way, wait until every
   data plane reports `Available=True` (a plane that is not Available will
   not receive new placements, #59). If you restarted the original lost
   planes (rather than replacing them), delete the stale pre-recovery
   `Member` objects in `<fleet-namespace>` on those revived planes BEFORE
   unpausing so the re-growing joiners receive fresh UIDs, wipe their
   pre-recovery WALs (which belong to the old etcd cluster ID), and join
   the survivor's recovered cluster ID cleanly:

   ```sh
   kubectl --context <revived-lost-plane> -n <fleet-namespace> delete members --all
   ```

   If Step 0a found a record that names a member on a revived plane, note
   in the incident that this deletion removed the recorded Member. The
   escalation needs that fact.

   **2a. Only if Step 0a found a drift-restart record: check it before
   unpausing.** Re-read the annotation and `DriftRolling` with the Step 0a
   commands. Compare the value with the one you saved.
   - **Annotation gone:** it was removed between Step 0a and the Step 2
     pause. The operator may have released it, or it may have been removed
     by hand; the disappearance alone does not show which. No record
     gates re-growth now. Continue with items 3 and 4. Item 4's done
     criteria, read from etcd itself, decide when you are finished.
   - **Byte-identical to the saved value and naming `<survivor-member>`:**
     only the operator's return proof can release it, and that needs the
     quorum unpaused. Do item 3, then item 3a **before** item 4.
   - **Anything else:** the record names another member, cannot be decoded
     (`DriftIntentInvalid`), or differs from the saved value. No automated
     return can be proven here. A lost member is not a voter of the
     recovered membership (Step 3 showed one voter), so the operator's
     proof cannot succeed for it, and the record would block re-growth
     anyway. **STOP:**
     - run **only the first command of item 3**, which unpauses the
       survivor's Member so its own pod comes back and serves;
     - **leave the `EtcdCluster` paused**, and skip item 4;
     - go to [Escalation](#escalation-standing-drift-restart-record).

     Do not remove the record. Do not unpause the `EtcdCluster` to see
     whether the record clears.

3. Unpause — reverse order, member first:

   ```sh
   kubectl --context <survivor-plane> -n <fleet-namespace> annotate member <survivor-member> \
     etcd-multicluster.managed.openshift.io/paused-
   kubectl -n <mgmt-namespace> annotate etcdcluster <quorum> \
     etcd-multicluster.managed.openshift.io/paused-
   ```

   **3a. Only if item 2a sent you here: check the record before waiting
   for growth.** Re-read the annotation and `DriftRolling` with the Step 0a
   commands. While the record stands, the operator changes no membership:
   it removes no dead voter and joins no learner, so item 4 would wait
   forever.
   - **Annotation gone:** re-growth is no longer gated. Do not read the
     disappearance as proof that the survivor's return was proven: the
     release emits no event, and the annotation can be removed by hand.
     Continue with item 4, whose done criteria come from etcd itself.
   - **Still present:** the operator's proof is pending. It needs a new
     Ready pod of the same Member, answering on its own endpoint as a
     started voter of the recorded `clusterID`, with the recorded `raftID`
     and a known leader. This repository has not verified whether
     `--force-new-cluster` preserves those IDs. **STOP** if any of these
     happens:
     - the `DriftRolling` message names a cluster or raft ID mismatch;
     - `DriftRolling` reports `DriftTargetUnobservable` or
       `DriftIntentInvalid`;
     - a `DriftTargetGone` Warning appears;
     - the record does not clear once the survivor's pod is Ready and
       passes Step 3's checks.

     To stop, re-pause the quorum, leave the survivor's Member unpaused,
     and go to [Escalation](#escalation-standing-drift-restart-record):

     ```sh
     kubectl -n <mgmt-namespace> annotate etcdcluster <quorum> \
       etcd-multicluster.managed.openshift.io/paused=true
     ```

     Waiting longer is a reason to escalate, never a reason to remove the
     record. If the cluster ID did change, `QuorumLost` could keep reading
     `True` even though the recovery succeeded (ADR-0056 L3). Do not repeat
     Step 3 on the strength of that condition: etcd's own answers to
     Step 3's checks decide.

4. Watch the control operator re-grow the quorum to `spec.members` through
   learner joins (ADR-0019): dead voters are removed first, learners join on
   the still-registered planes, catch up from the survivor, are promoted,
   and placement settles.

   ```sh
   kubectl -n <mgmt-namespace> get etcdcluster <quorum> -o json | jq '
     .status.conditions[] | select(.type == "QuorumLost" or .type == "QuorumHealthy")
     | {type, status, reason}'
   # done when: QuorumHealthy=True, QuorumLost=False/QuorumIntact,
   # member list counts spec.members voters and endpoint health --cluster is green
   ```

### Escalation: standing drift-restart record

You arrive here from Step 0a (a serving majority whose record does not
clear, or `Unknown`) or from Step 4 items 2a and 3a. This runbook does not
authorize removing or editing the
`etcd-multicluster.managed.openshift.io/drift-restart` annotation, and it
gives no command for doing so. None of the following, alone or together,
is grounds for removing the record or for unpausing the `EtcdCluster`:
- elapsed time, or the record's age;
- the recorded pod read as NotFound, absent, or still present;
- a `QuorumHealthy=True`;
- a Member reporting `Ready` or `PodTemplateStale=False`;
- `QuorumLost=Unknown`;
- an operator message saying a human must clear the record. That message
  points here; it is not permission.

#### Serving majority (`QuorumLost=False`)

The quorum serves, for example on two of three members. **Do not start
disaster recovery, and do not pause or unpause the quorum to unstick it.**
While the record stands:
- automatic replacement and membership changes are held, including for
  the recorded member;
- one more member failure can lose the quorum, and nothing automatic will
  respond.

Alert the quorum's owners and escalate.

Read the recorded Pod on its own plane. This tells you what Kubernetes
currently sees, not whether the voter is serving or whether an earlier
delete can still land. `<recorded-plane>` is the context for `dataPlane`:

```sh
kubectl --context <recorded-plane> -n <recorded-namespace> get pod <recorded-podName> \
  -o jsonpath='{.metadata.uid}{" "}{.metadata.deletionTimestamp}{"\n"}'
```

- **Recorded UID, no deletion timestamp:** the original Pod object still
  exists. This is consistent with a hold before deletion (ADR-0056 I1);
  it proves neither that this voter serves nor that a delete is not in
  flight. Do not infer which voter failed from this read.
- **Recorded UID with a deletion timestamp:** the Pod is terminating.
  Keep the hold; this read does not show that another voter can restart.
- **NotFound or a different UID:** the original Pod was not observed at
  that name. This does not establish who removed it, or that its
  replacement is serving. Inspect the replacement's scheduling, volume
  and image-pull events. Restoring its normal prerequisites can let the
  operator prove the recorded voter's return without changing identity,
  TLS material or the Member spec.
- **Plane or API read error:** no Pod observation was obtained. Do not
  treat this as NotFound. Keep the record and escalate.

In both I1 and C1, the recorded member is normally still a voter, so
prerequisite 3 below rules out clearing the record. This runbook gives no
procedure for either case. It stays a maintainer escalation, and the
quorum stays as it is.

#### `Unknown`

STOP. Do not start disaster recovery and do not touch the record. A real
majority loss can hide in this state (ADR-0056 L2), and no documented
recovery path exists for it today. Escalate.

#### From recovery (Step 4 items 2a and 3a)

The `EtcdCluster` stays paused, and the survivor's Member stays unpaused
so it keeps serving. Escalate.

#### What to bring and when a clear may be considered

Escalate to the control-operator maintainers. Bring:
- the saved record;
- the `DriftRolling`, `QuorumLost` and `AutoReplacement` conditions;
- the quorum's Warning events;
- the classification read above, if you took it;
- the Step 3 `etcdctl` output, if you are in recovery.

Clearing the record with human help is a maintainer decision, recorded on
the incident's work item. It is considered only when **all** of these
hold:

1. **Paused.** The `EtcdCluster` is paused (`Paused=True`, the first
   command of Step 2) while the decision is made and the record changed.
   The serving members' Members stay unpaused so they keep serving.
2. **Verified from etcd itself.** The cluster is checked directly, with
   the quorum's own client certificate, as in Step 3:
   - `member list` names exactly the expected voters;
   - `endpoint status` shows them serving with a leader.

   The quorum floor is met by etcd's own answers, never by an operator
   condition or by placements. Do not infer the voter set from
   `status.placement`, `status.knownMembers` or condition text.
3. **Not a voter.** The recorded `member` is not a voter in that list, by
   name or by `raftID`. Compare IDs as text: jq before 1.7 rounds 64-bit
   integers. If the recorded member is a voter, the operator's proof is
   the release path. Do not clear.
4. **Pod gone, by a read that answers.** On the recorded `dataPlane`, a
   read in the recorded `namespace` shows the recorded `podName` is
   NotFound or carries a UID other than `podUID`. A plane that cannot be
   read does not satisfy this. The drift delete carries `podUID` as its
   precondition, so this is what makes a delete issued before a
   controller crash unable to match anything. It is necessary, never
   sufficient: a NotFound read alone permits nothing.
5. **Same record.** The annotation's current value is byte-identical to
   the saved value; no different restart replaced it.
6. **Nothing changed to make a check pass.** No TLS material, advertised
   URL, Member spec (immutable, ADR-0037) or cluster identity was changed
   to make the operator's proof or these checks pass.

Meeting all six makes the record *eligible* for a maintainer decision. It
does not authorize anyone to clear it from this runbook. If any
prerequisite cannot be established, the record stays, and the quorum stays
as it is (paused if it was paused). In particular:
- `QuorumLost=Unknown`, where no recorded roster exists to check against
  (ADR-0056 L2);
- a recorded member that is still a voter (ADR-0056 I1 and C1);
- a survivor whose proof fails on an ID mismatch (ADR-0056 L3).

`make e2e-recovery` does not exercise this section.

## Step 5 — Zero survivors: do NOT improvise

If NO member answers (`QuorumLost=True` with an empty survivor list), no data
is reachable and `--force-new-cluster` has nothing to recover from. Stop;
restoring from an etcd snapshot / Velero-OADp backup is the zero-survivor
path and is not yet designed — tracked in #6. Nothing in this runbook applies.

## Step 6 — Dead management-cluster reclaim (#54, note 25719378)

A management cluster that is PERMANENTLY gone leaves its quorums' identities
on every shared plane: fleet namespaces labelled with its namespace/name, and
AWS target-group/listener residue in the endpoint tier. Only after confirming
the owning management cluster is permanently gone (not paused, not transiently
unreachable — a pausing hub can come back):

1. On each data plane, enumerate the dead hub's identity namespaces:

   ```sh
   kubectl --context <plane> get namespaces -l '
     etcd-multicluster.managed.openshift.io/quorum-namespace=<mgmt-namespace>,
     etcd-multicluster.managed.openshift.io/quorum-name=<quorum>'
   # identities are per (clusterID, namespace, name), ADR-0049: the
   # quorum-uid annotation on the namespace confirms the owning hub
   ```

2. Delete them: the member-operator's per-member finalizers retire the
   projections and claims as the namespaces terminate.

3. In AWS (when the dead hub owned `aws-nlb` quorums), remove the quorum's
   target groups and listeners from the fleet's NLB pool — the operator that
   would have released them is the one that died. They are findable by the
   quorum-identity tags the control operator stamps when it allocates them
   (ADR-0043; `mco-aws-teardown` carries the matching teardown vocabulary).

This reclaim is an administrative act with fleet-wide blast radius: it is
human-verified, one quorum at a time, and never automated.

## Reference

- [ADR-0052](../adr/0052-availability-probing-auto-replacement-and-quorum-loss-recovery.md)
  — the pause semantics, survivor telemetry and safety invariants
- [ADR-0056](../adr/0056-durable-drift-restart-intent-and-pinned-return-proof.md)
  — the drift-restart record, its holds, and the quorum verdicts while it
  stands (Step 0a, Step 4 items 2a and 3a, the escalation)
- [ADR-0005](../adr/0005-learner-only-membership.md) — why recovery is
  manual, permanently
- [ADR-0049](../adr/0049-fleet-scoped-quorum-identity.md) — the fleet
  identity this runbook enumerates
- `harness/e2e/recovery.sh` — the drill that executes this runbook
  verbatim against the kind fleet (`make e2e-recovery`), on the path with
  no drift-restart record only

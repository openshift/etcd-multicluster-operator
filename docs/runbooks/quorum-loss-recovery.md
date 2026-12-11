# Runbook: quorum-loss recovery (`--force-new-cluster`)

Release-blocking procedure for **#21**, decision record
[ADR-0052](../adr/0052-availability-probing-auto-replacement-and-quorum-loss-recovery.md).
Executed verbatim by the `make e2e-recovery` kind drill; any change here is a
change to that drill.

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

Proceed only when `QuorumLost` is `True`. Its message names each answering
survivor (`<member>@<dp> term=<T> index=<I> rev=<R>`) and each unreachable
member; a `QuorumLost` Warning event accompanies the transition. Confirm the
automatic response stood down:

```sh
kubectl -n <mgmt-namespace> get etcdcluster <quorum> -o jsonpath='{.status.conditions[?(@.type=="AutoReplacement")].reason}'
# expected: PausedQuorumLost
```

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

3. Unpause — reverse order, member first:

   ```sh
   kubectl --context <survivor-plane> -n <fleet-namespace> annotate member <survivor-member> \
     etcd-multicluster.managed.openshift.io/paused-
   kubectl -n <mgmt-namespace> annotate etcdcluster <quorum> \
     etcd-multicluster.managed.openshift.io/paused-
   ```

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
- [ADR-0005](../adr/0005-learner-only-membership.md) — why recovery is
  manual, permanently
- [ADR-0049](../adr/0049-fleet-scoped-quorum-identity.md) — the fleet
  identity this runbook enumerates
- `harness/e2e/recovery.sh` — the drill that executes this runbook
  verbatim against the kind fleet (`make e2e-recovery`)

# ADR-0027: Dataplane resource and evacuation semantics

- **Status:** Accepted
- **Date:** 2026-11-08

## Context

Until now an `EtcdCluster` carried its data planes inline:
`spec.dataPlanes[]` held, per plane, a name and the reference to the
kubeconfig Secret that reaches that plane's API (ADR-0014). That put
fleet infrastructure — credentials and topology that belong to the
platform operator — inside every tenant's cluster spec, repeated per
cluster, and gave a plane no identity of its own: nothing could say
"this plane is going away" and nothing could react to it.

A data plane is shared fleet infrastructure and an `EtcdCluster` is a
workload placed on it. Retiring a plane (decommissioning a cloud
region, rebuilding a site) must move every member off it first, using
the replacement flow ADR-0005 and ADR-0021 already proved: join the
replacement as a learner, catch it up, promote it, only then remove the
old member.

Two Kubernetes mechanisms look applicable and need an explicit answer:
`ownerReferences` and finalizers.

## Decision

**A `Dataplane` resource.** `Dataplane` (plural `dataplanes`, short
name `dp`) is a cluster-scoped kind in
`etcd-multicluster.managed.openshift.io/v1alpha1`. The kind is
`Dataplane`, not `DataPlane`: the compound is a single concept, like
`Nodepool` or `Configmap` in naming discussions, and the spelling is
used everywhere — kind, resource, Go types, field names.

- `spec.kubeconfigSecret` (`name`, optional `namespace` defaulting to
  the control operator's namespace, optional `key` defaulting to
  `kubeconfig`) locates the credential. The Secret now sits in a
  platform-owned namespace instead of the cluster's.
- `spec.failureDomain` (optional) names the plane's failure domain.
  *Removed by [ADR-0036](0036-etcdcluster-failure-domain-policy.md) (#8):
  zones are observed into `status.zones`, and the failure-domain policy is
  `EtcdCluster.spec.failureDomain`.*
- `status.conditions` reports `Ready` (the kubeconfig resolves and the
  plane answers with a control-plane node), `Evacuating` and
  `EvacuationBlocked`; `status.members` counts the etcd `Member`s the
  plane hosts, read from the plane itself across every hub. *(Amended by
  #36: it replaced `status.activeClusters`, a per-hub list of
  `namespace/name` capped at 64 entries — at 70 one-member quorums on one
  plane the list overflowed and every Dataplane status write was rejected,
  and two hubs sharing the plane wrote two different lists. Amended by
  [ADR-0048](0048-load-aware-dataplane-and-zone-selection.md) (#53): a
  zoned plane also reports `status.zones[].members`, a per-zone
  breakdown of the same plane-wide count — the load-aware selector's
  zone input.)*

**References, not embedding.** `EtcdCluster.spec.dataplanes` is a list
of `DataplaneReference`, a dedicated struct holding the Dataplane's
`name`. The field has no `Ref` suffix, in line with the OpenShift API
conventions adopted in ADR-0020 (a field names what it holds, not that
it is a reference), and the element type is a specific reference type
rather than a generic `ObjectReference`. The list is `listType=map`
keyed by `name` (duplicates are rejected by the API server), 1 to 3
entries, with the CEL rule `self.members == self.dataplanes.size()`.
`status.knownDataplanes` keeps the quorum's history of planes in the
same shape. Member names stay `<cluster>-<dataplane>`; admission
rejects a combination longer than 63 characters.

**No `ownerReference`.** An `EtcdCluster` has no `ownerReference` to any
`Dataplane`, and the controllers never set one. Owner references drive
garbage collection: with a Dataplane as owner, `kubectl delete
dataplane dp1` would make the garbage collector delete the
`EtcdCluster` — every member on every plane — which is the opposite of
the mobility this resource exists for. The relationship is also
many-to-many (one cluster spans up to three planes; one plane serves
many clusters) and the plane outlives any one tenant, so there is no
single owner. The relationship is a name reference.

**Finalizer-held deletion.** Every `Dataplane` carries the finalizer
`etcd-multicluster.managed.openshift.io/dataplane-evacuation`. When it
is deleted (`deletionTimestamp` set) the Dataplane controller:

1. sets `Evacuating=True`;
2. for each `EtcdCluster` whose `spec.dataplanes` lists it, picks a
   spare Dataplane and swaps the retiring name for the spare's, in
   place, with an optimistic-lock patch. The swap is exactly the
   one-for-one replacement of ADR-0021, so the existing engine does the
   work: learner add, catch-up, promotion, then removal of the old
   member and deletion of its projection;
3. releases the finalizer only when no cluster lists the plane **and**
   no cluster's projection namespace remains on it. The second
   condition is needed because the control operator cleans a retired
   plane's projection through its Dataplane object; the object must
   stay resolvable until that cleanup is done.

A **spare** is a Dataplane that is `Ready`, not itself being deleted,
and not already in the cluster. A spare outside the failure domains the
cluster keeps is preferred; ties break on name so the choice is
deterministic.

**Safety gates.** The controller swaps only a settled, healthy cluster:
`QuorumHealthy=True` for the cluster's current generation, with no
`Scaling` or `Updating` in progress. A second replacement must never
land on top of an unfinished first. With no spare available, it sets
`EvacuationBlocked=True` (reason `NoSpareDataplane`), changes nothing,
and keeps the finalizer: blocking is safe, dropping a member is not.
Registering a spare Dataplane unblocks it without further action. A
cluster that is itself being deleted is left to its own finalizer. A
plane whose API cannot be reached to verify cleanup is not guessed
clean; the finalizer stays.

**Admission.** The validating webhook requires every Dataplane an
`EtcdCluster` newly references to exist and not be deleting. On create
that is every entry; on update only the entries added by the update, so
a cluster mid-evacuation (still listing the retiring plane) can still
take unrelated updates and its own finalizer changes. The ADR-0021 rule
stays: at the same size, at most one plane may be swapped per update.

## Consequences

+ Fleet credentials and failure domains are declared once, by the
  platform operator, and referenced by name; cluster specs no longer
  carry Secret references.
+ Retiring a plane is one `kubectl delete dataplane`; members move off
  by the same add-then-remove flow as any replacement, with no write
  failures. The harness proves it: the e2e `replace` suite deletes a
  member's Dataplane under a live writer and asserts the spare takes
  over, join-first ordering, finalizer release, and zero failed writes.
+ Deleting a Dataplane can never cascade into deleting a cluster.
− This is a breaking change to `v1alpha1`: `spec.dataPlanes[]` (with
  its embedded `kubeconfigSecret`) becomes `spec.dataplanes[]` of
  names, and `status.knownDataPlanes` becomes `status.knownDataplanes`.
  Existing clusters and their kubeconfig Secrets must be re-expressed
  as Dataplane objects. The per-member status fields (`dataPlane` in
  `memberStatuses` and `knownMembers`) keep their names.
− A cluster that is not healthy is not evacuated. In particular, a
  Dataplane whose API is down while the cluster runs degraded stays
  blocked in `Evacuating`; that case is recovered by the manual swap of
  ADR-0021 (edit `spec.dataplanes`), after which the finalizer
  releases. Evacuation is deliberately never faster than safety.
− A Dataplane whose cleanup cannot be verified (unreachable, kubeconfig
  Secret gone) holds its finalizer indefinitely; the escape hatch is
  removing the finalizer by hand, accepting that the projection may be
  orphaned on that plane.
− With three data planes and a three-member cluster, a spare is a
  fourth plane. Evacuating a plane from a cluster that already spans
  every registered plane is blocked until one is registered.
− `Ready` is a periodic probe (every 30 seconds), so a spare
  registered or recovered just before an evacuation may not qualify
  until the next probe.

#!/usr/bin/env bash
# E2E suite: pvc — cluster1 runs on real persistent volumes (#13,
# ADR-0032). The suite patches every Dataplane with a `data` claim
# template on kind's default StorageClass (local-path, the only real
# provisioner in the harness) instead of relying on the hostPath default,
# so the kind registry stays template-free outside this run. It proves
# every member is PVC-backed end to end — Bound claim, provisioned PV,
# pod mount, unpinned pod, Local traffic policy, and the projected
# Member carrying the template with an empty dataDir — then exercises an
# in-place act (#47: a patch-class move; every claim is retained and
# adopted by its successor Member, no snapshot apply) and one replace act
# to prove create-time stamping on a member that did not exist when the
# quorum formed, and asserts the claims are deleted with their members.
# Witness W1 (#56, ADR-0050 H3) then runs a one-member PVC-backed quorum
# through an in-place step with the control operator force-killed mid-step,
# and proves the lone voter replays its own retained WAL.
# Self-contained: creates and removes its own quorums.
set -euo pipefail
# The helper path is resolved at runtime, as in every suite here.
# shellcheck source=lib.sh disable=SC1091
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# The rendered quorum CR (deploy.sh templates the mgmt node IP into
# spec.endpoint; the checked-in sample cannot carry a dynamic address).
RENDERED="$ROOT/state/cluster1.yaml"
[ -f "$RENDERED" ] || fail "quorum template not rendered — run 'make deploy' first"

# kind's default StorageClass: rancher.io/local-path, WaitForFirstConsumer
# (so a claim binds when the member pod first schedules), reclaimPolicy
# Delete (so the volume directory goes with the claim).
STORAGE_CLASS="standard"
PVC_SIZE="1Gi"
# The member operator mounts the data claim at the in-pod data directory;
# no host path is involved for a PVC-backed member (ADR-0032 B2).
DATA_PATH="/var/lib/etcd-member"
# cluster1's planes plus dp4, the spare the replace act lands on.
PLANES=(dp1 dp2 dp3 dp4)
# W1's one-member quorum (#56): its own name, so its own fleet identity and
# plane namespace — never cluster1's cached quorum_ns (#54).
SINGLE="${QUORUM_NAME}-single"

# volume_templates_patch — the merge patch the suite stamps on a Dataplane:
# the same shape as aws/manifests/dataplane-volume-templates.yaml,
# adapted to kind's local-path class.
volume_templates_patch() {
  printf '{"spec":{"volumeClaimTemplates":[{"name":"data","spec":{"accessModes":["ReadWriteOnce"],"storageClassName":"%s","resources":{"requests":{"storage":"%s"}}}}]}}' \
    "$STORAGE_CLASS" "$PVC_SIZE"
}

patch_planes() {
  local dp
  for dp in "${PLANES[@]}"; do
    kubectl --context "$MGMT" patch dataplane "$dp" --type=merge \
      -p "$(volume_templates_patch)" >/dev/null
  done
  log "Dataplanes ${PLANES[*]} carry a $STORAGE_CLASS data claim template"
}

# unpatch_planes — merge-patch the field away (null removes it), leaving
# the kind registry as deploy.sh wrote it: hostPath default, no templates.
unpatch_planes() {
  local dp
  for dp in "${PLANES[@]}"; do
    kubectl --context "$MGMT" patch dataplane "$dp" --type=merge \
      -p '{"spec":{"volumeClaimTemplates":null}}' >/dev/null 2>&1 || true
  done
}
# The suite owns the patch: a failed or interrupted run must not leave the
# fleet PVC-backed for the hostPath suites that follow.
trap unpatch_planes EXIT

# --- helpers --------------------------------------------------------------
# dpk <dp> <kubectl args...> — kubectl against a plane's quorum namespace
dpk() {
  local dp="$1"; shift
  kubectl --context "$(kctx "$dp")" -n "$(quorum_ns)" "$@"
}

member_pvc_bound() { # <dp> <claim> — Bound on the suite's StorageClass
  local phase class
  phase="$(dpk "$1" get pvc "$2" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  class="$(dpk "$1" get pvc "$2" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
  [ "$phase" = Bound ] && [ "$class" = "$STORAGE_CLASS" ]
}

pvc_has_provisioned_pv() { # <dp> <claim> — a real PV exists and is Bound
  local pv
  pv="$(dpk "$1" get pvc "$2" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  [ -n "$pv" ] || return 1
  [ "$(kubectl --context "$(kctx "$1")" get pv "$pv" -o jsonpath='{.status.phase}' 2>/dev/null || true)" = Bound ]
}

pvc_owned_by_member() { # <dp> <claim> <member> — controller ownerRef to the Member
  dpk "$1" get pvc "$2" -o json | jq -e --arg m "$3" \
    'any(.metadata.ownerReferences[]?; .kind == "Member" and .name == $m and .controller == true)' >/dev/null
}

pod_mounts_claim() { # <dp> <pod> <claim> — etcd container mounts the claim at DATA_PATH
  dpk "$1" get pod "$2" -o json | jq -e --arg path "$DATA_PATH" --arg claim "$3" '
    .spec as $s
    | [ $s.containers[]? | select(.name == "etcd") | .volumeMounts[]?
        | select(.mountPath == $path) | .name ] as $mounted
    | [ $s.volumes[]? | select(.persistentVolumeClaim.claimName == $claim) | .name ] as $claims
    | any($mounted[]; . as $n | any($claims[]; . == $n))' >/dev/null
}

pod_uses_no_hostpath() { # <dp> <pod> — the data volume is the claim, not a host path
  dpk "$1" get pod "$2" -o json | jq -e \
    '[.spec.volumes[]? | select(.hostPath != null)] | length == 0' >/dev/null
}

pod_is_unpinned() { # <dp> <pod> — PVC members carry no hostname nodeSelector
  dpk "$1" get pod "$2" -o json | jq -e \
    '(.spec.nodeSelector // {}) | has("kubernetes.io/hostname") | not' >/dev/null
}

service_local_policy() { # <dp> <service> — the address is the pod's own node IP (ADR-0036)
  [ "$(dpk "$1" get service "$2" -o jsonpath='{.spec.externalTrafficPolicy}' 2>/dev/null || true)" = Local ]
}

member_stamped_with_template() { # <dp> <member> — projection carried the template, dataDir empty
  dpk "$1" get member "$2" -o json | jq -e --arg class "$STORAGE_CLASS" '
    (.spec.volumeClaimTemplates | length) == 1
    and .spec.volumeClaimTemplates[0].name == "data"
    and .spec.volumeClaimTemplates[0].spec.storageClassName == $class
    and (.spec.dataDir // "") == ""' >/dev/null
}

peer_san_check_on() { # <dp> <member> — no peer SAN skip flag anywhere in the pod (ADR-0036)
  dpk "$1" get pod "$2" -o json | jq -e \
    '[.spec.containers[]? | select(.name == "etcd") | ((.args // []) + (.command // []))[]
      | select(contains("skip-client-san"))] | length == 0' >/dev/null
}

dataplane_stamped() { # <dp> — the Dataplane carries the suite's data template
  [ "$(kubectl --context "$MGMT" get dataplane "$1" -o jsonpath='{.spec.volumeClaimTemplates[0].name}' 2>/dev/null || true)" = data ] &&
  [ "$(kubectl --context "$MGMT" get dataplane "$1" -o jsonpath='{.spec.volumeClaimTemplates[0].spec.storageClassName}' 2>/dev/null || true)" = "$STORAGE_CLASS" ]
}

pod_running() { # <dp> <pod>
  [ "$(dpk "$1" get pod "$2" -o jsonpath='{.status.phase}' 2>/dev/null || true)" = Running ]
}

quorum_healthy_on() { # <timeout> <plane...> — QuorumHealthy with exactly these planes
  local timeout="$1"; shift
  local expected
  expected="$(printf '%s\n' "$@" | sort | tr '\n' ' ' | sed 's/ $//')"
  wait_for "quorum healthy on {$expected}" "$timeout" bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.memberStatuses[*].dataPlane}' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ \$//')\" = '$expected' ]"
}

# --- clean slate ----------------------------------------------------------
# A standing quorum holds a VIP listener port and a projected namespace;
# suites expect a clean fleet (the create-suite convention, extended to
# every EtcdCluster so cluster1 keeps listener index 0).
standing="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)"
if [ -n "$standing" ]; then
  log "deleting standing EtcdClusters: $(echo "$standing" | tr '\n' ' ')"
  # shellcheck disable=SC2086 # one object name per word
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete $standing --wait=false >/dev/null
  wait_for "standing EtcdClusters removed" 180 \
    bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdclusters -o name 2>/dev/null)\" ]"
fi
# An interrupted earlier run can outlive its CR, and without the CR there is no
# identity to resolve: find the stale projection by the ownership labels the
# control operator stamps on it (#54, ADR-0049).
STALE=""
for dp in "${DATA_PLANES[@]}"; do
  for q in "$QUORUM_NAME" "$SINGLE"; do
    while read -r ns; do
      [ -n "$ns" ] || continue
      log "removing stale namespace $ns on $dp"
      kubectl --context "$(kctx "$dp")" delete namespace "$ns" --wait=false >/dev/null
      STALE="$STALE $dp/$ns"
    done < <(kubectl --context "$(kctx "$dp")" get namespace \
      -l "etcd-multicluster.managed.openshift.io/quorum-namespace=$QUORUM_NAMESPACE,etcd-multicluster.managed.openshift.io/quorum-name=$q" \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
  done
done
# The names just deleted are the ones to wait out; a fresh run resolves its own
# identity from its own CR once it exists.
for entry in $STALE; do
  dp="${entry%%/*}"; ns="${entry#*/}"
  wait_for "stale namespace $ns gone on $dp" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$ns' 2>/dev/null"
done

# --- preconditions: the harness default and the provisioner ---------------
for dp in "${PLANES[@]}"; do
  assert "StorageClass $STORAGE_CLASS exists on $dp" \
    kubectl --context "$(kctx "$dp")" get storageclass "$STORAGE_CLASS"
  assert "Dataplane $dp is template-free before the suite" \
    bash -c "[ -z \"\$(kubectl --context $MGMT get dataplane '$dp' -o jsonpath='{.spec.volumeClaimTemplates}')\" ]"
done

# --- stamp the Dataplanes, then form the quorum ---------------------------
patch_planes
for dp in "${PLANES[@]}"; do
  assert "Dataplane $dp carries the $STORAGE_CLASS data claim template" dataplane_stamped "$dp"
done

log "applying EtcdCluster $QUORUM_NAME (PVC-backed members)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f "$RENDERED" >/dev/null

# Longer than create.sh's 300s: first-use binding also provisions a volume.
wait_for "QuorumHealthy=True" 420 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# --- assertions: every member is PVC-backed end to end --------------------
CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"
# The spec declares no port (#36, ADR-0043): the operator's pick is
# published in status.endpoint.
ENDPOINT="$(quorum_endpoint "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
assert "status.endpoint is on the VIP host $(vip_host) (got $ENDPOINT)" \
  test "$(url_host "$ENDPOINT")" = "$(vip_host)"
assert "status.endpoint port is in $VIP_PORT_FIRST-$VIP_PORT_LAST and unique among live quorums (got $(url_port "$ENDPOINT"))" \
  endpoint_port_ok "$QUORUM_NAMESPACE" "$QUORUM_NAME"

# Placement is the control operator's (#42, ADR-0039): the member set is
# read from status.placement.current; a member's name carries the -a/-b
# suffix (ND11) and names its claim (<member>-data).
while read -r dp member; do
  [ -n "$member" ] || continue
  claim="$member-data"
  assert "Member $member exists on $dp" dpk "$dp" get member "$member"
  assert "member pod $member is Running on $dp" pod_running "$dp" "$member"
  assert "$member has a Bound PVC $claim on $STORAGE_CLASS" member_pvc_bound "$dp" "$claim"
  assert "PVC $claim is backed by a Bound provisioned PV" pvc_has_provisioned_pv "$dp" "$claim"
  assert "PVC $claim is owned by Member $member" pvc_owned_by_member "$dp" "$claim" "$member"
  assert "member pod $member mounts $claim at $DATA_PATH" pod_mounts_claim "$dp" "$member" "$claim"
  assert "member pod $member carries no hostPath volume" pod_uses_no_hostpath "$dp" "$member"
  assert "member pod $member carries no hostname nodeSelector" pod_is_unpinned "$dp" "$member"
  assert "member Service $member uses externalTrafficPolicy Local" \
    service_local_policy "$dp" "$member"
  assert "member pod $member has the peer SAN check on (no skip flag)" \
    peer_san_check_on "$dp" "$member"
  assert "member $member advertises its pod's node IP" \
    member_address_ok "$dp" "$(quorum_ns)" "$member"
  assert "projected Member $member carries the data template with an empty dataDir" \
    member_stamped_with_template "$dp" "$member"
done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")

# The quorum itself serves from those claims (mTLS, as create.sh proves
# for the hostPath default).
MEMBERS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json)"
assert_placement "PVC launch"
assert "member list has exactly 3 voters" \
  bash -c "[ \"\$(echo '$MEMBERS' | jq '.members | length')\" = 3 ] &&
           [ \"\$(echo '$MEMBERS' | jq '[.members[] | select(.isLearner)] | length')\" = 0 ]"
healthy_count="$(etcd_client "$CERTDIR" "$ENDPOINTS" endpoint health --cluster 2>/dev/null | grep -c 'is healthy' || true)"
assert "all 3 endpoints healthy (got $healthy_count)" test "$healthy_count" -eq 3
etcd_client "$CERTDIR" "$ENDPOINTS" put e2e-pvc "ok-$$" >/dev/null
roundtrip="$(etcd_client "$CERTDIR" "$ENDPOINTS" get e2e-pvc --print-value-only)"
assert "put/get roundtrip over mTLS (got '$roundtrip')" test "$roundtrip" = "ok-$$"

# --- in-place act (#47, ADR-0040): a patch-class move on PVC-backed members --
# The kind proof of the claim-retention contract, ahead of the AWS gp3 run.
# The move is declared on the 4.20 RESPIN reference of the SAME digest
# (delivered 4.20.0 -> 4.20.19; ADR-0038 ND7): the measured etcd line does
# not change, so the control operator restarts every member IN PLACE — it
# deletes the Member, the member operator RETAINS its data claim (the
# retained-for marker, set while the Member is gone and cleared on
# adoption), and the successor Member of the same name ADOPTS that claim and
# replays its own WAL. Retention is therefore witnessed in its end state:
# the claim keeps its name AND its UID (never recreated), is controlled by
# the successor's UID (not the predecessor's), carries no retained-for
# marker, and the member IDs and logs show a WAL replay, not a snapshot.
# The writer rides the VIP (the one stable endpoint) and may fail at most 3
# puts per member restart window.
curl -sf -o /dev/null \
  -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json' \
  "http://$(registry_api):5000/v2/etcd-operand-respin/manifests/$ETCD_IMAGE_V0_DIGEST" \
  || fail "respin $ETCD_IMAGE_V0_DIGEST not published — run 'make images' first (scripts/kind/registry.sh respin)"
IP_IMAGE="$ETCD_IMAGE_V0_RESPIN"
IP_DELIVERED="$ETCD_DELIVERED_PATCH"
IP_RETAINED_ANN="etcd-multicluster.managed.openshift.io/retained-for"

# inplace_snapshot — "<member> <member-uid> <claim> <claim-uid> <claim-owner-uid>"
# per settled member, sorted. The two UIDs witness the successor (a NEW
# Member object) and the retention (the SAME claim object).
inplace_snapshot() {
  local dp member claim
  while read -r dp member; do
    [ -n "$member" ] || continue
    claim="$member-data"
    printf '%s %s %s %s %s\n' "$member" \
      "$(dpk "$dp" get member "$member" -o jsonpath='{.metadata.uid}')" \
      "$claim" \
      "$(dpk "$dp" get pvc "$claim" -o jsonpath='{.metadata.uid}')" \
      "$(dpk "$dp" get pvc "$claim" -o json \
          | jq -r '[.metadata.ownerReferences[]? | select(.kind == "Member") | .uid] | first // "-"')"
  done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME") | sort
}
# snap_col <snapshot> <n> — one column of a snapshot, in member order
snap_col() { awk -v n="$2" '{print $n}' <<< "$1"; }
# changed_per_member <before> <after> <n> — column n differs for EVERY member
# (same member order: the names are the sort key)
changed_per_member() {
  local b a
  [ "$(snap_col "$1" 1)" = "$(snap_col "$2" 1)" ] || return 1
  [ -n "$(snap_col "$1" "$3")" ] || return 1
  while read -r b a; do [ "$b" != "$a" ] || return 1; done \
    < <(paste -d' ' <(snap_col "$1" "$3") <(snap_col "$2" "$3"))
}
# unchanged_per_member <before> <after> <n> — column n is identical for every member
unchanged_per_member() {
  [ -n "$(snap_col "$1" "$3")" ] && [ "$(snap_col "$1" "$3")" = "$(snap_col "$2" "$3")" ]
}
# adopted_by_successor <after> — every claim's controlling owner is the
# successor Member (the member UID in column 2), not a predecessor
adopted_by_successor() {
  local mu owner
  [ -n "$1" ] || return 1
  while read -r _ mu _ _ owner; do [ "$mu" = "$owner" ] || return 1; done <<< "$1"
}
# claims_unmarked <plane-member lines> — no claim still carries retained-for
claims_unmarked() {
  local dp member
  while read -r dp member; do
    [ -n "$member" ] || continue
    dpk "$dp" get pvc "$member-data" -o json \
      | jq -e --arg a "$IP_RETAINED_ANN" '(.metadata.annotations // {}) | has($a) | not' >/dev/null || return 1
  done <<< "$1"
}
no_snapshot_in_logs() { # <since> — a WAL replay, never a peer snapshot (the update.sh negative witness)
  local dp member hits
  while read -r dp member; do
    [ -n "$member" ] || continue
    hits="$(dpk "$dp" logs "$member" -c etcd --since-time="$1" 2>/dev/null \
      | grep -ciE 'fetching snapshot|recovering from snapshot|snapshot received' || true)"
    [ "$hits" = 0 ] || return 1
  done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")
}
ids_of() { etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json | jq -r '.members[].ID' | sort | paste -sd, -; }

IP_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
IP_BEFORE="$(inplace_snapshot)"
IP_BEFORE_IDS="$(ids_of)"
IP_BEFORE_PLANES="$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME" | tr ' ' '\n' | sort | paste -sd, -)"
IP_MEMBERS="$(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
assert "before the move the snapshot holds one row per member (3)" \
  test "$(printf '%s\n' "$IP_BEFORE" | grep -c . || true)" = 3

wait_for "EndpointReady=True (VIP listener serves)" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"EndpointReady\")].status}')\" = True ]"
IP_RESULTS="$(mktemp /tmp/quorum-pvc-inplace-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$ENDPOINT" "$IP_RESULTS" &
IP_WRITER_PID=$!
trap 'kill -TERM "${IP_WRITER_PID:-}" 2>/dev/null || true; unpatch_planes' EXIT
log "in-place act: declaring ${IP_IMAGE##*@} (respin) / delivered $IP_DELIVERED; writer on the VIP started (pid $IP_WRITER_PID)"
sleep 5 # a few acknowledged writes before the move
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
  -p "{\"spec\":{\"image\":\"$IP_IMAGE\",\"deliveredVersion\":\"$IP_DELIVERED\"}}" >/dev/null
wait_for "appliedImage and appliedVersion advanced to the respin / $IP_DELIVERED" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.appliedImage}')\" = '$IP_IMAGE' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.appliedVersion}')\" = '$IP_DELIVERED' ]"
wait_for "QuorumHealthy=True after the in-place move" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"

IP_AFTER="$(inplace_snapshot)"
assert "in-place: appliedImage advanced to the respin reference" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.appliedImage}')\" = '$IP_IMAGE' ]"
assert "in-place: appliedVersion advanced to $IP_DELIVERED" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.appliedVersion}')\" = '$IP_DELIVERED' ]"
assert "in-place: every Member was replaced by a successor (same name, new UID)" \
  changed_per_member "$IP_BEFORE" "$IP_AFTER" 2
assert "in-place: every data claim kept its NAME (retained, <member>-data)" \
  unchanged_per_member "$IP_BEFORE" "$IP_AFTER" 3
assert "in-place: every data claim kept its UID (the same claim object, never recreated)" \
  unchanged_per_member "$IP_BEFORE" "$IP_AFTER" 4
assert "in-place: every claim is ADOPTED by the successor Member (controller owner is the new UID)" \
  adopted_by_successor "$IP_AFTER"
assert "in-place: no claim still carries the retained-for marker (adoption cleared it)" \
  claims_unmarked "$IP_MEMBERS"
assert "in-place: member IDs unchanged (a restart, not a replacement)" \
  test -n "$IP_BEFORE_IDS" -a "$IP_BEFORE_IDS" = "$(ids_of)"
assert "in-place: status.placement planes unchanged (no move)" \
  test "$IP_BEFORE_PLANES" = "$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME" | tr ' ' '\n' | sort | paste -sd, -)"
assert "in-place: every member replayed its own WAL (no snapshot apply in any member log)" \
  no_snapshot_in_logs "$IP_SINCE"
assert_placement "after the in-place move"

kill -TERM "$IP_WRITER_PID" 2>/dev/null || true
wait "$IP_WRITER_PID" 2>/dev/null || true
IP_WRITER_PID=""
trap unpatch_planes EXIT
IP_WRITES="$(grep -o 'writes=[0-9]*' "$IP_RESULTS" | cut -d= -f2 || true)"
IP_FAILURES="$(grep -c write-failure "$IP_RESULTS" || true)"
IP_LAST="$(grep -o 'last=[0-9]*' "$IP_RESULTS" | cut -d= -f2 || true)"
log "in-place writer finished: writes=${IP_WRITES:-0} failures=${IP_FAILURES:-0} last=${IP_LAST:-?}"
assert "in-place: the writer made progress through the roll (${IP_WRITES:-0} writes)" \
  test "${IP_WRITES:-0}" -gt 20
assert "in-place: writer failures bounded, at most 3 per member restart window (got ${IP_FAILURES:-0} over 3 windows)" \
  test "${IP_FAILURES:-0}" -le 9
IP_FINAL="$(etcd_client "$CERTDIR" "$ENDPOINTS" get counter --print-value-only)"
assert "in-place: data durable across the roll (counter '$IP_FINAL' >= last acknowledged '${IP_LAST:-?}')" \
  test "${IP_FINAL:-0}" -ge "${IP_LAST:-0}"
rm -f "$IP_RESULTS"

# --- replace act: a member created after the template rollout -------------
# The move is a Dataplane deletion (#42, ADR-0039): the finalizer
# evacuates the retiree onto the free plane, and the new member must be
# born PVC-backed (create-time stamping on a member that did not exist
# when the quorum formed).
IFS=' ' read -r -a CURRENT <<< "$(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
[ "${#CURRENT[@]}" -eq 3 ] || { echo "precondition: cluster1 must have 3 members (has ${#CURRENT[@]})" >&2; exit 2; }
REPLACEMENT=""
for dp in "${DATA_PLANES[@]}"; do
  if ! printf '%s\n' "${CURRENT[@]}" | grep -qx "$dp"; then REPLACEMENT="$dp"; break; fi
done
[ -n "$REPLACEMENT" ] || { echo "precondition: a free data plane must exist" >&2; exit 2; }
RETIREE="${CURRENT[$((${#CURRENT[@]} - 1))]}"
[ "$RETIREE" != "$REPLACEMENT" ] || { echo "precondition: retiree and replacement differ" >&2; exit 2; }
RETIREE_MEMBER="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath="{.status.placement.current[?(@.name==\"$RETIREE\")].member}")"
RETIRED_CLAIM="$RETIREE_MEMBER-data"
log "retiring $RETIREE_MEMBER on $RETIREE by deleting its Dataplane (onto $REPLACEMENT)"

RESULTS="$(mktemp /tmp/quorum-pvc-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$ENDPOINTS" "$RESULTS" &
WRITER_PID=$!
trap 'kill -TERM "${WRITER_PID:-}" 2>/dev/null || true; unpatch_planes' EXIT
log "writer started (pid $WRITER_PID)"

# The replacement member does not exist yet, so neither does its claim —
# that is what makes the Bound claim asserted below a NEW one. Its name
# is minted by the selector and published in status.placement.target.
kubectl --context "$MGMT" delete dataplane "$RETIREE" --wait=false >/dev/null
NEW_SET=()
for dp in "${CURRENT[@]}"; do
  [ "$dp" != "$RETIREE" ] && NEW_SET+=("$dp")
done
NEW_SET+=("$REPLACEMENT")
quorum_healthy_on 600 "${NEW_SET[@]}"
NEW_MEMBER="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath="{.status.placement.current[?(@.name==\"$REPLACEMENT\")].member}")"
[ -n "$NEW_MEMBER" ] || fail "no member placed on $REPLACEMENT after the evacuation"
NEW_CLAIM="$NEW_MEMBER-data"
assert "the replacement's name is freshly minted ($NEW_MEMBER, distinct from the retiree's $RETIREE_MEMBER), so its claim is new" \
  test "$NEW_MEMBER" != "$RETIREE_MEMBER"

wait_for "member pod $NEW_MEMBER Running" 300 pod_running "$REPLACEMENT" "$NEW_MEMBER"
assert "replacement $NEW_MEMBER came up on a NEW Bound PVC $NEW_CLAIM ($STORAGE_CLASS)" \
  member_pvc_bound "$REPLACEMENT" "$NEW_CLAIM"
assert "replacement PVC $NEW_CLAIM is backed by a Bound provisioned PV" \
  pvc_has_provisioned_pv "$REPLACEMENT" "$NEW_CLAIM"
assert "replacement pod $NEW_MEMBER mounts $NEW_CLAIM at $DATA_PATH" \
  pod_mounts_claim "$REPLACEMENT" "$NEW_MEMBER" "$NEW_CLAIM"
assert "replacement pod $NEW_MEMBER carries no hostPath volume" \
  pod_uses_no_hostpath "$REPLACEMENT" "$NEW_MEMBER"
assert "replacement pod $NEW_MEMBER carries no hostname nodeSelector" \
  pod_is_unpinned "$REPLACEMENT" "$NEW_MEMBER"
assert "replacement Service $NEW_MEMBER uses externalTrafficPolicy Local" \
  service_local_policy "$REPLACEMENT" "$NEW_MEMBER"
assert "replacement pod $NEW_MEMBER has the peer SAN check on (no skip flag)" \
  peer_san_check_on "$REPLACEMENT" "$NEW_MEMBER"
assert "replacement member $NEW_MEMBER advertises its pod's node IP" \
  member_address_ok "$REPLACEMENT" "$(quorum_ns)" "$NEW_MEMBER"
assert "projected replacement Member $NEW_MEMBER carries the data template with an empty dataDir" \
  member_stamped_with_template "$REPLACEMENT" "$NEW_MEMBER"
# The finalizer releases on the drain pass AFTER the last member and
# projection left the plane — bounded wait first, the S1 shape
# (update.sh); asserting cold raced that pass once already.
wait_for "Dataplane $RETIREE gone (finalizer released)" 300 \
  bash -c "! kubectl --context $MGMT get dataplane '$RETIREE' 2>/dev/null"
assert "Dataplane $RETIREE is gone after its finalizer released" \
  bash -c "! kubectl --context $MGMT get dataplane '$RETIREE' 2>/dev/null"

# The retiree's projection and claim go with its Member (cleanup finalizer:
# a PVC member's claims are deleted with it; no cleaner pod runs, ADR-0050).
wait_for "retired plane $RETIREE projection gone" "$CLEANUP_BUDGET_S" \
  bash -c "! kubectl --context $(kctx "$RETIREE") get namespace '$(quorum_ns)' 2>/dev/null"
assert "retired member's claim $RETIRED_CLAIM is gone with its member" \
  bash -c "! kubectl --context $(kctx "$RETIREE") -n $QUORUM_NAMESPACE get pvc '$RETIRED_CLAIM' 2>/dev/null"

LIVE_EP="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"
VOTERS="$(etcd_client "$CERTDIR" "$LIVE_EP" member list -w json)"
assert_placement "after the PVC replacement onto $REPLACEMENT"
assert "replacement joined as voter on $REPLACEMENT, retiree $RETIREE_MEMBER gone" \
  bash -c "echo '$VOTERS' | jq -e '(.members | length) == 3 and ([.members[].name] | contains([\"$NEW_MEMBER\"])) and ([.members[].name | contains(\"$RETIREE_MEMBER\")] | any) | not' >/dev/null"
assert "no learners remain" \
  bash -c "echo '$VOTERS' | jq -e '[.members[] | select(.isLearner == true)] | length == 0' >/dev/null"

# Re-register the retired plane so the fleet (and a rerun) finds all four
# Dataplanes as deploy.sh left them; the restored plane carries no claim
# template (the kind registry is template-free), which the teardown's
# template-removed assertions then confirm.
"$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$RETIREE" >/dev/null

kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITER_PID=""
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2)"
FAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2)"
LAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2)"
log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"
assert "writer made progress through the replace act (${WRITES:-0} writes)" \
  test "${WRITES:-0}" -gt 20
assert "write failures bounded during the replace act (${FAILURES:-unknown})" \
  bash -c "[ '${FAILURES:-99}' -le 3 ]"
FINAL="$(etcd_client "$CERTDIR" "$LIVE_EP" get counter --print-value-only)"
assert "data durable across the replace act (got '$FINAL', >= '${LAST:-?}')" \
  test "$FINAL" -ge "${LAST:-0}"

# --- W1 (#56, ADR-0050 H3): control operator killed mid in-place step -----
# A one-member PVC-backed quorum takes an acknowledged write, is patched to
# the respin reference (a patch-class, in-place move), and the control
# operator pod is force-deleted the moment the step is seen in flight: the
# in-place intent on the EtcdCluster, the predecessor's retainData latch, or
# its deletion. Before ADR-0050 a restart between the delete and the
# successor's create let the projection recreate a plain shell without
# replaced-from, and the member's data wipe deleted the retained WAL. With a
# lone voter there is no peer to recover from, so the sentinel surviving is
# the proof that the successor replayed its own retained WAL. Runs while
# the Dataplanes still carry the data template (before the teardown's
# unpatch) and in its own fleet namespace, so cluster1 is not touched.
CONTROL_NS="etcd-multicluster-operator"            # scripts/kind/deploy.sh
CONTROL_DEPLOY="etcd-multicluster-operator-controller-manager"
CONTROL_SELECTOR="control-plane=controller-manager"
INTENT_ANN="etcd-multicluster.managed.openshift.io/in-place-intent"
REPLACED_FROM_ANN="etcd-multicluster.managed.openshift.io/replaced-from"
SENTINEL_KEY="e2e-56-sentinel"
SENTINEL="wal-survived-$$"

cleanup_single() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$SINGLE" \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap 'cleanup_single; unpatch_planes' EXIT

# The replace act restored the retired plane template-free; stamp every
# plane again so the single member is PVC-backed wherever it lands
# (templates are create-time only: cluster1's live members are unaffected).
patch_planes
for dp in "${PLANES[@]}"; do
  assert "W1: Dataplane $dp carries the $STORAGE_CLASS data claim template" dataplane_stamped "$dp"
done

log "W1: creating one-member PVC-backed quorum $SINGLE"
sed -e "s/^  name: $QUORUM_NAME\$/  name: $SINGLE/" -e "s/^  members: 3\$/  members: 1/" \
    -e "s|^  image: .*|  image: $ETCD_IMAGE_V0|" \
    -e "s|^  deliveredVersion: .*|  deliveredVersion: \"$ETCD_DELIVERED_V0\"|" "$RENDERED" \
  | kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null
wait_for "W1: $SINGLE QuorumHealthy=True" 420 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $SINGLE \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

SINGLE_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$SINGLE")"
[ -n "$SINGLE_NS" ] || fail "W1: $SINGLE published no fleet identity"
read -r SINGLE_DP SINGLE_MEMBER <<< "$(placement_members "$QUORUM_NAMESPACE" "$SINGLE")"
[ -n "${SINGLE_MEMBER:-}" ] || fail "W1: $SINGLE has no settled member in status.placement.current"
SINGLE_CLAIM="$SINGLE_MEMBER-data"
SINGLE_CERT="$(QUORUM_NAME="$SINGLE" client_cert_dir)"
log "W1: $SINGLE runs $SINGLE_MEMBER on $SINGLE_DP in $SINGLE_NS"

# sk <kubectl args...> — kubectl against the single member's plane namespace
sk() { kubectl --context "$(kctx "$SINGLE_DP")" -n "$SINGLE_NS" "$@"; }
single_spec() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$SINGLE" -o "jsonpath=$1"
}
single_eps() { single_spec '{.status.endpoints[*]}'; }
single_healthy() { [ "$(single_spec '{.status.conditions[?(@.type=="QuorumHealthy")].status}')" = True ]; }
# single_member_id — the lone voter's etcd member ID, in etcdctl's own hex
# form (no JSON number round-trip to lose precision)
single_member_id() { etcd_client "$SINGLE_CERT" "$(single_eps)" member list | cut -d, -f1; }
single_voters() { etcd_client "$SINGLE_CERT" "$(single_eps)" member list -w json | jq '.members | length'; }
sentinel_ok() {
  [ "$(etcd_client "$SINGLE_CERT" "$(single_eps)" get "$SENTINEL_KEY" --print-value-only)" = "$SENTINEL" ]
}
single_claim_pvc_backed() {
  [ "$(sk get pvc "$SINGLE_CLAIM" -o jsonpath='{.status.phase}/{.spec.storageClassName}' 2>/dev/null || true)" = "Bound/$STORAGE_CLASS" ]
}
intent_present() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$SINGLE" -o json \
    | jq -e --arg a "$INTENT_ANN" '(.metadata.annotations // {}) | has($a)' >/dev/null
}
intent_absent() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$SINGLE" -o json \
    | jq -e --arg a "$INTENT_ANN" '(.metadata.annotations // {}) | has($a) | not' >/dev/null
}
single_member_ann() { # <annotation> — its value on the single Member, or ""
  sk get member "$SINGLE_MEMBER" -o json | jq -r --arg a "$1" '.metadata.annotations[$a] // ""'
}
single_claim_owner() { # the UID of the claim's controlling Member, or ""
  sk get pvc "$SINGLE_CLAIM" -o json \
    | jq -r '[.metadata.ownerReferences[]? | select(.kind == "Member" and .controller == true) | .uid] | first // ""'
}
single_claim_unmarked() { # none of the three retention annotations remain
  sk get pvc "$SINGLE_CLAIM" -o json | jq -e '(.metadata.annotations // {}) as $a
    | ["etcd-multicluster.managed.openshift.io/retained-for",
       "etcd-multicluster.managed.openshift.io/retained-at",
       "etcd-multicluster.managed.openshift.io/retained-from-uid"]
    | all(. as $k | $a | has($k) | not)' >/dev/null
}
# single_pod_restricted_shape — no hostPath volume, and runAsUser set nowhere
# (pod, containers, init containers): the restricted-v2 shape (ADR-0050 H4)
single_pod_restricted_shape() {
  sk get pod "$SINGLE_MEMBER" -o json | jq -e '
    ([.spec.volumes[]? | select(.hostPath != null)] | length == 0)
    and ([.spec.securityContext.runAsUser?,
          ((.spec.containers[]?, .spec.initContainers[]?) | .securityContext.runAsUser?)]
         | map(select(. != null)) | length == 0)' >/dev/null
}
# control_replaced <old pod names> — a control operator pod other than the
# killed one(s) is Ready (rollout status alone can still read the old count
# in the instant after a force delete)
control_replaced() {
  kubectl --context "$MGMT" -n "$CONTROL_NS" get pod -l "$CONTROL_SELECTOR" -o json \
    | jq -e --arg old " $1 " '[.items[]
        | select(.metadata.deletionTimestamp == null)
        | select(.metadata.name as $n | $old | contains(" " + $n + " ") | not)
        | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length >= 1' >/dev/null
}

assert "W1: $SINGLE has exactly one voter" test "$(single_voters)" = 1
assert "W1: $SINGLE_MEMBER runs on Bound PVC $SINGLE_CLAIM ($STORAGE_CLASS)" single_claim_pvc_backed
etcd_client "$SINGLE_CERT" "$(single_eps)" put "$SENTINEL_KEY" "$SENTINEL" >/dev/null
assert "W1: sentinel $SENTINEL_KEY acknowledged and read back before the move" sentinel_ok

PRE_MEMBER_UID="$(sk get member "$SINGLE_MEMBER" -o jsonpath='{.metadata.uid}')"
PRE_CLAIM_UID="$(sk get pvc "$SINGLE_CLAIM" -o jsonpath='{.metadata.uid}')"
PRE_ETCD_ID="$(single_member_id)"
[ -n "$PRE_MEMBER_UID" ] && [ -n "$PRE_CLAIM_UID" ] && [ -n "$PRE_ETCD_ID" ] \
  || fail "W1: could not capture the before-state (member '$PRE_MEMBER_UID' claim '$PRE_CLAIM_UID' etcd '$PRE_ETCD_ID')"
OLD_CONTROL_PODS="$(kubectl --context "$MGMT" -n "$CONTROL_NS" get pod -l "$CONTROL_SELECTOR" \
  -o jsonpath='{.items[*].metadata.name}')"
[ -n "$OLD_CONTROL_PODS" ] || fail "W1: no control operator pod found in $CONTROL_NS"
log "W1: before — member UID $PRE_MEMBER_UID, claim UID $PRE_CLAIM_UID, etcd ID $PRE_ETCD_ID"

log "W1: declaring ${IP_IMAGE##*@} (respin) / delivered $IP_DELIVERED on $SINGLE"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$SINGLE" --type merge \
  -p "{\"spec\":{\"image\":\"$IP_IMAGE\",\"deliveredVersion\":\"$IP_DELIVERED\"}}" >/dev/null

# Tight poll (0.5 s, bounded) for the step in flight. The Member read decides
# first: a deleting or latched predecessor, or no Member at all (the #56
# window itself); a Member with a new UID means the successor already exists
# and the window was missed — reported as a FAIL below, never hidden.
W1_TRIGGER=""
W1_DEADLINE=$(( $(date +%s) + 120 ))
while [ -z "$W1_TRIGGER" ]; do
  [ "$(date +%s)" -lt "$W1_DEADLINE" ] || fail "W1: the in-place step on $SINGLE_MEMBER was not observed within 120s"
  if ! W1_STATE="$(sk get member "$SINGLE_MEMBER" --ignore-not-found \
      -o jsonpath='{.metadata.uid}|{.spec.retainData}|{.metadata.deletionTimestamp}' 2>/dev/null)"; then
    sleep 0.5; continue # a transient API error is not an observation
  fi
  IFS='|' read -r W1_UID W1_RETAIN W1_DELETING <<< "$W1_STATE"
  if [ -z "$W1_STATE" ]; then W1_TRIGGER="predecessor-gone"
  elif [ "$W1_UID" != "$PRE_MEMBER_UID" ]; then W1_TRIGGER="successor-exists"
  elif [ -n "$W1_DELETING" ]; then W1_TRIGGER="predecessor-deleting"
  elif [ "$W1_RETAIN" = true ]; then W1_TRIGGER="retain-latched"
  elif intent_present 2>/dev/null; then W1_TRIGGER="intent-persisted"
  else sleep 0.5
  fi
done
kubectl --context "$MGMT" -n "$CONTROL_NS" delete pod -l "$CONTROL_SELECTOR" \
  --grace-period=0 --force >/dev/null 2>&1
log "W1: step observed ($W1_TRIGGER); control operator pod(s) $OLD_CONTROL_PODS force-deleted"
assert "W1: control operator killed while the in-place step was in flight (observed: $W1_TRIGGER)" \
  test "$W1_TRIGGER" != successor-exists

# Record whether the predecessor disappeared while no control operator ran:
# that is the exact #56 window, which only recovery can close.
W1_GAP=no
W1_DEADLINE=$(( $(date +%s) + 240 ))
until control_replaced "$OLD_CONTROL_PODS" 2>/dev/null; do
  [ "$(date +%s)" -lt "$W1_DEADLINE" ] || fail "W1: no replacement control operator pod Ready within 240s"
  if W1_STATE="$(sk get member "$SINGLE_MEMBER" --ignore-not-found -o jsonpath='{.metadata.uid}' 2>/dev/null)" \
      && [ -z "$W1_STATE" ]; then
    W1_GAP=yes
  fi
  sleep 0.5
done
kubectl --context "$MGMT" -n "$CONTROL_NS" rollout status "deployment/$CONTROL_DEPLOY" --timeout=180s >/dev/null
log "W1: control operator back; Member $SINGLE_MEMBER absent during the restart (the #56 window): $W1_GAP"

wait_for "W1: $SINGLE appliedImage advanced to the respin / $IP_DELIVERED" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $SINGLE \
      -o jsonpath='{.status.appliedImage}')\" = '$IP_IMAGE' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $SINGLE \
      -o jsonpath='{.status.appliedVersion}')\" = '$IP_DELIVERED' ]"
wait_for "W1: $SINGLE QuorumHealthy=True after the interrupted move" 300 single_healthy
wait_for "W1: in-place intent cleared from $SINGLE" 120 intent_absent
wait_for "W1: retention annotations cleared from $SINGLE_CLAIM" 120 single_claim_unmarked
# How the successor came to exist is reported, not gated: a force delete
# still lets the old process run for a moment, so it may have finished the
# step itself (the intent then reads spent) — the end state is the gate.
W1_RECOVERED="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get events \
  --field-selector "involvedObject.name=$SINGLE,reason=MemberReplacedInPlace" \
  -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | grep -c '^Recovered' || true)"
log "W1: MemberReplacedInPlace events recording a restart recovery: ${W1_RECOVERED:-0}"

POST_MEMBER_UID="$(sk get member "$SINGLE_MEMBER" -o jsonpath='{.metadata.uid}')"
assert "W1: the Member is a successor (new UID, was $PRE_MEMBER_UID, now $POST_MEMBER_UID)" \
  test -n "$POST_MEMBER_UID" -a "$POST_MEMBER_UID" != "$PRE_MEMBER_UID"
assert "W1: the successor Member carries replaced-from = the predecessor UID" \
  test "$(single_member_ann "$REPLACED_FROM_ANN")" = "$PRE_MEMBER_UID"
assert "W1: the successor pod carries replaced-from = the predecessor UID" \
  test "$(sk get pod "$SINGLE_MEMBER" -o json | jq -r --arg a "$REPLACED_FROM_ANN" '.metadata.annotations[$a] // ""')" = "$PRE_MEMBER_UID"
assert "W1: no in-place intent remains on $SINGLE" intent_absent
assert "W1: data claim kept its UID (the retained claim, never recreated)" \
  test "$(sk get pvc "$SINGLE_CLAIM" -o jsonpath='{.metadata.uid}')" = "$PRE_CLAIM_UID"
assert "W1: data claim is controlled by the successor Member" \
  test "$(single_claim_owner)" = "$POST_MEMBER_UID"
assert "W1: data claim carries none of retained-for / retained-at / retained-from-uid" single_claim_unmarked
assert "W1: etcd member ID unchanged ($PRE_ETCD_ID) — a restart on retained data, not a new member" \
  test "$(single_member_id)" = "$PRE_ETCD_ID"
assert "W1: still exactly one voter" test "$(single_voters)" = 1
assert "W1: sentinel $SENTINEL_KEY survived — the lone voter replayed its own retained WAL" sentinel_ok
assert "W1: successor pod runs the respin image" \
  test "$(sk get pod "$SINGLE_MEMBER" -o jsonpath='{.spec.containers[?(@.name=="etcd")].image}')" = "$IP_IMAGE"
assert "W1: successor pod runs etcd-version then wipe-stale-data as init containers" \
  test "$(sk get pod "$SINGLE_MEMBER" -o jsonpath='{.spec.initContainers[*].name}')" = "etcd-version wipe-stale-data"
assert "W1: successor pod has no hostPath volume and sets runAsUser nowhere (restricted-v2 shape)" \
  single_pod_restricted_shape

log "W1: deleting $SINGLE"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$SINGLE" >/dev/null
wait_for "W1: $SINGLE removed (finalizer cleared)" 180 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$SINGLE' 2>/dev/null"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "W1: $SINGLE claims gone on $dp" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context $(kctx "$dp") get pvc -A --no-headers 2>/dev/null | grep -q '^$SINGLE_NS '"
  wait_for "W1: namespace $SINGLE_NS gone on $dp" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$SINGLE_NS' 2>/dev/null"
done
assert "W1: no claim of $SINGLE remains on $SINGLE_DP" \
  bash -c "! kubectl --context $(kctx "$SINGLE_DP") get pvc -A --no-headers 2>/dev/null | grep -q '^$SINGLE_NS '"
rm -rf "$SINGLE_CERT"
trap unpatch_planes EXIT

# --- teardown: template removal is create-time-only, then delete ----------
unpatch_planes
for dp in "${PLANES[@]}"; do
  assert "Dataplane $dp template removed" \
    bash -c "[ -z \"\$(kubectl --context $MGMT get dataplane '$dp' -o jsonpath='{.spec.volumeClaimTemplates}')\" ]"
done
# Existing members keep the backing they were born with: removing the
# Dataplane template never flips a live member (ADR-0032 decision 4/#27).
while read -r dp member; do
  [ -n "$member" ] || continue
  assert "existing Member $member keeps its PVC template after the Dataplane template is removed" \
    member_stamped_with_template "$dp" "$member"
done < <(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")

log "deleting EtcdCluster $QUORUM_NAME"
# The plane namespace is about to become unreadable off the CR; hold it first.
remember_quorum_ns
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
wait_for "EtcdCluster removed (finalizer cleared)" 180 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$QUORUM_NAME'"

# The member cleanup finalizer deletes a PVC member's claims before
# releasing the Member, so no claim outlives its member.
for dp in "${PLANES[@]}"; do
  wait_for "member PVCs gone on $dp" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context $(kctx "$dp") get pvc -A --no-headers 2>/dev/null | grep -q '^$QUORUM_NS '"
  assert "no member PVCs remain on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get pvc -A --no-headers 2>/dev/null | grep -q '^$QUORUM_NS '"
done
wait_namespaces_gone
for dp in "${PLANES[@]}"; do
  assert "namespace $QUORUM_NS gone on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NS' 2>/dev/null"
  assert "no Members left on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get members -A 2>/dev/null | grep -q '$QUORUM_NAME'"
done
# HostPath backstop, as destroy.sh runs it (no-op for PVC members).
clean_member_data "$(quorum_ns)"

trap - EXIT
finish

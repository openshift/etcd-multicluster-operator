#!/usr/bin/env bash
# E2E suite: pvc — cluster1 runs on real persistent volumes (#13,
# ADR-0032). The suite patches every Dataplane with a `data` claim
# template on kind's default StorageClass (local-path, the only real
# provisioner in the harness) instead of relying on the hostPath default,
# so the kind registry stays template-free outside this run. It proves
# every member is PVC-backed end to end — Bound claim, provisioned PV,
# pod mount, unpinned pod, Local traffic policy, and the projected
# Member carrying the template with an empty dataDir — then exercises one
# replace act to prove create-time stamping on a member that did not
# exist when the quorum formed, and asserts the claims are deleted with
# their members. Self-contained: creates and removes its own quorum.
set -euo pipefail
# The helper path is resolved at runtime, as in every suite here.
# shellcheck source=lib.sh disable=SC1091
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# The rendered quorum CR (deploy.sh templates the mgmt node IP into
# spec.endpoint; the checked-in sample cannot carry a dynamic address).
RENDERED="$ROOT/harness/state/cluster1.yaml"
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

# volume_templates_patch — the merge patch the suite stamps on a Dataplane:
# the same shape as harness/aws/manifests/dataplane-volume-templates.yaml,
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
  kubectl --context "$(kctx "$dp")" -n "$QUORUM_NAME" "$@"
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
# An interrupted earlier run can outlive its CR: remove a stale projection.
for dp in "${DATA_PLANES[@]}"; do
  if kubectl --context "$(kctx "$dp")" get namespace "$QUORUM_NAME" >/dev/null 2>&1; then
    log "removing stale namespace $QUORUM_NAME on $dp"
    kubectl --context "$(kctx "$dp")" delete namespace "$QUORUM_NAME" --wait=false >/dev/null
  fi
done
wait_namespaces_gone
clean_member_data "$QUORUM_NAME"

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
    member_address_ok "$dp" "$QUORUM_NAME" "$member"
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
  member_address_ok "$REPLACEMENT" "$QUORUM_NAME" "$NEW_MEMBER"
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
# PVC members delete their claims instead of running a hostPath cleaner).
wait_for "retired plane $RETIREE projection gone" "$CLEANUP_BUDGET_S" \
  bash -c "! kubectl --context $(kctx "$RETIREE") get namespace '$QUORUM_NAME' 2>/dev/null"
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
"$(dirname "$0")/../deploy.sh" dataplanes "$RETIREE" >/dev/null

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
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
wait_for "EtcdCluster removed (finalizer cleared)" 180 \
  bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$QUORUM_NAME'"

# The member cleanup finalizer deletes a PVC member's claims before
# releasing the Member, so no claim outlives its member.
for dp in "${PLANES[@]}"; do
  wait_for "member PVCs gone on $dp" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context $(kctx "$dp") get pvc -A --no-headers 2>/dev/null | grep -q '^$QUORUM_NAME '"
  assert "no member PVCs remain on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get pvc -A --no-headers 2>/dev/null | grep -q '^$QUORUM_NAME '"
done
wait_namespaces_gone
for dp in "${PLANES[@]}"; do
  assert "namespace $QUORUM_NAME gone on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NAME' 2>/dev/null"
  assert "no Members left on $dp" \
    bash -c "! kubectl --context $(kctx "$dp") get members -A 2>/dev/null | grep -q '$QUORUM_NAME'"
done
# HostPath backstop, as destroy.sh runs it (no-op for PVC members).
clean_member_data "$QUORUM_NAME"

trap - EXIT
finish

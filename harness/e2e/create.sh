#!/usr/bin/env bash
# E2E suite: create — create an EtcdCluster from scratch and assert a
# healthy 3-member mTLS quorum forms across the data planes (M4 gate),
# then wait, bounded, for the creation canary's verdict on it (#15).
# Witness W2 (#4, ADR-0050) then proves founder data hygiene: every member
# pod runs the member-scoped wipe-stale-data init container, no cleaner pod
# exists, and a founder recreated on stale hostPath data wipes it.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
# The creation-canary observer shared with the update suites (#15).
source "$(dirname "$0")/../canary-verdict.sh"

MGMT="$(kctx mgmt)"
# The rendered quorum CR (deploy.sh templates the mgmt node IP into
# spec.endpoint; the checked-in sample cannot carry a dynamic address).
RENDERED="$ROOT/state/cluster1.yaml"
[ -f "$RENDERED" ] || fail "quorum template not rendered — run 'make deploy' first"
# One canary verdict's budget: the update suite's existing value (the
# operator's 180 s canary deadline, updateGateTimeout, plus a pass). The
# creation-canary gate reads it.
CANARY_VERDICT_BUDGET=240

# Start from a clean slate (also exercises the destroy path).
if kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" >/dev/null 2>&1; then
  log "deleting existing $QUORUM_NAME for a fresh run"
  # Capture the fleet identity while the CR still reports it (#54): the record
  # goes with the object, and this is the namespace the finalizer retires.
  QUORUM_NS="$(fleet_ns "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_NAME" >/dev/null
  wait_for "old EtcdCluster removed" 180 \
    bash -c "! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$QUORUM_NAME'"
  if [ -n "$QUORUM_NS" ]; then
    wait_namespaces_gone
    clean_member_data "$QUORUM_NS"
    # The cache must not leak the retired namespace into the new quorum:
    # quorum_ns() re-resolves from the fresh CR or trips on the unset
    # key (set -u) and returns empty.
    unset QUORUM_NS QUORUM_NS_KEY
  fi
fi

# --- the creation-canary gate (#15) -------------------------------------------
# The creation canary is asynchronous and report-only (OD-5): the quorum
# goes healthy while ImageVerified is still absent or Unknown/Measuring and
# measuredImage is unset (a kind run sampled exactly that with one read
# after the readiness wait). The gate waits — bounded by
# CANARY_VERDICT_BUDGET — for the verdict on the object THIS run created
# (UID and generation from the create response), decides on one coherent
# object read (canary-verdict.sh), and asserts on that same read. Anything
# but a converging pending — a refusal, a timeout, a failed read, a
# replaced or mutated object, a stale verdict or a wrong measurement —
# stops the suite. Pod stamps are asserted separately and never stand in
# for the measurement.

# create_read <timeout-s> — the one EtcdCluster read the gate decides on,
# on the management cluster, its GET bounded by the observer's remaining
# budget. Refuses (no request at all) without a positive whole-second
# bound: kubectl reads --request-timeout=0 as "no timeout".
create_read() {
  case "${1:-}" in ""|0*|*[!0-9]*) return 2 ;; esac
  kubectl --context "$MGMT" --request-timeout="${1}s" -n "$QUORUM_NAMESPACE" \
    get etcdcluster "$QUORUM_NAME" -o json
}

# create_canary_gate — wait for the creation canary's verdict, assert both
# halves of the measurement on the gate's final read, fail closed. assert()
# only counts a FAIL row, so the gate keeps each assertion's own result: a
# failure of either one stops the suite even when the wait said verified.
create_canary_gate() {
  local verified=1 v_ok=1 m_ok=1
  canary_wait_verified "[create]" "$CANARY_VERDICT_BUDGET" "$CREATE_UID" "$CREATE_GEN" \
    "$ETCD_IMAGE_V0" "$ETCD_VERSION_V0" create_read || verified=0
  canary_json_verified "$CANARY_WAIT_JSON" "$CREATE_UID" "$CREATE_GEN" || v_ok=0
  canary_json_measured "$CANARY_WAIT_JSON" "$ETCD_IMAGE_V0" "$ETCD_VERSION_V0" || m_ok=0
  assert "ImageVerified=True/Verified at creation (the canary measured the 4.20 digest)" \
    test "$v_ok" -eq 1
  assert "measuredImage records the 4.20 digest at etcd $ETCD_VERSION_V0" \
    test "$m_ok" -eq 1
  if [ "$verified" -ne 1 ] || [ "$v_ok" -ne 1 ] || [ "$m_ok" -ne 1 ]; then
    dump_artifacts || true
    fail "[create] creation canary not verified (wait=$verified ImageVerified-assertion=$v_ok measuredImage-assertion=$m_ok): $CANARY_WAIT_DIAG — stopping before the remaining create assertions"
  fi
  log "ready: [create] creation canary $CANARY_WAIT_DIAG"
}

log "creating EtcdCluster $QUORUM_NAME"
# create, not apply: the clean slate above leaves no $QUORUM_NAME, and the
# response is the object's identity — the UID and generation the canary
# gate must see again.
CREATED="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f "$RENDERED" \
  -o jsonpath='{.metadata.uid} {.metadata.generation}')"
read -r CREATE_UID CREATE_GEN _ <<< "$CREATED"
if [ -z "${CREATE_UID:-}" ] || [ -z "${CREATE_GEN:-}" ]; then
  fail "the create response for $QUORUM_NAME carried no UID/generation (got '$CREATED')"
fi
log "created $QUORUM_NAME uid=$CREATE_UID generation=$CREATE_GEN"

wait_for "QuorumHealthy=True" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# --- assertions -----------------------------------------------------------
assert_placement "launch"
assert "spec.failureDomain is stated explicitly as cluster" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.spec.failureDomain}')\" = cluster ]"
CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"
EP1="${ENDPOINTS%% *}" # per-member ports are assigned dynamically now
# The spec declares no port (#36, ADR-0043): the operator picks it from its
# --endpoint-port-range and publishes it in status.endpoint, which is the
# only place it is read.
ENDPOINT="$(quorum_endpoint "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
assert "status.endpoint is on the VIP host $(vip_host) (got $ENDPOINT)" \
  test "$(url_host "$ENDPOINT")" = "$(vip_host)"
assert "status.endpoint port is in $VIP_PORT_FIRST-$VIP_PORT_LAST and unique among live quorums (got $(url_port "$ENDPOINT"))" \
  endpoint_port_ok "$QUORUM_NAMESPACE" "$QUORUM_NAME"

# Placement is the control operator's (#42, ADR-0039): the spec named no
# plane, so the launch set is read from status.placement.current — it
# must count spec.members and equal target set-wise (a settled quorum),
# with one member per distinct plane (assert_placement, below, proves the
# policy verdict). The member names carry the -a suffix (ND11): a
# member's name is not derived from its plane.
assert "placement current counts spec.members and equals target (settled)" \
  placement_settled "$QUORUM_NAMESPACE" "$QUORUM_NAME"
PLACEMENT="$(placement_members "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
assert "placement selected 3 members on distinct planes (got: $(placement_planes "$QUORUM_NAMESPACE" "$QUORUM_NAME"))" \
  test "$(printf '%s\n' "$PLACEMENT" | grep -c .)" = 3
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "Member $member exists on $plane" \
    kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member"
  # The pod was scheduled before any address existed, so its first
  # incarnation carries no node selector: the node it landed on was
  # adopted (spec.advertisement.nodeName/address == the pod's node and
  # IP). A hostPath member's pods created after adoption are
  # required-pinned to it.
  assert "$plane member pod $member is pod-network, Running and bound to the node its address was adopted from" \
    bash -c "[ \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get pod $member -o jsonpath='{.status.phase}')\" = Running ] &&
             [ \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get pod $member -o jsonpath='{.spec.hostNetwork}')\" != true ] &&
             [ \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get pod $member -o jsonpath='{.spec.nodeName}')\" \
               = \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get member $member -o jsonpath='{.spec.advertisement.nodeName}')\" ]"
  # The member's reachable port is the NodePort the plane's API server
  # assigned to its Service, published in Member status and
  # EtcdCluster status.endpoints — not a fixed literal.
  MEMBER_CLIENT_NODEPORT="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" \
    -o jsonpath='{.status.clientNodePort}')"
  MEMBER_PEER_NODEPORT="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" \
    -o jsonpath='{.status.peerNodePort}')"
  assert "$plane Service $member assigned NodePorts ($MEMBER_CLIENT_NODEPORT/$MEMBER_PEER_NODEPORT)" bash -c "
    [ -n '$MEMBER_CLIENT_NODEPORT' ] && [ -n '$MEMBER_PEER_NODEPORT' ] &&
    [ \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get service $member \
        -o jsonpath='{.spec.ports[?(@.name==\"client\")].nodePort}')\" = '$MEMBER_CLIENT_NODEPORT' ] &&
    [ \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get service $member \
        -o jsonpath='{.spec.ports[?(@.name==\"peer\")].nodePort}')\" = '$MEMBER_PEER_NODEPORT' ]"
  assert "status.endpoints carries $member's assigned client NodePort ($MEMBER_CLIENT_NODEPORT)" \
    bash -c "printf '%s\n' $ENDPOINTS | grep -q ':${MEMBER_CLIENT_NODEPORT}\$'"
  # Members run the digest-pinned official OCP payload etcd (the composed
  # index, #71) directly, straight from the ladder in lib.sh — no local
  # operand build (#16). The template creates at the ladder's V0 rung
  # (#42, ADR-0038); the update suite rolls up from here.
  assert "member pod $member on $plane runs the digest-pinned composed operand index" \
    bash -c "[ \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get pod $member \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].image}')\" = '$ETCD_IMAGE_V0' ]"
  # The pod-start stamp (#44, ADR-0042 M2): the etcd-version init
  # container terminated with the binary's own version, and control's
  # observation carries it as serverVersion.
  assert "member $member on $plane is stamped etcd $ETCD_VERSION_V0 at pod start" \
    bash -c "[ \"\$(kubectl --context $(kctx $plane) -n $(quorum_ns) get member $member \
        -o jsonpath='{.status.etcdVersion}')\" = '$ETCD_VERSION_V0' ]"
  assert "member $member's serverVersion matches its stamp" \
    bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.memberStatuses[?(@.name==\"$member\")].serverVersion}')\" = '$ETCD_VERSION_V0' ]"
done <<< "$PLACEMENT"
# The canary measured spec.image at creation (#44, OD-5: report only,
# creation is never held up — so the SUITE waits for it, bounded, before
# asserting) and no declaration exists anywhere: the measurement is the
# etcd line.
create_canary_gate
assert "no spec.etcdVersion is set on the live object (the declared line is retired, #44)" \
  bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.spec.etcdVersion}')\" ]"
assert "spec.etcdVersion is absent from the served CRD schema (the field is gone, not merely unset)" \
  bash -c "! kubectl --context $MGMT get crd etcdclusters.etcd-multicluster.managed.openshift.io \
      -o jsonpath='{.spec.versions[?(@.name==\"v1alpha1\")].schema.openAPIV3Schema.properties.spec.properties.etcdVersion}' | grep -q ."
assert "no member pod carries the peer SAN-verification skip and every member Service is Local" \
  addresses_ok "$QUORUM_NAMESPACE" "$QUORUM_NAME"

MEMBERS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json)"
assert "member list has exactly 3 voters" \
  bash -c "[ \"\$(echo '$MEMBERS' | jq '.members | length')\" = 3 ] &&
           [ \"\$(echo '$MEMBERS' | jq '[.members[] | select(.isLearner)] | length')\" = 0 ]"

healthy_count="$(etcd_client "$CERTDIR" "$ENDPOINTS" endpoint health --cluster 2>/dev/null | grep -c 'is healthy' || true)"
assert "all 3 endpoints healthy (got $healthy_count)" test "$healthy_count" -eq 3

STATUS_JSON="$(etcd_client "$CERTDIR" "$ENDPOINTS" endpoint status --cluster -w json)"
assert "endpoint status lists 3 members with a leader" \
  bash -c "echo '$STATUS_JSON' | jq -e 'length == 3 and any(.[]; .Status.leader != 0)' >/dev/null"

etcd_client "$CERTDIR" "$ENDPOINTS" put e2e-create "ok-$$" >/dev/null
roundtrip="$(etcd_client "$CERTDIR" "$ENDPOINTS" get e2e-create --print-value-only)"
assert "put/get roundtrip over mTLS (got '$roundtrip')" test "$roundtrip" = "ok-$$"

# Negative TLS assertions (ADR-0003 enforced end to end).
assert "client without cert is rejected" \
  bash -c "! ETCDCTL_API=3 etcdctl --endpoints=$EP1 \
             --cacert='$CERTDIR/ca.crt' get e2e-create >/dev/null 2>&1"
assert "plain HTTP is rejected" \
  bash -c "! curl -sf -m 5 http://${EP1#https://}/health"

# --- W2 (#4, ADR-0050 H1/H2): founder data hygiene, no cleaner pods -------
# Every member pod — founders included — runs the member-scoped
# wipe-stale-data init container (no securityContext, its own volume only),
# which writes the Member's UID to .member-uid; and no cleaner pod exists
# anywhere: a deleted hostPath member's data stays on its node until the next
# member pod at that path wipes it. The stale-founder act proves that wipe on
# a FOUNDER (initialClusterState new), the case the join-only wipe left open.
MEMBER_OPERATOR_NS="etcd-multicluster-member-operator"
W2="${QUORUM_NAME}-w2"
W2_NS=""
STALE_UID="stale-foreign-uid"
STALE_FILE="stale-poison"

# node_of <plane> — the plane's kind node container (hostPath data lives there)
node_of() { printf '%s%s' "$1" "$KIND_NODE_SUFFIX"; }
# pod_data_hostpath <plane> <ns> <pod> — the host path of the pod's data volume
pod_data_hostpath() {
  kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" \
    -o jsonpath='{.spec.volumes[?(@.name=="data")].hostPath.path}'
}
# node_marker <plane> <dir> — the .member-uid marker in a node directory
node_marker() { podman exec "$(node_of "$1")" cat "$2/.member-uid" 2>/dev/null; }
# init_shape_ok <plane> <ns> <pod> — etcd-version then wipe-stale-data, and
# runAsUser set nowhere (pod, containers, init containers)
init_shape_ok() {
  kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" -o json | jq -e '
    ([.spec.initContainers[]?.name] == ["etcd-version", "wipe-stale-data"])
    and ([.spec.securityContext.runAsUser?,
          ((.spec.containers[]?, .spec.initContainers[]?) | .securityContext.runAsUser?)]
         | map(select(. != null)) | length == 0)' >/dev/null
}
# no_cleaner_pods <plane> — no retired deletion cleaner (wipe-* pods, or the
# data-cleanup label it carried) in the member operator's namespace
no_cleaner_pods() {
  kubectl --context "$(kctx "$1")" -n "$MEMBER_OPERATOR_NS" get pods -o json | jq -e '
    [.items[] | select((.metadata.name | startswith("wipe-"))
      or ((.metadata.labels // {}) | has("etcd-multicluster.managed.openshift.io/data-cleanup")))]
    | length == 0' >/dev/null
}
w2_get() { kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$W2" -o "jsonpath=$1"; }
w2_healthy() { [ "$(w2_get '{.status.conditions[?(@.type=="QuorumHealthy")].status}')" = True ]; }
w2_gone() { ! kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$W2" >/dev/null 2>&1; }
w2_ns_gone() { # every plane has retired the W2 fleet namespace
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    ! kubectl --context "$(kctx "$dp")" get namespace "$W2_NS" >/dev/null 2>&1 || return 1
  done
}
w2_apply() {
  sed -e "s/^  name: $QUORUM_NAME\$/  name: $W2/" -e "s/^  members: 3\$/  members: 1/" "$RENDERED" \
    | kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null
}
w2_delete() { # delete the W2 quorum and wait out its plane namespaces
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$W2" --ignore-not-found >/dev/null
  wait_for "W2: $W2 removed" 180 w2_gone
  [ -z "$W2_NS" ] || wait_for "W2: namespace $W2_NS gone on every plane" "$CLEANUP_BUDGET_S" w2_ns_gone
}
trap 'kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$W2" --ignore-not-found --wait=false >/dev/null 2>&1 || true' EXIT

# Founders of cluster1: the universal init container, its marker, no root.
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "W2: founder pod $member on $plane runs etcd-version then wipe-stale-data, runAsUser nowhere" \
    init_shape_ok "$plane" "$(quorum_ns)" "$member"
  FOUNDER_DIR="$(pod_data_hostpath "$plane" "$(quorum_ns)" "$member")"
  FOUNDER_UID="$(kubectl --context "$(kctx "$plane")" -n "$(quorum_ns)" get member "$member" -o jsonpath='{.metadata.uid}')"
  assert "W2: founder $member's hostPath dir ${FOUNDER_DIR:-<none>} names its own Member UID in .member-uid" \
    test -n "$FOUNDER_DIR" -a -n "$FOUNDER_UID" -a "$(node_marker "$plane" "$FOUNDER_DIR")" = "$FOUNDER_UID"
done <<< "$PLACEMENT"
for dp in "${DATA_PLANES[@]}"; do
  assert "W2: no cleaner pod (wipe-*, data-cleanup label) in $MEMBER_OPERATOR_NS on $dp" no_cleaner_pods "$dp"
done

# Stale-founder act. The data root is keyed by the quorum's fleet identity
# (#54), which only the control operator derives — so a first incarnation of
# $W2 publishes it, takes a write, and is deleted: its hostPath data must
# SURVIVE (no deletion cleaner ran). Foreign stale data is then seeded at
# every plane's founder path for that identity, and the recreated $W2 (same
# name, so the same identity) must boot on a wiped directory.
if ! w2_gone; then
  W2_NS="$(fleet_ns "$QUORUM_NAMESPACE" "$W2")"
  log "W2: removing a leftover $W2 from an earlier run"
  w2_delete
fi
log "W2: creating $W2 (first incarnation, one founder)"
w2_apply
wait_for "W2: $W2 QuorumHealthy=True (first incarnation)" 300 w2_healthy
W2_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$W2")"
[ -n "$W2_NS" ] || fail "W2: $W2 published no fleet identity"
read -r W2_PLANE1 W2_MEMBER1 <<< "$(placement_members "$QUORUM_NAMESPACE" "$W2")"
[ -n "${W2_MEMBER1:-}" ] || fail "W2: $W2 has no settled member"
W2_UID1="$(kubectl --context "$(kctx "$W2_PLANE1")" -n "$W2_NS" get member "$W2_MEMBER1" -o jsonpath='{.metadata.uid}')"
W2_DIR1="$(pod_data_hostpath "$W2_PLANE1" "$W2_NS" "$W2_MEMBER1")"
[ -n "$W2_DIR1" ] || fail "W2: $W2_MEMBER1 is not hostPath-backed (the kind registry must be template-free)"
W2_CERT="$(QUORUM_NAME="$W2" client_cert_dir)"
etcd_client "$W2_CERT" "$(w2_get '{.status.endpoints[*]}')" put e2e-w2-incarnation1 "stale-$$" >/dev/null
rm -rf "$W2_CERT"
log "W2: first incarnation $W2_MEMBER1 on $W2_PLANE1 (UID $W2_UID1, data $W2_DIR1)"

w2_delete
assert "W2: the deleted hostPath member's data stayed on $W2_PLANE1 (no deletion cleaner ran; .member-uid = $W2_UID1)" \
  test "$(node_marker "$W2_PLANE1" "$W2_DIR1")" = "$W2_UID1"
for dp in "${DATA_PLANES[@]}"; do
  assert "W2: no cleaner pod in $MEMBER_OPERATOR_NS on $dp after a hostPath member's deletion" no_cleaner_pods "$dp"
done

# Seed foreign stale data at the founder path a recreated $W2 member would
# take on each plane (<quorum>-<plane>-a, ND11). On $W2_PLANE1 it lands on
# top of the first incarnation's real etcd data, re-marked as foreign.
[ -n "$MEMBER_DATA_ROOT" ] || fail "W2: cannot derive the member data root from member-operator/api (DefaultDataRoot)"
for dp in "${DATA_PLANES[@]}"; do
  podman exec "$(node_of "$dp")" sh -c "d='$MEMBER_DATA_ROOT/$W2_NS/$W2-$dp-a' &&
    mkdir -p \"\$d\" && printf '%s' '$STALE_UID' > \"\$d/.member-uid\" &&
    echo poison > \"\$d/$STALE_FILE\""
done
log "W2: seeded $STALE_FILE + .member-uid=$STALE_UID at $MEMBER_DATA_ROOT/$W2_NS/$W2-<plane>-a on ${DATA_PLANES[*]}"

log "W2: recreating $W2 (second incarnation: a founder on stale data)"
w2_apply
wait_for "W2: $W2 QuorumHealthy=True (second incarnation)" 300 w2_healthy
read -r W2_PLANE2 W2_MEMBER2 <<< "$(placement_members "$QUORUM_NAMESPACE" "$W2")"
[ -n "${W2_MEMBER2:-}" ] || fail "W2: recreated $W2 has no settled member"
W2_UID2="$(kubectl --context "$(kctx "$W2_PLANE2")" -n "$W2_NS" get member "$W2_MEMBER2" -o jsonpath='{.metadata.uid}')"
W2_DIR2="$(pod_data_hostpath "$W2_PLANE2" "$W2_NS" "$W2_MEMBER2")"
W2_CERT="$(QUORUM_NAME="$W2" client_cert_dir)"
w2_eps() { w2_get '{.status.endpoints[*]}'; }
log "W2: second incarnation $W2_MEMBER2 on $W2_PLANE2 (UID $W2_UID2; same plane as the first: $([ "$W2_PLANE2" = "$W2_PLANE1" ] && echo yes || echo no))"

assert "W2: the recreated quorum keeps its fleet identity ($W2_NS)" \
  test "$(fleet_ns "$QUORUM_NAMESPACE" "$W2")" = "$W2_NS"
assert "W2: the recreated founder mounts the path seeded on $W2_PLANE2 (got ${W2_DIR2:-<none>})" \
  test "$W2_DIR2" = "$MEMBER_DATA_ROOT/$W2_NS/$W2-$W2_PLANE2-a"
assert "W2: the recreated founder is a NEW Member (UID $W2_UID2, not $W2_UID1)" \
  test -n "$W2_UID2" -a "$W2_UID2" != "$W2_UID1"
assert "W2: the recreated founder pod runs etcd-version then wipe-stale-data, runAsUser nowhere" \
  init_shape_ok "$W2_PLANE2" "$W2_NS" "$W2_MEMBER2"
assert "W2: the founder's wipe-stale-data reported a wipe" \
  bash -c "kubectl --context $(kctx "$W2_PLANE2") -n $W2_NS logs $W2_MEMBER2 -c wipe-stale-data | grep -q 'wiped stale member data'"
assert "W2: the seeded $STALE_FILE is gone from the founder's directory" \
  bash -c "! podman exec $(node_of "$W2_PLANE2") test -e '$W2_DIR2/$STALE_FILE'"
assert "W2: .member-uid now names the new founder ($W2_UID2), not $STALE_UID" \
  test "$(node_marker "$W2_PLANE2" "$W2_DIR2")" = "$W2_UID2"
assert "W2: the founder did not resume the first incarnation (its key is absent)" \
  test -z "$(etcd_client "$W2_CERT" "$(w2_eps)" get e2e-w2-incarnation1 --print-value-only 2>/dev/null || echo unreadable)"
etcd_client "$W2_CERT" "$(w2_eps)" put e2e-w2 "fresh-$$" >/dev/null
assert "W2: the recreated founder serves put/get" \
  test "$(etcd_client "$W2_CERT" "$(w2_eps)" get e2e-w2 --print-value-only)" = "fresh-$$"
rm -rf "$W2_CERT"

w2_delete
# Harness backstop: the seeded and left-behind hostPath data goes with the act.
clean_member_data "$W2_NS"
trap - EXIT

# --- W60 (#60, ADR-0049): a quorum AT the member-name budget is healthy ----
# The control CRD bounds quorum names at 44 characters (a member is named
# <quorum>-<plane>-a|b and must fit the 63-character DNS-label budget with 16
# characters reserved for plane names). The denial half of the witness lives
# in admission.sh (45-character EtcdCluster and 17-character Dataplane are
# refused); this is the other edge: a quorum named EXACTLY 44 characters is
# admitted, reaches QuorumHealthy=True, and every placed member carries the
# full <quorum>-<plane>-a name. The kind planes are dp1..dp4 (3 characters), so
# the member names are 50 characters here; the 63 ceiling is reached only with
# a 16-character plane name.
W60_QUORUM_MAX=44
W60="e2e-budget-"
while [ "${#W60}" -lt "$W60_QUORUM_MAX" ]; do W60="${W60}x"; done
[ "${#W60}" -eq "$W60_QUORUM_MAX" ] || fail "W60: fixture name is ${#W60} characters, want $W60_QUORUM_MAX"
W60_NS=""
w60_get() { kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$W60" -o "jsonpath=$1"; }
w60_healthy() { [ "$(w60_get '{.status.conditions[?(@.type=="QuorumHealthy")].status}')" = True ]; }
w60_gone() { ! kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$W60" >/dev/null 2>&1; }
w60_ns_gone() { # every plane has retired the W60 fleet namespace
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    ! kubectl --context "$(kctx "$dp")" get namespace "$W60_NS" >/dev/null 2>&1 || return 1
  done
}
w60_delete() { # delete the W60 quorum and wait out its plane namespaces
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$W60" --ignore-not-found >/dev/null
  wait_for "W60: $W60 removed" 180 w60_gone
  [ -z "$W60_NS" ] || wait_for "W60: namespace $W60_NS gone on every plane" "$CLEANUP_BUDGET_S" w60_ns_gone
}
trap 'kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$W60" --ignore-not-found --wait=false >/dev/null 2>&1 || true' EXIT

if ! w60_gone; then
  W60_NS="$(fleet_ns "$QUORUM_NAMESPACE" "$W60")"
  log "W60: removing a leftover $W60 from an earlier run"
  w60_delete
  [ -z "$W60_NS" ] || clean_member_data "$W60_NS"
fi
log "W60: creating $W60 (${#W60} characters, one founder)"
sed -e "s/^  name: $QUORUM_NAME\$/  name: $W60/" -e "s/^  members: 3\$/  members: 1/" "$RENDERED" \
  | kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null
wait_for "W60: $W60 QuorumHealthy=True" 300 w60_healthy
W60_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$W60")"
[ -n "$W60_NS" ] || fail "W60: $W60 published no fleet identity"
W60_PLACEMENT="$(placement_members "$QUORUM_NAMESPACE" "$W60")"

assert "W60: the quorum name is exactly $W60_QUORUM_MAX characters and was admitted" \
  test "${#W60}" -eq "$W60_QUORUM_MAX"
assert "W60: one member is placed (got $(printf '%s\n' "$W60_PLACEMENT" | grep -c .))" \
  test "$(printf '%s\n' "$W60_PLACEMENT" | grep -c .)" = 1
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "W60: member $member is named <quorum>-$plane-a, in full (${#member} characters)" \
    test "$member" = "$W60-$plane-a"
  assert "W60: member name is ${#member} characters, inside the 63-character DNS-label budget" \
    test "${#member}" -eq $((W60_QUORUM_MAX + 1 + ${#plane} + 2)) -a "${#member}" -le 63
  assert "W60: Member $member exists on $plane at the budgeted name" \
    kubectl --context "$(kctx "$plane")" -n "$W60_NS" get member "$member"
  assert "W60: member pod $member on $plane is Running" \
    bash -c "[ \"\$(kubectl --context $(kctx "$plane") -n $W60_NS get pod $member -o jsonpath='{.status.phase}')\" = Running ]"
done <<< "$W60_PLACEMENT"

w60_delete
clean_member_data "$W60_NS"
trap - EXIT

finish

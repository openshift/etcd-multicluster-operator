#!/usr/bin/env bash
# E2E suite: create — apply an EtcdCluster from scratch and assert a
# healthy 3-member mTLS quorum forms across the data planes (M4 gate).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# The rendered quorum CR (deploy.sh templates the mgmt node IP into
# spec.endpoint; the checked-in sample cannot carry a dynamic address).
RENDERED="$ROOT/state/cluster1.yaml"
[ -f "$RENDERED" ] || fail "quorum template not rendered — run 'make deploy' first"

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
  fi
fi

log "applying EtcdCluster $QUORUM_NAME"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f "$RENDERED" >/dev/null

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
  # Members run the digest-pinned OKD origin-etcd image directly, straight
  # from the ladder in lib.sh — no local operand build (#16). The template
  # creates at the ladder's bottom rung V0 (#42, ADR-0038); the update
  # suite rolls up from here.
  assert "member pod $member on $plane runs the digest-pinned origin-etcd image" \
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
# creation is never held up) and no declaration exists anywhere: the
# measurement is the etcd line.
assert "ImageVerified=True/Verified at creation (the canary measured the 4.20 digest)" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"ImageVerified\")].status}/{.status.conditions[?(@.type==\"ImageVerified\")].reason}')\" = True/Verified ]"
assert "measuredImage records the 4.20 digest at etcd $ETCD_VERSION_V0" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.measuredImage.image}')\" = '$ETCD_IMAGE_V0' ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.measuredImage.etcdVersion}')\" = '$ETCD_VERSION_V0' ]"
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

finish

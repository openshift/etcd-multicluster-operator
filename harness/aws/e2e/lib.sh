#!/usr/bin/env bash
# Shared helpers for the AWS fleet e2e scripts (#7, #35): selective, short
# launch / operation / stop checks of an EtcdCluster against the live EKS
# fleet. Run on the HOST. They mutate only Kubernetes objects inside the
# fleet clusters — AWS is read-only here (nlb.sh) and is the truth the
# endpoint assertions compare against — and are idempotent: each starts
# from a clean slate for its own cluster name.
#
# Endpoint tier (ADR-0031, ADR-0043): every quorum declares `provider:
# aws-nlb` and no host and no port. The control operator owns the fleet's NLB
# pool, the per-quorum target group and listener (it picks the listener
# port), and the TargetGroupBinding each plane's AWS Load
# Balancer Controller reconciles into pod-IP registrations. The suites
# therefore never create, sync or detach AWS resources; they wait on
# EndpointReady and read the consumer URL from status.endpoint.
#
# Profiles (the EtcdCluster name is also its namespace on the data planes):
#   one    eqo-one    1 member
#   three  eqo-three  3 members
# Placement is load-aware (#53, ADR-0048): the control operator picks the
# least-loaded Ready (plane, zone) slots, so a profile's members land on
# whatever planes are least loaded — never a name-ordered set, and dp4 is
# a hosting plane like any other, not a designated spare. The client side
# of the operation checks (CLIENT_DP) is whatever plane hosts no member of
# the quorum under test, so its pod reaches the quorum across the Transit
# Gateway like a consumer.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/aws/lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/act-pairs.sh"
set -euo pipefail

KCFG="$AWS_STATE_DIR/kubeconfig"
[ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG"
# shellcheck source=/dev/null
source "$AWS_IMAGES_ENV"
# Self-label (#71): the rung refs below are the committed last-resolved
# CACHE of scripts/lib.sh (what registry.sh mirrored), not a fresh graph
# resolution, and the run says so. The update suite resolves its act pairs
# at run start and prints THAT label instead (OPERAND_PINS_LABEL_SKIP=1).
if [ -z "${OPERAND_PINS_LABEL_SKIP:-}" ]; then
  log "operand pins: the committed last-resolved CACHE (scripts/lib.sh) — V0 $ETCD_DELIVERED_V0 / V1 $ETCD_DELIVERED_V1 / V2 $ETCD_DELIVERED_V2 — not a fresh graph resolution"
fi
OPERAND="${ECR_ETCD_IMAGE_V2:?run scripts/aws/registry.sh digests}"
# Version of the operand rung mirrored as ECR_ETCD_IMAGE_V2 (lib.sh ladder).
# These are shared with every script that sources this library; unused here
# alone.
# shellcheck disable=SC2034
OPERAND_VERSION="$ETCD_VERSION_V2"
# Delivered rung of $OPERAND (#42, ADR-0038): the spec.deliveredVersion
# every AWS suite declares alongside it (the V2 rung of the lib ladder).
# shellcheck disable=SC2034
OPERAND_DELIVERED_VERSION="$ETCD_DELIVERED_V2"
# The respin repository on AWS (#42, ADR-0038 ND7): re-points the kind
# ladder's ETCD_RESPIN_REPO at ECR. registry.sh digests records the full
# reference as ECR_ETCD_RESPIN_REPO; the fallback covers an env file
# written before the respin step existed.
# shellcheck disable=SC2034
ETCD_RESPIN_REPO="${ECR_ETCD_RESPIN_REPO:-$ETCD_RESPIN_REPO}"
# shellcheck disable=SC2034
CLIENT_DP=dp4
# shellcheck disable=SC2034
CLIENT_NS=eqo-e2e-client
# Ownership label (#18 steer: the AWS fleet is shared). Every quorum the
# harness creates carries it; fleet-wide listings in verify.sh and the
# suites filter on it so foreign EtcdClusters are never checked, and
# cleanup always names the exact objects a suite created.
HARNESS_QUORUM_LABEL="harness-quorum=true"
DATA_ROOT="$MEMBER_DATA_ROOT"
NLB_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/scripts/aws/nlb.sh"

kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

# STS posture preflight (#18, ADR-0035): every AWS suite runs over the
# control operator's assumed AWS identity. Fail fast if a static
# credential sneaks back or a Dataplane leaves the sts profile — a suite
# must never prove green on the retired ServiceAccount token path.
sts_preflight() {
  local dp
  for dp in "${AWS_CLUSTERS[@]}"; do
    is_data_plane "$dp" || continue
    if kc "$dp" -n "$QUORUM_NAMESPACE" get serviceaccount quorum-control >/dev/null 2>&1; then
      fail "$dp still carries the static quorum-control ServiceAccount (ADR-0035)"
    fi
    # A mgmt-less shape carries no EKS control member: the Dataplane posture
    # lives on the EXTERNAL control plane (the created ROSA cluster, ADR-0047
    # D2a) — whose teardown the OpenShift layer owns, and by fleet-down time
    # that plane is already deleted. The mgmt-side reads below would then read
    # a context that never existed and fail every plane (found live 2026-11-28:
    # the mixed fleet's first down stopped at quorums-zero, 'Dataplane dp1 is
    # not on the sts profile'). They apply only to a shape with its own EKS
    # control member.
    has_mgmt || continue
    if kc mgmt -n "$QUORUM_NAMESPACE" get secret "$dp-kubeconfig" >/dev/null 2>&1; then
      fail "mgmt still stores the $dp-kubeconfig Secret (ADR-0035)"
    fi
    [ "$(kc mgmt get dataplane "$dp" -o jsonpath='{.spec.sts.clusterName}' 2>/dev/null || true)" \
        = "$FLEET-$dp" ] \
      || fail "Dataplane $dp is not on the sts profile (ADR-0035)"
    [ -z "$(kc mgmt get dataplane "$dp" -o jsonpath='{.spec.kubeconfigSecret.name}' 2>/dev/null || true)" ] \
      || fail "Dataplane $dp still sets kubeconfigSecret (ADR-0035)"
  done
}
sts_preflight

# profile <one|three> — sets NAME and PLANES for the profile. PLANES is
# the MEMBER COUNT vehicle only (the manifest's spec.members and the
# per-member assertions): which planes actually host them is the control
# operator's load-aware pick (#53, ADR-0048), read back from
# status.placement.current — never these names.
profile() {
  case "${1:-}" in
    one)   NAME=eqo-one;   PLANES=(dp1) ;;
    three) NAME=eqo-three; PLANES=(dp1 dp2 dp3) ;;
    *) echo "usage: $0 one|three" >&2; exit 2 ;;
  esac
}

E2E_FAILURES=0
E2E_PASSES=0
E2E_NOTES=0
assert() { # assert <description> <command...> — print PASS/FAIL, count
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'PASS  %s\n' "$desc"; E2E_PASSES=$((E2E_PASSES + 1))
  else
    printf 'FAIL  %s\n' "$desc"; E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}
# settle <seconds> <command...> — retry a check until it passes or the
# budget runs out, then return its verdict. For residue assertions whose
# check is a list call served from the API server's watch cache, which
# can trail etcd by seconds right after a namespace deletion (#54 run 2:
# namespace NotFound on dp1 while its pod and PVC still listed). A
# genuine leftover outlives the budget and still fails; a cache trail
# never does. Use only for reads, never for state changes.
settle() {
  local budget="$1"; shift
  local deadline=$(( $(date +%s) + budget ))
  until "$@" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then return 1; fi
    sleep 2
  done
}
# note <description> — record a witnessed quantity that gates nothing
# (#52: a kind-only witness's AWS samples are recorded, not asserted; the
# kind act carries the gate). Printed like an assert but never counted.
note() {
  printf 'NOTE  %s\n' "$1"; E2E_NOTES=$((E2E_NOTES + 1))
}

finish() { # finish — summary; exit nonzero if any assertion failed
  printf '== %s: %d passed, %d failed\n' "$(basename "$0")" "$E2E_PASSES" "$E2E_FAILURES"
  if [ "$E2E_FAILURES" -gt 0 ]; then
    dump_state
    fail "$E2E_FAILURES assertion(s) failed"
  fi
}

# dump_state — cluster state for a failed run, under state/aws-deploy
dump_state() {
  local out="$ROOT/state/aws-deploy/failure-${NAME:-e2e}.txt" c
  {
    echo "### mgmt ###"
    # Harness-owned quorums only (#18 steer): foreign quorums on the
    # shared fleet are not this suite's state to collect.
    kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster -l "$HARNESS_QUORUM_LABEL" -o yaml 2>&1 || true
    kc mgmt -n etcd-multicluster-operator logs deploy/etcd-multicluster-operator-controller-manager --tail=80 2>&1 || true
    for c in "${PLANES[@]:-dp1}"; do
      echo "### $c ###"
      kc "$c" get pods -A -o wide 2>&1 || true
      kc "$c" -n "${NAME:-x}" get member,pod -o yaml 2>&1 || true
    done
  } > "$out" 2>&1
  log "failure state written to $out"
}

cluster_json() { kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o json; }
cluster_exists() { kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" >/dev/null 2>&1; }

condition_status() { # condition_status <type> — status of an EtcdCluster condition
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" \
    -o jsonpath="{.status.conditions[?(@.type==\"$1\")].status}"
}

# status_endpoint [quorum] — the quorum's consumer URL as the control
# operator resolved it (https://<nlb-dns>:<port>). Consumers read this,
# never spec.endpoint.host: with provider aws-nlb the host does not exist
# until the operator has created a pool NLB, and the port is the
# operator's pick (ADR-0031 D1, ADR-0043).
status_endpoint() {
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "${1:-$NAME}" -o jsonpath='{.status.endpoint}'
}

# wait_endpoint_ready [timeout] [quorum] — EndpointReady=True. For an
# aws-nlb quorum that means the listener exists AND every target of the
# quorum's target group is healthy (ADR-0031 D1), so it subsumes a target
# health wait without the harness ever driving the registration.
wait_endpoint_ready() {
  local timeout="${1:-600}" q="${2:-$NAME}"
  wait_for "EndpointReady=True on $q" "$timeout" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $q \
        -o jsonpath='{.status.conditions[?(@.type==\"EndpointReady\")].status}')\" = True ]"
}

# ENDPOINT_PORT_RANGE — the control operator's --endpoint-port-range (#36);
# the suites never set a port, they assert the one the operator picked lies
# in it. scripts/aws/deploy.sh deploys the same variable's value.
ENDPOINT_PORT_RANGE="${ENDPOINT_PORT_RANGE:-2379-2428}"

# port_in_range <port> — is the port inside ENDPOINT_PORT_RANGE?
port_in_range() {
  [ "$1" -ge "${ENDPOINT_PORT_RANGE%-*}" ] && [ "$1" -le "${ENDPOINT_PORT_RANGE#*-}" ]
}

# quorum_endpoint [quorum] [timeout-seconds] — the quorum's published
# client URL (status.endpoint), the only place its port is read (#36).
# Waits for it (the operator publishes in the first pass, but not before
# the object exists); prints the URL, or fails the script on timeout.
# Call in a plain assignment so set -e carries a failure.
quorum_endpoint() {
  local q="${1:-$NAME}" timeout="${2:-300}" ep deadline
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    ep="$(status_endpoint "$q" 2>/dev/null || true)"
    if [ -n "$ep" ]; then printf '%s\n' "$ep"; return 0; fi
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 3
  done
  fail "$q published no status.endpoint within ${timeout}s"
}

# endpoint_is_pool_slot <quorum> — status.endpoint is exactly the pool NLB
# DNS name and port of the listener AWS holds TAGGED with the quorum
# (nlb.sh slot reads the store, status.endpoint is the published view), and
# the port lies in ENDPOINT_PORT_RANGE. Reads only; never mutates AWS.
endpoint_is_pool_slot() {
  local slot dns port
  slot="$("$NLB_SH" slot "$1" 2>/dev/null || true)"
  [ "$(printf '%s\n' "$slot" | grep -c .)" = 1 ] || return 1
  read -r _ dns port <<< "$slot"
  [ "$(status_endpoint "$1")" = "https://$dns:$port" ] && port_in_range "$port"
}

# nlb_targets <quorum> — the target table the NLB reports, one "ip:port"
# per line (sorted, unique). AWS stays the truth; nlb.sh only reads it.
nlb_targets() {
  { "$NLB_SH" status "$1" 2>/dev/null || true; } \
    | awk 'NF >= 2 {print $1 ":" $2}' | sort -u
}

# member_pod_ips <quorum> <dp> — the member Services' pod IPs from their
# EndpointSlices: the addresses the plane's LBC registers (ADR-0031 D3).
# A Service is named after its member, and a member's name is not its
# plane (ND11: <quorum>-<plane>-a/-b), so the quorum's Services on the
# plane are enumerated, not composed. The Services live in the quorum's
# fleet-identity namespace (#54, ADR-0049), read via status.fleet.id —
# never re-derived — while the service names still carry the quorum
# prefix.
member_pod_ips() {
  local ns svc ips
  ns="$(fleet_ns_of "$1")"
  [ -n "$ns" ] || return 0
  for svc in $(kc "$2" -n "$ns" get services -o name 2>/dev/null \
      | sed -n "s|^service/$1-||p" || true); do
    [ -n "$svc" ] || continue
    ips="$(kc "$2" -n "$ns" get endpointslice -l "kubernetes.io/service-name=$1-$svc" \
      -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true)"
    printf '%s\n' $ips
  done
}

# expected_tg_targets <quorum> — the union of the quorum's member pod IPs
# on the member container port (2379): what its target group must contain.
# Every data plane is scanned, not just the profile's PLANES: a move or an
# evacuation changes the member set, and only namespaces that exist carry
# a member's EndpointSlice (ADR-0031 D3).
expected_tg_targets() {
  local q="$1" dp ip
  for dp in "${AWS_CLUSTERS[@]}"; do
    is_data_plane "$dp" || continue
    for ip in $(member_pod_ips "$q" "$dp"); do printf '%s:2379\n' "$ip"; done
  done | sort -u
}

# tg_tracks_pods <quorum> — the target group equals the member pod-IP
# union: LBC reconciliation owns target membership now, so a move or a
# restart retargets the NLB without a harness sync.
tg_tracks_pods() {
  local want have
  want="$(expected_tg_targets "$1")"
  have="$(nlb_targets "$1")"
  [ -n "$have" ] && [ "$have" = "$want" ]
}

# member_pod <dp> [quorum] — the member name control placed on the plane
# (status.placement.current, #42 ADR-0039). A member's name is not its
# plane: it carries the -a/-b suffix (ND11) and is authoritative for the
# projected Member, its pod, its Service, its certificate and its claim.
# Empty when the quorum has no member on the plane.
placement_member() {
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "${2:-$NAME}" \
    -o jsonpath="{.status.placement.current[?(@.name==\"$1\")].member}"
}
member_pod() { placement_member "$1" "${2:-$NAME}"; }

# --- failure-domain policy (#8, ADR-0036) ----------------------------------
# EtcdCluster.spec.failureDomain is cluster or clusterZone. The control
# operator must satisfy it at every launch and replacement; the suites
# validate that explicitly (assert_placement) after each of those points
# instead of trusting it. The suites create BOTH policies: pass the policy
# to launch.sh / move.sh / multi.sh as FAILURE_DOMAIN, default cluster.

# policy_arg <value> — validate a failure-domain policy name
policy_arg() {
  case "$1" in
    cluster|clusterZone) printf '%s\n' "$1" ;;
    *) echo "failureDomain must be cluster or clusterZone (got '$1')" >&2; exit 2 ;;
  esac
}

# member_pod_node <dp> [quorum] — the node the member's pod runs on
member_pod_node() {
  kc "$1" -n "$(fleet_ns_of "${2:-$NAME}")" get pod "$(member_pod "$1" "${2:-$NAME}")" -o jsonpath='{.spec.nodeName}'
}

# node_zone_of <dp> <node> — the node's topology.kubernetes.io/zone label
node_zone_of() {
  kc "$1" get node "$2" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}'
}

# member_spec <dp> <field> [quorum] — one Member.spec field of the member
# projected on that plane (zone, advertisement.nodeName, advertisement.address;
# the field is a jsonpath below .spec)
member_spec() {
  kc "$1" -n "$(fleet_ns_of "${3:-$NAME}")" get member "$(member_pod "$1" "${3:-$NAME}")" -o jsonpath="{.spec.$2}"
}

# member_planes <quorum> — the member planes in status, one per line
member_planes() {
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{range .status.memberStatuses[*]}{.dataPlane}{"\n"}{end}'
}

# placement_planes <quorum> — the planes hosting the quorum's settled
# members (status.placement.current, #42 ADR-0039), one per line
placement_planes() {
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{range .status.placement.current[*]}{.name}{"\n"}{end}'
}

# placement_settled <quorum> — exit 0 iff current counts spec.members and
# target equals current set-wise (ADR-0039's stability rule: a settled
# quorum's target is its current).
placement_settled() {
  local q="$1" want cur tgt
  want="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" -o jsonpath='{.spec.members}')"
  cur="$(placement_planes "$q")"
  [ "$(printf '%s\n' "$cur" | grep -c .)" = "$want" ] || return 1
  tgt="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
    -o jsonpath='{.status.placement.target[*].name}')"
  # shellcheck disable=SC2086 # intentional: [*].name is space-joined, so
  # the unquoted expansion is what puts one plane per line — quoted, a
  # 3-member target compares "dp1 dp2 dp3" against current's "dp1,dp2,dp3"
  # and the check can never pass (found live at CP2: launch three's only
  # failure; the 1-member launch-one pass hid it).
  [ "$(printf '%s\n' "$cur" | sort | paste -sd, -)" = "$(printf '%s\n' $tgt | sort | paste -sd, -)" ]
}

# member_address_ok <dp> [quorum] — the address-after-scheduling invariant
# (ADR-0036 I3): the member advertises the IP of the node its pod runs on.
# Member.spec.advertisement.address, Member.status.nodeIP and the pod's own
# status.hostIP are one address, and Member.spec.advertisement.nodeName is the
# pod's node.
member_address_ok() {
  local dp="$1" q="${2:-$NAME}" ns addr node stip podip podnode m
  m="$(member_pod "$dp" "$q")"
  [ -n "$m" ] || return 1
  # The member lives in the quorum's fleet namespace (#54, ADR-0049), not one
  # named after the quorum.
  ns="$(fleet_ns_of "$q")"
  addr="$(member_spec "$dp" advertisement.address "$q")"
  node="$(member_spec "$dp" advertisement.nodeName "$q")"
  stip="$(kc "$dp" -n "$ns" get member "$m" -o jsonpath='{.status.nodeIP}')"
  podip="$(kc "$dp" -n "$ns" get pod "$m" -o jsonpath='{.status.hostIP}')"
  podnode="$(member_pod_node "$dp" "$q")"
  [ -n "$addr" ] && [ "$addr" = "$podip" ] && [ "$addr" = "$stip" ] && [ -n "$node" ] && [ "$node" = "$podnode" ]
}

# member_posture_ok <dp> [quorum] — the peer SAN check is ON (ADR-0036 I5):
# the member Service is externalTrafficPolicy Local and no etcd pod carries a
# peer SAN-verification skip flag. A cloud quorum that only forms with the
# skip is a defect, never a configuration.
member_posture_ok() {
  local dp="$1" q="${2:-$NAME}" ns m
  m="$(member_pod "$dp" "$q")"
  [ -n "$m" ] || return 1
  ns="$(fleet_ns_of "$q")"
  [ "$(kc "$dp" -n "$ns" get service "$m" -o jsonpath='{.spec.externalTrafficPolicy}')" = Local ] &&
    kc "$dp" -n "$ns" get pod "$m" -o json | jq -e \
      '[.spec.containers[]? | ((.args // []) + (.command // []))[] | select(contains("skip-client-san"))] | length == 0' >/dev/null
}

# placement_ok <quorum> — exit 0 iff the quorum satisfies its policy as the
# cluster actually runs, not as the control operator claims:
#   cluster     one member per distinct Dataplane;
#   clusterZone that, and for EVERY member the assigned Member.spec.zone,
#               the zone of its ADVERTISED node (Member.spec.advertisement.nodeName, whose
#               IP is the advertised address) and the zone of the node its
#               POD runs on are one zone — pairwise distinct across members —
#               and memberStatuses[].zone reports the same (ADR-0036 I6).
# Under either policy EVERY member advertises its pod's node IP and keeps the
# Local / SAN-check-on posture (I3, I5): checked here so it holds at launch
# and after every replacement, evacuation and re-advertise.
# The operator's own verdict must agree: PlacementVerified=True for the
# CURRENT generation (reason DistinctPlanes / DistinctZones), so a verdict
# from before a replacement is never accepted. Sets PLACEMENT_REPORT to a
# one-line summary (plane=zone ...) for logs.
placement_ok() {
  local q="${1:-$NAME}" policy members planes dp n gen cgen cstatus creason
  local zone anchor_zone pod_zone status_zone zones="" want_reason
  PLACEMENT_REPORT=""
  policy="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" -o jsonpath='{.spec.failureDomain}')"
  policy="${policy:-cluster}"
  members="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" -o jsonpath='{.spec.members}')"
  planes="$(member_planes "$q")"
  n="$(printf '%s\n' "$planes" | grep -c . || true)"
  [ "$n" -eq "$members" ] || return 1
  [ "$(printf '%s\n' "$planes" | sort -u | wc -l)" -eq "$members" ] || return 1

  gen="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" -o jsonpath='{.metadata.generation}')"
  cgen="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].observedGeneration}')"
  cstatus="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].status}')"
  creason="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].reason}')"
  want_reason=DistinctPlanes
  [ "$policy" = clusterZone ] && want_reason=DistinctZones
  [ "$cgen" = "$gen" ] && [ "$cstatus" = True ] && [ "$creason" = "$want_reason" ] || return 1
  for dp in $planes; do
    member_address_ok "$dp" "$q" && member_posture_ok "$dp" "$q" || return 1
  done

  [ "$policy" = clusterZone ] || { PLACEMENT_REPORT="${planes//$'\n'/ } (cluster)"; return 0; }
  for dp in $planes; do
    zone="$(member_spec "$dp" zone "$q")"
    [ -n "$zone" ] || return 1
    anchor_zone="$(node_zone_of "$dp" "$(member_spec "$dp" advertisement.nodeName "$q")")"
    pod_zone="$(node_zone_of "$dp" "$(member_pod_node "$dp" "$q")")"
    status_zone="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
      -o jsonpath="{.status.memberStatuses[?(@.dataPlane==\"$dp\")].zone}")"
    [ "$anchor_zone" = "$zone" ] && [ "$pod_zone" = "$zone" ] && [ "$status_zone" = "$zone" ] || return 1
    zones+="$zone"$'\n'
    PLACEMENT_REPORT+="$dp=$zone "
  done
  [ "$(printf '%s' "$zones" | sort -u | wc -l)" -eq "$members" ]
}

# assert_placement <label> [quorum] — wait for the policy to hold (the
# verdict follows the projection, so it lags a replacement), then assert
# it. Run at launch and after every replacement or evacuation.
assert_placement() {
  local label="$1" q="${2:-$NAME}" policy
  policy="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" -o jsonpath='{.spec.failureDomain}')"
  # Three planes can each need a Karpenter node launch (about NODE_LAUNCH_S
  # apiece, in parallel) before their pods are scheduled and adopted.
  wait_for "$label: $q satisfies failureDomain ${policy:-cluster}" "$((4 * NODE_LAUNCH_S))" placement_ok "$q"
  placement_ok "$q" || true
  assert "$label: $q satisfies failureDomain ${policy:-cluster} (${PLACEMENT_REPORT:-?})" placement_ok "$q"
}

# url_host <https://host:port> / url_port <https://host:port>
url_host() { printf '%s' "$1" | sed -nE 's#^https://([^:]+):([0-9]+).*#\1#p'; }
url_port() { printf '%s' "$1" | sed -nE 's#^https://([^:]+):([0-9]+).*#\2#p'; }

# member_endpoint <dp> <clientEndpoint|peerEndpoint> — the member's
# advertised URL from EtcdCluster status (nodeIP:assigned NodePort)
member_endpoint() {
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" \
    -o jsonpath="{.status.memberStatuses[?(@.dataPlane==\"$1\")].$2}"
}
member_client_endpoint() { member_endpoint "$1" clientEndpoint; }
member_peer_endpoint()   { member_endpoint "$1" peerEndpoint; }

# etcdctl_in <dp> <etcdctl args...> — run etcdctl inside that data plane's
# member pod, against the member's OWN advertised client endpoint, with the
# pod's own mTLS material (the path the readiness probe uses).
etcdctl_in() {
  local dp="$1" ep; shift
  ep="$(member_client_endpoint "$dp")"
  [ -n "$ep" ] || fail "no client endpoint for $NAME on $dp"
  kc "$dp" -n "$(fleet_ns_of)" exec "$(member_pod "$dp")" -c etcd -- /usr/bin/etcdctl \
    --endpoints="$ep" \
    --cacert=/etc/etcd/tls/ca/ca.crt --cert=/etc/etcd/tls/server/tls.crt \
    --key=/etc/etcd/tls/server/tls.key "$@"
}

# host_pod <dp> <name> <script> — run a short root hostPath pod on the data
# plane's node with /var/lib/kubelet mounted at /host-kubelet; prints its
# log. Used only to inspect/clean our member data directory.
host_pod() {
  local dp="$1" name="$2" script="$3" phase
  kc "$dp" delete pod "$name" -n default --ignore-not-found --wait >/dev/null
  kc "$dp" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: default
spec:
  restartPolicy: Never
  containers:
  - name: host
    image: $OPERAND
    command: ["/bin/sh", "-c", $(printf '%s' "$script" | jq -Rs .)]
    securityContext: {runAsUser: 0}
    volumeMounts:
    - {name: kubelet, mountPath: /host-kubelet}
  volumes:
  - name: kubelet
    hostPath: {path: /var/lib/kubelet}
YAML
  local deadline=$(( $(date +%s) + 240 ))
  while :; do
    phase="$(kc "$dp" -n default get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "$phase" in Succeeded|Failed) break ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || { kc "$dp" -n default delete pod "$name" --wait=false >/dev/null || true; fail "host pod $name on $dp timed out"; }
    sleep 3
  done
  kc "$dp" -n default logs "$name"
  kc "$dp" -n default delete pod "$name" --wait=false >/dev/null || true
  [ "$phase" = Succeeded ] || fail "host pod $name on $dp ended $phase"
}

# data_dir_state <dp> — "present" or "absent" for this cluster's hostPath
# data root on the plane's node (DATA_ROOT/<fleet identity>). A PVC-backed
# member keeps its data on its claim, so on a PVC-backed plane (the AWS
# default) the directory must be absent at every point: "present" there is
# hostPath leakage. On a hostPath plane nothing deletes it when a Member
# goes — the deletion cleaner pod was retired (ADR-0050, #4) — so it stays
# until the next member pod at that path wipes it or wipe_data_dir does.
data_dir_state() {
  host_pod "$1" "eqo-datadir-$NAME" \
    "if [ -d /host-kubelet/${DATA_ROOT#/var/lib/kubelet/}/$(fleet_ns_of) ]; then echo present; else echo absent; fi"
}

# fleet_ns_of [quorum] — the quorum's plane namespace, which is its fleet
# identity (#54, ADR-0049): status.fleet.id, derived by the control operator
# from (management cluster, management namespace, name). Read, never
# re-derived, and cached: the identity is deterministic, so a suite may keep
# asking after the EtcdCluster is deleted (the cache holds what the finalizer
# is retiring).
declare -gA FLEET_NS_BY_QUORUM=()
fleet_ns_of() {
  local q="${1:-$NAME}" ns
  ns="${FLEET_NS_BY_QUORUM[$q]:-}"
  if [ -z "$ns" ]; then
    ns="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" \
      -o jsonpath='{.status.fleet.id}' 2>/dev/null || true)"
    [ -n "$ns" ] && FLEET_NS_BY_QUORUM[$q]="$ns"
  fi
  printf '%s' "$ns"
}

# teardown_cluster — delete the EtcdCluster and wait for everything it
# projected to go (the stop semantics, shared by stop.sh and launch.sh's
# clean slate). Returns after the finalizer, the per-plane namespaces and
# the mgmt Secrets are gone. The namespace wait covers EVERY data plane:
# placement is load-aware (#53), so the quorum's namespaces can sit on
# any planes — waiting on a plane that never hosted one returns at once.
teardown_cluster() {
  local dp
  if cluster_exists; then
    kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$NAME" --wait=false >/dev/null
  fi
  wait_for "EtcdCluster $NAME removed" 300 bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME"
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $(fleet_ns_of) gone on $dp" 300 bash -c "
      ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace '$(fleet_ns_of)'"
  done
  # No listener/target-group cleanup here: the control operator's aws-nlb
  # finalizer deletes this quorum's listener and target group, and deletes
  # the fleet NLB once its last listener is gone (ADR-0031 D2). The suites
  # never mutate the NLB.
}

# clear_harness_quorums — delete EVERY harness-owned EtcdCluster (label
# harness-quorum=true, any namespace) with the operators live, and wait
# until each quorum's per-plane namespace is gone, so the finalizers
# retire the NLB listeners/target groups, the namespaces and the member
# PVCs (#39: the chain owns teardown; #45: fleet.sh park zeroes the
# fleet through this before taking the planes down). Foreign quorums are
# never touched. Lifted from update.sh's clean-slate block; the suites'
# inline copies collapse onto this helper in #39's chunk.
clear_harness_quorums() {
  local standing="" listed=0 _ ns q dp
  # Retry listing briefly so a transient exec-plugin or apiserver blip is
  # never misread as "no harness quorums to clear" (found live in #53 when a
  # background brew upgrade unlinked aws for ~2s during teardown).
  for _ in 1 2 3 4 5 6; do
    if standing="$(kc mgmt get etcdclusters -A -l "$HARNESS_QUORUM_LABEL" \
      -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.status.fleet.id}{"\n"}{end}')"; then
      listed=1
      break
    fi
    sleep 5
  done
  if [ "$listed" -ne 1 ]; then
    log "ERROR: failed to list harness EtcdClusters on mgmt after retries"
    return 1
  fi
  standing="$(printf '%s\n' "$standing" | grep . || true)"
  if [ -z "$standing" ]; then
    log "no harness quorums to clear"
    return 0
  fi
  log "deleting harness EtcdClusters: $(echo "$standing" | awk '{print $1 "/" $2}' | tr '\n' ' ')"
  # The fleet namespace is read from status.fleet.id while the CR still
  # carries it (#54): the record goes with the object, and that name is what
  # the finalizer retires on each plane.
  while read -r ns q _fid; do
    kc mgmt -n "$ns" delete etcdcluster "$q" --wait=false >/dev/null
  done <<< "$standing"
  wait_for "harness EtcdClusters removed" 900 bash -c "
    [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt get etcdclusters -A -l harness-quorum=true -o name 2>/dev/null)\" ]"
  while read -r _ q fid; do
    [ -n "$fid" ] || continue
    for dp in "${DATA_PLANES[@]}"; do
      wait_for "namespace $fid gone on $dp" 600 bash -c "
        ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace '$fid' 2>/dev/null"
    done
  done <<< "$standing"
}

# plane_pvc_backed <dp> — exit 0 iff the plane's Dataplane carries a data
# claim template, i.e. the members it places are PVC-backed (#13,
# ADR-0032); otherwise they fall back to the hostPath default.
plane_pvc_backed() {
  [ -n "$(kc mgmt get dataplane "$1" -o jsonpath='{.spec.volumeClaimTemplates[*].name}' 2>/dev/null || true)" ]
}

# wipe_data_dir <dp> — remove this cluster's hostPath member data from the
# node: the clean-slate step before launch, and the backstop that clears a
# hostPath plane after a stop or move. No operator deletes hostPath data when
# its Member goes (the deletion cleaner was retired, ADR-0050, #4); the next
# member pod at that path would wipe it at start (wipe-stale-data).
wipe_data_dir() {
  host_pod "$1" "eqo-wipe-$NAME" \
    "rm -rf /host-kubelet/${DATA_ROOT#/var/lib/kubelet/}/$(fleet_ns_of) && echo wiped" >/dev/null
}

# --- the fleet's zero state (#39) -------------------------------------------
# One definition of "the chain left nothing behind", shared by the creator
# suites' tails, the chain runner's EXIT trap and fleet.sh park: no harness
# quorum, no canary pod, no member claim/volume on any plane, no available
# EBS orphan and no pool NLB. The query strings and helpers live HERE only
# (harness/zero-state-gate.sh, in make lint, fails on any re-inlining).
# Fleet-wide, not label-scoped: it is the CHAIN's zero state — a foreign
# quorum legitimately holding a pool NLB and member claims fails it by
# design, so run it on a fleet the harness owns.

no_harness_quorums() {
  [ -z "$(kc mgmt get etcdclusters -A -l "$HARNESS_QUORUM_LABEL" -o name 2>/dev/null)" ]
}

# no_canary_pods — the etcd-version canary (#44, ADR-0042) carries no owner
# reference, so nothing may outlive the quorums: fleet-wide, every plane,
# every namespace (a suite's own namespace-scoped canary checks stay in the
# suite; this is the zero-state form).
no_canary_pods() {
  local dp found=""
  for dp in "${DATA_PLANES[@]}"; do
    found+="$(kc "$dp" get pods -A \
      -l etcd-multicluster.managed.openshift.io/canary=etcd-version -o name 2>/dev/null || true)"
  done
  [ -z "$found" ]
}

# no_orphan_volumes — the CSI driver deletes a member claim's EBS volume
# asynchronously once the PV goes; this is the "none left available" check
# (the wait that precedes it budgets the drain).
no_orphan_volumes() {
  [ -z "$(awsx ec2 describe-volumes \
    --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
    --query 'Volumes[?State==`available`].VolumeId' --output text 2>/dev/null \
    | tr ' \t' '\n\n' | grep . || true)" ]
}

# pool_empty — the control operator deletes a pool NLB with its last
# listener (ADR-0031 D2, ADR-0043); with every quorum deleted the whole
# pool (<fleet>-vip-*) must be gone, not just NLB #0.
pool_empty() { [ -z "$("$NLB_SH" pool 2>/dev/null)" ]; }

# assert_fleet_zero — assert the zero state (assertions via assert, the
# async drains via wait_for). Callers: the creator suites' tails, the
# chain runner's EXIT trap (#39: the chain owns teardown even on a
# mid-run stop) and fleet.sh park's assert step.
assert_fleet_zero() {
  local dp
  assert "no harness EtcdCluster remains on the fleet" no_harness_quorums
  assert "no etcd-version canary pod remains on any plane" no_canary_pods
  for dp in "${DATA_PLANES[@]}"; do
    # A claim disappears with its namespace, but the list is served from
    # the API server's watch cache and the CSI delete lands asynchronously
    # — budget both drains before asserting (the PVC check was one-shot
    # until the #54 samename run tripped on a just-deleted claim).
    wait_for "no PVCs remain on $dp" 120 bash -c \
      "! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pvc -A --no-headers 2>/dev/null | grep -q ."
    assert "no PVCs remain on $dp" bash -c "
      ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pvc -A --no-headers 2>/dev/null | grep -q ."
    # A member claim's PV is deleted asynchronously once the claim goes
    # (the CSI driver's delete is not instantaneous); budget the drain
    # before asserting.
    wait_for "no PVs remain on $dp" 300 bash -c \
      "! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pv --no-headers 2>/dev/null | grep -q ."
    assert "no PVs remain on $dp" bash -c \
      "! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pv --no-headers 2>/dev/null | grep -q ."
  done
  wait_for "no available EBS volumes tagged for member claims" 600 no_orphan_volumes
  assert "no available EBS orphans tagged kubernetes.io/created-for/pvc/name" no_orphan_volumes
  wait_for "every pool NLB is gone with its last listener" 300 pool_empty
  assert "no pool NLB remains (the operator deleted each with its last listener)" pool_empty
}

# --- the fail-closed zero state (#15) ---------------------------------------
# The same zero state, read so that a FAILED read is a FAILED check — never
# an empty fleet — and with no delete anywhere. Used where the sweep above
# must not run: the tuning chain's EXIT trap (run.sh's standalone `tuning`
# mode) and harness/aws/e2e/tuning.sh's own preflight and tail.
# Stricter than the harness-label form on purpose: tuning refuses beside ANY
# EtcdCluster, so its zero state counts every EtcdCluster in every
# namespace. The drains are budgeted with settle (it returns, never exits),
# and every check is printed, so residue fails visibly and is left as found.
zero_etcdclusters_strict() {
  local out
  out="$(kc mgmt get etcdclusters -A -o name)" || return 1
  [ -z "$out" ]
}
zero_canary_pods_strict() {
  local dp out
  for dp in "${DATA_PLANES[@]}"; do
    out="$(kc "$dp" get pods -A -l etcd-multicluster.managed.openshift.io/canary=etcd-version -o name)" || return 1
    [ -z "$out" ] || return 1
  done
  return 0
}
zero_pvcs_strict() { # <plane>
  local out
  out="$(kc "$1" get pvc -A -o name)" || return 1
  [ -z "$out" ]
}
zero_pvs_strict() { # <plane>
  local out
  out="$(kc "$1" get pv -o name)" || return 1
  [ -z "$out" ]
}
zero_orphan_volumes_strict() {
  local out
  out="$(awsx ec2 describe-volumes \
    --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
    --query 'Volumes[?State==`available`].VolumeId' --output text)" || return 1
  [ -z "${out//[[:space:]]/}" ]
}
zero_pool_nlbs_strict() {
  local out
  out="$(awsx elbv2 describe-load-balancers \
    --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].LoadBalancerName" \
    --output text)" || return 1
  [ -z "${out//[[:space:]]/}" ]
}
assert_fleet_zero_strict() {
  local dp
  assert "no EtcdCluster of any label remains on the fleet (the list read succeeded)" zero_etcdclusters_strict
  assert "no etcd-version canary pod remains on any plane (every read succeeded)" zero_canary_pods_strict
  for dp in "${DATA_PLANES[@]}"; do
    settle 120 zero_pvcs_strict "$dp" || true
    assert "no PVCs remain on $dp (the read succeeded)" zero_pvcs_strict "$dp"
    settle 300 zero_pvs_strict "$dp" || true
    assert "no PVs remain on $dp (the read succeeded)" zero_pvs_strict "$dp"
  done
  settle 600 zero_orphan_volumes_strict || true
  assert "no available EBS volume tagged for a member claim (the read succeeded)" zero_orphan_volumes_strict
  settle 300 zero_pool_nlbs_strict || true
  assert "no pool NLB remains (the read succeeded)" zero_pool_nlbs_strict
}

# wait_default_sa <cluster> <namespace> — wait until kube-controller-manager
# mints ServiceAccount/default in a freshly created namespace, closing the
# Kubernetes #66689 race where an immediate Pod create fails admission with
# 'error looking up service account <ns>/default: serviceaccount "default" not found'.
wait_default_sa() {
  local cluster="$1" ns="$2"
  wait_for "default ServiceAccount in $cluster/$ns" 30 \
    kc "$cluster" -n "$ns" get serviceaccount default
}

# recreate_client_ns <cluster> <namespace> — delete if present, create fresh,
# and wait for ServiceAccount/default before callers apply a client Pod.
recreate_client_ns() {
  local cluster="$1" ns="$2"
  kc "$cluster" delete namespace "$ns" --ignore-not-found --wait >/dev/null 2>&1 || true
  kc "$cluster" create namespace "$ns" >/dev/null
  wait_default_sa "$cluster" "$ns"
}

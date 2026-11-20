#!/usr/bin/env bash
# AWS fleet e2e: pool — the NLB pool and the operator-assigned listener
# slots (#36, ADR-0043): packing, spill-over to further NLBs, freed-slot
# reuse and delete-on-empty, on 7 one-member quorums.
#
# Needs the control operator deployed with ENDPOINT_PORT_RANGE=2379-2381 (a
# THREE-port range, so each pool NLB holds 3 listeners and the pool spills
# at the 4th and 7th quorum without 50 of them):
#
#   ENDPOINT_PORT_RANGE=2379-2381 scripts/aws/deploy.sh operators   # operator step
#   ENDPOINT_PORT_RANGE=2379-2381 harness/aws/e2e/pool.sh
#   scripts/aws/deploy.sh operators                                 # restore
#
# Acts:
#   1. seven harness-labelled one-member quorums are created; the pool must
#      be exactly eqo-vip-0, eqo-vip-1, eqo-vip-2 holding 3, 3 and 1
#      listeners, every quorum EndpointReady on a distinct (NLB, port) slot
#      AWS holds tagged with it, the two full NLBs each using the WHOLE
#      range (ports repeat across NLBs) and the third the lowest port; an
#      etcdctl put/get goes through every quorum's status.endpoint.
#   2. reuse: two quorums on eqo-vip-0 are deleted; two NEW quorums must
#      land on eqo-vip-0 at exactly the freed ports (lowest free slot first,
#      no rebalancing: the quorums on the other NLBs keep their slots).
#   3. delete-on-empty: the quorum on eqo-vip-2 is deleted; eqo-vip-2 must be
#      deleted with its last listener.
#   4. teardown: every suite quorum deleted; zero harness quorums, zero pool
#      NLBs and no unattached member EBS volume remain.
#
# The harness sets no port anywhere and never creates, syncs or detaches AWS
# resources: nlb.sh is read-only here and AWS state (the NLBs, the tagged
# listeners) is the truth the assertions read. A brand-new NLB is
# provisioning for 2-5 minutes, during which its quorum reports
# TargetsUnhealthy/NoTargets (expected, budgeted below).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"
PREFIX="${QUORUM_PREFIX:-awspool}"
POOL_BASE="$FLEET-vip"
QUORUMS=("${PREFIX}1" "${PREFIX}2" "${PREFIX}3" "${PREFIX}4" "${PREFIX}5" "${PREFIX}6" "${PREFIX}7")
RANGE_FIRST="${ENDPOINT_PORT_RANGE%-*}"
RANGE_LAST="${ENDPOINT_PORT_RANGE#*-}"
RANGE_SIZE=$((RANGE_LAST - RANGE_FIRST + 1))
RANGE_PORTS="$(seq "$RANGE_FIRST" "$RANGE_LAST" | paste -sd' ' -)"
# A new NLB provisions for 2-5 min before it can take targets.
ENDPOINT_BUDGET_S=1200
# Test the harness's own assumption, not just the operator's: the suite's
# arithmetic (3/3/1 over 7 quorums) only holds for a 3-port range.
[ "$RANGE_SIZE" = 3 ] \
  || fail "pool.sh needs ENDPOINT_PORT_RANGE of exactly 3 ports (got $ENDPOINT_PORT_RANGE): deploy the operator with ENDPOINT_PORT_RANGE=2379-2381"

TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
  kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# --- helpers ---------------------------------------------------------------

# pool_names / pool_counts — the pool's NLB names and listener counts, in
# name order, comma-joined (nlb.sh pool: "<name> <state> <listeners>")
pool_names()  { "$NLB" pool | awk '{print $1}' | paste -sd, -; }
pool_counts() { "$NLB" pool | awk '{print $3}' | paste -sd, -; }
pool_states() { "$NLB" pool | awk '{print $2}' | sort -u | paste -sd, -; }

# slot_of <quorum> — "<nlb-name> <dns> <port>" AWS holds for the quorum
slot_nlb()  { "$NLB" slot "$1" | awk '{print $1}'; }
slot_port() { "$NLB" slot "$1" | awk '{print $3}'; }

# ports_on <nlb-name> <quorums...> — the listener ports the given quorums
# hold on that NLB, sorted and space-joined
ports_on() {
  local nlb="$1" q; shift
  for q in "$@"; do
    if [ "$(slot_nlb "$q")" = "$nlb" ]; then slot_port "$q"; fi
  done | sort -n | paste -sd' ' -
}

# on_nlb <nlb-name> <quorums...> — the quorums holding a slot on that NLB
on_nlb() {
  local nlb="$1" q; shift
  for q in "$@"; do
    if [ "$(slot_nlb "$q")" = "$nlb" ]; then printf '%s\n' "$q"; fi
  done
}

create_pool_quorum() { # <quorum> — one member; placement and port are the operator's
  kc mgmt -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $1
  namespace: $QUORUM_NAMESPACE
  labels:
    # Harness-owned (#18 steer): fleet-wide listings ignore foreign quorums.
    harness-quorum: "true"
spec:
  members: 1
  image: $OPERAND
  deliveredVersion: "$OPERAND_DELIVERED_VERSION"
  failureDomain: cluster
  endpoint:
    provider: aws-nlb
YAML
}

quorum_healthy() {
  [ "$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="QuorumHealthy")].status}' 2>/dev/null)" = True ]
}

wait_pool_quorum() { # <quorum> — healthy, EndpointReady (listener + target health), targets healthy
  wait_for "$1 QuorumHealthy=True" "$((5 * NODE_LAUNCH_S))" quorum_healthy "$1"
  wait_endpoint_ready "$ENDPOINT_BUDGET_S" "$1"
  "$NLB" wait "$1" >/dev/null
}

delete_pool_quorum() { # <quorum> — delete and wait the finalizer + planes' namespaces gone
  local dp
  kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$1" --ignore-not-found --wait=false >/dev/null
  wait_for "$1 EtcdCluster removed" 600 bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n '$QUORUM_NAMESPACE' get etcdcluster '$1' 2>/dev/null"
  for dp in dp1 dp2 dp3 dp4; do
    wait_for "namespace $1 gone on $dp" 600 bash -c "
      ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace '$1' 2>/dev/null"
  done
}

# client_up <quorums...> — a pod on dp4 (it hosts no member) carrying each
# quorum's client mTLS material at /certs/<quorum>, operate.sh's client
# path: it reaches the quorum across the Transit Gateway through the NLB.
client_up() {
  local q k mounts="" volumes=""
  kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait >/dev/null
  kc "$CLIENT_DP" create namespace "$CLIENT_NS" >/dev/null
  for q in "$@"; do
    mkdir -p "$TMP/$q"
    for k in ca.crt tls.crt tls.key; do
      kc mgmt -n "$QUORUM_NAMESPACE" get secret "$q-client-tls" -o jsonpath="{.data.${k//./\\.}}" \
        | base64 -d > "$TMP/$q/$k"
      [ -s "$TMP/$q/$k" ] || fail "client secret $q-client-tls lacks $k"
    done
    kc "$CLIENT_DP" -n "$CLIENT_NS" create secret generic "client-tls-$q" \
      --from-file="$TMP/$q/ca.crt" --from-file="$TMP/$q/tls.crt" --from-file="$TMP/$q/tls.key" >/dev/null
    mounts+="    - {name: certs-$q, mountPath: /certs/$q, readOnly: true}"$'\n'
    volumes+="  - {name: certs-$q, secret: {secretName: client-tls-$q}}"$'\n'
  done
  kc "$CLIENT_DP" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: etcd-client, namespace: $CLIENT_NS}
spec:
  terminationGracePeriodSeconds: 0
  containers:
  - name: etcdctl
    image: $OPERAND
    command: ["/bin/sh", "-c", "sleep 7200"]
    volumeMounts:
$mounts
  volumes:
$volumes
YAML
  # dp4 keeps no warm node (ADR-0036): the pending client pod makes Karpenter
  # launch one.
  kc "$CLIENT_DP" -n "$CLIENT_NS" wait --for=condition=Ready pod/etcd-client \
    --timeout="$((2 * NODE_LAUNCH_S))s" >/dev/null
}

# etcdc <quorum> <etcdctl args...> — etcdctl in the client pod against the
# quorum's status.endpoint with its own client mTLS material
etcdc() {
  local q="$1"; shift
  kc "$CLIENT_DP" -n "$CLIENT_NS" exec etcd-client -- /usr/bin/etcdctl \
    --endpoints="$(status_endpoint "$q")" --cacert="/certs/$q/ca.crt" \
    --cert="/certs/$q/tls.crt" --key="/certs/$q/tls.key" --command-timeout=10s "$@"
}

# kv_roundtrip <quorum> — a put through the quorum's published endpoint is
# read back through it (the value is unique per run and quorum, so another
# quorum's data can never satisfy it)
kv_roundtrip() {
  local q="$1" key="eqo-pool/$1" val="v-$$-$RANDOM"
  etcdc "$q" put "$key" "$val" >/dev/null || return 1
  [ "$(etcdc "$q" get "$key" --print-value-only)" = "$val" ]
}

distinct_slots() { # <quorums...> — distinct "<nlb> <port>" pairs among them
  local q
  for q in "$@"; do printf '%s %s\n' "$(slot_nlb "$q")" "$(slot_port "$q")"; done | sort -u | wc -l
}

orphan_volumes() {
  awsx ec2 describe-volumes \
    --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
    --query "Volumes[?State=='available'].VolumeId" --output text 2>/dev/null \
    | tr ' \t' '\n\n' | grep . || true
}
no_orphan_volumes() { [ -z "$(orphan_volumes)" ]; }
pool_empty() { [ -z "$("$NLB" pool)" ]; }
operator_range_flag() {
  kc mgmt -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager \
    -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' \
    | grep -Fqx -- "--endpoint-port-range=$ENDPOINT_PORT_RANGE"
}

# --- preflight and clean slate ---------------------------------------------
assert "the control operator runs with --endpoint-port-range=$ENDPOINT_PORT_RANGE" operator_range_flag
assert "all data planes registered Ready" bash -c "
  for dp in dp1 dp2 dp3 dp4; do
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt get dataplane \$dp \
        -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ] || exit 1
  done"
# A previous run's quorums (including the replacements of act 2).
for q in "${QUORUMS[@]}" "${PREFIX}8" "${PREFIX}9"; do
  if kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$q" >/dev/null 2>&1; then
    log "removing $q from a previous run"
    delete_pool_quorum "$q"
  fi
done
wait_for "the NLB pool is empty before the suite (no standing aws-nlb quorum)" 600 pool_empty

# --- act 1: pack, spill over, serve -----------------------------------------
log "act 1: creating ${#QUORUMS[@]} one-member quorums (range $ENDPOINT_PORT_RANGE: 3 listeners per NLB)"
for q in "${QUORUMS[@]}"; do create_pool_quorum "$q"; done
for q in "${QUORUMS[@]}"; do wait_pool_quorum "$q"; done

assert "the pool is exactly $POOL_BASE-0, -1 and -2 (got $(pool_names))" \
  test "$(pool_names)" = "$POOL_BASE-0,$POOL_BASE-1,$POOL_BASE-2"
assert "the NLBs hold 3, 3 and 1 listeners (got $(pool_counts))" test "$(pool_counts)" = "3,3,1"
assert "every pool NLB is active (got $(pool_states))" test "$(pool_states)" = active
for q in "${QUORUMS[@]}"; do
  assert "$q is EndpointReady=True" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $q \
        -o jsonpath='{.status.conditions[?(@.type==\"EndpointReady\")].status}')\" = True ]"
  assert "$q status.endpoint is the slot AWS holds tagged with it, port in $ENDPOINT_PORT_RANGE (got $(status_endpoint "$q"))" \
    endpoint_is_pool_slot "$q"
done
assert "the seven quorums hold seven distinct (NLB, port) slots (got $(distinct_slots "${QUORUMS[@]}"))" \
  test "$(distinct_slots "${QUORUMS[@]}")" = 7
assert "$POOL_BASE-0 uses the whole range ($RANGE_PORTS; got $(ports_on "$POOL_BASE-0" "${QUORUMS[@]}"))" \
  test "$(ports_on "$POOL_BASE-0" "${QUORUMS[@]}")" = "$RANGE_PORTS"
assert "$POOL_BASE-1 repeats the whole range ($RANGE_PORTS; got $(ports_on "$POOL_BASE-1" "${QUORUMS[@]}"))" \
  test "$(ports_on "$POOL_BASE-1" "${QUORUMS[@]}")" = "$RANGE_PORTS"
assert "$POOL_BASE-2 holds the lowest port $RANGE_FIRST (got $(ports_on "$POOL_BASE-2" "${QUORUMS[@]}"))" \
  test "$(ports_on "$POOL_BASE-2" "${QUORUMS[@]}")" = "$RANGE_FIRST"

client_up "${QUORUMS[@]}"
for q in "${QUORUMS[@]}"; do
  wait_for "put/get through $q's endpoint $(status_endpoint "$q")" 300 kv_roundtrip "$q"
  assert "etcdctl put/get roundtrip through $q's status.endpoint" kv_roundtrip "$q"
done

# --- act 2: freed slots are reused -------------------------------------------
mapfile -t ON_FIRST < <(on_nlb "$POOL_BASE-0" "${QUORUMS[@]}")
[ "${#ON_FIRST[@]}" = 3 ] || fail "act 2: expected 3 quorums on $POOL_BASE-0, found ${#ON_FIRST[@]}"
GONE_A="${ON_FIRST[0]}"; GONE_B="${ON_FIRST[1]}"
FREED="$(printf '%s\n%s\n' "$(slot_port "$GONE_A")" "$(slot_port "$GONE_B")" | sort -n | paste -sd' ' -)"
STAYED_NLB0="${ON_FIRST[2]}"
STAYED_NLB0_PORT="$(slot_port "$STAYED_NLB0")"
log "act 2: deleting $GONE_A and $GONE_B on $POOL_BASE-0 (freeing ports $FREED); $STAYED_NLB0 keeps :$STAYED_NLB0_PORT"
delete_pool_quorum "$GONE_A"
delete_pool_quorum "$GONE_B"
assert "$POOL_BASE-0 is down to 1 listener (got $(pool_counts))" test "$(pool_counts)" = "1,3,1"

NEW_A="${PREFIX}8"; NEW_B="${PREFIX}9"
create_pool_quorum "$NEW_A"; create_pool_quorum "$NEW_B"
wait_pool_quorum "$NEW_A"; wait_pool_quorum "$NEW_B"
assert "$NEW_A and $NEW_B both landed on $POOL_BASE-0, not on a new NLB (got $(slot_nlb "$NEW_A"), $(slot_nlb "$NEW_B"))" \
  test "$(slot_nlb "$NEW_A") $(slot_nlb "$NEW_B")" = "$POOL_BASE-0 $POOL_BASE-0"
assert "the new quorums took exactly the freed ports ($FREED; got $(ports_on "$POOL_BASE-0" "$NEW_A" "$NEW_B"))" \
  test "$(ports_on "$POOL_BASE-0" "$NEW_A" "$NEW_B")" = "$FREED"
assert "$STAYED_NLB0 kept its slot :$STAYED_NLB0_PORT on $POOL_BASE-0 (no rebalancing)" \
  test "$(slot_nlb "$STAYED_NLB0") $(slot_port "$STAYED_NLB0")" = "$POOL_BASE-0 $STAYED_NLB0_PORT"
assert "the pool is back to $POOL_BASE-0/-1/-2 with 3, 3 and 1 listeners (got $(pool_names): $(pool_counts))" \
  test "$(pool_names)=$(pool_counts)" = "$POOL_BASE-0,$POOL_BASE-1,$POOL_BASE-2=3,3,1"

LIVE=()
for q in "${QUORUMS[@]}" "$NEW_A" "$NEW_B"; do
  if [ "$q" != "$GONE_A" ] && [ "$q" != "$GONE_B" ]; then LIVE+=("$q"); fi
done
assert "the live set is 7 quorums (got ${#LIVE[@]})" test "${#LIVE[@]}" = 7
client_up "${LIVE[@]}"
for q in "$NEW_A" "$NEW_B"; do
  wait_for "put/get through the replacement $q's endpoint" 300 kv_roundtrip "$q"
  assert "etcdctl put/get roundtrip through the replacement $q's status.endpoint" kv_roundtrip "$q"
done

# --- act 3: an NLB is deleted with its last listener --------------------------
mapfile -t ON_LAST < <(on_nlb "$POOL_BASE-2" "${LIVE[@]}")
[ "${#ON_LAST[@]}" = 1 ] || fail "act 3: expected exactly 1 quorum on $POOL_BASE-2, found ${#ON_LAST[@]}"
log "act 3: deleting ${ON_LAST[0]}, the only quorum on $POOL_BASE-2"
delete_pool_quorum "${ON_LAST[0]}"
pool_without_last() { [ "$(pool_names)" = "$POOL_BASE-0,$POOL_BASE-1" ]; }
wait_for "$POOL_BASE-2 deleted with its last listener" 300 pool_without_last
assert "$POOL_BASE-2 is gone; the pool is $POOL_BASE-0 and -1 with 3 and 3 listeners (got $(pool_names): $(pool_counts))" \
  test "$(pool_names)=$(pool_counts)" = "$POOL_BASE-0,$POOL_BASE-1=3,3"

# --- teardown: the fleet ends as it began --------------------------------------
for q in "${LIVE[@]}"; do
  if [ "$q" != "${ON_LAST[0]}" ]; then delete_pool_quorum "$q"; fi
done
wait_for "every pool NLB is gone with its last listener" 300 pool_empty
assert "no pool NLB remains (got '$("$NLB" pool | paste -sd';' -)')" pool_empty
assert "no harness EtcdCluster remains on the fleet" bash -c "
  [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdclusters -l harness-quorum=true -o name 2>/dev/null)\" ]"
wait_for "no available EBS volumes tagged for member claims" 600 no_orphan_volumes
assert "no available EBS orphans tagged kubernetes.io/created-for/pvc/name (got $(orphan_volumes | paste -sd, -))" \
  no_orphan_volumes

finish

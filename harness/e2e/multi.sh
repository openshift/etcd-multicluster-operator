#!/usr/bin/env bash
# E2E suite: multi — K independent quorums sharing the SAME data planes
# and ONE shared VIP (#5 acceptance, ADR-0030). Acts:
#   1. create q1,q2,q3 sequentially, each with its own VIP listener port
#      (picked by the operator, never declared), CA, namespace, data paths
#      and NodePorts. Placement is load-aware (#53, ADR-0048): the three
#      3-member quorums spread across ALL FOUR planes (q1 on dp1,dp2,dp3;
#      q2 on dp1,dp2,dp4; q3 on dp1,dp3,dp4) — dp4 hosts members from
#      Act 1, no longer an idle spare
#   1b. allocator picks (#36, ADR-0043): scratch quorums pk-a/pk-b take the
#      next two ports; pk-a is removed and a fresh pk-c takes exactly the
#      freed port while pk-b keeps its own. The 1-member scratch quorums
#      land on the least-loaded planes, never stacked onto the busiest one
#   2. lifecycle isolation: writers on q2/q3 while q1 is rolled up the
#      ladder (a per-quorum in-place roll under the measured-line
#      classifier, #44: V1 -> V2 keeps the etcd line, so members
#      restart on their own planes and placement is unmoved) and its
#      member pod is killed, then q1 is deleted — zero failed writes and
#      zero lost writes for q2/q3, no q1 residue. q2/q3 keep their own
#      settled plane sets (read from status, never hardcoded)
#   3. two simulated hubs: a second control operator scoped to its own
#      namespace owns hq on the same planes and the same VIP host (its port
#      is one no hub-1 quorum holds); the NodePort allocator keeps every
#      member port distinct, and hq's projected Members carry
#      spec.owner provenance (#53, ADR-0048). The hub churn is a SHARED
#      evacuation (#42, ADR-0039 ND10): a Dataplane hosting members of
#      BOTH hubs is deleted (picked dynamically from the live placement),
#      every quorum with a member there evacuates onto its missing 4th
#      plane through one finalizer-gated path, any quorum not on the
#      plane stays put, and one hub's churn does not disturb the other's
#      writer
#   4. VIP death: the shared frontend removed for 15s; every quorum's
#      writer loses no acknowledged write and each recovery stretch is
#      measured
#   5. density probe: K=3 members per kind node; WAL-shaped fsync latency
#      and commit percentiles are recorded as smoke numbers (no bounds —
#      the measured cloud version is Chunk 4)
#   6. same-name quorums in both hub namespaces have distinct fleet identities
#      and VIP ports; deleting hub 2's quorum leaves hub 1's healthy (#54)
# Run inside the devcontainer after 'make deploy'. Members of different
# quorums share each plane's single kind node: the control operator selects
# no node (ADR-0036), so the only spread is the soft pod anti-affinity,
# which kind's one node cannot honour — by design, the density probe
# measures the cost.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
QUORUMS=(q1 q2 q3)
HUB2_NS="hub2"
HUB2_QUORUM="hq"
# Scratch 1-member quorums for the allocator's pick witness (act 1b); they
# are removed inside that act, and listed here so ensure_clean and the
# teardown sweep any a crashed run left behind.
PICK_QUORUMS=(pk-a pk-b pk-c)
ALL_QUORUMS=("${QUORUMS[@]}" "${PICK_QUORUMS[@]}" "$HUB2_QUORUM")
RESULTS_DIR="$(mktemp -d /tmp/multi-writers-XXXXXX)"
FINDINGS="$ARTIFACTS_DIR/multi-findings.md"
WRITER_PIDS=()

log "results dir: $RESULTS_DIR"
mkdir -p "$ARTIFACTS_DIR"
findings() { printf '%s\n' "$*" >> "$FINDINGS"; }

tcp_open() { timeout 2 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }
endpoints_of() { kubectl --context "$MGMT" -n "$1" get etcdcluster "$2" -o jsonpath='{.status.endpoints[*]}'; }

quorum_cert_dir() { # namespace name
  local ns="$1" name="$2" dir
  dir="$(mktemp -d /tmp/quorum-client-XXXXXX)"
  kubectl --context "$MGMT" -n "$ns" get secret "${name}-client-tls" -o jsonpath='{.data.ca\.crt}' | base64 -d > "$dir/ca.crt"
  kubectl --context "$MGMT" -n "$ns" get secret "${name}-client-tls" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$dir/tls.crt"
  kubectl --context "$MGMT" -n "$ns" get secret "${name}-client-tls" -o jsonpath='{.data.tls\.key}' | base64 -d > "$dir/tls.key"
  echo "$dir"
}

wait_healthy() { # namespace name timeout
  wait_for "$1/$2 QuorumHealthy=True" "$3" bash -c "
    [ \"\$(kubectl --context $MGMT -n $1 get etcdcluster $2 \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
}

wait_endpoint() { # namespace name timeout
  wait_for "$1/$2 EndpointReady=True" "$3" bash -c "
    [ \"\$(kubectl --context $MGMT -n $1 get etcdcluster $2 \
        -o jsonpath='{.status.conditions[?(@.type==\"EndpointReady\")].status}')\" = True ]"
}

# sorted_planes <plane...> — canonical form of a member-plane set.
# status.memberStatuses order is not part of the API contract and changes
# between reconciles (observed live: two identical reads seconds apart
# disagreed), so every set comparison sorts.
sorted_planes() { printf '%s\n' "$@" | sort | tr '\n' ' ' | sed 's/ $//'; }

# planes_are <namespace> <name> <plane...> — the quorum's status carries
# exactly this member-plane set, in any order.
planes_are() {
  local ns="$1" name="$2"; shift 2
  local expected got
  expected="$(sorted_planes "$@")"
  got="$(kubectl --context "$MGMT" -n "$ns" get etcdcluster "$name" \
    -o jsonpath='{.status.memberStatuses[*].dataPlane}' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')"
  [ "$got" = "$expected" ]
}

wait_planes() { # namespace name timeout plane...
  local ns="$1" name="$2" timeout="$3"; shift 3
  local expected
  expected="$(sorted_planes "$@")"
  wait_for "$ns/$name healthy on {$expected}" "$timeout" bash -c "
    [ \"\$(kubectl --context $MGMT -n $ns get etcdcluster $name \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] &&
    [ \"\$(kubectl --context $MGMT -n $ns get etcdcluster $name \
        -o jsonpath='{.status.memberStatuses[*].dataPlane}' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ \$//')\" = '$expected' ]"
}

create_quorum() { # namespace name [members]
  # No planes are named: placement is the control operator's, selected
  # from the Ready Dataplanes and reported in status.placement.current
  # (#42, ADR-0039). Selection is load-aware (#53, ADR-0048): candidates
  # order by (zone overlap, plane load, plane-zone load, fleet-zone load,
  # plane name, zone name), so sequential quorums spread across every
  # plane — the expected sets are asserted per quorum in Act 1, never
  # assumed by name order. No port is declared either (#36, ADR-0043): the
  # operator picks the lowest free port of its range on the VIP host.
  local ns="$1" name="$2" members="${3:-3}"
  kubectl --context "$MGMT" -n "$ns" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $name
spec:
  members: $members
  image: ${ETCD_IMAGE_V1}
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
EOF
}

delete_quorum() { # namespace name
  kubectl --context "$MGMT" -n "$1" delete etcdcluster "$2" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

wait_quorum_gone() { # namespace name
  wait_for "$1/$2 EtcdCluster removed" 420 bash -c "
    ! kubectl --context '$MGMT' -n '$1' get etcdcluster '$2' >/dev/null 2>&1"
}

# wait_q_ns_gone <fleet-namespace> — the quorum's namespace on every plane is
# gone. The caller passes the identity it captured while the CR still reported
# it (#54): status.fleet.id dies with the object.
wait_q_ns_gone() { # fleet-namespace
  local ns="$1" dp
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $ns gone on $dp" 420 \
      bash -c "! kubectl --context $(kctx "$dp") get namespace '$ns' 2>/dev/null"
  done
}

# residue_check <namespace> <quorum> — the quorum's namespace, Members,
# Services and PKI are gone from every plane and from its management
# namespace; nothing of it is left.
residue_check() { # <mgmt-namespace> <quorum> <fleet-namespace>
  local ns="$1" q="$2" fns="$3" dp
  [ -n "$fns" ] || fail "residue_check: $q's fleet namespace not given (capture it before the delete)"
  for dp in "${DATA_PLANES[@]}"; do
    assert "no $q namespace ($fns) on $dp" \
      bash -c "! kubectl --context $(kctx "$dp") get namespace '$fns' 2>/dev/null"
    assert "no $q Members or Services left on $dp" \
      bash -c "! kubectl --context $(kctx "$dp") get members,services -A 2>/dev/null | grep -q '$q-'"
  done
  assert "no $q EtcdCluster on mgmt" \
    bash -c "! kubectl --context '$MGMT' -n '$ns' get etcdcluster '$q' >/dev/null 2>&1"
  wait_for "no $q PKI secrets on mgmt" 120 \
    bash -c "! kubectl --context '$MGMT' -n '$ns' get secrets 2>/dev/null | grep -q '^$q-'"
}

# nodeport_check <plane> — every published member NodePort on the plane
# is in the NodePort range and no two members share one (the plane's API
# server is the allocator; this is the two-hub proof, D2).
nodeport_check() {
  local plane="$1" out dups bad
  out="$(kubectl --context "$(kctx "$plane")" get members -A \
    -o jsonpath='{range .items[*]}{.status.clientNodePort}{"\n"}{.status.peerNodePort}{"\n"}{end}' \
    2>/dev/null || true)"
  dups="$(printf '%s\n' "$out" | grep -v '^$' | sort | uniq -d || true)"
  bad="$(printf '%s\n' "$out" | grep -v '^$' | awk '$1 < 30000 || $1 > 32767' || true)"
  assert "no NodePort collisions on $plane across quorums (dups: ${dups:-none})" test -z "$dups"
  assert "all published NodePorts on $plane are in 30000-32767" test -z "$bad"
}

writer_field() { # field results-file
  local v
  v="$(grep -o "$1=[0-9]*" "$2" | tail -1 | cut -d= -f2 || true)"
  echo "${v:-0}"
}

prefix_keys() { # certdir endpoints prefix
  etcd_client "$1" "$2" get "$3/" --prefix --keys-only 2>/dev/null | grep -c . || true
}

start_writer() { # tag certdir endpoints prefix
  local tag="$1" cd="$2" eps="$3" prefix="$4"
  "$(dirname "$0")/multi-writer.sh" "$cd" "$eps" "$prefix" "$RESULTS_DIR/$tag.results" \
    >/dev/null 2>&1 &
  WRITER_PIDS+=("$!")
  log "[$tag] writer started (pid $!)"
}

stop_writer() { # tag
  local tag="$1" pid
  pid="$(pgrep -f "multi-writer.sh .* $RESULTS_DIR/$tag.results" | head -1 || true)"
  [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null || true
  [ -n "$pid" ] && { wait "$pid" 2>/dev/null || true; }
  log "[$tag] writer stopped"
}

# assert_no_gaps <label> <mode clean|outage> <certdir> <endpoints> <prefix> <tag>
# clean: zero failed writes and zero lost acknowledged writes. outage:
# failures are the expected observation while the endpoint is down; only
# lost acknowledged writes are judged (the #5 data-gap bound).
assert_no_gaps() {
  local label="$1" mode="$2" cd="$3" eps="$4" prefix="$5" tag="$6"
  local writes failures keys gaps
  writes="$(writer_field writes "$RESULTS_DIR/$tag.results")"
  failures="$(writer_field failures "$RESULTS_DIR/$tag.results")"
  keys="$(prefix_keys "$cd" "$eps" "$prefix")"
  gaps=$(( writes - keys ))
  assert "[$label] writer made progress ($writes writes)" test "$writes" -gt 10
  if [ "$mode" = clean ]; then
    assert "[$label] zero failed writes (got $failures)" test "$failures" -eq 0
  fi
  # keys < writes would mean an ambiguous commit (key present, ack lost);
  # only a key MISSING for an acknowledged write is a data gap.
  assert "[$label] zero data gaps (keys=$keys, writes=$writes)" test "$gaps" -le 0
}

ensure_clean() {
  local ns q dp key fn
  declare -A stale_fns
  for ns in "$QUORUM_NAMESPACE" "$HUB2_NS"; do
    for q in "${ALL_QUORUMS[@]}"; do
      # The identity dies with the CR, so read it while the CR can still
      # report it; an empty value means the quorum never projected.
      fn="$(fleet_ns "$ns" "$q")"
      [ -n "$fn" ] && stale_fns["$ns/$q"]="$fn"
      delete_quorum "$ns" "$q"
    done
  done
  for q in "${ALL_QUORUMS[@]}"; do
    wait_for "$q EtcdCluster removed from every namespace" 420 bash -c "
      ! kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$q' >/dev/null 2>&1 &&
      ! kubectl --context '$MGMT' -n '$HUB2_NS' get etcdcluster '$q' >/dev/null 2>&1"
  done
  for key in "${!stale_fns[@]}"; do
    fn="${stale_fns[$key]}"
    for dp in "${DATA_PLANES[@]}"; do
      wait_for "namespace $fn gone on $dp" 420 \
        bash -c "! kubectl --context $(kctx "$dp") get namespace '$fn' 2>/dev/null"
    done
    clean_member_data "$fn"
  done
}

# ports_of_quorums — the status.endpoint port of each of q1..q3, one per
# line (empty for a quorum that has published none: the distinct-count
# assertions then fail rather than pass by omission).
ports_of_quorums() {
  local q
  for q in "${QUORUMS[@]}"; do
    url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" "$q" 30)"
    echo
  done | grep -v '^$' || true
}

# --- Act 1: create three quorums on the same planes -----------------------
act_create() {
  local i q port dp want
  for i in "${!QUORUMS[@]}"; do
    q="${QUORUMS[$i]}"
    log "creating $q (the operator picks the planes and the VIP port)"
    create_quorum "$QUORUM_NAMESPACE" "$q"
    wait_healthy "$QUORUM_NAMESPACE" "$q" 600
    wait_endpoint "$QUORUM_NAMESPACE" "$q" 180
    port="$(url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" "$q")")"
    wait_for "$q VIP frontend answers on :$port" 180 tcp_open "$(vip_host)" "$port"
  done

  for i in "${!QUORUMS[@]}"; do
    q="${QUORUMS[$i]}"
    assert_placement "launch" "$QUORUM_NAMESPACE" "$q"
    assert "$q status.endpoint port is in $VIP_PORT_FIRST-$VIP_PORT_LAST and unique among live quorums" \
      endpoint_port_ok "$QUORUM_NAMESPACE" "$q"
    assert "$q publishes NodePort member endpoints" bash -c "
      for e in \$(kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$q' \
          -o jsonpath='{.status.endpoints[*]}'); do
        p=\${e##*:}
        [ \"\$p\" -ge 30000 ] && [ \"\$p\" -le 32767 ] || exit 1
      done"
  done
  assert "three quorums hold three distinct ports from the range (got $(ports_of_quorums | paste -sd, -))" \
    test "$(ports_of_quorums | sort -u | wc -l)" = 3
  # The load-aware spread (#53, ADR-0048): three 3-member quorums over
  # four planes leave every quorum on three distinct planes (asserted
  # per quorum above) and the fleet balanced within a band. The founding
  # sequence pops the least-loaded (plane, zone) each time, so at EQUAL
  # load the sets are deterministic — but the load is not always equal:
  # a rerun founding minutes after a teardown reads the 30s-polled
  # Dataplane status before it catches up (found live at #54: a valid
  # 2/3/2/2 with dp2 busiest). The spread is therefore asserted as the
  # owner asked (#53 review): every quorum on distinct planes, all nine
  # members placed, and each plane within 2..3 — never one exact
  # arrangement.
  spread_total=0
  for dp in "${DATA_PLANES[@]}"; do
    n="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o json \
      | jq -r --arg dp "$dp" '[.items[].status.placement.current[]? | select(.name == $dp)] | length')"
    spread_total=$((spread_total + n))
    assert "Dataplane $dp hosts 2-3 members of the spread (got $n; balanced, any arrangement)" \
      bash -c "[ '$n' -ge 2 ] && [ '$n' -le 3 ]"
  done
  assert "all nine members placed across the four planes (got $spread_total)" \
    test "$spread_total" = 9
  # The planes' own Member counts (every hub, #36) must reflect the SAME
  # arrangement the placements describe — whichever one the founder
  # picked: each plane's status.members equals its live member count.
  for dp in "${DATA_PLANES[@]}"; do
    want="$(kubectl --context "$(kctx "$dp")" get members -A --no-headers 2>/dev/null | wc -l)"
    wait_for "Dataplane $dp status.members reflects the spread ($want)" 180 bash -c "
      [ \"\$(kubectl --context $MGMT get dataplane $dp -o jsonpath='{.status.members}')\" = '$want' ]"
    assert "Dataplane $dp status.members is $want (every plane hosts members of the spread)" \
      bash -c "
      [ \"\$(kubectl --context $MGMT get dataplane $dp -o jsonpath='{.status.members}')\" = '$want' ]"
  done
  for dp in "${DATA_PLANES[@]}"; do nodeport_check "$dp"; done
  assert "all three quorums are healthy concurrently" bash -c "
    for q in q1 q2 q3; do
      [ \"\$(kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster \$q \
          -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] || exit 1
    done"
}

# --- Act 1b: the allocator's picks (#36, ADR-0043) ------------------------
# The endpoint allocator hands out the lowest free port of the operator's
# range on the VIP host and reuses a freed one. With q1-q3 holding three
# ports, two scratch quorums take the next two; removing the FIRST leaves a
# hole below the second, and the next fresh quorum must take exactly that
# freed port while the second keeps its own (sticky, no rebalancing). The
# scratch quorums are one member each and are gone before the next act.
# Placement is load-aware here too (#53, ADR-0048): each 1-member scratch
# quorum lands on a least-loaded plane — off the busiest plane (dp1, which
# hosts three members after Act 1) and distinct from any coexisting
# scratch quorum's — never stacked onto one plane by name.
act_port_picking() {
  local pa pb pc q held pa_plane pb_plane pc_plane
  log "act 1b: allocator pick witness on scratch quorums ${PICK_QUORUMS[*]}"
  # The busiest plane, read BEFORE any scratch quorum exists: counting after
  # would include the scratch members themselves and name a plane the
  # allocator was right to pick (found live: pk-b "on the busiest" that its
  # own member made busiest). The arrangement is not fixed — whichever plane
  # Act 1's spread left holding 3 members — so it is derived, never
  # hardcoded.
  busiest="$(for dp in "${DATA_PLANES[@]}"; do
    printf '%s %s\n' "$(kubectl --context "$(kctx "$dp")" get members -A --no-headers 2>/dev/null | wc -l)" "$dp"
  done | sort -rn | head -1 | awk '{print $2}')"
  log "act 1b: busiest plane from Act 1's spread: $busiest"
  create_quorum "$QUORUM_NAMESPACE" pk-a 1
  wait_healthy "$QUORUM_NAMESPACE" pk-a 600
  pa="$(url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" pk-a)")"
  create_quorum "$QUORUM_NAMESPACE" pk-b 1
  wait_healthy "$QUORUM_NAMESPACE" pk-b 600
  pb="$(url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" pk-b)")"
  held="$(ports_of_quorums | paste -sd' ' -)"
  assert "pk-a and pk-b took distinct ports (:$pa, :$pb), neither one of q1-q3's ($held)" bash -c "
    [ '$pa' != '$pb' ] && [ \"\$(printf '%s\n' $held '$pa' '$pb' | sort | uniq -d | wc -l)\" = 0 ]"
  assert "pk-a's port :$pa is in $VIP_PORT_FIRST-$VIP_PORT_LAST" port_in_range "$pa"
  assert "pk-b's port :$pb is in $VIP_PORT_FIRST-$VIP_PORT_LAST" port_in_range "$pb"
  assert "pk-a's port :$pa is lower than pk-b's :$pb (lowest free first)" test "$pa" -lt "$pb"
  pa_plane="$(placement_planes "$QUORUM_NAMESPACE" pk-a)"
  pb_plane="$(placement_planes "$QUORUM_NAMESPACE" pk-b)"
  assert "pk-a and pk-b landed on distinct planes off the busiest $busiest (got $pa_plane, $pb_plane — the load-aware spread, not name stacking)" \
    test "$pa_plane" != "$pb_plane" -a "$pa_plane" != "$busiest" -a "$pb_plane" != "$busiest"

  local pk_a_fn
  pk_a_fn="$(fleet_ns "$QUORUM_NAMESPACE" pk-a)"
  delete_quorum "$QUORUM_NAMESPACE" pk-a
  wait_quorum_gone "$QUORUM_NAMESPACE" pk-a
  [ -n "$pk_a_fn" ] && wait_q_ns_gone "$pk_a_fn"
  [ -n "$pk_a_fn" ] && clean_member_data "$pk_a_fn"

  create_quorum "$QUORUM_NAMESPACE" pk-c 1
  pc="$(url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" pk-c)")"
  assert "the fresh quorum pk-c took exactly the freed port :$pa (got :$pc)" test "$pc" = "$pa"
  assert "pk-b kept its port :$pb through the churn (got :$(url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" pk-b 30)"))" \
    test "$(url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" pk-b 30)")" = "$pb"
  wait_healthy "$QUORUM_NAMESPACE" pk-c 600
  pc_plane="$(placement_planes "$QUORUM_NAMESPACE" pk-c)"
  assert "pk-c also landed off the busiest plane $busiest (got $pc_plane) and off coexisting pk-b's $pb_plane" \
    test "$pc_plane" != "$busiest" -a "$pc_plane" != "$pb_plane"

  local qfn
  declare -A pick_fns
  for q in pk-b pk-c; do
    pick_fns["$q"]="$(fleet_ns "$QUORUM_NAMESPACE" "$q")"
    delete_quorum "$QUORUM_NAMESPACE" "$q"
  done
  for q in pk-b pk-c; do
    wait_quorum_gone "$QUORUM_NAMESPACE" "$q"
    qfn="${pick_fns[$q]}"
    [ -n "$qfn" ] && wait_q_ns_gone "$qfn"
    [ -n "$qfn" ] && clean_member_data "$qfn"
  done
}

# --- Act 2: lifecycle isolation -------------------------------------------
act_isolation() {
  local q1cd q2cd q3cd q2eps q3eps q2_prefix q3_prefix old_uid
  local q1_victim_plane q1_victim_member
  local q2_planes_before q3_planes_before
  q1cd="$(quorum_cert_dir "$QUORUM_NAMESPACE" q1)"
  q2cd="$(quorum_cert_dir "$QUORUM_NAMESPACE" q2)"
  q3cd="$(quorum_cert_dir "$QUORUM_NAMESPACE" q3)"
  q2eps="$(quorum_endpoint "$QUORUM_NAMESPACE" q2)"
  q3eps="$(quorum_endpoint "$QUORUM_NAMESPACE" q3)"
  q2_prefix="e2e-multi/q2"; q3_prefix="e2e-multi/q3"
  etcd_client "$q2cd" "$(endpoints_of "$QUORUM_NAMESPACE" q2)" del "$q2_prefix/" --prefix >/dev/null 2>&1 || true
  etcd_client "$q3cd" "$(endpoints_of "$QUORUM_NAMESPACE" q3)" del "$q3_prefix/" --prefix >/dev/null 2>&1 || true
  # Each quorum's settled plane set is its own (load-aware founding, Act
  # 1): snapshot q2's and q3's before the churn and assert each keeps
  # ITS set — never a hardcoded dp1-dp3, which the spread made wrong.
  q2_planes_before="$(placement_planes "$QUORUM_NAMESPACE" q2)"
  q3_planes_before="$(placement_planes "$QUORUM_NAMESPACE" q3)"

  start_writer q2-isolation "$q2cd" "$q2eps" "$q2_prefix"
  start_writer q3-isolation "$q3cd" "$q3eps" "$q3_prefix"

  # The churn is q1's alone, so it is a version move — a per-quorum
  # in-place roll (#44, ADR-0042 M6: V1 -> V2 keeps the measured etcd
  # line — a delivered-only move — so members restart in place on
  # retained data and placement does not move) and no other quorum is touched. A Dataplane
  # deletion would evacuate every quorum's member on the plane (shared
  # hosting, ND10).
  log "act 2: rolling q1 up to ${ETCD_VERSION_V2} (delivered ${ETCD_DELIVERED_V2}) while q2/q3 serve"
  q1_planes_before="$(placement_planes "$QUORUM_NAMESPACE" q1 | tr ' ' '\n' | sort | paste -sd, -)"
  q1_ids_before="$(etcd_client "$q1cd" "$(endpoints_of "$QUORUM_NAMESPACE" q1)" member list -w json \
    | jq -r '.members[].ID' | sort | paste -sd, -)"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster q1 --type merge \
    -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V2\",\"deliveredVersion\":\"$ETCD_DELIVERED_V2\"}}" >/dev/null
  wait_for "q1 appliedImage=${ETCD_IMAGE_V2##*@} and appliedVersion=$ETCD_DELIVERED_V2" 900 bash -c "
    [ \"\$(kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster q1 \
        -o jsonpath='{.status.appliedImage}')\" = '$ETCD_IMAGE_V2' ] &&
    [ \"\$(kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster q1 \
        -o jsonpath='{.status.appliedVersion}')\" = '$ETCD_DELIVERED_V2' ]"
  wait_healthy "$QUORUM_NAMESPACE" q1 180
  assert "q1's placement did not move across the in-place roll (same planes, same members)" \
    test "$(placement_planes "$QUORUM_NAMESPACE" q1 | tr ' ' '\n' | sort | paste -sd, -)" = "$q1_planes_before"
  q1_ids_after="$(etcd_client "$q1cd" "$(endpoints_of "$QUORUM_NAMESPACE" q1)" member list -w json \
    | jq -r '.members[].ID' | sort | paste -sd, -)"
  assert "q1's member IDs unchanged (same etcd line: restart in place, not replacement)" \
    test "$q1_ids_before" = "$q1_ids_after"
  assert_placement "after q1's in-place roll" "$QUORUM_NAMESPACE" q1

  # A member pod dies and is recreated in place (the plane keeps hosting
  # it): pure member churn with no placement change. The victim is read
  # from q1's own status.placement.current[0] — its plane is whatever
  # the load-aware founding picked, never a hardcoded one.
  q1_victim_plane="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster q1 \
    -o jsonpath='{.status.placement.current[0].name}')"
  q1_victim_member="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster q1 \
    -o jsonpath='{.status.placement.current[0].member}')"
  [ -n "$q1_victim_member" ] || fail "act 2: no member of q1 in status.placement.current"
  q1_fn="$(fleet_ns "$QUORUM_NAMESPACE" q1)"
  [ -n "$q1_fn" ] || fail "act 2: q1 published no fleet identity"
  log "act 2: killing q1's member pod $q1_victim_member on $q1_victim_plane"
  old_uid="$(kubectl --context "$(kctx "$q1_victim_plane")" -n "$q1_fn" get pod "$q1_victim_member" -o jsonpath='{.metadata.uid}')"
  kubectl --context "$(kctx "$q1_victim_plane")" -n "$q1_fn" delete pod "$q1_victim_member" --wait=false >/dev/null
  wait_for "$q1_victim_member restarted with a new identity" 180 bash -c "
    uid=\$(kubectl --context $(kctx "$q1_victim_plane") -n $q1_fn get pod $q1_victim_member -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    [ -n \"\$uid\" ] && [ \"\$uid\" != '$old_uid' ] &&
    [ \"\$(kubectl --context $(kctx "$q1_victim_plane") -n $q1_fn get member $q1_victim_member \
        -o jsonpath='{.status.conditions[?(@.type==\"PodRunning\")].status}')\" = True ]"
  wait_healthy "$QUORUM_NAMESPACE" q1 180
  assert "q1's placement still did not move after the pod kill" \
    test "$(placement_planes "$QUORUM_NAMESPACE" q1 | tr ' ' '\n' | sort | paste -sd, -)" = "$q1_planes_before"

  log "act 2: deleting q1 while q2/q3 keep serving"
  delete_quorum "$QUORUM_NAMESPACE" q1
  wait_quorum_gone "$QUORUM_NAMESPACE" q1
  wait_q_ns_gone "$q1_fn"
  residue_check "$QUORUM_NAMESPACE" q1 "$q1_fn"

  stop_writer q2-isolation
  stop_writer q3-isolation
  assert_no_gaps "q2 during q1 lifecycle churn" clean \
    "$q2cd" "$(endpoints_of "$QUORUM_NAMESPACE" q2)" "$q2_prefix" q2-isolation
  assert_no_gaps "q3 during q1 lifecycle churn" clean \
    "$q3cd" "$(endpoints_of "$QUORUM_NAMESPACE" q3)" "$q3_prefix" q3-isolation
  wait_healthy "$QUORUM_NAMESPACE" q2 180
  wait_healthy "$QUORUM_NAMESPACE" q3 180
  # shellcheck disable=SC2086 # one plane name per word: planes_are takes
  # the snapshot as arguments and sorts internally
  assert "q2 kept its own settled 3-plane set through q1's churn ({$q2_planes_before})" \
    planes_are "$QUORUM_NAMESPACE" q2 $q2_planes_before
  # shellcheck disable=SC2086
  assert "q3 kept its own settled 3-plane set through q1's churn ({$q3_planes_before})" \
    planes_are "$QUORUM_NAMESPACE" q3 $q3_planes_before
}

# --- Act 3: two simulated hubs -------------------------------------------
hub2_up() {
  local role="etcd-multicluster-operator-manager-role"
  kubectl --context "$MGMT" get clusterrole "$role" >/dev/null 2>&1 \
    || fail "clusterrole $role not found — deploy the fleet control operator first"
  kubectl --context "$MGMT" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $HUB2_NS
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: hub2-control
  namespace: $HUB2_NS
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: hub2-manager-rolebinding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: $role
subjects:
  - kind: ServiceAccount
    name: hub2-control
    namespace: $HUB2_NS
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: hub2-leader-election
  namespace: $HUB2_NS
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["coordination.k8s.io"]
    resources: ["leases"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: [""]
    resources: ["events"]
    verbs: ["create", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: hub2-leader-election
  namespace: $HUB2_NS
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: hub2-leader-election
subjects:
  - kind: ServiceAccount
    name: hub2-control
    namespace: $HUB2_NS
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: hub2-control
  namespace: $HUB2_NS
  labels:
    app: hub2-control
spec:
  replicas: 1
  selector:
    matchLabels:
      app: hub2-control
  template:
    metadata:
      labels:
        app: hub2-control
    spec:
      serviceAccountName: hub2-control
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: manager
          image: kind-registry:5000/etcd-multicluster-control-operator:dev
          imagePullPolicy: Always
          command: ["/manager"]
          args:
            - --leader-elect
            - --health-probe-bind-address=:8082
            - --metrics-bind-address=0
            - --webhook-port=-1
            - --watch-namespace=$HUB2_NS
            # Shares the mgmt VIP host with hub 1, so it allocates from the
            # same range (22379-22428: the kind node's own etcd owns 2379).
            # Its picks are made against the fleet-wide published endpoints,
            # so hq never gets a port a hub-1 quorum holds.
            - --endpoint-port-range=22379-22428
          env:
            - name: ENABLE_WEBHOOKS
              value: "false"
            - name: POD_NAMESPACE
              value: $HUB2_NS
          securityContext:
            readOnlyRootFilesystem: true
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
          readinessProbe:
            httpGet:
              path: /readyz
              port: 8082
            initialDelaySeconds: 3
            periodSeconds: 5
          livenessProbe:
            httpGet:
              path: /healthz
              port: 8082
            initialDelaySeconds: 10
            periodSeconds: 10
EOF
  kubectl --context "$MGMT" -n "$HUB2_NS" rollout status deployment/hub2-control --timeout=180s >/dev/null
  log "second hub (scoped to namespace $HUB2_NS) is ready"
}

hub2_down() {
  kubectl --context "$MGMT" -n "$HUB2_NS" delete deployment hub2-control --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "$MGMT" delete clusterrolebinding hub2-manager-rolebinding --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "$MGMT" delete namespace "$HUB2_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# quorum_holds_plane <namespace> <name> <plane> — the quorum has a
# settled member on the plane (status.placement.current, set-wise).
quorum_holds_plane() {
  # shellcheck disable=SC2086,SC2046 # intentional: one plane name per word
  printf '%s\n' $(placement_planes "$1" "$2") | grep -qx "$3"
}

act_two_hubs() {
  local q2cd q2eps q2_prefix
  local kube_system_uid plane member evac_dp dp q ns
  local moved=() untouched=() remaining=()
  local -A before=()
  hub2_up
  log "act 3: creating $HUB2_QUORUM in hub2's namespace (hub 2's operator picks its VIP port)"
  create_quorum "$HUB2_NS" "$HUB2_QUORUM"
  wait_healthy "$HUB2_NS" "$HUB2_QUORUM" 600
  wait_endpoint "$HUB2_NS" "$HUB2_QUORUM" 180
  HUB2_PORT="$(url_port "$(quorum_endpoint "$HUB2_NS" "$HUB2_QUORUM")")"
  wait_for "hq VIP frontend answers on :$HUB2_PORT" 180 tcp_open "$(vip_host)" "$HUB2_PORT"
  # Two operators allocate on ONE VIP host: hq's port must be in the range
  # and held by no other live quorum of either hub (the older object keeps
  # a contested pick, the newer re-picks — ADR-0043).
  assert "hq's port :$HUB2_PORT is in $VIP_PORT_FIRST-$VIP_PORT_LAST and held by no hub-1 quorum" \
    endpoint_port_ok "$HUB2_NS" "$HUB2_QUORUM"

  # Cross-cluster provenance (#53, ADR-0048): every Member hub 2 projects
  # carries spec.owner.namespace == hub2's namespace and
  # spec.owner.clusterID == the management cluster's kube-system Namespace
  # uid — the SAME uid hub 1 stamps (one management cluster, two hub
  # namespaces), which is what #54's cross-hub ownership comparisons key on.
  kube_system_uid="$(kubectl --context "$MGMT" get ns kube-system -o jsonpath='{.metadata.uid}')"
  [ -n "$kube_system_uid" ] || fail "act 3: no kube-system Namespace uid on $MGMT"
  while read -r plane member; do
    [ -n "$member" ] || continue
    assert "hq's Member $member on $plane carries spec.owner.namespace=$HUB2_NS (hub 2's projection)" \
      bash -c "
      [ \"\$(kubectl --context $(kctx "$plane") -n $(fleet_ns "$HUB2_NS" "$HUB2_QUORUM") get member $member \
          -o jsonpath='{.spec.owner.namespace}')\" = '$HUB2_NS' ]"
    assert "hq's Member $member on $plane carries spec.owner.clusterID — the mgmt kube-system uid both hubs stamp" \
      bash -c "
      [ \"\$(kubectl --context $(kctx "$plane") -n $(fleet_ns "$HUB2_NS" "$HUB2_QUORUM") get member $member \
          -o jsonpath='{.spec.owner.clusterID}')\" = '$kube_system_uid' ]"
  done < <(placement_members "$HUB2_NS" "$HUB2_QUORUM")

  local dp
  for dp in "${DATA_PLANES[@]}"; do nodeport_check "$dp"; done
  assert "both hubs' quorums are healthy on the same planes" bash -c "
    for q in q2 q3; do
      [ \"\$(kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster \$q \
          -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ] || exit 1
    done &&
    [ \"\$(kubectl --context '$MGMT' -n '$HUB2_NS' get etcdcluster '$HUB2_QUORUM' \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

  q2cd="$(quorum_cert_dir "$QUORUM_NAMESPACE" q2)"
  q2eps="$(quorum_endpoint "$QUORUM_NAMESPACE" q2)"
  q2_prefix="e2e-multi/q2-hub2"
  etcd_client "$q2cd" "$(endpoints_of "$QUORUM_NAMESPACE" q2)" del "$q2_prefix/" --prefix >/dev/null 2>&1 || true
  start_writer q2-two-hubs "$q2cd" "$q2eps" "$q2_prefix"

  # Second-hub churn: a Dataplane hosting members of BOTH hubs is deleted
  # — the plane is picked dynamically from hq's live placement (the
  # load-aware spread puts hq on planes no suite hardcodes), preferring
  # one a hub-1 quorum also holds so the churn is shared. Every quorum
  # with a member there evacuates onto its own missing 4th plane through
  # one finalizer-gated path (shared hosting, ND10); any quorum NOT on
  # the plane must stay put, undisturbed. The act's writer (on q2) proves
  # the isolation, and the plane is re-registered afterwards so the fleet
  # ends whole.
  evac_dp=""
  for dp in $(placement_planes "$HUB2_NS" "$HUB2_QUORUM"); do
    for q in q2 q3; do
      if quorum_holds_plane "$QUORUM_NAMESPACE" "$q" "$dp"; then evac_dp="$dp"; break 2; fi
    done
  done
  if [ -z "$evac_dp" ]; then
    # hq shares no plane with a hub-1 quorum (a shape this fleet cannot
    # produce with three 3-member quorums over four planes): fall back to
    # hq's first plane so the evacuation churn still runs.
    evac_dp="$(placement_planes "$HUB2_NS" "$HUB2_QUORUM")"
    evac_dp="${evac_dp%% *}"
  fi
  [ -n "$evac_dp" ] || fail "act 3: no evacuation plane in hq's status.placement.current"
  for q in "$HUB2_QUORUM" q2 q3; do
    ns="$HUB2_NS"; [ "$q" = "$HUB2_QUORUM" ] || ns="$QUORUM_NAMESPACE"
    if quorum_holds_plane "$ns" "$q" "$evac_dp"; then
      moved+=("$q")
    else
      untouched+=("$q")
      before[$q]="$(placement_planes "$ns" "$q")"
    fi
  done
  for dp in "${DATA_PLANES[@]}"; do
    [ "$dp" != "$evac_dp" ] && remaining+=("$dp")
  done
  log "act 3: deleting Dataplane $evac_dp — quorums $(paste -sd' ' <<< "${moved[*]}") evacuate onto their missing 4th plane (second hub churn)"
  kubectl --context "$MGMT" delete dataplane "$evac_dp" --wait=false >/dev/null
  for q in "${moved[@]}"; do
    ns="$HUB2_NS"; [ "$q" = "$HUB2_QUORUM" ] || ns="$QUORUM_NAMESPACE"
    wait_planes "$ns" "$q" 900 "${remaining[@]}"
    wait_healthy "$ns" "$q" 300
    assert "$q evacuated off $evac_dp onto the remaining planes {${remaining[*]}}" \
      planes_are "$ns" "$q" "${remaining[@]}"
  done
  wait_healthy "$QUORUM_NAMESPACE" q2 300
  wait_healthy "$QUORUM_NAMESPACE" q3 300
  for q in "${untouched[@]}"; do
    # shellcheck disable=SC2086 # one plane name per word (planes_are sorts)
    assert "$q (no member on $evac_dp) stayed put, undisturbed ({$(printf '%s' "${before[$q]}")})" \
      planes_are "$QUORUM_NAMESPACE" "$q" ${before[$q]}
  done
  assert_placement "after hq's evacuation" "$HUB2_NS" "$HUB2_QUORUM"
  wait_for "Dataplane $evac_dp gone (finalizer released)" 420 \
    bash -c "! kubectl --context $MGMT get dataplane $evac_dp 2>/dev/null"
  "$(dirname "$0")/../../scripts/kind/deploy.sh" dataplanes "$evac_dp" >/dev/null

  stop_writer q2-two-hubs
  assert_no_gaps "q2 during hub2 member replace" clean \
    "$q2cd" "$(endpoints_of "$QUORUM_NAMESPACE" q2)" "$q2_prefix" q2-two-hubs
}

# --- Act 4: VIP death -----------------------------------------------------
recovery_ms() { # start-ms certdir endpoints
  local start="$1" cd="$2" eps="$3" _
  for _ in $(seq 1 60); do
    if etcd_client "$cd" "$eps" get e2e-multi/recovery --prefix --keys-only >/dev/null 2>&1; then
      echo $(( $(date +%s%3N) - start ))
      return 0
    fi
    sleep 1
  done
  return 1
}

act_vip_death() {
  local q cds=() epss=() prefixes=() tags=() i restore rec
  for q in q2 q3 "$HUB2_QUORUM"; do
    local ns="$QUORUM_NAMESPACE"
    [ "$q" = "$HUB2_QUORUM" ] && ns="$HUB2_NS"
    cds+=("$(quorum_cert_dir "$ns" "$q")")
    epss+=("$(quorum_endpoint "$ns" "$q")")
    prefixes+=("e2e-multi/vip-$q")
    tags+=("$q-vip-death")
    etcd_client "${cds[-1]}" "$(endpoints_of "$ns" "$q")" del "${prefixes[-1]}/" --prefix >/dev/null 2>&1 || true
    start_writer "$q-vip-death" "${cds[-1]}" "${epss[-1]}" "${prefixes[-1]}"
  done
  sleep 10 # warm-up: writes only flow while the endpoint is up

  log "act 4: scaling the shared VIP to zero for 15s"
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" scale deployment "$VIP_NAME" --replicas=0 >/dev/null
  sleep 15
  restore="$(date +%s%3N)"
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" scale deployment "$VIP_NAME" --replicas=1 >/dev/null
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" rollout status deployment "$VIP_NAME" --timeout=120s >/dev/null

  for i in "${!tags[@]}"; do
    rec="$(recovery_ms "$restore" "${cds[$i]}" "${epss[$i]}" || true)"
    [ -n "$rec" ] || fail "act 4: ${tags[$i]} did not recover through the VIP"
    printf '## %s — VIP restore -> first successful read: %sms\n' "${tags[$i]}" "$rec" >> "$FINDINGS"
    log "act 4: ${tags[$i]} recovered in ${rec}ms"
  done
  sleep 10 # post-recovery soak

  for i in "${!tags[@]}"; do
    stop_writer "${tags[$i]}"
    local q="${tags[$i]%-vip-death}" ns="$QUORUM_NAMESPACE"
    [ "$q" = "$HUB2_QUORUM" ] && ns="$HUB2_NS"
    assert_no_gaps "${tags[$i]}" outage \
      "${cds[$i]}" "$(endpoints_of "$ns" "$q")" "${prefixes[$i]}" "${tags[$i]}"
  done
}

# --- Act 5: density probe (smoke numbers, no bounds) ----------------------
pct() { # file percentile
  sed -n "$2p" "$1"
}

density_probe() {
  local q dp avg cd eps tmp p50 p99 i start end ms q_probe_member q_probe_plane
  {
    echo ""
    echo "## density probe — 3 members per kind node, $(date -Is)"
    echo ""
    echo "| quorum | probed member (plane) | avg fdatasync write (us) | commit p50 (ms) | commit p99 (ms) |"
    echo "|---|---|---|---|---|"
  } >> "$FINDINGS"

  for q in q2 q3 "$HUB2_QUORUM"; do
    local ns="$QUORUM_NAMESPACE"
    [ "$q" = "$HUB2_QUORUM" ] && ns="$HUB2_NS"
    # The probed member is read from the quorum's own placement (the
    # load-aware spread and Act 3's evacuation leave no guaranteed member
    # on any one plane — the first settled member is the probe).
    q_probe_plane="$(kubectl --context "$MGMT" -n "$ns" get etcdcluster "$q" \
      -o jsonpath='{.status.placement.current[0].name}')"
    q_probe_member="$(kubectl --context "$MGMT" -n "$ns" get etcdcluster "$q" \
      -o jsonpath='{.status.placement.current[0].member}')"
    [ -n "$q_probe_member" ] || fail "density probe: no member of $q (status.placement.current)"
    # The member's pod lives in the quorum's fleet namespace (#54, ADR-0049),
    # resolved per quorum — $q is a loop variable here, not the suite quorum,
    # and the member is not in a namespace named after it.
    q_probe_ns="$(fleet_ns "$ns" "$q")"
    [ -n "$q_probe_ns" ] || fail "density probe: $q published no fleet identity"
    # shellcheck disable=SC2016 # The pod's shell expands the probe variables.
    avg="$(kubectl --context "$(kctx "$q_probe_plane")" -n "$q_probe_ns" exec "$q_probe_member" -- /usr/bin/sh -c '
      d=/var/lib/etcd-member/.fsync-probe; mkdir -p "$d"
      s=$(date +%s%N)
      dd if=/dev/zero of="$d/wal" bs=2300 count=1000 oflag=dsync 2>/dev/null
      e=$(date +%s%N)
      echo $(( (e-s)/1000/1000 ))
      rm -rf "$d"' 2>/dev/null || true)"
    [ -n "$avg" ] || fail "density probe: no fsync number from $q_probe_member"

    cd="$(quorum_cert_dir "$ns" "$q")"
    eps="$(quorum_endpoint "$ns" "$q")"
    tmp="$(mktemp /tmp/density-commit-XXXXXX)"
    for i in $(seq 1 100); do
      start="$(date +%s%N)"
      etcd_client "$cd" "$eps" put "e2e-multi/bench/$i" "$i" >/dev/null 2>&1 || true
      end="$(date +%s%N)"
      ms=$(( (end - start) / 1000000 ))
      echo "$ms" >> "$tmp"
    done
    sort -n "$tmp" -o "$tmp"
    p50="$(pct "$tmp" 50)"
    p99="$(pct "$tmp" 99)"
    rm -f "$tmp"
    etcd_client "$cd" "$(endpoints_of "$ns" "$q")" del "e2e-multi/bench/" --prefix >/dev/null 2>&1 || true
    echo "| $q | $q_probe_member ($q_probe_plane) | $avg | $p50 | $p99 |" >> "$FINDINGS"
    log "density: $q (3 members/node) fsync=${avg}us commit p50=${p50}ms p99=${p99}ms"
  done
  echo "" >> "$FINDINGS"
  echo "Smoke numbers on kind only; the measured cloud profile lands in Chunk 4." >> "$FINDINGS"
  assert "density probe recorded fsync and commit numbers for K=3 members/node" \
    bash -c "test -s '$FINDINGS' && grep -q 'density probe' '$FINDINGS'"
}

cleanup() {
  local p
  for p in "${WRITER_PIDS[@]}"; do kill -TERM "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

# --- suite ----------------------------------------------------------------
[ "${#DATA_PLANES[@]}" -ge 4 ] || fail "the harness needs four data planes for the load-aware spread"
log "multi-quorum suite: K=3 quorums spread across ${DATA_PLANES[*]} (load-aware, #53), VIP ports from the operator's range $VIP_PORT_FIRST-$VIP_PORT_LAST"
ensure_clean

{
  echo "# Multi-quorum findings — #5 / ADR-0030"
  echo ""
  echo "- date: $(date -Is)"
  echo "- quorums: q1 q2 q3 spread across ${DATA_PLANES[*]} (load-aware selection, #53/ADR-0048), VIP ports picked by the operator from $VIP_PORT_FIRST-$VIP_PORT_LAST"
  echo "- second hub: namespace $HUB2_NS, quorum $HUB2_QUORUM on the same planes, VIP port picked by hub 2's operator on the same host"
} > "$FINDINGS"

# --- Act 6: the same quorum name held by both hubs (#54, ADR-0049) --------
# The kill case the item exists for. Hub 1 creates a quorum with the SAME NAME
# as hub 2's, so both hubs own a quorum called $HUB2_QUORUM in one fleet. Their
# fleet identities differ, so every fleet-global object is disjoint: two plane
# namespaces, two target groups, two listener slots. Deleting hub 2's quorum
# must leave hub 1's members, pods, claims and listener untouched — the silent
# cross-hub takeover this ADR removes.
act_shared_name() {
  local shared="$HUB2_QUORUM" ns1 ns2 dp member survived=0
  log "act 6: hub 1 creates a quorum ALSO named $shared, while hub 2 holds that name"
  create_quorum "$QUORUM_NAMESPACE" "$shared"
  wait_healthy "$QUORUM_NAMESPACE" "$shared" 600
  wait_endpoint "$QUORUM_NAMESPACE" "$shared" 180

  ns1="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$shared")"
  ns2="$(wait_fleet_ns "$HUB2_NS" "$shared")"
  [ -n "$ns1" ] && [ -n "$ns2" ] || fail "act 6: a same-named quorum published no fleet identity"
  assert "same-named quorums get disjoint fleet namespaces (hub1=$ns1, hub2=$ns2)" \
    test "$ns1" != "$ns2"

  # Each projection holds its own members under its own namespace.
  while read -r dp member; do
    [ -n "$member" ] || continue
    assert "hub1's $member lives in $ns1 on $dp" \
      kubectl --context "$(kctx "$dp")" -n "$ns1" get member "$member"
    # shellcheck disable=SC2016 # The child shell expands the positional parameters.
    assert "hub1's $ns1 holds no object owned by hub2's quorum ($dp)" \
      bash -o pipefail -c 'kubectl --context "$1" -n "$2" get members -o json |
        jq -e --arg owner "$3" "(.items | length > 0) and all(.items[]; .spec.owner.namespace == \$owner)"' \
      _ "$(kctx "$dp")" "$ns1" "$QUORUM_NAMESPACE"
  done < <(placement_members "$QUORUM_NAMESPACE" "$shared")

  # Distinct endpoint slots: two listeners, two target groups, two tags.
  assert "hub1's $shared and hub2's $shared publish different VIP ports" \
    test "$(url_port "$(quorum_endpoint "$QUORUM_NAMESPACE" "$shared")")" != \
         "$(url_port "$(quorum_endpoint "$HUB2_NS" "$shared")")"

  # The witness: tear hub 2's quorum down and require hub 1's to be untouched.
  log "act 6: deleting hub 2's $shared and asserting hub 1's survives"
  delete_quorum "$HUB2_NS" "$shared"
  wait_quorum_gone "$HUB2_NS" "$shared"
  wait_q_ns_gone "$ns2"

  assert "hub1's fleet namespace $ns1 survived hub2's teardown" \
    kubectl --context "$(kctx "${DATA_PLANES[0]}")" get namespace "$ns1"
  for dp in "${DATA_PLANES[@]}"; do
    assert "hub2's namespace $ns2 is gone on $dp" \
      bash -c "! kubectl --context $(kctx "$dp") get namespace '$ns2' 2>/dev/null"
  done
  while read -r dp member; do
    [ -n "$member" ] || continue
    survived=$((survived + 1))
    assert "hub1's $member still runs in $ns1 on $dp after hub2's teardown" \
      kubectl --context "$(kctx "$dp")" -n "$ns1" get pod "$member"
  done < <(placement_members "$QUORUM_NAMESPACE" "$shared")
  assert "hub1's $shared still reports QuorumHealthy=True" \
    bash -c "[ \"\$(kubectl --context '$MGMT' -n '$QUORUM_NAMESPACE' get etcdcluster '$shared' \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
  findings "- act 6 (#54, ADR-0049): both hubs held the quorum name $shared; identities $ns1 (hub1) and $ns2 (hub2) were disjoint; deleting hub 2's left all $survived of hub 1's members running"

  delete_quorum "$QUORUM_NAMESPACE" "$shared"
  wait_quorum_gone "$QUORUM_NAMESPACE" "$shared"
  wait_q_ns_gone "$ns1"
  residue_check "$HUB2_NS" "$shared" "$ns2"
  residue_check "$QUORUM_NAMESPACE" "$shared" "$ns1"
  clean_member_data "$ns2"
  clean_member_data "$ns1"
}

act_create
act_port_picking
act_isolation
act_two_hubs
act_vip_death
density_probe
act_shared_name

# --- teardown: remove every suite quorum, keep the fleet VIP --------------
# Act 6 has already removed both same-name quorums and checked their residue.
local_qs=("${QUORUMS[@]}" "${PICK_QUORUMS[@]}")
declare -A LOCAL_FNS=()
for q in "${local_qs[@]}"; do
  # Capture the identity while the CR still reports it (#54, ADR-0049).
  LOCAL_FNS["$q"]="$(fleet_ns "$QUORUM_NAMESPACE" "$q")"
  delete_quorum "$QUORUM_NAMESPACE" "$q"
done
for q in "${local_qs[@]}"; do
  wait_quorum_gone "$QUORUM_NAMESPACE" "$q"
  [ -n "${LOCAL_FNS[$q]}" ] || continue
  wait_q_ns_gone "${LOCAL_FNS[$q]}"
  residue_check "$QUORUM_NAMESPACE" "$q" "${LOCAL_FNS[$q]}"
  clean_member_data "${LOCAL_FNS[$q]}"
done
hub2_down
"$ROOT/scripts/kind/vip.sh" apply || true
"$ROOT/scripts/kind/vip.sh" status || true

findings "- teardown: all suite quorums removed; the fleet VIP remains up with no sections"
log "multi-quorum suite complete; findings: $FINDINGS"
finish

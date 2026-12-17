#!/usr/bin/env bash
# Shared helpers for the e2e suites (create/update/destroy). Suites run
# inside the devcontainer against the kind fleet (ADR-0013).
source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/act-pairs.sh"

# Self-label (#71): every rung ref the suites use is the committed
# last-resolved CACHE of scripts/lib.sh, not a fresh graph resolution, and
# the run says so. The update suites resolve their act pairs at run start
# (act_pairs_load) and print THAT label instead (they set
# OPERAND_PINS_LABEL_SKIP=1 before sourcing this file).
if [ -z "${OPERAND_PINS_LABEL_SKIP:-}" ]; then
  log "operand pins: the committed last-resolved CACHE (scripts/lib.sh) — V0 $ETCD_DELIVERED_V0 / V1 $ETCD_DELIVERED_V1 / V2 $ETCD_DELIVERED_V2 — not a fresh graph resolution"
fi

# Safety net for callers that forget, not the enforcement mechanism
# (#1); the meta-test plus the pipeline lint are the guarantee.
set -euo pipefail

# assert <description> <command...> — print PASS/FAIL, count failures
E2E_FAILURES=0
assert() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'PASS  %s\n' "$desc"
  else
    printf 'FAIL  %s\n' "$desc"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}

finish() { # finish — exit nonzero if any assertion failed, dump artifacts
  if [ "$E2E_FAILURES" -gt 0 ]; then
    dump_artifacts
    fail "$E2E_FAILURES assertion(s) failed"
  fi
  log "all assertions passed"
}

# --- failure-domain policy validation (#8, ADR-0036) -----------------------
# The control operator must satisfy spec.failureDomain at every launch and
# replacement, and the suites validate that explicitly at each of those
# points rather than trusting it. Kind planes are kubeconfig-profile: they
# report no zones, so kind exercises (and can only create) policy cluster —
# each member on a distinct Dataplane. The zone half of the check lives in
# the AWS suites' own lib.

# placement_ok <namespace> <name> — exit 0 iff the EtcdCluster declares
# failureDomain cluster, runs one member per distinct Dataplane (the
# status.placement.current planes, #42 ADR-0039), and the control
# operator reports PlacementVerified=True/DistinctPlanes for the CURRENT
# generation (a verdict from before a replacement is not accepted).
placement_ok() {
  local ns="$1" name="$2" ctx policy planes uniq members gen cond_gen status reason
  ctx="$(kctx mgmt)"
  policy="$(kubectl --context "$ctx" -n "$ns" get etcdcluster "$name" -o jsonpath='{.spec.failureDomain}')"
  [ "$policy" = cluster ] || return 1
  planes="$(placement_planes "$ns" "$name")"
  members="$(kubectl --context "$ctx" -n "$ns" get etcdcluster "$name" -o jsonpath='{.spec.members}')"
  uniq="$(printf '%s\n' $planes | sort -u | wc -l)"
  [ "$uniq" -eq "$members" ] || return 1
  [ "$(printf '%s\n' $planes | grep -c .)" -eq "$members" ] || return 1
  gen="$(kubectl --context "$ctx" -n "$ns" get etcdcluster "$name" -o jsonpath='{.metadata.generation}')"
  cond_gen="$(kubectl --context "$ctx" -n "$ns" get etcdcluster "$name" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].observedGeneration}')"
  status="$(kubectl --context "$ctx" -n "$ns" get etcdcluster "$name" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].status}')"
  reason="$(kubectl --context "$ctx" -n "$ns" get etcdcluster "$name" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].reason}')"
  [ "$cond_gen" = "$gen" ] && [ "$status" = True ] && [ "$reason" = DistinctPlanes ]
}

# --- control-owned placement (#42, ADR-0039) --------------------------------
# The EtcdCluster spec names no plane: the control operator selects the
# planes and reports them in status.placement.current (settled members)
# and .target (what it is converging on). Every suite reads placement
# from these, never from a spec list.

# placement_planes <namespace> <name> — the Dataplanes hosting the
# quorum's settled members, one per word.
placement_planes() {
  kubectl --context "$(kctx mgmt)" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.placement.current[*].name}'
}

# placement_members <namespace> <name> — "<plane> <member>" per settled
# member, from status.placement.current. The member name carries the
# -a/-b suffix (ND11) and is authoritative for the projected Member, its
# pod, its certificate and its claim.
placement_members() {
  kubectl --context "$(kctx mgmt)" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{range .status.placement.current[*]}{.name}{" "}{.member}{"\n"}{end}'
}

# placement_target_planes <namespace> <name> — the planes the control
# operator is converging on, one per word.
placement_target_planes() {
  kubectl --context "$(kctx mgmt)" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.placement.target[*].name}'
}

# sorted_csv <words> — a set's canonical form: sorted, comma-joined.
sorted_csv() { printf '%s\n' "$@" | sort | paste -sd, -; }

# placement_settled <namespace> <name> — exit 0 iff current counts
# spec.members and target equals current set-wise (ADR-0039's stability
# rule: a settled quorum's target is its current).
placement_settled() {
  local ns="$1" name="$2" want cur tgt
  want="$(kubectl --context "$(kctx mgmt)" -n "$ns" get etcdcluster "$name" -o jsonpath='{.spec.members}')"
  cur="$(placement_planes "$ns" "$name")"
  [ "$(printf '%s\n' $cur | grep -c .)" = "$want" ] || return 1
  tgt="$(placement_target_planes "$ns" "$name")"
  [ "$(sorted_csv $cur)" = "$(sorted_csv $tgt)" ]
}

# --- address == node IP (#8 rework, ADR-0036) -------------------------------
# A member advertises the IP of the node its pod runs on: the control
# operator adopts the address from the scheduled pod and re-adopts it when
# the pod moves. Every member Service is externalTrafficPolicy Local and no
# etcd pod carries the peer SAN-verification skip (the check is ON).

# member_address_ok <plane> <namespace> <member> — exit 0 iff the Member's
# spec.advertisement address and node are the pod's own node IP and name, and its status
# reports the same.
member_address_ok() {
  local ctx addr node podip podnode stip
  ctx="$(kctx "$1")"
  addr="$(kubectl --context "$ctx" -n "$2" get member "$3" -o jsonpath='{.spec.advertisement.address}')"
  node="$(kubectl --context "$ctx" -n "$2" get member "$3" -o jsonpath='{.spec.advertisement.nodeName}')"
  stip="$(kubectl --context "$ctx" -n "$2" get member "$3" -o jsonpath='{.status.nodeIP}')"
  podip="$(kubectl --context "$ctx" -n "$2" get pod "$3" -o jsonpath='{.status.hostIP}')"
  podnode="$(kubectl --context "$ctx" -n "$2" get pod "$3" -o jsonpath='{.spec.nodeName}')"
  [ -n "$addr" ] && [ "$addr" = "$podip" ] && [ "$addr" = "$stip" ] &&
    [ -n "$node" ] && [ "$node" = "$podnode" ]
}

# member_posture_ok <plane> <namespace> <member> — Service Local and no
# peer SAN-skip flag in the member pod.
member_posture_ok() {
  local ctx
  ctx="$(kctx "$1")"
  [ "$(kubectl --context "$ctx" -n "$2" get service "$3" -o jsonpath='{.spec.externalTrafficPolicy}')" = Local ] &&
    kubectl --context "$ctx" -n "$2" get pod "$3" -o json | jq -e \
      '[.spec.containers[]? | ((.args // []) + (.command // []))[] | select(contains("skip-client-san"))] | length == 0' >/dev/null
}

# members_of <namespace> <name> — "<plane> <member>" per line, from status.
members_of() {
  kubectl --context "$(kctx mgmt)" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{range .status.memberStatuses[*]}{.dataPlane}{" "}{.name}{"\n"}{end}'
}

# addresses_ok <namespace> <name> — every member of the cluster advertises
# its pod's node IP and keeps the Local/SAN-check-on posture. A quorum's
# members live in one namespace per quorum on each plane: the quorum's
# fleet identity (#54, ADR-0049), not its bare name.
addresses_ok() {
  local plane member n=0 pns
  # $1 is the MANAGEMENT namespace of the EtcdCluster; the members live in the
  # quorum's fleet namespace on each plane (#54, ADR-0049).
  pns="$(fleet_ns "$1" "$2")"
  [ -n "$pns" ] || return 1
  while read -r plane member; do
    [ -n "$member" ] || continue
    member_address_ok "$plane" "$pns" "$member" || return 1
    member_posture_ok "$plane" "$pns" "$member" || return 1
    n=$((n + 1))
  done < <(members_of "$1" "$2")
  [ "$n" -gt 0 ]
}

# assert_placement <label> [namespace] [name] — wait (the verdict follows
# the member projection, so it lags a replacement) and assert the policy
# holds, and that every member advertises its pod's node IP. Defaults to
# the suite's quorum.
assert_placement() {
  local label="$1" ns="${2:-$QUORUM_NAMESPACE}" name="${3:-$QUORUM_NAME}"
  wait_for "$label: $ns/$name placement verified (failureDomain cluster, distinct planes)" 180 \
    placement_ok "$ns" "$name"
  assert "$label: $ns/$name members on distinct Dataplanes, PlacementVerified=True" \
    placement_ok "$ns" "$name"
  wait_for "$label: $ns/$name members advertise their pods' node IPs" 180 addresses_ok "$ns" "$name"
  assert "$label: $ns/$name every member advertises its pod's node IP, Service Local, peer SAN check on" \
    addresses_ok "$ns" "$name"
}

# wait_namespaces_gone — after deleting the EtcdCluster, its finalizer
# removes the per-quorum namespace from every data plane; recreation
# must wait out that (asynchronous) termination or projection races it.
# The wait reads quorum_ns(), cached from the first resolution: status.fleet.id
# dies with the EtcdCluster, so a wait that resolved it after the delete would
# pass vacuously (#54).
# A member delete waits on the member operator's finalizer: the member pod
# stops, then a PVC-backed member's claims are deleted (or retained). No
# cleaner pod runs any more — hostPath data stays on the node for the next
# member pod's wipe-stale-data init container or clean_member_data
# (ADR-0050, #4) — but namespace termination behind a slow pod stop or a
# volume detach still takes minutes, so these waits keep a 7-minute budget
# rather than reading a slow teardown as a hang.
CLEANUP_BUDGET_S=420

# remember_quorum_ns — cache the suite quorum's plane namespace BEFORE the
# EtcdCluster is deleted: quorum_ns reads status.fleet.id from the CR, so a
# first resolution after the delete waits out its timeout and yields "", and
# every later "-n $(quorum_ns)" either fails or, worse, passes vacuously
# (scale.sh hit exactly that: "namespace  gone on dp1").
remember_quorum_ns() {
  [ -n "${QUORUM_NS:-}" ] || quorum_ns >/dev/null
}

wait_namespaces_gone() {
  [ -n "${QUORUM_NS:-}" ] || fail "wait_namespaces_gone: no plane namespace remembered (call remember_quorum_ns before the delete)"
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "namespace $QUORUM_NS gone on $dp" "$CLEANUP_BUDGET_S" \
      bash -c "! kubectl --context $(kctx "$dp") get namespace '$QUORUM_NS' 2>/dev/null"
  done
}

# fleet_ns <mgmt-namespace> <quorum> — the quorum's fleet identity, which is
# the namespace its members occupy on every data plane (#54, ADR-0049). The
# control operator derives it from the management cluster, the management
# namespace and the quorum name, and publishes it in status.fleet.id; the
# harness reads that report and never re-derives the hash, so there is one
# implementation of the rule.
fleet_ns() {
  kubectl --context "$(kctx mgmt)" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.fleet.id}' 2>/dev/null || true
}

# wait_fleet_ns <mgmt-namespace> <quorum> [timeout] — fleet_ns once the
# control operator has published it (it is written before the first plane
# write, so this returns as soon as the quorum reconciles).
wait_fleet_ns() {
  wait_for "quorum $2 publishes its fleet identity" "${3:-180}" \
    bash -c "kubectl --context $(kctx mgmt) -n '$1' get etcdcluster '$2' \
      -o jsonpath='{.status.fleet.id}' 2>/dev/null | grep -q ."
  fleet_ns "$1" "$2"
}

# quorum_ns [mgmt-namespace] [quorum] — the suite quorum's plane namespace,
# resolved on demand and cached. The identity is deterministic for
# (management cluster, namespace, name), so a suite may keep calling it after
# the EtcdCluster is deleted: the cache holds what the finalizer is retiring.
# Suites call this at each plane-side site rather than threading a variable
# through every helper.
quorum_ns() {
  if [ -z "${QUORUM_NS:-}" ]; then
    QUORUM_NS="$(wait_fleet_ns "${1:-$QUORUM_NAMESPACE}" "${2:-$QUORUM_NAME}")"
    [ -n "$QUORUM_NS" ] || fail "quorum ${2:-$QUORUM_NAME} published no fleet identity"
    QUORUM_NS_KEY="${1:-$QUORUM_NAMESPACE}/${2:-$QUORUM_NAME}"
  fi
  # The cache holds the suite quorum only: a call for a different quorum
  # through this helper would silently return the wrong namespace, so refuse
  # it — secondary quorums (readvertise's solo) resolve with wait_fleet_ns
  # into their own variable.
  [ "${1:-$QUORUM_NAMESPACE}/${2:-$QUORUM_NAME}" = "$QUORUM_NS_KEY" ] \
    || fail "quorum_ns is cached for $QUORUM_NS_KEY; resolve ${1}/${2} with wait_fleet_ns"
  printf '%s' "$QUORUM_NS"
}

# cert material: extract client cert for $QUORUM_NAME from mgmt into a tmpdir
client_cert_dir() {
  local dir; dir="$(mktemp -d /tmp/quorum-client-XXXXXX)"
  kubectl --context "$(kctx mgmt)" -n "$QUORUM_NAMESPACE" get secret \
    "${QUORUM_NAME}-client-tls" -o jsonpath='{.data.ca\.crt}'   | base64 -d > "$dir/ca.crt"
  kubectl --context "$(kctx mgmt)" -n "$QUORUM_NAMESPACE" get secret \
    "${QUORUM_NAME}-client-tls" -o jsonpath='{.data.tls\.crt}'  | base64 -d > "$dir/tls.crt"
  kubectl --context "$(kctx mgmt)" -n "$QUORUM_NAMESPACE" get secret \
    "${QUORUM_NAME}-client-tls" -o jsonpath='{.data.tls\.key}'  | base64 -d > "$dir/tls.key"
  echo "$dir"
}

# etcd_client <certdir> <endpoints> <command...> — run etcdctl with client
# mTLS; <endpoints> is a single comma- or space-separated string.
etcd_client() {
  local dir="$1" eps="$2"; shift 2
  local endpoints="${eps// /,}"
  # --command-timeout bounds EVERY call: etcdctl's default is unbounded, so
  # one put against a mid-restart member (or a conntrack entry pointing at a
  # dead one) hangs forever — the pvc in-place writer froze this way (0
  # writes, 1 failure, no further activity) instead of recording the bounded
  # failures the availability witness exists to count. A failed call is a
  # retry; a hang is a wedged suite (#54 CP-A).
  ETCDCTL_API=3 etcdctl --command-timeout=5s \
    --cacert="$dir/ca.crt" --cert="$dir/tls.crt" --key="$dir/tls.key" \
    --endpoints="$endpoints" "$@"
}

# --- consumer (#17, ADR-0022) ---------------------------------------------
# The consumer is a second kube-apiserver static pod on the mgmt node
# whose only storage is the quorum VIP. Constants are shared with
# harness/e2e/consumer/consumer.sh (the bring-up script); suites use the
# helpers below to check on it and to run its oracle.
CONSUMER_NAME="kube-apiserver-quorum17"
# Must match --secure-port in harness/e2e/consumer/kube-apiserver.yaml.tpl;
# the node's own apiserver owns 6443.
CONSUMER_PORT=6444
CONSUMER_MANIFEST_DIR="/etc/kubernetes/manifests"         # on the mgmt node
CONSUMER_CERT_DIR="/etc/quorum-client"                    # on the mgmt node
CONSUMER_RENDERED="$ROOT/state/$CONSUMER_NAME.yaml" # gitignored
MGMT_NODE="mgmt${KIND_NODE_SUFFIX}"
ORACLE_BIN="$ROOT/harness/e2e/consumer/oracle/oracle"
# Safety bound for one oracle run (an act is churn + waits + soak); the
# bound only exists so a forgotten stop cannot hang a suite.
ORACLE_BOUND_SECONDS=1800

# consumer_admin_certs — mgmt admin client cert/key/CA for the consumer's
# authenticated endpoints: the consumer trusts the mgmt CA
# (--client-ca-file) and AlwaysAllow authorizes the admin identity.
consumer_admin_certs() {
  local dir; dir="$(mktemp -d /tmp/consumer-admin-XXXXXX)"
  kubectl config view --raw --minify --flatten --context "$(kctx mgmt)" \
    -o jsonpath='{.users[0].user.client-certificate-data}' | base64 -d > "$dir/admin.crt"
  kubectl config view --raw --minify --flatten --context "$(kctx mgmt)" \
    -o jsonpath='{.users[0].user.client-key-data}'         | base64 -d > "$dir/admin.key"
  kubectl config view --raw --minify --flatten --context "$(kctx mgmt)" \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$dir/ca.crt"
  echo "$dir"
}

# consumer_readyz <admindir> — exit 0 iff the consumer's authenticated
# /readyz answers 200 (every check, including etcd, passes). Anonymous
# polling cannot work: AlwaysAllow disables anonymous auth.
consumer_readyz() {
  local dir="$1"
  curl -sf -o /dev/null -m 5 --cacert "$dir/ca.crt" --cert "$dir/admin.crt" --key "$dir/admin.key" \
    "https://$(vip_host):$CONSUMER_PORT/readyz"
}

# consumer_down — remove the consumer's static pod and certs from the
# mgmt node. Best-effort by design (safe in an EXIT trap): the kubelet
# removes the mirror pod once the manifest file is gone.
consumer_down() {
  podman exec "$MGMT_NODE" rm -f "$CONSUMER_MANIFEST_DIR/$CONSUMER_NAME.yaml" \
    >/dev/null 2>&1 || true
  local deadline=$(( $(date +%s) + 180 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    kubectl --context "$(kctx mgmt)" -n kube-system get pod "$CONSUMER_NAME-$MGMT_NODE" \
      >/dev/null 2>&1 || break
    sleep 2
  done
  podman exec "$MGMT_NODE" rm -rf "$CONSUMER_CERT_DIR" >/dev/null 2>&1 || true
  if kubectl --context "$(kctx mgmt)" -n kube-system get pod "$CONSUMER_NAME-$MGMT_NODE" \
      >/dev/null 2>&1; then
    log "WARN: consumer pod still present after manifest removal"
  else
    log "consumer removed (manifest, pod, certs)"
  fi
}

# oracle_start <tag> — run the consumer oracle in the background for one
# churn act. --preserve-status matters when the bound fires: the TERM it
# delivers is the same signal a normal stop uses, and the oracle's own
# exit status (0) must not become timeout's 124.
oracle_start() {
  local tag="$1"
  ORACLE_TAG="$tag"
  ORACLE_SUMMARY="$ARTIFACTS_DIR/oracle-$tag.json"
  ORACLE_LOG="$ARTIFACTS_DIR/oracle-$tag.log"
  rm -f "$ORACLE_SUMMARY"
  timeout --preserve-status --signal=TERM "$ORACLE_BOUND_SECONDS" \
    "$ORACLE_BIN" -server "https://$(vip_host):$CONSUMER_PORT" -output "$ORACLE_SUMMARY" \
    > "$ORACLE_LOG" 2>&1 &
  ORACLE_PID=$!
  log "oracle [$tag] started (pid $ORACLE_PID, bound ${ORACLE_BOUND_SECONDS}s)"
}

# oracle_stop — SIGTERM the oracle (timeout forwards it) and require the
# JSON summary; sets ORACLE_SUMMARY_LINE for logs and findings.
oracle_stop() {
  [ -n "${ORACLE_PID:-}" ] || fail "oracle not started"
  kill -TERM "$ORACLE_PID" 2>/dev/null || true
  local i
  for i in $(seq 1 30); do
    kill -0 "$ORACLE_PID" 2>/dev/null || break
    sleep 1
  done
  kill -KILL "$ORACLE_PID" 2>/dev/null || true
  wait "$ORACLE_PID" 2>/dev/null || true
  [ -f "$ORACLE_SUMMARY" ] || fail "oracle [$ORACLE_TAG] produced no summary (log: $ORACLE_LOG)"
  ORACLE_SUMMARY_LINE="$(tr -d '\n ' < "$ORACLE_SUMMARY")"
  log "oracle [$ORACLE_TAG] stopped: $ORACLE_SUMMARY_LINE"
}

# oracle_field <name> — one number out of the last oracle summary
oracle_field() { jq -r ".$1" "$ORACLE_SUMMARY"; }

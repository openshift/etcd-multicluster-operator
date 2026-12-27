#!/usr/bin/env bash
# E2E suite: backup and restore — #6's release-blocking DR drill
# (ADR-0055 amending ADR-0011), executed against an in-cluster S3
# compatible mock. Self-contained: creates and removes its own quorums.
#
#   1. Deploy the S3 mock (harness/e2e/backup/s3mock, an unprivileged
#      UBI9-based Deployment) on mgmt behind a NodePort Service, and the
#      static AWS credentials Secret its SigV4 uploads and presigned
#      downloads are signed with. The mock's NodePort is reachable from
#      the devcontainer, from the management cluster's backup Job pods
#      and from every data plane over the shared kind network.
#   2. Act 1 — scheduled backup, on-demand trigger, retention: found a
#      3-member quorum with spec.backup (S3, keyPrefix e2e,
#      retentionCount 2), write 20 sentinel keys through the VIP, and
#      wait for the initial scheduled backup Job to complete: a
#      status.backup.lastSnapshotURL under s3://backups/e2e/, a
#      BackupRecent=True verdict and a non-empty snapshot size. Write 10
#      more sentinels, bump the backup-trigger annotation twice, assert
#      each trigger is consumed into status.backup.lastTrigger with the
#      snapshot URL advancing, and assert the mock retains at most
#      retentionCount objects under the quorum's prefix (pruning proved).
#   3. Act 2 — creation-time s3:// restore and full 1 -> 3 HA growth:
#      create a brand-new 3-member EtcdCluster with spec.restore pointing
#      at the captured snapshot URL. Assert SnapshotRestored=True, the
#      short-lived restore-snapshot Secret deleted from the fleet
#      namespace, QuorumHealthy=True, PlacementVerified=True and 3 voters
#      with 0 learners; assert every one of the 30 sentinel keys is intact
#      with its exact value, the restored header revision carries the
#      --bump-revision floor, and a brand-new write lands; assert no
#      X-Amz-Signature material leaked into member pod logs, EtcdCluster
#      conditions or events (SigV4 query-string redaction).
#   4. Remove both quorums, the credentials Secret and the mock, leaving
#      the fleet clean.
set -euo pipefail
# shellcheck source=lib.sh disable=SC1091
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
TRIGGER_ANN="etcd-multicluster.managed.openshift.io/backup-trigger"
BK="cluster-bk"
RS="cluster-restored"
CRED_SECRET="backup-creds"
S3MOCK_NAME="etcd-quorum-s3mock"
S3MOCK_IMAGE="${REGISTRY_PULL_HOST}/etcd-quorum-s3mock:dev"
S3MOCK_NODEPORT=30900
# The region every SigV4 signature is minted for. Arbitrary on purpose:
# the mock never checks it, and the portability gate keeps real region
# literals out of portable files.
S3_REGION="kind-local-1"

# --- read helpers (the lib.sh read/predicate shapes, as in recovery.sh)
dp_status() {
  kubectl --context "$MGMT" get dataplane "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].status}' 2>/dev/null || true
}
q_status() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].status}' 2>/dev/null || true
}
q_reason() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].reason}' 2>/dev/null || true
}
backup_url() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.backup.lastSnapshotURL}' 2>/dev/null || true
}
backup_trigger() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.backup.lastTrigger}' 2>/dev/null || true
}
backup_size() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.backup.lastSnapshotSizeBytes}' 2>/dev/null || true
}
dp_status_is()  { [ "$(dp_status "$1" "$2")" = "$3" ]; }
q_status_is()   { [ "$(q_status "$1" "$2")" = "$3" ]; }
q_reason_is()   { [ "$(q_reason "$1" "$2")" = "$3" ]; }
q_healthy()     { q_status_is "$1" QuorumHealthy True; }
no_etcdclusters() {
  [ -z "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)" ]
}
quorum_gone() {
  [ -z "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o name 2>/dev/null || true)" ]
}
ns_gone_everywhere() { # <namespace> — gone from every data plane
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    kubectl --context "$(kctx "$dp")" get namespace "$1" >/dev/null 2>&1 && return 1
  done
  return 0
}
restore_secret_gone() { # <namespace> — the short-lived restore Secret is absent
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    kubectl --context "$(kctx "$dp")" -n "$1" get secret restore-snapshot >/dev/null 2>&1 && return 1
  done
  return 0
}

# cert_dir_for <quorum> — the quorum's client certificate material in a
# tmpdir (lib.sh's client_cert_dir is bound to QUORUM_NAME; this suite
# runs two quorums).
cert_dir_for() {
  local dir; dir="$(mktemp -d /tmp/quorum-client-XXXXXX)"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "${1}-client-tls" \
    -o jsonpath='{.data.ca\.crt}'  | base64 -d > "$dir/ca.crt"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "${1}-client-tls" \
    -o jsonpath='{.data.tls\.crt}' | base64 -d > "$dir/tls.crt"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "${1}-client-tls" \
    -o jsonpath='{.data.tls\.key}' | base64 -d > "$dir/tls.key"
  echo "$dir"
}

# --- the S3 mock ------------------------------------------------------------
s3_endpoint() { echo "http://$(node_ip mgmt):$S3MOCK_NODEPORT"; }
s3mock_up() {
  [ "$(curl -s -m 5 "http://$(node_ip mgmt):$S3MOCK_NODEPORT/healthz" 2>/dev/null || true)" = "ok" ]
}
s3mock_in_registry() {
  local host
  host="$(registry_read_host 2>/dev/null || true)"
  [ -n "$host" ] || host="$REGISTRY_PULL_HOST"
  skopeo inspect --tls-verify=false "docker://$host/etcd-quorum-s3mock:dev" >/dev/null 2>&1
}
# s3mock_list <prefix> — the mock's ListBucketResult body for the prefix
s3mock_list() {
  curl -s -m 10 -G "http://$(node_ip mgmt):$S3MOCK_NODEPORT/backups" \
    --data-urlencode "list-type=2" --data-urlencode "prefix=$1" || true
}
# snapshot_prefix <snapshot-url> — the retention prefix of a snapshot URL
# (s3://backups/e2e/<fleetID>/<ts>.db -> e2e/<fleetID>/)
snapshot_prefix() {
  local key="${1#s3://backups/}"
  printf '%s/' "${key%/*}"
}
# snapshot_key <snapshot-url> — the S3 object key of a snapshot URL
snapshot_key() { printf '%s' "${1#s3://backups/}"; }
retained_count() { # <prefix> — objects the mock retains under the prefix
  local n
  n="$(s3mock_list "$1" | (grep -o "<Key>" || true) | wc -l | tr -d '[:space:]')"
  printf '%s' "$n"
}
retention_holds() { # <snapshot-url> — retentionCount=2 kept out of 3, newest among them
  local prefix n
  prefix="$(snapshot_prefix "$1")"
  n="$(retained_count "$prefix")"
  [ "$n" -eq 2 ] || { echo "retention: $n objects under $prefix (want 2)" >&2; return 1; }
  s3mock_list "$prefix" | grep -qF "<Key>$(snapshot_key "$1")</Key>"
}

deploy_s3mock() {
  # A leftover mock from an aborted run keeps its in-memory objects: the
  # Deployment is deleted first so the fresh pod starts with an empty
  # store and every count below is this run's alone.
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete deployment "$S3MOCK_NAME" \
    --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $S3MOCK_NAME
  labels:
    app: $S3MOCK_NAME
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $S3MOCK_NAME
  template:
    metadata:
      labels:
        app: $S3MOCK_NAME
    spec:
      containers:
      - name: s3mock
        image: $S3MOCK_IMAGE
        ports:
        - containerPort: 9000
        readinessProbe:
          httpGet:
            path: /healthz
            port: 9000
---
apiVersion: v1
kind: Service
metadata:
  name: $S3MOCK_NAME
spec:
  type: NodePort
  selector:
    app: $S3MOCK_NAME
  ports:
  - port: 9000
    targetPort: 9000
    nodePort: $S3MOCK_NODEPORT
EOF
}

create_credentials() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $CRED_SECRET
type: Opaque
stringData:
  credentials: |
    [default]
    aws_access_key_id = test
    aws_secret_access_key = testsecret
EOF
}

# --- the quorums -------------------------------------------------------------
apply_cluster_bk() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $BK
spec:
  members: 3
  image: ${ETCD_IMAGE_V1}
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
  backup:
    intervalSeconds: 3600
    retentionCount: 2
    storage:
      storageType: S3
      s3:
        bucket: backups
        region: $S3_REGION
        keyPrefix: e2e
        endpoint: $(s3_endpoint)
        credentials:
          name: $CRED_SECRET
EOF
}

apply_cluster_restored() { # <snapshot-url>
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $RS
spec:
  members: 3
  image: ${ETCD_IMAGE_V1}
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
  restore:
    url: $1
    s3:
      region: $S3_REGION
      endpoint: $(s3_endpoint)
      credentials:
        name: $CRED_SECRET
EOF
}

voters_ok() { # <certdir> <endpoints> <want> — <want> voters, no learners
  local members
  members="$(etcd_client "$1" "$2" member list -w json 2>/dev/null || true)"
  [ -n "$members" ] || return 1
  echo "$members" | jq -e --argjson want "$3" \
    '(.members | length) == $want and ([.members[] | select(.isLearner == true)] | length) == 0' >/dev/null
}

# --- SigV4 hygiene: the presigned URL's query string never leaks ------------
conditions_sigv4_free() {
  local doc
  doc="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$RS" -o json 2>/dev/null || true)"
  ! grep -q "X-Amz-Signature" <<<"$doc"
}
events_sigv4_free() {
  local doc
  doc="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get events -o json 2>/dev/null || true)"
  ! grep -q "X-Amz-Signature" <<<"$doc"
}
logs_sigv4_free() { # <plane-namespace>
  local plane member doc
  while read -r plane member; do
    [ -n "$member" ] || continue
    doc="$(kubectl --context "$(kctx "$plane")" -n "$1" logs "$member" -c etcd 2>/dev/null || true)"
    grep -q "X-Amz-Signature" <<<"$doc" && return 1
  done < <(members_of "$QUORUM_NAMESPACE" "$RS")
  return 0
}

# --- sentinels: the durability oracle ----------------------------------------
declare -a SENT_KEYS=() SENT_VALS=()
for i in $(seq 1 20); do
  SENT_KEYS+=("bk-before-$i"); SENT_VALS+=("before-$$-$i")
done
for i in $(seq 1 10); do
  SENT_KEYS+=("bk-after-$i");  SENT_VALS+=("after-$$-$i")
done
sentinels_intact() { # <certdir> <endpoints> — every sentinel reads back exact
  local idx got
  for idx in "${!SENT_KEYS[@]}"; do
    got="$(etcd_client "$1" "$2" get "${SENT_KEYS[$idx]}" --print-value-only 2>/dev/null || true)"
    [ "$got" = "${SENT_VALS[$idx]}" ] || return 1
  done
}
restored_revision() { # <certdir> <endpoints> <key> — the header revision of a get
  local rev
  rev="$(etcd_client "$1" "$2" get "$3" -w json 2>/dev/null | jq -r '.header.revision // 0' || true)"
  printf '%s' "$rev"
}

# --- cleanup (safe in an EXIT trap) ------------------------------------------
BK_NS=""
RS_NS=""
cleanup() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$BK" "$RS" \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete deployment "$S3MOCK_NAME" \
    --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete service "$S3MOCK_NAME" \
    --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete secret "$CRED_SECRET" \
    --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

SWEEP_NS=()
sweep_standing_quorums() {
  local standing q ns
  standing="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdclusters -o name 2>/dev/null || true)"
  [ -n "$standing" ] || return 0
  log "deleting standing EtcdClusters: $(echo "$standing" | tr '\n' ' ')"
  for q in $standing; do
    q="${q#*/}"
    ns="$(fleet_ns "$QUORUM_NAMESPACE" "$q")"
    [ -n "$ns" ] && SWEEP_NS+=("$ns")
    kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$q" --wait=false >/dev/null
  done
  wait_for "standing EtcdClusters removed" 180 no_etcdclusters
  for ns in "${SWEEP_NS[@]}"; do
    clean_member_data "$ns"
    wait_for "swept namespace $ns gone from every plane" "$CLEANUP_BUDGET_S" ns_gone_everywhere "$ns"
  done
}

# --- preconditions --------------------------------------------------------------
s3mock_in_registry \
  || fail "no etcd-quorum-s3mock:dev in the local registry — run 'scripts/kind/images.sh s3mock' (or make images) first"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "Dataplane $dp Ready (fleet standing)" 180 dp_status_is "$dp" Ready True
  wait_for "Dataplane $dp Available (probes green, #59)" 180 dp_status_is "$dp" Available True
done
sweep_standing_quorums

# --- stage 1: the mock and the credentials Secret ------------------------------
log "stage 1: deploying the S3 mock and the backup credentials Secret"
deploy_s3mock
create_credentials
wait_for "s3mock ready and reachable at $(s3_endpoint)" 300 s3mock_up

# --- act 1: scheduled backup, on-demand trigger, retention ---------------------
log "act 1: founding $BK with spec.backup"
apply_cluster_bk
BK_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$BK")"
wait_for "act 1: $BK healthy (3 members)" 420 q_healthy "$BK"
assert_placement "act 1 (founding)" "$QUORUM_NAMESPACE" "$BK"

BK_CERT="$(cert_dir_for "$BK")"
BK_ENDPOINTS="$(quorum_endpoint "$QUORUM_NAMESPACE" "$BK")"
wait_for "act 1: 3 voters on $BK" 180 voters_ok "$BK_CERT" "$BK_ENDPOINTS" 3
assert "act 1: $BK serves with 3 voters, no learners" voters_ok "$BK_CERT" "$BK_ENDPOINTS" 3

for idx in "${!SENT_KEYS[@]}"; do
  etcd_client "$BK_CERT" "$BK_ENDPOINTS" put "${SENT_KEYS[$idx]}" "${SENT_VALS[$idx]}" >/dev/null
done
assert "act 1: 30 sentinel keys committed through the VIP" sentinels_intact "$BK_CERT" "$BK_ENDPOINTS"

wait_for "act 1: the initial scheduled backup Job completes" 600 \
  bash -c "[ -n \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $BK \
      -o jsonpath='{.status.backup.lastSnapshotURL}' 2>/dev/null)\" ]"
URL1="$(backup_url "$BK")"
case "$URL1" in
  s3://backups/e2e/*) log "act 1: snapshot landed at $URL1" ;;
  *) fail "act 1: lastSnapshotURL is '$URL1', want s3://backups/e2e/..." ;;
esac
assert "act 1: BackupRecent=True (reason Recent)" q_status_is "$BK" BackupRecent True
assert "act 1: BackupRecent reason is Recent" q_reason_is "$BK" BackupRecent Recent
SNAP_SIZE="$(backup_size "$BK")"
assert "act 1: snapshot size recorded and non-zero ($SNAP_SIZE bytes)" \
  test "$SNAP_SIZE" -gt 0

log "act 1: bumping the backup-trigger annotation (manual-1)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" annotate etcdcluster "$BK" \
  "$TRIGGER_ANN=manual-1" --overwrite >/dev/null
wait_for "act 1: manual-1 consumed into status.backup.lastTrigger" 600 \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $BK \
      -o jsonpath='{.status.backup.lastTrigger}' 2>/dev/null)\" = manual-1 ]"
URL2="$(backup_url "$BK")"
assert "act 1: the snapshot URL advanced past the scheduled one ($URL2)" \
  bash -c "[ '$URL2' != '$URL1' ]"

log "act 1: bumping the backup-trigger annotation (manual-2)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" annotate etcdcluster "$BK" \
  "$TRIGGER_ANN=manual-2" --overwrite >/dev/null
wait_for "act 1: manual-2 consumed into status.backup.lastTrigger" 600 \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $BK \
      -o jsonpath='{.status.backup.lastTrigger}' 2>/dev/null)\" = manual-2 ]"
SNAP_URL="$(backup_url "$BK")"
assert "act 1: the snapshot URL advanced again ($SNAP_URL)" \
  bash -c "[ '$SNAP_URL' != '$URL2' ]"
assert "act 1: retention pruning keeps at most retentionCount=2 snapshots, newest among them" \
  retention_holds "$SNAP_URL"
log "act 1: s3mock retains $(retained_count "$(snapshot_prefix "$SNAP_URL")") object(s) under $(snapshot_prefix "$SNAP_URL")"

log "act 1: deleting $BK cleanly"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$BK" >/dev/null
wait_for "act 1: $BK removed" 180 quorum_gone "$BK"
wait_for "act 1: $BK fleet namespace gone from every plane" "$CLEANUP_BUDGET_S" ns_gone_everywhere "$BK_NS"
clean_member_data "$BK_NS"

# --- act 2: creation-time restore and full 1 -> 3 HA growth --------------------
log "act 2: founding $RS from $SNAP_URL"
apply_cluster_restored "$SNAP_URL"
RS_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$RS")"
wait_for "act 2: SnapshotRestored=True (founding member restored)" 900 \
  q_status_is "$RS" SnapshotRestored True
assert "act 2: SnapshotRestored reason is Restored" q_reason_is "$RS" SnapshotRestored Restored
wait_for "act 2: the short-lived restore-snapshot Secret is deleted from the fleet namespace" 180 \
  restore_secret_gone "$RS_NS"
assert "act 2: restore-snapshot Secret gone from every plane" restore_secret_gone "$RS_NS"

wait_for "act 2: $RS healthy after the re-grow" 900 q_healthy "$RS"
wait_for "act 2: $RS placement settled at spec.members" 900 \
  placement_settled "$QUORUM_NAMESPACE" "$RS"
assert_placement "act 2 (after the re-grow)" "$QUORUM_NAMESPACE" "$RS"

RS_CERT="$(cert_dir_for "$RS")"
RS_ENDPOINTS="$(quorum_endpoint "$QUORUM_NAMESPACE" "$RS")"
wait_for "act 2: 3 voters on $RS (automatic 1 -> 3 learner growth)" 600 \
  voters_ok "$RS_CERT" "$RS_ENDPOINTS" 3
assert "act 2: $RS serves with 3 voters, no learners" voters_ok "$RS_CERT" "$RS_ENDPOINTS" 3

assert "act 2: every sentinel key intact with its exact value (30 of 30)" \
  sentinels_intact "$RS_CERT" "$RS_ENDPOINTS"
REVISION="$(restored_revision "$RS_CERT" "$RS_ENDPOINTS" "${SENT_KEYS[0]}")"
assert "act 2: header revision $REVISION carries the --bump-revision floor" \
  bash -c "[ '$REVISION' -ge 1000000000 ]"
etcd_client "$RS_CERT" "$RS_ENDPOINTS" put bk-post-restore "post-$$" >/dev/null
POST_VAL="$(etcd_client "$RS_CERT" "$RS_ENDPOINTS" get bk-post-restore --print-value-only 2>/dev/null || true)"
assert "act 2: a brand-new write succeeds on the restored quorum (got '$POST_VAL')" \
  test "$POST_VAL" = "post-$$"

# --- hygiene: no SigV4 signature material anywhere user-visible ----------------
assert "act 2: no X-Amz-Signature in $RS conditions" conditions_sigv4_free
assert "act 2: no X-Amz-Signature in $RS events" events_sigv4_free
assert "act 2: no X-Amz-Signature in member pod logs" logs_sigv4_free "$RS_NS"

# --- teardown: clean slate, whole fleet ----------------------------------------
log "teardown: deleting $RS"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete etcdcluster "$RS" >/dev/null
wait_for "teardown: $RS removed" 180 quorum_gone "$RS"
wait_for "teardown: $RS fleet namespace gone from every plane" "$CLEANUP_BUDGET_S" \
  ns_gone_everywhere "$RS_NS"
clean_member_data "$RS_NS"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete deployment "$S3MOCK_NAME" >/dev/null
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete service "$S3MOCK_NAME" >/dev/null
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete secret "$CRED_SECRET" >/dev/null
for dp in "${DATA_PLANES[@]}"; do
  assert "teardown: Dataplane $dp Ready" dp_status_is "$dp" Ready True
  assert "teardown: Dataplane $dp Available" dp_status_is "$dp" Available True
done

rm -rf "$BK_CERT" "$RS_CERT"
trap - EXIT
finish

#!/usr/bin/env bash
# Single-node storage/security probe for a data-plane cluster (#7, gate 4a),
# plus the two #5 measurement modes (ADR-0030). Run on the HOST against a
# cluster built by clusters.sh.
#
#   scripts/aws/node-probe.sh <cluster> [storage|peer-path|density]
#
# storage (default): starts one hostNetwork probe pod — root, hostPath
# under MEMBER_DATA_ROOT, the operand's base image — on the cluster's
# eqo-member node and reports, as PASS/FAIL lines (members themselves are
# pod-network now, ADR-0030; the probe stays hostNetwork to reach the
# node's filesystem and devices directly):
#   1. where MEMBER_DATA_ROOT and the kubelet dir live (device, fs, NVMe?)
#   2. whether the hostPath can be created and written (read-only root FS)
#   3. the smallest SELinux context that can write it: none, then spc_t
#   4. WAL-shaped fdatasync latency on that path (etcd's fio recipe)
#
# peer-path: records what kube-proxy/conntrack on the raft peer path costs
#   (ADR-0030 D8). For every live member on the cluster it scrapes etcd's
#   own histograms through the member's advertised client endpoint (a
#   NodePort Service), and prints peer RTT, WAL fsync and backend commit
#   p50/p99/average next to the ADR-0028 direct-path baseline. Numbers
#   only: the decision is already made, so there is no pass/fail bound.
#
# density: the same histograms for every member on THIS probe node, plus a
#   raw WAL-shaped fsync under the current load, labelled with K (members
#   on the node). The control operator selects no node and enforces no cap
#   (ADR-0036); members are spread by a soft pod anti-affinity only, so K
#   follows wherever Karpenter and the scheduler put the quorums. Run it
#   once at K=1, again at K=2 and K=3 as quorums are added on the plane.
#   Nothing is created or changed here; this is a read-only table.
#
# storage output decides the member data path and pod security context.
# Probe pods are deleted on exit. Neither measurement mode asserts.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 <cluster> [storage|peer-path|density]" >&2; exit 2; }
[ $# -ge 1 ] && [ $# -le 2 ] || usage
c="$1"
mode="${2:-storage}"
case "$mode" in storage|peer-path|density) ;; *) usage ;; esac
known_cluster "$c" || fail "unknown cluster '$c'"

KCFG="$AWS_STATE_DIR/kubeconfig"
CTX="$FLEET-$c"
NS=eqo-probe
# The operand base image (#16, #71): the official payload etcd, a
# composed amd64+arm64 index served from the fleet's ECR; has sh/bash/
# curl/findmnt/dd. Pinned by digest: the ladder's TOP RUNG as mirrored by
# registry.sh (ECR_ETCD_IMAGE_V2 in the binding's images.env). Fails
# closed without it — there is no literal fallback to rot. fio is not in
# it, so the fsync test uses dd oflag=dsync.
if [ -z "${PROBE_IMAGE:-}" ]; then
  PROBE_IMAGE="${ECR_ETCD_IMAGE_V2:-}"
  if [ -z "$PROBE_IMAGE" ] && [ -r "$AWS_IMAGES_ENV" ]; then
    PROBE_IMAGE="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_IMAGES_ENV")"
  fi
fi
[ -n "$PROBE_IMAGE" ] || fail "no probe image: run scripts/aws/registry.sh all (writes ECR_ETCD_IMAGE_V2 to $AWS_IMAGES_ENV) or set PROBE_IMAGE"
MEMBER_DATA_ROOT="${MEMBER_DATA_ROOT:-/var/lib/etcd-quorum}"
# Certificate paths inside a member pod (member-operator, ADR-0030); the
# server certificate also authorises the readiness client, so it scrapes
# /metrics too.
CA_FILE=/etc/etcd/tls/ca/ca.crt
CERT_FILE=/etc/etcd/tls/server/tls.crt
KEY_FILE=/etc/etcd/tls/server/tls.key

kc() { kubectl --kubeconfig "$KCFG" --context "$CTX" "$@"; }

cleanup() { kc delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

# A previous run's namespace may still be terminating; wait it out.
kc wait --for=delete "namespace/$NS" --timeout=180s >/dev/null 2>&1 || true

# The probe runs on a node hosting a member pod (the node the member data and
# the member's own NVMe are on). A plane keeps no warm node (ADR-0036), so
# with no member there fall back to any node that exists, and otherwise stop:
# launch a quorum (or any pod) first.
node="$(kc get pods -A -l app.kubernetes.io/name=etcd-member -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true)"
if [ -z "$node" ]; then
  node="$(kc get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
fi
[ -n "$node" ] || fail "$c: no node on the plane (it scales from zero; launch a quorum first, clusters.sh status)"
log "$c: probing node $node ($(kc get node "$node" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type} {.metadata.labels.topology\.kubernetes\.io/zone}'))"

ensure_ns() {
  kc create namespace "$NS" --dry-run=client -o yaml | kc apply -f - >/dev/null
  kc label namespace "$NS" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
}

# probe_pod <name> <selinux-type or ""> <privileged true|false> <script>
probe_pod() {
  local name="$1" setype="$2" priv="$3" script="$4" selinux=""
  if [ -n "$setype" ]; then selinux="seLinuxOptions: {type: $setype}"; fi
  kc -n "$NS" delete pod "$name" --ignore-not-found --wait=true >/dev/null
  kc -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  nodeName: $node
  hostNetwork: true
  restartPolicy: Never
  containers:
  - name: probe
    image: $PROBE_IMAGE
    command: ["/bin/sh", "-c", $(printf '%s' "$script" | jq -Rs .)]
    securityContext:
      runAsUser: 0
      privileged: $priv
      $selinux
    volumeMounts:
    - {name: data, mountPath: /data}
    - {name: host, mountPath: /host, readOnly: true}
  volumes:
  - name: data
    hostPath: {path: $MEMBER_DATA_ROOT, type: DirectoryOrCreate}
  - name: host
    hostPath: {path: /}
EOF
  local deadline=$(( $(date +%s) + 300 )) phase
  while :; do
    phase="$(kc -n "$NS" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "$phase" in Succeeded|Failed) break ;; esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      kc -n "$NS" describe pod "$name" | tail -15 >&2
      echo "TIMEOUT"; return 0
    fi
    sleep 3
  done
  echo "phase=$phase"
  kc -n "$NS" logs "$name" 2>&1 || true
  kc -n "$NS" get pod "$name" -o jsonpath='{range .status.containerStatuses[*]}{.state.terminated.reason} {.state.waiting.message}{"\n"}{end}' 2>/dev/null || true
}

WRITE='set -e; mkdir -p /data/probe && echo ok > /data/probe/w && cat /data/probe/w && rm -rf /data/probe && echo WRITE_OK'

FSYNC_PROBE='
mkdir -p /data/fsync-probe
start=$(date +%s%N)
dd if=/dev/zero of=/data/fsync-probe/wal bs=2300 count=2000 oflag=dsync 2>&1 | tail -1
end=$(date +%s%N)
echo "avg_per_dsync_write_us=$(( (end-start)/2000/1000 ))"
rm -rf /data/fsync-probe
'

# --- measurement helpers (peer-path, density) -----------------------------

# members_json [node-only] — one compact object per Member that has an
# assigned client NodePort: {ns,name,pod,addr,node,client,peer}. The
# advertised address is the node IP (MemberSpec.advertisement.address).
members_json() {
  kc get members -A -o json 2>/dev/null | jq -c --arg node "$node" --argjson only "${1:-0}" '
    .items[]
    | select(.status.clientNodePort > 0 and .status.peerNodePort > 0)
    | select($only == 0 or .spec.advertisement.nodeName == $node)
    | {ns: .metadata.namespace, name: .metadata.name,
       pod: (.status.podName // .metadata.name),
       addr: .spec.advertisement.address, node: .spec.advertisement.nodeName,
       client: .status.clientNodePort, peer: .status.peerNodePort}' 2>/dev/null || true
}

# scrape_metrics <ns> <pod> <node-ip> <client-port> <out-file> — the
# member's own /metrics, reached over its advertised client NodePort with
# the pod's own mTLS material (the readiness probe's path).
scrape_metrics() {
  local ns="$1" pod="$2" addr="$3" port="$4" out="$5"
  kc -n "$ns" exec "$pod" -c etcd -- /bin/bash -c \
    "curl -s --max-time 10 --cacert $CA_FILE --cert $CERT_FILE --key $KEY_FILE https://$addr:$port/metrics" \
    > "$out" 2>/dev/null || true
  [ -s "$out" ]
}

# hist_pctl <file> <metric> <q> — smallest bucket bound whose cumulative
# count reaches q, from a Prometheus histogram (labels collapsed). Prints
# seconds, "inf", or "n/a".
hist_pctl() {
  awk -v m="$2" -v q="$3" '
    index($1, m "_bucket{") == 1 {
      if (match($1, /le="[^"]*"/)) {
        le = substr($1, RSTART + 4, RLENGTH - 5)
        cnt[le] += $NF
      }
      next
    }
    ($1 == m "_count" || index($1, m "_count{") == 1) { total += $NF }
    END {
      if (total <= 0) { print "n/a"; exit }
      t = q * total; best = -1
      for (le in cnt) {
        if (cnt[le] + 0 >= t) {
          b = (le == "+Inf") ? 1e18 : le + 0
          if (best < 0 || b < best) { best = b; bestle = le }
        }
      }
      if (best < 0) print "n/a"
      else if (bestle == "+Inf") print "inf"
      else print bestle
    }' "$1"
}

# hist_avg <file> <metric> — sum/count in seconds, or "n/a".
hist_avg() {
  awk -v m="$2" '
    ($1 == m "_sum" || index($1, m "_sum{") == 1)   { s += $NF; next }
    ($1 == m "_count" || index($1, m "_count{") == 1) { c += $NF; next }
    END { if (c > 0) printf "%.6f", s / c; else print "n/a" }' "$1"
}

# fmt_ms <seconds|n/a|inf> — milliseconds with three decimals.
fmt_ms() {
  case "$1" in
    n/a|inf) printf '%s' "$1" ;;
    *) awk -v v="$1" 'BEGIN { printf "%.3f", v * 1000 }' ;;
  esac
}

M_FSYNC=etcd_disk_wal_fsync_duration_seconds
M_COMMIT=etcd_disk_backend_commit_duration_seconds
M_RTT=etcd_network_peer_round_trip_time_seconds
# ADR-0028 direct-path baseline (hostNetwork, no kube-proxy): averages and
# the band they span. The midpoint is the delta reference only.
BASE_RTT_LO=3.40
BASE_RTT_HI=4.01
BASE_FSYNC_AVG="50-290 us"
BASE_COMMIT_AVG="180-1180 us"

# row <label> <file> — one table row of peer RTT / WAL fsync / commit.
row() {
  local label="$1" f="$2" rtt_p50 rtt_p99 rtt_avg fs_p50 fs_p99 fs_avg cm_p50 cm_p99 cm_avg delta
  rtt_p50="$(fmt_ms "$(hist_pctl "$f" "$M_RTT" 0.5)")"
  rtt_p99="$(fmt_ms "$(hist_pctl "$f" "$M_RTT" 0.99)")"
  rtt_avg="$(fmt_ms "$(hist_avg "$f" "$M_RTT")")"
  fs_p50="$(fmt_ms "$(hist_pctl "$f" "$M_FSYNC" 0.5)")"
  fs_p99="$(fmt_ms "$(hist_pctl "$f" "$M_FSYNC" 0.99)")"
  fs_avg="$(fmt_ms "$(hist_avg "$f" "$M_FSYNC")")"
  cm_p50="$(fmt_ms "$(hist_pctl "$f" "$M_COMMIT" 0.5)")"
  cm_p99="$(fmt_ms "$(hist_pctl "$f" "$M_COMMIT" 0.99)")"
  cm_avg="$(fmt_ms "$(hist_avg "$f" "$M_COMMIT")")"
  delta="$(awk -v v="$rtt_avg" -v lo="$BASE_RTT_LO" -v hi="$BASE_RTT_HI" 'BEGIN {
    if (v == "n/a" || v == "inf") { print "n/a"; exit }
    printf "%+.3f", v - (lo + hi) / 2 }')"
  printf '%-28s %10s %10s %10s %9s %11s %11s %11s %10s %10s %10s\n' \
    "$label" "$rtt_p50" "$rtt_p99" "$rtt_avg" "$delta" \
    "$fs_p50" "$fs_p99" "$fs_avg" "$cm_p50" "$cm_p99" "$cm_avg"
}

table_header() {
  printf '%-28s %10s %10s %10s %9s %11s %11s %11s %10s %10s %10s\n' \
    "MEMBER" "RTT_P50" "RTT_P99" "RTT_AVG" "D_AVG" \
    "FSYNC_P50" "FSYNC_P99" "FSYNC_AVG" "CMT_P50" "CMT_P99" "CMT_AVG"
  log "all columns in milliseconds; D_AVG = RTT_AVG minus the ADR-0028 band midpoint ($(awk -v lo="$BASE_RTT_LO" -v hi="$BASE_RTT_HI" 'BEGIN { printf "%.2f", (lo + hi) / 2 }') ms)"
}

# --- modes ----------------------------------------------------------------

mode_storage() {
  ensure_ns

  echo "== 1. mounts"
  probe_pod mounts "" true "
chroot /host findmnt -no SOURCE,FSTYPE,OPTIONS -T $MEMBER_DATA_ROOT 2>/dev/null || findmnt -no SOURCE,FSTYPE,OPTIONS -T /data
echo kubelet: \$(chroot /host findmnt -no SOURCE,FSTYPE -T /var/lib/kubelet 2>/dev/null)
echo root:    \$(chroot /host findmnt -no SOURCE,FSTYPE,OPTIONS -T / 2>/dev/null)
chroot /host lsblk -o NAME,SIZE,TYPE,MOUNTPOINTS,MODEL 2>/dev/null || cat /proc/partitions
"

  echo "== 2/3. write as root, no SELinux options, unprivileged"
  probe_pod write-plain "" false "$WRITE"
  echo "== 3. write with seLinuxOptions type=spc_t, unprivileged"
  probe_pod write-spct spc_t false "$WRITE"
  echo "== 3. write privileged"
  probe_pod write-priv "" true "$WRITE"

  echo "== 4. fdatasync latency on the data path (2300-byte dsync writes x 2000)"
  # shellcheck disable=SC2016 # expanded by the pod's shell, not this one
  probe_pod fsync "" true "$FSYNC_PROBE"
}

mode_peer_path() {
  local tmp f count=0 label
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064 # captured paths are plain directories
  trap "rm -rf '$tmp'; cleanup" EXIT

  echo "== peer path through the per-member NodePort Services (ADR-0030 D8)"
  log "ADR-0028 direct-path baseline: peer RTT avg ${BASE_RTT_LO}-${BASE_RTT_HI} ms, p50 <= 1.6 ms; WAL fsync avg ${BASE_FSYNC_AVG}, p99 <= 1-4 ms; backend commit avg ${BASE_COMMIT_AVG}, p99 <= 1-16 ms"
  table_header
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    label="$(jq -r '(.ns) + "/" + (.name)' <<<"$m")"
    f="$tmp/p.$count"
    if scrape_metrics "$(jq -r .ns <<<"$m")" "$(jq -r .pod <<<"$m")" \
        "$(jq -r .addr <<<"$m")" "$(jq -r .client <<<"$m")" "$f"; then
      row "$label" "$f"
      count=$((count + 1))
    else
      printf '%-28s  no /metrics from the advertised client endpoint\n' "$label"
    fi
  done < <(members_json 0)
  [ "$count" -gt 0 ] || log "no live member endpoints on $c; nothing measured (run after launch)"
  rm -rf "$tmp"
}

mode_density() {
  local tmp f count k label
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064 # captured paths are plain directories
  trap "rm -rf '$tmp'; cleanup" EXIT
  count=0
  while IFS= read -r m; do [ -n "$m" ] && count=$((count + 1)); done < <(members_json 1)
  k="$count"

  echo "== density: K=$k member(s) on $node (soft anti-affinity only; no per-node cap, ADR-0036)"
  log "table is read-only; K follows the quorums actually placed here"
  if [ "$k" -eq 0 ]; then
    log "no live members on $node; the raw fsync below is the empty-node reference"
  fi
  if [ "$k" -gt 0 ]; then
    table_header
    while IFS= read -r m; do
      [ -n "$m" ] || continue
      label="K=$k $(jq -r '(.ns) + "/" + (.name)' <<<"$m")"
      f="$tmp/d.$k"
      if scrape_metrics "$(jq -r .ns <<<"$m")" "$(jq -r .pod <<<"$m")" \
          "$(jq -r .addr <<<"$m")" "$(jq -r .client <<<"$m")" "$f"; then
        row "$label" "$f"
      else
        printf '%-28s  no /metrics from the advertised client endpoint\n' "$label"
      fi
    done < <(members_json 1)
  fi

  ensure_ns
  echo "== raw WAL-shaped fsync on the data path at K=$k (2300-byte dsync writes x 2000)"
  # shellcheck disable=SC2016 # expanded by the pod's shell, not this one
  probe_pod "density-fsync-$k" "" true "$FSYNC_PROBE" | sed "s/^/K=$k /"
  rm -rf "$tmp"
}

case "$mode" in
  storage)   mode_storage ;;
  peer-path) mode_peer_path ;;
  density)   mode_density ;;
esac

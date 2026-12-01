#!/usr/bin/env bash
# Perf sampler (#36/#37/#43): run in the BACKGROUND beside density.sh and
# throughput.sh, it appends one CSV row set every 15 s until it is killed
# (TERM/INT stops it cleanly). AWS is described every 60 s only, to spare the
# account's ELB bucket (10 calls/s shared with the plane LBCs, G2); the 15 s
# samples are Kubernetes reads.
#
#   sample.sh <outdir> &      # the supervisor owns the pid; kill it when done
#
# Files under <outdir> (the first line of each is a header):
#   quorums.csv        ts,total,endpoint_ready,quorum_healthy,updating_true
#   pool.csv           ts,nlb,state,listeners                        (60 s)
#   operator.csv       ts,pod,cpu,memory,restarts,oomkilled
#   certmanager.csv    ts,pod,cpu,memory
#   members.csv        ts,plane,pod,cpu,memory     (every data plane — the
#                      load-aware spread, #53, puts 1-member quorums on the
#                      least-loaded planes and 3-member ones across distinct
#                      planes, so every plane can host members of either)
#   nodes.csv          ts,plane,nodes
#   metrics.tsv        ts<TAB>series line  (workqueue depth and queue
#                      duration, reconcile time and errors, REST client
#                      requests and the ELB call counter; summarised by
#                      density.sh/throughput.sh with bucket_quantile)
#
# `kubectl top` needs metrics-server on every cluster sampled: it is live on
# mgmt and dp1 (G17); the first sample logs any plane where it is not, and
# that is an OPEN item to confirm at CP-C rather than a silent gap.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

[ $# -eq 1 ] || { echo "usage: $0 <outdir>" >&2; exit 2; }
OUT="$1"
mkdir -p "$OUT"
INTERVAL_S="${SAMPLE_INTERVAL_S:-15}"
AWS_EVERY=$(( 60 / INTERVAL_S ))
[ "$AWS_EVERY" -ge 1 ] || AWS_EVERY=1

hdr() { [ -s "$OUT/$1" ] || printf '%s\n' "$2" > "$OUT/$1"; }
hdr quorums.csv 'ts,total,endpoint_ready,quorum_healthy,updating_true'
hdr pool.csv 'ts,nlb,state,listeners'
hdr operator.csv 'ts,pod,cpu,memory,restarts,oomkilled'
hdr certmanager.csv 'ts,pod,cpu,memory'
hdr members.csv 'ts,plane,pod,cpu,memory'
hdr nodes.csv 'ts,plane,nodes'

trap 'metrics_stop; log "sampler stopped"; exit 0' TERM INT
metrics_start || log "WARNING: operator metrics unreadable; metrics.tsv will stay empty"

sample_quorums() {
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdclusters -l harness-quorum=true -o json \
    | jq -r --arg ts "$1" '
        def cond($t): [.status.conditions[]? | select(.type == $t and .status == "True")] | length > 0;
        [$ts, (.items | length),
         ([.items[] | select(cond("EndpointReady"))] | length),
         ([.items[] | select(cond("QuorumHealthy"))] | length),
         ([.items[] | select(cond("Updating"))] | length)] | @csv' >> "$OUT/quorums.csv"
}

sample_pool() { # <ts> — nlb.sh pool: "<name> <state> <listeners>"
  "$NLB_SH" pool 2>/dev/null | while read -r name state n; do
    [ -n "$name" ] || continue
    printf '%s,%s,%s,%s\n' "$1" "$name" "$state" "$n"
  done >> "$OUT/pool.csv"
}

sample_operator() { # <ts>
  local pod restarts oom
  kc mgmt -n "$OPERATOR_NS" top pod --no-headers 2>/dev/null \
    | awk -v ts="$1" -v d="$OPERATOR_DEPLOY" '$1 ~ "^" d {print ts "," $1 "," $2 "," $3}' \
    | while IFS=, read -r ts pod cpu mem; do
        restarts="$(kc mgmt -n "$OPERATOR_NS" get pod "$pod" \
          -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || true)"
        oom="$(kc mgmt -n "$OPERATOR_NS" get pod "$pod" \
          -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason}' 2>/dev/null || true)"
        printf '%s,%s,%s,%s,%s,%s\n' "$ts" "$pod" "$cpu" "$mem" "${restarts:-?}" \
          "$([ "$oom" = OOMKilled ] && echo yes || echo no)"
      done >> "$OUT/operator.csv" || true
}

sample_certmanager() { # <ts>
  kc mgmt -n cert-manager top pod --no-headers 2>/dev/null \
    | awk -v ts="$1" '{print ts "," $1 "," $2 "," $3}' >> "$OUT/certmanager.csv" || true
}

sample_members() { # <ts> — every data plane's member pods and node count
  local dp n
  for dp in "${DATA_PLANES[@]}"; do
    kc "$dp" top pod -A -l app.kubernetes.io/name=etcd-member --no-headers 2>/dev/null \
      | awk -v ts="$1" -v dp="$dp" '{print ts "," dp "," $2 "," $3 "," $4}' >> "$OUT/members.csv" || true
    n="$(kc "$dp" get nodes --no-headers 2>/dev/null | grep -c . || true)"
    printf '%s,%s,%s\n' "$1" "$dp" "${n:-0}" >> "$OUT/nodes.csv"
  done
}

sample_metrics() { # <ts>
  metrics_scrape \
    | grep -E '^(workqueue_depth|workqueue_queue_duration_seconds|controller_runtime_reconcile_time_seconds|controller_runtime_reconcile_errors_total|rest_client_requests_total|etcd_multicluster_aws_)' \
    | awk -v ts="$1" '{print ts "\t" $0}' >> "$OUT/metrics.tsv" || true
}

tick=0
log "sampling every ${INTERVAL_S}s into $OUT (AWS describes every ~60s)"
while :; do
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  sample_quorums "$ts" || log "quorum sample failed"
  sample_operator "$ts"
  sample_certmanager "$ts"
  sample_members "$ts"
  sample_metrics "$ts"
  if [ $((tick % AWS_EVERY)) -eq 0 ]; then sample_pool "$ts" || true; fi
  tick=$((tick + 1))
  sleep "$INTERVAL_S" &
  wait $! || true
done

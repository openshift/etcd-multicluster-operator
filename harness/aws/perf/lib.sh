#!/usr/bin/env bash
# Shared helpers for the AWS perf suite (#36/#37/#43, ADR-0043/0044): the
# density run (110 one-member quorums over a 3-NLB pool) and the throughput
# run (waves of in-place patch moves on the standing fleet). Run on the HOST
# like every AWS script. This is NOT part of the regression chain: it costs
# real money (extra i4i.large node-hours, ~110 x 8Gi gp3, three NLBs), runs
# after CP-B is green, and is driven by the supervisor (see README.md).
#
# Everything here is read-or-apply on Kubernetes objects; AWS is read through
# nlb.sh and describe-volumes only, exactly as the regression suites do.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../e2e/lib.sh"
set -euo pipefail

PERF_LABEL="perf-suite=true"
PERF_PREFIX="${PERF_PREFIX:-perf}"
PERF_OUT="${PERF_OUT:-$ROOT/state/aws-deploy/perf}"
mkdir -p "$PERF_OUT"
OPERATOR_NS=etcd-multicluster-operator
OPERATOR_DEPLOY=etcd-multicluster-operator-controller-manager

# The 4.20 bottom rung and its respin reference of the SAME digest: the
# throughput waves are patch-class moves between the two (update.sh's A1/A2
# shape), so every roll is in place and nothing changes content.
IMG_V0="${ECR_ETCD_IMAGE_V0:?images.env predates #42 — run scripts/aws/registry.sh all}"
# shellcheck disable=SC2034 # read by throughput.sh
IMG_V0_RESPIN="$ETCD_RESPIN_REPO@$ETCD_IMAGE_V0_DIGEST"

perf_name() { printf '%s-%03d' "$PERF_PREFIX" "$1"; } # perf_name <n> -> perf-007

# perf_manifest <name> <members> — a harness- and perf-labelled quorum at the
# 4.20 rung. No port, no host: the operator assigns the pool slot (#36).
perf_manifest() {
  cat <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $1
  namespace: $QUORUM_NAMESPACE
  labels:
    harness-quorum: "true"
    perf-suite: "true"
spec:
  members: $2
  image: $IMG_V0
  deliveredVersion: "$ETCD_DELIVERED_V0"
  failureDomain: cluster
  endpoint:
    provider: aws-nlb
YAML
}

# perf_apply <members> <name...> — create the quorums in ONE apply, server-side
# under its own field manager: throughput.sh's waves patch with SSA as
# eqo-perf, and a client-side create would let kubectl migrate every field to
# eqo-perf, so the next partial wave patch would drop spec.members and be
# rejected (found by kind perf-smoke at CP-A).
perf_apply() {
  local members="$1" n; shift
  for n in "$@"; do perf_manifest "$n" "$members"; echo '---'; done \
    | kc mgmt -n "$QUORUM_NAMESPACE" apply --server-side --field-manager=eqo-perf-create -f - >/dev/null
}

perf_json() { kc mgmt -n "$QUORUM_NAMESPACE" get etcdclusters -l "$PERF_LABEL" -o json; }
perf_names() { perf_json | jq -r '.items[].metadata.name' | sort || true; }
perf_count() { perf_json | jq '.items | length'; }

# perf_not_ready <name...> — the given quorums that are not yet both
# EndpointReady and QuorumHealthy (one list call, however many names)
perf_not_ready() {
  local want
  want="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
  perf_json | jq -r --argjson want "$want" '
    ([.items[]
      | select([.status.conditions[]?
                | select(.type == "EndpointReady" or .type == "QuorumHealthy")
                | select(.status == "True")] | length == 2)
      | .metadata.name]) as $ready
    | $want[] | select(. as $n | ($ready | index($n)) == null)'
}

# wait_perf_ready <timeout-s> <name...> — every quorum EndpointReady and
# QuorumHealthy; fails the script naming the laggards on timeout. A brand-new
# NLB takes 2-5 minutes, so callers pass a generous budget.
wait_perf_ready() {
  local timeout="$1" late deadline; shift
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    late="$(perf_not_ready "$@" | paste -sd' ' -)"
    if [ -z "$late" ]; then log "ready: $# quorum(s) EndpointReady and QuorumHealthy"; return 0; fi
    [ "$(date +%s)" -lt "$deadline" ] || fail "timed out after ${timeout}s; not ready: $late"
    sleep 10
  done
}

# pool_shape — "<names>|<listener counts>" of the NLB pool, e.g.
# "eqo-vip-0,eqo-vip-1|50,3" (the density gates compare it whole)
pool_shape() {
  printf '%s|%s' "$("$NLB_SH" pool | awk '{print $1}' | paste -sd, - || true)" \
    "$("$NLB_SH" pool | awk '{print $3}' | paste -sd, - || true)"
}

available_volumes() { # unattached member EBS volumes (the CSI driver's residue)
  awsx ec2 describe-volumes \
    --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
    --query "length(Volumes[?State=='available'])" --output text
}

# --- operator metrics (§5.6): scrape path verified at the first CP-C step ---
# Primary: the apiserver pod proxy. Fallback: a port-forward plus a token for
# a ServiceAccount bound to the operator's metrics-reader ClusterRole (the
# metrics endpoint authenticates the caller). METRICS_MODE is raw|forward|none;
# `none` makes every metrics-dependent gate FAIL rather than pass unmeasured.
METRICS_MODE=none
METRICS_PF_PID=""
METRICS_PORT="${METRICS_PORT:-18443}"
METRICS_SA=eqo-perf-metrics
METRICS_TRIES="${METRICS_TRIES:-6}"
METRICS_PF_LOG="${METRICS_PF_LOG:-${TMPDIR:-/tmp}/eqo-perf-metrics-pf.log}"

operator_pod() {
  kc mgmt -n "$OPERATOR_NS" get pods -o name 2>/dev/null \
    | sed -n "s|^pod/\\($OPERATOR_DEPLOY-.*\\)\$|\\1|p" | head -1 || true
}

metrics_raw() {
  local pod; pod="$(operator_pod)"
  [ -n "$pod" ] || return 1
  kc mgmt get --raw "/api/v1/namespaces/$OPERATOR_NS/pods/https:$pod:8443/proxy/metrics"
}

metrics_forward() {
  curl -sk --max-time 20 -H "Authorization: Bearer $METRICS_TOKEN" "https://127.0.0.1:$METRICS_PORT/metrics"
}

# metrics_port_busy <port> — a listener already answers on 127.0.0.1:<port>
metrics_port_busy() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

# metrics_pick_port — the first local port at/above METRICS_PORT with no
# listener: the previous suite's forward can linger after its kill and kubectl
# port-forward does not reuse a bound address
metrics_pick_port() {
  local p
  for ((p = METRICS_PORT; p < METRICS_PORT + 20; p++)); do
    if ! metrics_port_busy "$p"; then printf '%s' "$p"; return 0; fi
  done
  return 1
}

# metrics_start — pick the scrape path; returns 0 when metrics are readable.
# The forward leg is retried and re-ports: the first attempt can lose the bind
# to the previous suite's dying forward or fail its token request while the API
# is loaded, and one transient miss must not leave the throttle gate
# unmeasured (CP-C run 3: attempt 1 failed 1 s after density's forward was
# killed; the same path read fine by hand minutes later).
metrics_start() {
  local pod attempt port
  if metrics_raw 2>/dev/null | grep -q '^workqueue_depth'; then
    METRICS_MODE=raw; log "metrics: apiserver pod proxy works"; return 0
  fi
  pod="$(operator_pod)"
  [ -n "$pod" ] || { log "metrics: no operator pod"; return 1; }
  kc mgmt -n "$OPERATOR_NS" create serviceaccount "$METRICS_SA" --dry-run=client -o yaml \
    | kc mgmt apply -f - >/dev/null
  # The kustomize namePrefix makes the product's metrics-reader ClusterRole
  # etcd-multicluster-operator-metrics-reader.
  kc mgmt create clusterrolebinding "$METRICS_SA" \
    --clusterrole=etcd-multicluster-operator-metrics-reader \
    --serviceaccount="$OPERATOR_NS:$METRICS_SA" --dry-run=client -o yaml \
    | kc mgmt apply -f - >/dev/null
  for ((attempt = 1; attempt <= METRICS_TRIES; attempt++)); do
    port="$(metrics_pick_port)" || { log "metrics: no free local port in ${METRICS_PORT}+20"; return 1; }
    METRICS_PORT="$port"
    METRICS_TOKEN="$(kc mgmt -n "$OPERATOR_NS" create token "$METRICS_SA" --duration=4h 2>/dev/null || true)"
    if [ -z "$METRICS_TOKEN" ]; then
      log "metrics: attempt $attempt: create token failed"
      sleep 5; continue
    fi
    : > "$METRICS_PF_LOG"
    kc mgmt -n "$OPERATOR_NS" port-forward "pod/$pod" "$METRICS_PORT:8443" >>"$METRICS_PF_LOG" 2>&1 &
    METRICS_PF_PID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      metrics_port_busy "$METRICS_PORT" && break
      kill -0 "$METRICS_PF_PID" 2>/dev/null || break
      sleep 1
    done
    if metrics_forward 2>/dev/null | grep -q '^workqueue_depth'; then
      METRICS_MODE=forward
      log "metrics: port-forward with a metrics-reader token works (port $METRICS_PORT, attempt $attempt)"
      return 0
    fi
    log "metrics: attempt $attempt on port $METRICS_PORT unreadable ($(tail -2 "$METRICS_PF_LOG" 2>/dev/null | paste -sd'; ' -))"
    metrics_stop
    METRICS_PORT=$((METRICS_PORT + 1))
    sleep 5
  done
  log "metrics: neither the pod proxy nor a port-forward could read the operator's metrics after $METRICS_TRIES attempts"
  return 1
}

metrics_stop() {
  if [ -n "$METRICS_PF_PID" ]; then
    kill "$METRICS_PF_PID" 2>/dev/null || true
    wait "$METRICS_PF_PID" 2>/dev/null || true
  fi
  METRICS_PF_PID=""
  METRICS_MODE=none
}

# metrics_scrape — the operator's /metrics text ("" when unreadable)
metrics_scrape() {
  case "$METRICS_MODE" in
    raw)     metrics_raw 2>/dev/null || true ;;
    forward) metrics_forward 2>/dev/null || true ;;
    *)       true ;;
  esac
}

# metric_sum <metrics-text> <series-regex> — the summed value of every
# series line matching the regex (0 when none)
metric_sum() {
  printf '%s\n' "$1" | awk -v re="$2" '$0 ~ re {s += $NF} END {printf "%d\n", s}'
}

# elb_calls <metrics-text> [outcome] — etcd_multicluster_aws_elb_api_calls_total
# summed over operations, optionally for one outcome (success|throttled|error)
elb_calls() {
  if [ -n "${2:-}" ]; then
    metric_sum "$1" "^etcd_multicluster_aws_elb_api_calls_total[{].*outcome=\"$2\""
  else
    metric_sum "$1" "^etcd_multicluster_aws_elb_api_calls_total[{]"
  fi
}

# bucket_quantile <metrics-text> <histogram-name> <label-regex> <q> — the
# q-quantile (seconds) of a Prometheus histogram's cumulative buckets over
# the series whose labels match, by linear interpolation; "n/a" without data
bucket_quantile() {
  printf '%s\n' "$1" | awk -v name="$2" -v lre="$3" -v q="$4" '
    $0 ~ "^" name "_bucket[{]" && $0 ~ lre {
      match($0, /le="[^"]+"/); le = substr($0, RSTART + 4, RLENGTH - 5)
      cnt[le] += $NF; if (!(le in seen)) { seen[le] = 1; order[++n] = le }
    }
    END {
      if (n == 0) { print "n/a"; exit }
      total = cnt["+Inf"]; if (total == 0) { print "n/a"; exit }
      target = q * total; prev = 0; prevle = 0
      for (i = 1; i <= n; i++) {
        le = order[i]; if (le == "+Inf") { printf "%s\n", prevle; exit }
        if (cnt[le] >= target) {
          span = cnt[le] - prev
          frac = (span > 0) ? (target - prev) / span : 0
          printf "%.3f\n", prevle + (le - prevle) * frac; exit
        }
        prev = cnt[le]; prevle = le
      }
      printf "%s\n", prevle
    }'
}

# aws_nlb_error_events — AWSNLBError events recorded fleet-wide so far; the
# gates compare a before and an after count (events age out, so the delta
# is the gate, never the absolute)
aws_nlb_error_events() {
  kc mgmt get events -A --field-selector reason=AWSNLBError -o json | jq '.items | length'
}

# Re-issued-certificate events (#36): a leaf found signed by another CA is
# deleted and re-issued, with a CertificateReissued Warning. Any during a
# fresh-quorum run means a quorum's CA split.
cert_reissued_events() {
  kc mgmt get events -A --field-selector reason=CertificateReissued -o json | jq '.items | length'
}

# Leftover cert-manager CA objects (#36): the operator owns the quorum CA,
# so no perf quorum may carry a <q>-ca Certificate or a <q>-selfsigned
# Issuer.
cm_ca_objects() {
  { kc mgmt -n "$QUORUM_NAMESPACE" get certificates -o name 2>/dev/null | grep -E '/perf-[0-9]+-ca$'
    kc mgmt -n "$QUORUM_NAMESPACE" get issuers -o name 2>/dev/null | grep -E '/perf-[0-9]+-selfsigned$'
  } | wc -l
}

# Dataplanes whose status stopped landing (#36): every Ready plane reports
# status.members, read from the plane. A plane with no count while Ready
# was rejected by the apiserver (the old 64-entry list did this at 65).
dataplanes_without_count() {
  kc mgmt get dataplanes -o json | jq -r '.items[]
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True") and (.status.members == null))
    | .metadata.name' | paste -sd' ' -
}

every_dataplane_counted() { [ -z "$(dataplanes_without_count)" ]; }

# The plane-read member count summed over every Dataplane.
dataplane_member_total() {
  kc mgmt get dataplanes -o json | jq '[.items[].status.members // 0] | add // 0'
}

dataplane_total_reached() { [ "$(dataplane_member_total)" -ge "$1" ]; }

# --- load-aware spread gates (#53, ADR-0048) ---------------------------------
# The density run's placement gates: the founding spread must be even
# across planes, per-zone counts must be intact on zoned (STS) planes,
# and the fleet-wide AZ totals must be even. Every helper is read-only
# over `kc mgmt get dataplanes`; each returns the OFFENDING names
# ("" when the gate holds), so density.sh can both gate and name the
# violation.

# ready_dataplanes_json — the Ready Dataplanes' documents, as one array
ready_dataplanes_json() {
  kc mgmt get dataplanes -o json | jq '[.items[]
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))]'
}

# spread_bounds <total> <buckets> [min-slack] — "lo hi": threshold band
# around an ideal <total>/<buckets> split (#53, ADR-0048). Slack is ~10% of
# the ideal bucket load (floored at min-slack, default 2) so the gate catches
# stacking or plane/AZ starvation well below node caps without flaking on a
# 1-2 member poll-boundary or shared-fleet offset (e.g. 24..31 per plane and
# 32..41 per AZ at 110 over 4 planes x 3 AZs).
spread_bounds() {
  local total="$1" buckets="$2" min_slack="${3:-2}" ideal slack lo hi
  ideal=$(( total / buckets ))
  slack=$(( (ideal + 9) / 10 ))
  [ "$slack" -ge "$min_slack" ] || slack="$min_slack"
  lo=$(( ideal - slack ))
  [ "$lo" -ge 0 ] || lo=0
  hi=$(( (total + buckets - 1) / buckets + slack ))
  echo "$lo $hi"
}

# planes_out_of_bounds <ready-json> <lo> <hi> — Ready Dataplane names
# whose status.members lies outside [lo, hi]
planes_out_of_bounds() {
  printf '%s' "$1" | jq -r --argjson lo "$2" --argjson hi "$3" \
    '.[] | select((.status.members // -1) < $lo or (.status.members // -1) > $hi)
     | .metadata.name' | paste -sd' ' -
}

# zones_broken <ready-json> — Ready STS Dataplane names (zones reported)
# with a null per-zone count anywhere or per-zone counts that do not sum
# to status.members
zones_broken() {
  printf '%s' "$1" | jq -r '
    .[] | select(((.status.zones // []) | length) > 0)
        | select(([.status.zones[].members | select(. == null)] | length > 0)
                  or (([.status.zones[].members] | add) != .status.members))
        | .metadata.name' | paste -sd' ' -
}

# az_out_of_bounds <ready-json> <lo> <hi> — "zone=count" pairs for AZs
# whose fleet-wide member total (every Ready STS Dataplane's per-zone
# counts summed by zone name) lies outside [lo, hi]
az_out_of_bounds() {
  printf '%s' "$1" | jq -r --argjson lo "$2" --argjson hi "$3" '
    [ .[] | .status.zones[]? | select(.members != null) ]
    | group_by(.name)
    | map({key: .[0].name, value: ([.[].members] | add)})
    | .[] | select(.value < $lo or .value > $hi) | "\(.key)=\(.value)"' | paste -sd' ' -
}

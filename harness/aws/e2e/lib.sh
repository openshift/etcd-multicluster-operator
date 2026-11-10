#!/usr/bin/env bash
# Shared helpers for the AWS fleet e2e scripts (#7): selective, short
# launch / operation / stop checks of an EtcdCluster against the live EKS
# fleet. Run on the HOST. They touch only Kubernetes objects inside the
# fleet clusters — never an AWS resource — and are idempotent: each starts
# from a clean slate for its own cluster name.
#
# Profiles (the EtcdCluster name is also its namespace on the data planes):
#   one    eqo-one    1 member on dp1
#   three  eqo-three  3 members on dp1, dp2, dp3 (one per AZ)
# dp4 is the client side of the operation checks: it hosts no member, so
# its pod reaches the quorum across the Transit Gateway like a consumer.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/../../lib.sh"
# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
set -euo pipefail

KCFG="$AWS_STATE_DIR/kubeconfig"
[ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG"
# shellcheck source=/dev/null
source "$AWS_IMAGES_ENV"
OPERAND="${ECR_ETCD_IMAGE_V3:?run harness/aws/registry.sh digests}"
# Version of the operand rung mirrored as ECR_ETCD_IMAGE_V3 (lib.sh ladder).
OPERAND_VERSION="$ETCD_VERSION_V3"
CLIENT_DP=dp4
CLIENT_NS=eqo-e2e-client
DATA_ROOT="$MEMBER_DATA_ROOT"
NLB_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/nlb.sh"

kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

# profile <one|three> — sets NAME and PLANES for the profile
profile() {
  case "${1:-}" in
    one)   NAME=eqo-one;   PLANES=(dp1) ;;
    three) NAME=eqo-three; PLANES=(dp1 dp2 dp3) ;;
    *) echo "usage: $0 one|three" >&2; exit 2 ;;
  esac
}

E2E_FAILURES=0
E2E_PASSES=0
assert() { # assert <description> <command...> — print PASS/FAIL, count
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'PASS  %s\n' "$desc"; E2E_PASSES=$((E2E_PASSES + 1))
  else
    printf 'FAIL  %s\n' "$desc"; E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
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
  local out="$ROOT/harness/state/aws-deploy/failure-${NAME:-e2e}.txt" c
  {
    echo "### mgmt ###"
    kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster -o yaml 2>&1 || true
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

# dp_node_ip <dp> — internal IP of the data plane's (single) worker
dp_node_ip() {
  kc "$1" get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'
}

# member_pod <dp> — the member pod name on a data plane
member_pod() { echo "$NAME-$1"; }

# url_ip <https://ip:port> / url_port <https://ip:port>
url_ip()   { printf '%s' "$1" | sed -nE 's#^https://([^:]+):([0-9]+).*#\1#p'; }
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
  kc "$dp" -n "$NAME" exec "$(member_pod "$dp")" -c etcd -- /usr/bin/etcdctl \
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

# data_dir_state <dp> — "present" or "absent" for this cluster's data root
data_dir_state() {
  host_pod "$1" "eqo-datadir-$NAME" \
    "if [ -d /host-kubelet/${DATA_ROOT#/var/lib/kubelet/}/$NAME ]; then echo present; else echo absent; fi"
}

# teardown_cluster — delete the EtcdCluster and wait for everything it
# projected to go (the stop semantics, shared by stop.sh and launch.sh's
# clean slate). Returns after the finalizer, the per-plane namespaces and
# the mgmt Secrets are gone.
teardown_cluster() {
  local dp
  if cluster_exists; then
    kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$NAME" --wait=false >/dev/null
  fi
  wait_for "EtcdCluster $NAME removed" 300 bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME"
  for dp in "${PLANES[@]}"; do
    wait_for "namespace $NAME gone on $dp" 300 bash -c "
      ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace $NAME"
  done
  # Drop this quorum's listener and target group from the shared fleet
  # NLB. The NLB itself stays up for every other quorum; no-op when absent.
  if [ -n "$("$NLB_SH" dns 2>/dev/null || true)" ]; then
    "$NLB_SH" detach "$NAME" >/dev/null 2>&1 || log "WARN: could not detach $NAME from the NLB"
  fi
}

# wipe_data_dir <dp> — remove this cluster's member data from the node.
# A clean-slate step before launch and a backstop after a failed stop; the
# member operator normally wipes it itself when the Member is deleted.
wipe_data_dir() {
  host_pod "$1" "eqo-wipe-$NAME" \
    "rm -rf /host-kubelet/${DATA_ROOT#/var/lib/kubelet/}/${NAME:?} && echo wiped" >/dev/null
}

#!/usr/bin/env bash
# Fleet connectivity check (#7). Run on the HOST after clusters.sh create.
#
#   harness/aws/verify.sh
#
# Proves the paths the operators need, from inside the clusters:
#   1. mgmt -> every data-plane API server — the control operator's path
#      (ADR-0014): by name (public endpoint via mgmt's NAT instance, on the
#      allowlist), and by private endpoint IP over the TGW (cluster SG
#      tcp/443).
#   2. every data-plane member node -> every other member node on the etcd
#      client and peer ports (TGW, cluster SG tcp/12379-12380) — the member
#      pods' path (ADR-0016). The check runs with or without a live quorum:
#      where a member already owns a port (hostNetwork), a TCP connect is
#      the assertion and the label says "member listening"; where the port
#      is free, a hostNetwork socat listener answers a banner instead.
#   3. member node egress to the internet through its NAT instance (image
#      pulls without ECR endpoints).
# Prints PASS/FAIL per check and exits nonzero on any FAIL. Probe pods are
# deleted on exit.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

KCFG="$AWS_STATE_DIR/kubeconfig"
NS=eqo-verify
# Same digest-pinned image as node-probe.sh: has bash, curl, socat, getent.
IMAGE="${PROBE_IMAGE:-quay.io/openshift/origin-etcd@sha256:fe4dcc438ae642dba935b36ae0dde513a649f323dd5d66c011c2e97eba26fb9c}"
MGMT=mgmt
DPS=()
for c in "${AWS_CLUSTERS[@]}"; do
  if [ -n "${DP_ZONE[$c]:-}" ]; then DPS+=("$c"); fi
done

kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

failures=0
check() { # check <label> <command...> — up to 3 tries; retries are reported
  local label="$1" try; shift
  for try in 1 2 3; do
    if "$@" >/dev/null 2>&1; then
      if [ "$try" -gt 1 ]; then printf 'PASS  %s (try %d)\n' "$label" "$try"
      else printf 'PASS  %s\n' "$label"; fi
      return 0
    fi
    sleep 5
  done
  printf 'FAIL  %s\n' "$label"; failures=$((failures + 1))
}

cleanup() {
  local c
  for c in "$MGMT" "${DPS[@]}"; do
    kc "$c" delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

# run_pod <cluster> <name> <hostNetwork true|false> <node or ""> <script>
# Starts the pod and waits for Running (listeners) — callers exec into it.
run_pod() {
  local c="$1" name="$2" hostnet="$3" node="$4" script="$5" sel=""
  if [ -n "$node" ]; then sel="nodeName: $node"; fi
  kc "$c" wait --for=delete "namespace/$NS" --timeout=180s >/dev/null 2>&1 || true
  kc "$c" create namespace "$NS" --dry-run=client -o yaml | kc "$c" apply -f - >/dev/null
  kc "$c" label namespace "$NS" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
  kc "$c" -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  $sel
  hostNetwork: $hostnet
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  containers:
  - name: c
    image: $IMAGE
    command: ["/bin/bash", "-c", $(printf '%s' "$script" | jq -Rs .)]
    securityContext: {runAsUser: 0}
EOF
  kc "$c" -n "$NS" wait --for=condition=Ready "pod/$name" --timeout=300s >/dev/null
}

member_node() { kc "$1" get nodes -l karpenter.sh/nodepool=eqo-member -o jsonpath='{.items[0].metadata.name}'; }
member_ip()   { kc "$1" get nodes -l karpenter.sh/nodepool=eqo-member -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'; }

require_identity

# --- which data planes a live EtcdCluster places a member on --------------
# There the etcd member is hostNetwork and already owns 12379/12380 on the
# node, so the listener leaves those ports alone and the port check is a
# bare TCP connect rather than a banner exchange.
declare -A HAS_MEMBER=()
while read -r dp; do
  [ -z "$dp" ] || HAS_MEMBER[$dp]=1
done < <(kc "$MGMT" get etcdclusters -A \
           -o jsonpath='{range .items[*]}{.status.memberStatuses[*].dataPlane}{"\n"}{end}' 2>/dev/null \
         | tr ' ' '\n' | sed '/^$/d' | sort -u)

# --- listeners: one hostNetwork pod per data-plane member node -----------
# socat (in the image) answers one line per connection on a free member
# port. It must never be the pod's main process: a failed bind would let
# `wait` return, the container exit, and every later `exec` into it fail.
# Each socat is started only when the port is free, and the pod then idles.
declare -A IP=()
for c in "${DPS[@]}"; do
  IP[$c]="$(member_ip "$c")"
  [ -n "${IP[$c]}" ] || { printf 'FAIL  %s: no eqo-member node\n' "$c"; failures=$((failures + 1)); continue; }
  # shellcheck disable=SC2016 # $p is expanded inside the pod, not on the host
  run_pod "$c" listen true "$(member_node "$c")" '
for p in 12379 12380; do
  if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$p" 2>/dev/null; then
    echo "port $p already in use; leaving it to the member"
  else
    socat TCP-LISTEN:$p,reuseaddr,fork SYSTEM:"echo eqo-ok" &
  fi
done
exec sleep infinity'
  if [ -n "${HAS_MEMBER[$c]:-}" ]; then
    log "$c: member holds 12379/12380 on the node; listener covers any free port"
  else
    log "$c: listener on ${IP[$c]}:12379,12380"
  fi
done

# --- 1. mgmt -> data-plane API endpoints -----------------------------------
run_pod "$MGMT" client false "" 'exec sleep infinity'
# A TLS answer from the API server (any HTTP status, here 401/403) proves
# the path; curl -f is deliberately not used.
for c in "${DPS[@]}"; do
  ep="$(awsx eks describe-cluster --name "$FLEET-$c" --query cluster.endpoint --output text)"
  host="${ep#https://}"
  check "mgmt -> $c API by name (public endpoint via NAT)" \
    kc "$MGMT" -n "$NS" exec client -- curl -sk -m 10 -o /dev/null "$ep/version"
  pip="$(awsx ec2 describe-network-interfaces \
    --filters "Name=description,Values=Amazon EKS $FLEET-$c" \
    --query 'NetworkInterfaces[0].PrivateIpAddress' --output text)"
  check "mgmt -> $c API private endpoint $pip over TGW" \
    kc "$MGMT" -n "$NS" exec client -- curl -sk -m 10 -o /dev/null --resolve "$host:443:$pip" "$ep/version"
done

# --- 2. member node <-> member node on 12379/12380 -------------------------
for src in "${DPS[@]}"; do
  for dst in "${DPS[@]}"; do
    [ "$src" != "$dst" ] || continue
    for p in 12379 12380; do
      if [ -n "${HAS_MEMBER[$dst]:-}" ]; then
        # A member owns the port: a completed TCP connect is the assertion.
        check "$src -> $dst ${IP[$dst]}:$p (member listening)" \
          kc "$src" -n "$NS" exec listen -- bash -c "timeout 5 bash -c 'exec 3<>/dev/tcp/${IP[$dst]}/$p'"
      else
        check "$src -> $dst ${IP[$dst]}:$p" \
          kc "$src" -n "$NS" exec listen -- bash -c "timeout 5 bash -c 'exec 3<>/dev/tcp/${IP[$dst]}/$p; head -1 <&3' | grep -q eqo-ok"
      fi
    done
  done
done

# --- 3. member node egress via NAT -----------------------------------------
for c in "${DPS[@]}"; do
  check "$c member node -> internet (NAT)" \
    kc "$c" -n "$NS" exec listen -- curl -s -m 10 -o /dev/null https://quay.io/v2/
done

if [ "$failures" -gt 0 ]; then fail "$failures check(s) failed"; fi
log "all fleet connectivity checks passed"

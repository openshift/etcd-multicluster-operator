#!/usr/bin/env bash
# Shared probe-pod helpers (#45): the functions verify.sh and fleet.sh's
# sanity check both need, lifted here so the proven form lives in ONE
# place — a copy in fleet.sh would drift the day one of them learns a
# new flap (the every-ENI API probe exists because EKS rotates its
# control-plane ENIs, #45 L2). Source (never run) AFTER scripts/aws/lib.sh;
# it defines no set -e of its own.
#
# The caller provides:
#   kc <cluster> <kubectl args...>  its own kubeconfig/context wrapper
#   NS      the probe namespace (verify.sh: eqo-verify; sanity: eqo-sanity)
#   MGMT    the management member name (mgmt)
#   KCFG    the binding's kubeconfig path
# and params.env's NODE_LAUNCH_S (a plane keeps no warm node, ADR-0036:
# an unpinned probe pod on an empty plane makes Karpenter launch one).
# PROBE_IMAGE may be overridden in the environment.

# The digest-pinned probe image (same as node-probe.sh): has bash, curl,
# getent, python3 and socat (nc is absent). The default tracks the operand
# ladder's TOP RUNG (ETCD_IMAGE_V3 from scripts/lib.sh, sourced by every
# consumer); the literal fallback only applies without lib.sh and must be
# kept current — fe4dcc… rotted upstream 2026-11-26 mid-L1 and failed the
# verify battery's probe pods with ImagePullBackOff.
PROBE_IMAGE="${PROBE_IMAGE:-${ETCD_IMAGE_V3:-quay.io/openshift/origin-etcd@sha256:3cd40ceb6e0fada9ffafa7a254de5b09f2f8a284e012abea390fdf3d2171c016}}"

# run_pod <cluster> <name> <hostNetwork true|false> <node or ""> <script>
# Starts a probe pod and waits for Ready; callers exec into it.
# shellcheck disable=SC2154 # NS, KCFG, kc and NODE_LAUNCH_S are caller-provided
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
    image: $PROBE_IMAGE
    command: ["/bin/bash", "-c", $(printf '%s' "$script" | jq -Rs .)]
    securityContext: {runAsUser: 0}
EOF
  # A plane keeps no warm node (ADR-0036): an unpinned probe pod on an empty
  # plane makes Karpenter launch one, so the wait includes a node launch.
  kc "$c" -n "$NS" wait --for=condition=Ready "pod/$name" --timeout="$((2 * NODE_LAUNCH_S))s" >/dev/null
}

# tcp_from <cluster> <ip> <port> [pod] — TCP connect from that cluster's
# probe pod (default: the pod named client)
# shellcheck disable=SC2154 # NS and kc are caller-provided
tcp_from() {
  local c="$1" ip="$2" port="$3" pod="${4:-client}"
  kc "$c" -n "$NS" exec "$pod" -- bash -c "timeout 5 bash -c 'exec 3<>/dev/tcp/$ip/$port'"
}

# api_private_any <endpoint> <host> <ip>...: true when any ip answers the
# data-plane API from the mgmt client pod (three tries each). EKS rotates
# its control-plane ENIs (old and new coexist; a fresh one may not answer
# yet), so every in-use ENI is probed and any one answering passes
# (#45 L2). A TLS answer from the API server (any HTTP status, 401/403)
# proves the path; curl -f is deliberately not used.
# shellcheck disable=SC2154 # MGMT, NS and kc are caller-provided
api_private_any() {
  local ep="$1" host="$2" ip; shift 2
  for ip in "$@"; do
    for _ in 1 2 3; do
      if kc "$MGMT" -n "$NS" exec client -- curl -sk -m 10 -o /dev/null \
           --resolve "$host:443:$ip" "$ep/version" 2>/dev/null; then
        return 0
      fi
      sleep 5
    done
  done
  return 1
}

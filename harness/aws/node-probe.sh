#!/usr/bin/env bash
# Single-node storage/security probe for a data-plane cluster (#7, gate 4a).
# Run on the HOST against a cluster built by clusters.sh.
#
#   harness/aws/node-probe.sh <cluster>
#
# Starts one hostNetwork probe pod — root, hostPath under MEMBER_DATA_ROOT,
# the operand's base image — on the cluster's eqo-member node and reports,
# as PASS/FAIL lines (members themselves are pod-network now, ADR-0030;
# the probe stays hostNetwork to reach the node's filesystem and devices
# directly):
#   1. where MEMBER_DATA_ROOT and the kubelet dir live (device, fs, NVMe?)
#   2. whether the hostPath can be created and written (read-only root FS)
#   3. the smallest SELinux context that can write it: none, then spc_t
#   4. WAL-shaped fdatasync latency on that path (etcd's fio recipe)
# Nothing is fixed here; the output decides the member data path and pod
# security context. Probe pods are deleted on exit.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

[ $# -eq 1 ] || { echo "usage: $0 <cluster>" >&2; exit 2; }
c="$1"
known_cluster "$c" || fail "unknown cluster '$c'"

KCFG="$AWS_STATE_DIR/kubeconfig"
CTX="$FLEET-$c"
NS=eqo-probe
# The operand base image (#16): OKD etcd, amd64, has sh/findmnt/dd. Pinned
# by digest; fio is not in it, so the fsync test uses dd oflag=dsync.
PROBE_IMAGE="${PROBE_IMAGE:-quay.io/openshift/origin-etcd@sha256:fe4dcc438ae642dba935b36ae0dde513a649f323dd5d66c011c2e97eba26fb9c}"
MEMBER_DATA_ROOT="${MEMBER_DATA_ROOT:-/var/lib/etcd-quorum}"

kc() { kubectl --kubeconfig "$KCFG" --context "$CTX" "$@"; }

cleanup() { kc delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

# A previous run's namespace may still be terminating; wait it out.
kc wait --for=delete "namespace/$NS" --timeout=180s >/dev/null 2>&1 || true

node="$(kc get nodes -l karpenter.sh/nodepool=eqo-member -o jsonpath='{.items[0].metadata.name}')"
[ -n "$node" ] || fail "$c: no eqo-member node yet (clusters.sh status)"
log "$c: probing node $node ($(kc get node "$node" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type} {.metadata.labels.topology\.kubernetes\.io/zone}'))"

kc create namespace "$NS" --dry-run=client -o yaml | kc apply -f - >/dev/null
kc label namespace "$NS" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null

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
probe_pod fsync "" true '
mkdir -p /data/fsync-probe
start=$(date +%s%N)
dd if=/dev/zero of=/data/fsync-probe/wal bs=2300 count=2000 oflag=dsync 2>&1 | tail -1
end=$(date +%s%N)
echo "avg_per_dsync_write_us=$(( (end-start)/2000/1000 ))"
rm -rf /data/fsync-probe
'

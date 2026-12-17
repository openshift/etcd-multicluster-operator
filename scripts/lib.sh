#!/usr/bin/env bash
# Shared library for the etcd-multicluster-operator harness (ADR-0013).
# Source this from every scripts/**/*.sh script, the suite libs under
# harness/ (e2e, aws/e2e) and harness/fips-check.sh.

# Safety net for callers that forget, not the enforcement mechanism:
# sourcing this turns pipefail (and friends) on for the caller's shell.
# The guarantee that a failing suite cannot report green is the
# meta-test plus the pipeline lint, not this line (#1).
set -euo pipefail

CLUSTERS=(mgmt dp1 dp2 dp3 dp4)
DATA_PLANES=(dp1 dp2 dp3 dp4)
KIND_NETWORK="kind"
KIND_NODE_SUFFIX="-control-plane"

REGISTRY_NAME="kind-registry"
REGISTRY_PUSH_HOST="${REGISTRY_PUSH_HOST:-localhost:5001}" # build/push path (service-side loopback; overridable for a throwaway test registry)
REGISTRY_PULL_HOST="kind-registry:5000" # image-reference path (node-side name)

# registry_api — the registry's HTTP API as seen from INSIDE the
# devcontainer, where the suites and skopeo run (#42). The published host
# loopback (REGISTRY_PUSH_HOST) does not route there: `podman push` works
# from the container only because it goes through the host podman socket.
# Direct HTTP (skopeo copy/inspect, curl) must reach the registry the way
# the nodes do — over the kind network, where the registry listens on
# 5000 (5001 is the host-side published port only).
registry_api() {
  podman inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME"
}

# in_devcontainer — true when this shell runs inside the eqo-dev
# devcontainer (the `container` env podman sets, or the /workspace(s)
# bind mount as the working directory), false on the host.
in_devcontainer() {
  [ -n "${container:-}" ] || [[ "$PWD" == /workspace* ]]
}

# registry_read_host — host:port a skopeo READ (inspect/copy source) uses
# for the local registry: the kind-network address from inside the
# devcontainer (registry_api); on the HOST that address does not route, so
# the default there is the published loopback (localhost:5001). An explicit
# REGISTRY_READ_HOST always wins (a throwaway registry's port, #42).
registry_read_host() {
  if [ -n "${REGISTRY_READ_HOST:-}" ]; then printf '%s\n' "$REGISTRY_READ_HOST"; return 0; fi
  if ! in_devcontainer; then printf 'localhost:5001\n'; return 0; fi
  local ip; ip="$(registry_api)"
  [ -n "$ip" ] || return 1
  printf '%s:5000\n' "$ip"
}

# index_verify <repo-ref> <index-digest> [skopeo flags...] — the digest
# READ-BACK every composed-index copy owes (#71): re-inspect what the
# registry actually holds and prove it is the index, whole.
#   1. the manifest bytes served at <repo-ref>@<index-digest> hash to that
#      digest (a mirror that rewrote the list fails here);
#   2. it is a manifest list / OCI index;
#   3. BOTH arch children (OCP_ARCHES) are listed, each child's bytes hash
#      to its listed digest, and its image config reports that arch
#      (a mirror that silently served one arch fails here).
# The arches required are OCP_ARCHES (the composed operand) unless
# INDEX_VERIFY_ARCHES (space-separated, e.g. "amd64 arm64") names others
# — a first-party image built for a different platform list.
# Prints nothing on success but fills INDEX_CHILD[<arch>]=<digest>; on
# failure it logs the reason and returns 1 (callers fail closed).
# Extra args pass to skopeo (--tls-verify=false, --authfile, --creds).
declare -gA INDEX_CHILD=()
index_verify() {
  local repo="$1" want="$2" tmp raw arch child got cfg rc=0 archs
  shift 2
  INDEX_CHILD=()
  read -ra archs <<<"${INDEX_VERIFY_ARCHES:-${OCP_ARCHES[*]}}"
  tmp="$(mktemp -d)"
  raw="$tmp/index.json"
  if ! skopeo inspect --raw "$@" "docker://$repo@$want" > "$raw" 2>"$tmp/err"; then
    log "read-back: cannot fetch $repo@$want: $(tr '\n' ' ' < "$tmp/err")"
    rm -rf "$tmp"; return 1
  fi
  got="sha256:$(sha256sum "$raw" | cut -d' ' -f1)"
  if [ "$got" != "$want" ]; then
    log "read-back: $repo serves index $got, want $want (digest changed in transit)"
    rm -rf "$tmp"; return 1
  fi
  case "$(jq -r '.mediaType // empty' "$raw")" in
    application/vnd.docker.distribution.manifest.list.v2+json|application/vnd.oci.image.index.v1+json) ;;
    *) log "read-back: $repo@$want is not a manifest list (single-arch image?)"; rm -rf "$tmp"; return 1 ;;
  esac
  for arch in "${archs[@]}"; do
    child="$(jq -r --arg a "$arch" '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | .digest][0] // empty' "$raw")"
    if [ -z "$child" ]; then
      log "read-back: index $want carries no linux/$arch child"; rc=1; continue
    fi
    if ! skopeo inspect --raw "$@" "docker://$repo@$child" > "$tmp/child-$arch.json" 2>/dev/null; then
      log "read-back: $arch child $child is not retrievable from $repo"; rc=1; continue
    fi
    if [ "sha256:$(sha256sum "$tmp/child-$arch.json" | cut -d' ' -f1)" != "$child" ]; then
      log "read-back: $arch child bytes do not hash to $child"; rc=1; continue
    fi
    cfg="$(skopeo inspect --config --override-os linux --override-arch "$arch" "$@" "docker://$repo@$want" 2>/dev/null \
      | jq -r '.architecture // empty' || true)"
    if [ "$cfg" != "$arch" ]; then
      log "read-back: the $arch child's image config reports '${cfg:-nothing}', not $arch"; rc=1; continue
    fi
    INDEX_CHILD[$arch]="$child"
  done
  rm -rf "$tmp"
  return "$rc"
}

# platform_arches <linux/amd64,linux/arm64> — "amd64 arm64"
platform_arches() {
  local p out=()
  for p in ${1//,/ }; do out+=("${p#linux/}"); done
  printf '%s\n' "${out[*]}"
}

# require_binfmt <platform...> — a non-native platform builds under qemu
# emulation (the operator images are cgo builds, #14, ADR-0033: the Red Hat
# FIPS builder carries no aarch64 cross toolchain), which needs qemu binfmt
# registered on the build host. arm64 Go builds under qemu are SLOW (10-30
# minutes per module): build one platform after the other, with long timeouts.
require_binfmt() {
  local p
  for p in "$@"; do
    case "$p" in
      linux/amd64) : ;;
      linux/arm64)
        if [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] ||
           ! grep -q '^enabled' /proc/sys/fs/binfmt_misc/qemu-aarch64; then
          fail "arm64 builds run under emulation (cgo, #14) but qemu-aarch64 binfmt is not registered — install qemu-user-static and restart systemd-binfmt"
        fi
        ;;
      *) fail "no emulation check for platform $p" ;;
    esac
  done
}

# pull_secret_file / require_pull_secret — the OpenShift pull secret is a
# PRIVATE file prerequisite (#71, D4): OCP_PULL_SECRET_FILE (carried by the
# gitignored site bindings), default ~/.docker/openshift.json. The path is
# named in a failure, the contents never are; nothing copies it.
pull_secret_file() { printf '%s\n' "${OCP_PULL_SECRET_FILE:-$HOME/.docker/openshift.json}"; }
require_pull_secret() {
  local f; f="$(pull_secret_file)"
  [ -r "$f" ] \
    || fail "pull secret not readable at $f — save your OpenShift pull secret (console.redhat.com -> Pull Secret) to that private path, or point OCP_PULL_SECRET_FILE at it. Never commit it."
}

QUORUM_NAME="cluster1"
QUORUM_NAMESPACE="${QUORUM_NAMESPACE:-etcd-multicluster}"  # operators + kubeconfig secrets on mgmt; overridable for a second hub (#54 W2)

# Operand image ladder (#16, #42/ADR-0038, #44/ADR-0042; re-sourced by
# #71): members run the official OpenShift release-payload etcd — the RH
# strictfips build — digest-pinned, never the OKD origin-etcd tags
# (mutable; they drifted three times). The operator MEASURES the etcd
# line by executing the image (the canary preflight and the pod-start
# stamp, ADR-0042); nothing declares it — spec.etcdVersion is retired.
#
# The codebase carries ONLY the X.Y CHANNEL REGISTRY below (4.20, 4.22,
# 5.0): per channel, the Cincinnati channel name, the expected etcd class
# and the per-major art repo. z-versions are DATA, not code: the quorum
# creator names a full X.Y.Z and `scripts/operand-pin.sh resolve <X.Y.Z>`
# (graph -> payload -> per-arch component digests -> composed index ->
# measured etcd, both arches) emits the spec.image digest and
# spec.deliveredVersion pair to apply. Test tooling only: runtime
# operator code never consults the update graph (#71, D6).
#
# THE LADDER HAS THREE RUNGS (V0 = 4.20, V1 = 4.22, V2 = 5.0; V2 is the
# top). There is no 5.1 rung; no fourth rung exists (#71 Rev 2).
#
# Payload components are arch-specific single manifests; no multi-arch
# component digest exists upstream. The ladder's operand is therefore a
# COMPOSED manifest list (Docker v2 list; children = the SAME release's
# verbatim amd64 + arm64 component digests), one ref serving any arch on
# any plane. It is published to a registry WE run — the kind registry for
# local verification, the fleet's private ECR for AWS (#71 Rev 4), never
# a public repo — and the index digest is the same in every copy. The
# repo NAME lives here, once.
# The harness registry's repo for the composed index — ONE literal line
# (skills read it with sed, and skills-gate requires the extraction to
# expand); the bare repo name derives from it. Change the name HERE only.
# (= $REGISTRY_PULL_HOST/<OPERAND_REPO_NAME>; the kind ladder source.)
ETCD_IMAGE_REPO="kind-registry:5000/etcd-payload"
OPERAND_REPO_NAME="${ETCD_IMAGE_REPO##*/}"         # composed-index repo name, registry-independent (#71 Chunk 2 derives the fleet ECR repo from it)
OCP_GRAPH_URL="https://api.openshift.com/api/upgrades_info/v1/graph" # public, no auth; TEST TOOLING ONLY
OCP_ARCHES=(amd64 arm64)                           # Cincinnati arch names; mixed-arch quorums need both
OCP_CHANNELS=(4.20 4.22 5.0)                       # ladder order, bottom to top

# The registry proper — one entry per X.Y.
declare -gA OCP_CHANNEL_NAME=(                     # Cincinnati channel
  [4.20]="stable-4.20" [4.22]="stable-4.22" [5.0]="stable-5.0")
declare -gA OCP_CHANNEL_ETCD_CLASS=(               # expected measured etcd class (major.minor)
  [4.20]="3.5.x" [4.22]="3.6.x" [5.0]="3.6.x")
declare -gA OCP_CHANNEL_ART_REPO=(                 # component repo; differs per OCP major
  [4.20]="quay.io/openshift-release-dev/ocp-v4.0-art-dev"
  [4.22]="quay.io/openshift-release-dev/ocp-v4.0-art-dev"
  [5.0]="quay.io/openshift-release-dev/ocp-v5.0-art-dev")

# LAST-RESOLVED CACHE — an OFFLINE FALLBACK ONLY, NOT a source of truth.
# Pasted from `scripts/operand-pin.sh resolve <X.Y.Z>` output on
# 2026-12-16. Refresh by re-running resolve for each channel's chosen
# z-version and pasting the emitted values; `operand-pin.sh verify-cache`
# flags a stale entry. The kind harness and `scripts/aws/registry.sh`
# consume the ETCD_*_V<n> lines below, so a run on them is a run on the
# CACHED pin, not a fresh resolution; `operand-pin.sh resolve --offline`
# says so ("operand.source=cache"). The V<n> lines stay one literal each
# so skills can read them with sed (never copy a pin into a skill).
# V<n> is OCP_CHANNELS[n]; the per-arch component digests are the
# verbatim payload children of the composed index.
# 4.20 -> 4.20.49   amd64 1fa63105b91b…  arm64 f315476ba939…  etcd 3.5.26 (ededd4b7d)
# 4.22 -> 4.22.25   amd64 7145c7d512dd…  arm64 10d3e5a4d1e8…  etcd 3.6.16 (17e2f911f)
# 5.0  -> 5.0.4     amd64 8a8728b7e89a…  arm64 b12d826d8721…  etcd 3.6.16 (bf7b78cc7)
ETCD_IMAGE_V0_DIGEST="sha256:30e9ecc408135b3ed3d40dc026af7c8bba1392d84b07a2e7f7dbf3491012a95c" # 4.20 composed index
ETCD_IMAGE_V1_DIGEST="sha256:4a158b795e9630a1dc3fd80bb84ba93c2b05400f16a19b0a3f86f3b01bb039fc" # 4.22 composed index
ETCD_IMAGE_V2_DIGEST="sha256:35ff01f47f14cc9f732b3da4d9be9d16281d9c5750a45c6f019a761a17bd06a4" # 5.0 composed index (top rung)
# Measured etcd per rung (the assertion truth: Member.status.etcdVersion,
# memberStatuses[*].serverVersion, status.measuredImage). 4.22 and 5.0
# run the SAME etcd line today, so V1 -> V2 moves the delivered
# dimension only; the replace act is V0 -> V1 (3.5 -> 3.6 WAL line).
ETCD_VERSION_V0="3.5.26" # 4.20.49, measured both arches 2026-12-16
ETCD_VERSION_V1="3.6.16" # 4.22.25, measured both arches 2026-12-16
ETCD_VERSION_V2="3.6.16" # 5.0.4,   measured both arches 2026-12-16
# Delivered rungs (#42, ADR-0038 D1; #44, ADR-0042 M6): the OpenShift
# release version spec.deliveredVersion declares per image rung — the
# resolved X.Y.Z. The delivered dimension is admission-ordering only; it
# never triggers replacement (the measured etcd line does), and the
# operator validates shape and ordering only, so this map stays the
# operational control.
ETCD_DELIVERED_V0="4.20.49"
ETCD_DELIVERED_V1="4.22.25"
ETCD_DELIVERED_V2="5.0.4"

declare -gA OCP_CACHE_VERSION=([4.20]="$ETCD_DELIVERED_V0" [4.22]="$ETCD_DELIVERED_V1" [5.0]="$ETCD_DELIVERED_V2")
declare -gA OCP_CACHE_INDEX=([4.20]="$ETCD_IMAGE_V0_DIGEST" [4.22]="$ETCD_IMAGE_V1_DIGEST" [5.0]="$ETCD_IMAGE_V2_DIGEST")
declare -gA OCP_CACHE_ETCD=([4.20]="$ETCD_VERSION_V0" [4.22]="$ETCD_VERSION_V1" [5.0]="$ETCD_VERSION_V2")
declare -gA OCP_CACHE_AMD64=(
  [4.20]="sha256:1fa63105b91b4110ed3b2d8f36e89a82781eca11529f25b125063e80264190d7"
  [4.22]="sha256:7145c7d512ddad2aa42da95db215a67997fdce7411123ccfc1264ba3d45689bf"
  [5.0]="sha256:8a8728b7e89af7479accaf37e24c2ee04c61259f09b98cfb4d22bcea0b2f4f86")
declare -gA OCP_CACHE_ARM64=(
  [4.20]="sha256:f315476ba939fb8ae4f43b86250dbc4d0fe0144c2241908331771a6592fb69b1"
  [4.22]="sha256:10d3e5a4d1e85c7605f763ab1aff4bd552708dbb39eef18e697539df30c10e2a"
  [5.0]="sha256:b12d826d8721ef97155160355fc231ba1fad5c67008fea2c422182494d24d160")

# The last-resolved ACT-PAIR CHAIN (offline fallback only, #71): the update
# suites resolve their replace / patch / delivered-only pairs from the graph
# at run start; this committed snapshot of one live resolution is what
# `operand-pin.sh pairs --offline` emits (labelled cache) and what the
# ladder/mirror publishers also serve. Its rungs can differ from the tops
# above: a pair needs graph-COMPATIBLE endpoints, and the top of one
# channel often reaches only the top of the next.
# shellcheck disable=SC2034 # read by operand-pin.sh and act-pairs.sh
OCP_PAIRS_CACHE_FILE="$(dirname "${BASH_SOURCE[0]}")/operand-pairs.cache.env"
ETCD_IMAGE_V0="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V0_DIGEST"
ETCD_IMAGE_V1="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V1_DIGEST"
ETCD_IMAGE_V2="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V2_DIGEST"

# bump_patch <X.Y.Z> <n> — X.Y.(Z+n): the synthetic patch declarations
# (below) stay ahead of their rung's delivered version wherever the cache
# is re-resolved, so no z-bump invalidates the update suites' ordering.
bump_patch() {
  local v="${1%%-*}" n="$2"
  printf '%s.%s.%s\n' "${v%%.*}" "$(cut -d. -f2 <<<"$v")" "$(( ${v##*.} + n ))"
}
# Synthetic patch rung (ADR-0038 ND7): no same-minor image pair exists in
# the cache, so a live patch-level move is declared on a RESPIN reference
# — the same digest under a second repository name, published by
# `scripts/kind/registry.sh respin` (kind) and `scripts/aws/registry.sh
# respin` (ECR, where ETCD_RESPIN_REPO is re-pointed by the aws libs).
ETCD_DELIVERED_PATCH="$(bump_patch "$ETCD_DELIVERED_V0" 1)" # synthetic, declared on the 4.20 respin image
ETCD_RESPIN_REPO="$REGISTRY_PULL_HOST/etcd-operand-respin"
ETCD_IMAGE_V0_RESPIN="$ETCD_RESPIN_REPO@$ETCD_IMAGE_V0_DIGEST" # same digest as V0
ETCD_IMAGE_V1_RESPIN="$ETCD_RESPIN_REPO@$ETCD_IMAGE_V1_DIGEST" # same digest as V1
CERT_MANAGER_VERSION="v1.21.3"

# VIP (ADR-0022/0030): ONE shared L4 endpoint fronting every quorum —
# the kind stand-in for an internal NLB with ip targets. The harness
# declares no port anywhere (#36, ADR-0043): the control operator picks
# each quorum's listener port from its --endpoint-port-range (22379-22428
# on kind, patch-manager-args.yaml; the kind node's own kubelet etcd owns
# 2379/2380, ADR-0016; production profiles use 2379-2428) and publishes
# it in status.endpoint, which the VIP (vip.sh), the consumer render and
# every suite read back. These two bounds mirror that flag for assertions.
VIP_PORT_FIRST=22379
VIP_PORT_LAST=22428

# The shared VIP's fleet-level object names (ADR-0030): ONE deployment
# and ConfigMap serve every quorum, one listener section per quorum.
VIP_NAME="etcd-vip"
VIP_CONFIGMAP="etcd-vip-haproxy"
VIP_NAMESPACE="${VIP_NAMESPACE:-$QUORUM_NAMESPACE}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$ROOT/e2e-artifacts}"
VIP_STATE="$ROOT/state/vip-configmap.yaml" # last applied VIP config
VIP_WATCH_PIDFILE="$ROOT/state/vip-watch.pid"
VIP_WATCH_LOG="$ROOT/state/vip-watch.log"

# Kubeconfig state lives in the workspace so it survives devcontainer
# recreation; the Makefile exports the same path.
export KUBECONFIG="${KUBECONFIG:-$ROOT/state/kubeconfig}"
mkdir -p "$(dirname "$KUBECONFIG")"

# log writes to stderr: any function whose stdout is captured (fleet_ns and
# quorum_ns below, resolve-by-command helpers) must not emit progress text into
# its value, or "$(quorum_ns)" yields "ready: … ns" instead of the namespace.
# Assertion output (PASS/FAIL) is printed by assert/rejected and stays on stdout.
log()  { printf '[%s] %s\n' "$(basename "$0")" "$*" >&2; }
fail() { printf '[%s] FAIL: %s\n' "$(basename "$0")" "$*" >&2; exit 1; }

# Pre-rename object names (#7). A cluster deployed before the namespace
# rename keeps a second, fully working operator under these names: leader
# election cannot stop it (the lease is namespaced) and its failurePolicy:
# Fail webhook rejects every EtcdCluster once its Service is gone. Both
# deploy scripts prune them; assert_single_operator then proves it.
LEGACY_OPERATOR_PATTERN='/(quorum-control-operator-|quorum-member-operator-)'

# prune_legacy_operators <kubectl...> — delete pre-rename operator
# namespaces and cluster-scoped objects; a no-op on a clean cluster.
prune_legacy_operators() {
  local objs
  objs="$("$@" get namespaces,validatingwebhookconfigurations,mutatingwebhookconfigurations,clusterroles,clusterrolebindings \
    -o name 2>/dev/null | grep -E "$LEGACY_OPERATOR_PATTERN" || true)"
  [ -z "$objs" ] && return 0
  log "pruning $(echo "$objs" | wc -l) pre-rename operator object(s)"
  # shellcheck disable=SC2086 # one object name per word
  "$@" delete $objs --ignore-not-found --wait=false >/dev/null
}

# assert_single_operator <name> <kubectl...> — exactly one Deployment of
# the named operator may run on a cluster. Two reconcilers on one
# EtcdCluster split its records across two logs and fight over status.
assert_single_operator() {
  local name="$1"; shift
  local found
  found="$("$@" get deployments -A --no-headers \
    -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null \
    | awk -v n="$name" '$2 ~ (n "-controller-manager$") || $2 ~ /^quorum-(control|member)-operator-controller-manager$/' || true)"
  [ "$(printf '%s\n' "$found" | grep -c .)" -eq 1 ] \
    || fail "expected exactly one $name Deployment, found: $(printf '%s' "$found" | tr '\n' ';')"
}

# node_ip <cluster> — the cluster's control-plane node IP on the kind network
node_ip() {
  podman inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
    "${1}${KIND_NODE_SUFFIX}"
}

# kctx <cluster> — kubectl context name for a kind cluster
kctx() { echo "kind-$1"; }

# vip_host — the VIP's address: the mgmt node IP, where the hostNetwork
# VIP pod binds
vip_host() { node_ip mgmt; }

# quorum_endpoint <namespace> <name> [timeout-seconds] — the quorum's
# published client URL (status.endpoint), the only place its port is read
# (#36). The operator publishes it in the pass that first reconciles the
# object, so this waits (default QUORUM_ENDPOINT_TIMEOUT=180s). It prints
# the URL, or reports on stderr and returns 1 on timeout: call it in a
# plain assignment (ep="$(quorum_endpoint ...)") so set -e carries the
# failure.
quorum_endpoint() {
  local ns="$1" name="$2" timeout="${3:-${QUORUM_ENDPOINT_TIMEOUT:-180}}" ep deadline
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    ep="$(kubectl --context "$(kctx mgmt)" -n "$ns" get etcdcluster "$name" \
      -o jsonpath='{.status.endpoint}' 2>/dev/null || true)"
    if [ -n "$ep" ]; then printf '%s\n' "$ep"; return 0; fi
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 2
  done
  printf '[%s] FAIL: %s/%s published no status.endpoint within %ss\n' \
    "$(basename "$0")" "$ns" "$name" "$timeout" >&2
  return 1
}

# url_host <url> / url_port <url> — the host and port of a published
# status.endpoint (https://<host>:<port>).
url_host() { local u="${1#*://}"; echo "${u%:*}"; }
url_port() { echo "${1##*:}"; }

# port_in_range <port> — is the port inside the kind operator's
# --endpoint-port-range (VIP_PORT_FIRST-VIP_PORT_LAST)?
port_in_range() { [ "$1" -ge "$VIP_PORT_FIRST" ] && [ "$1" -le "$VIP_PORT_LAST" ]; }

# live_quorum_ports — the status.endpoint port of every live quorum on the
# mgmt cluster, one per line (a quorum that has not published one yet is
# absent).
live_quorum_ports() {
  kubectl --context "$(kctx mgmt)" get etcdclusters -A -o json \
    | jq -r '.items[] | select((.metadata.deletionTimestamp // null) == null)
             | (.status.endpoint // "") | select(. != "") | sub("^.*:"; "")'
}

# endpoint_port_ok <namespace> <name> — the quorum's published port lies
# in the operator's range AND no other live quorum holds it (the
# allocator's invariant, which replaces the old index formula).
endpoint_port_ok() {
  local port
  port="$(url_port "$(quorum_endpoint "$1" "$2" 30)")"
  port_in_range "$port" || return 1
  [ "$(live_quorum_ports | grep -cx "$port" || true)" = 1 ]
}

# vip_watch_stop — stop the VIP retarget watch loop if it is running
# (pidfile plus /proc cmdline guard against stale or reused pids)
vip_watch_stop() {
  [ -f "$VIP_WATCH_PIDFILE" ] || return 0
  local pid
  pid="$(cat "$VIP_WATCH_PIDFILE" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null \
     && grep -q "vip.sh" "/proc/$pid/cmdline" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    log "VIP watch loop stopped (pid $pid)"
  fi
  rm -f "$VIP_WATCH_PIDFILE"
}

# wait_for <description> <timeout-seconds> <command...>
# Re-runs the command until it exits 0; fails the script on timeout.
wait_for() {
  local desc="$1" timeout="$2"; shift 2
  local deadline=$(( $(date +%s) + timeout ))
  until "$@" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "timed out after ${timeout}s waiting for: $desc"
    fi
    sleep 2
  done
  log "ready: $desc"
}

# Member data root on the nodes: derived from the member API's
# DefaultDataRoot so the default has a single definition (#7).
MEMBER_DATA_ROOT="$(sed -n 's/^const DefaultDataRoot = "\(.*\)"$/\1/p' \
  "$ROOT/member-operator/api/v1alpha1/member_types.go" 2>/dev/null || true)"

# clean_member_data <quorum> — remove hostPath member data from every dp
# node. <quorum> is the quorum's fleet identity (its plane namespace, #54),
# which keys the data root. No operator deletes hostPath data when a Member
# goes: the deletion cleaner pod was retired (ADR-0050, #4), and the next
# member pod at that path wipes stale data at start (wipe-stale-data). This
# is the harness backstop for a clean slate, so a dev node does not keep a
# deleted quorum's data. Run after the quorum is deleted.
clean_member_data() {
  local quorum="$1"
  # An empty quorum would wipe the whole member data root on every node.
  [ -n "$quorum" ] || fail "clean_member_data: no quorum given"
  [ -n "$MEMBER_DATA_ROOT" ] || fail "cannot derive the member data root from member-operator/api (DefaultDataRoot)"
  for c in "${DATA_PLANES[@]}"; do
    podman exec "${c}${KIND_NODE_SUFFIX}" rm -rf "$MEMBER_DATA_ROOT/$quorum" 2>/dev/null || true
  done
  log "member data dirs removed for $quorum"
}

# dump_artifacts — collect cluster state for debugging a failed suite
dump_artifacts() {
  mkdir -p "$ARTIFACTS_DIR"
  for c in "${CLUSTERS[@]}"; do
    local ctx; ctx="$(kctx "$c")"
    { echo "### cluster $c ###"
      kubectl --context "$ctx" get pods -A -o wide 2>&1
      kubectl --context "$ctx" get members -A 2>&1
      kubectl --context "$ctx" get etcdclusters -A 2>&1
    } > "$ARTIFACTS_DIR/$c.txt" 2>&1
  done
  log "artifacts written to $ARTIFACTS_DIR"
}

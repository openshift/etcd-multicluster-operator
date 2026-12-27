#!/usr/bin/env bash
# Build and push all component images to the local registry (ADR-0013).
# The operand is NOT built here: members run the digest-pinned composed
# payload index (#71: the official OpenShift release-payload etcd, amd64 +
# arm64 children, composed by scripts/operand-pin.sh; the pin map lives in
# lib.sh). `ladder` fills the registry with the three rungs' composed
# indexes; the respin references — the same rung digests under a second
# repository name — ARE published here (#42, ADR-0038 ND7): `all` fills
# the local registry with everything the update suite references.
#
#   images.sh all|operators|vip|oracle|s3mock|respin|ladder|warm-ladder [--platform P]
#
# --platform linux/amd64,linux/arm64 builds the FIRST-PARTY images
# (operators, VIP, oracle, s3mock) as multi-arch manifest lists and pushes the
# list whole; each push is read back per arch (index_verify: digest, every
# platform present and reporting its arch). Without it the build is the
# host-native single image, as before — the kind host is amd64, and the
# arm64 legs build under qemu: SLOW (10-30 min per Go module), one platform
# after the other.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"
source "$(dirname "$0")/../act-pairs.sh"

usage() { echo "usage: $0 all|operators|vip|oracle|s3mock|respin|ladder|warm-ladder [--platform linux/amd64,linux/arm64]" >&2; exit 2; }
[ $# -ge 1 ] || usage
VERB="$1"; shift
PLATFORMS="${IMAGE_PLATFORMS:-}" # empty = host-native single-arch (the legacy path)
while [ $# -gt 0 ]; do
  case "$1" in
    --platform) [ $# -ge 2 ] || usage; PLATFORMS="$2"; shift ;;
    --platform=*) PLATFORMS="${1#--platform=}" ;;
    *) usage ;;
  esac
  shift
done

# push_list <local-manifest-list> <repo:tag> — push a multi-arch list whole
# and read it back per arch from the registry (not the push's word).
push_list() {
  local manifest="$1" name="$2" digestfile read_host
  digestfile="$(mktemp)"
  podman manifest push --all --tls-verify=false --digestfile "$digestfile" \
    "$manifest" "docker://${REGISTRY_PUSH_HOST}/$name" >/dev/null
  read_host="$(registry_read_host)" || fail "registry $REGISTRY_NAME has no kind-network IP — run 'scripts/kind/registry.sh up' first (REGISTRY_READ_HOST overrides)"
  INDEX_VERIFY_ARCHES="$(platform_arches "$PLATFORMS")" \
    index_verify "$read_host/${name%:*}" "$(cat "$digestfile")" --tls-verify=false \
    || fail "read-back of ${name} failed: the registry does not serve the pushed index for $PLATFORMS"
  log "pushed ${REGISTRY_PULL_HOST}/${name} ($(cat "$digestfile")): read back $(platform_arches "$PLATFORMS")"
  rm -f "$digestfile"
  podman manifest rm "$manifest" >/dev/null 2>&1 || true
}

# build_multi <repo:tag> <context-dir> <containerfile> [build-arg...] —
# one `podman build --platform A,B --manifest` (platforms build one after
# the other), then push the list.
build_multi() {
  local name="$1" dir="$2" file="$3" manifest="localhost/${1}"
  shift 3
  # shellcheck disable=SC2086 # PLATFORMS is a comma-separated list
  require_binfmt ${PLATFORMS//,/ }
  podman manifest rm "$manifest" >/dev/null 2>&1 || true
  log "building ${name} for $PLATFORMS (arm64 under qemu: expect minutes to tens of minutes)"
  podman build --platform "$PLATFORMS" --manifest "$manifest" "$@" -f "$file" "$dir"
  push_list "$manifest" "$name"
}

build_operators() {
  [ -d "$ROOT/member-operator" ]  || fail "member-operator/ submodule not checked out (M2)"
  [ -d "$ROOT/control-operator" ] || fail "control-operator/ submodule not checked out (M3)"
  for repo in member-operator control-operator; do
    local image
    case "$repo" in
      member-operator)  image="etcd-multicluster-member-operator" ;;
      control-operator) image="etcd-multicluster-control-operator" ;;
    esac
    if [ -n "$PLATFORMS" ]; then
      build_multi "$image:dev" "$ROOT/$repo" "$ROOT/$repo/Dockerfile" \
        ${BASE_IMAGE:+--build-arg "BASE_IMAGE=$BASE_IMAGE"}
      continue
    fi
    (cd "$ROOT/$repo" \
      && make docker-build CONTAINER_TOOL=podman IMG="$REGISTRY_PULL_HOST/$image:dev" \
      && podman tag "$REGISTRY_PULL_HOST/$image:dev" "$REGISTRY_PUSH_HOST/$image:dev" \
      && podman push --tls-verify=false "$REGISTRY_PUSH_HOST/$image:dev" >/dev/null)
    log "pushed $REGISTRY_PULL_HOST/$image:dev"
  done
}

build_vip() {
  # The kind-harness VIP image (ADR-0022): HAProxy L4 passthrough on a
  # digest-pinned UBI9 base — built in-harness because Red Hat publishes
  # no standalone UBI HAProxy container (kind/vip/README.md).
  local image="etcd-quorum-vip"
  if [ -n "$PLATFORMS" ]; then
    build_multi "$image:dev" "$ROOT/kind/vip" "$ROOT/kind/vip/Containerfile"
    return
  fi
  podman build -t "${REGISTRY_PULL_HOST}/${image}:dev" "$ROOT/kind/vip"
  podman tag "${REGISTRY_PULL_HOST}/${image}:dev" "${REGISTRY_PUSH_HOST}/${image}:dev"
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${image}:dev" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${image}:dev"
}

build_oracle() {
  # The #17 consumer oracle (ADR-0022): writes, watch continuity and
  # readiness against the consumer apiserver. Built with the
  # devcontainer's pinned Go toolchain and packaged onto the
  # digest-pinned UBI9 base — no build stage, so the image carries no
  # toolchain. The binary is static (CGO_ENABLED=0), so every platform's
  # binary CROSS-COMPILES on the host (oracle-<arch>; the Containerfile
  # copies the one for its TARGETARCH) — no emulation runs for the oracle.
  local dir="$ROOT/harness/e2e/consumer/oracle"
  local image="etcd-quorum-oracle" arch
  local -a arches
  if [ -n "$PLATFORMS" ]; then
    read -ra arches <<<"$(platform_arches "$PLATFORMS")"
  else
    arches=("$(go env GOARCH)")
  fi
  for arch in "${arches[@]}"; do
    (cd "$dir" && GOOS=linux GOARCH="$arch" CGO_ENABLED=0 go build -o "oracle-$arch" .)
  done
  # The suites run the native binary directly (harness/e2e/lib.sh ORACLE_BIN).
  (cd "$dir" && CGO_ENABLED=0 go build -o oracle .)
  if [ -n "$PLATFORMS" ]; then
    build_multi "$image:dev" "$dir" "$dir/Containerfile"
    return
  fi
  podman build --platform "linux/${arches[0]}" -t "${REGISTRY_PULL_HOST}/${image}:dev" "$dir"
  podman tag "${REGISTRY_PULL_HOST}/${image}:dev" "${REGISTRY_PUSH_HOST}/${image}:dev"
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${image}:dev" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${image}:dev"
}

# The #6 S3 mock (ADR-0055): stdlib-only, so it cross-compiles like the
# oracle — no emulation, one static binary per platform, packaged onto
# the digest-pinned UBI9 base with no build stage. The backup suite
# (harness/e2e/backup.sh) deploys it as an unprivileged Deployment on
# mgmt and fronts it with a NodePort Service.
build_s3mock() {
  local dir="$ROOT/harness/e2e/backup/s3mock"
  local image="etcd-quorum-s3mock" arch
  local -a arches
  if [ -n "$PLATFORMS" ]; then
    read -ra arches <<<"$(platform_arches "$PLATFORMS")"
  else
    arches=("$(go env GOARCH)")
  fi
  for arch in "${arches[@]}"; do
    (cd "$dir" && GOOS=linux GOARCH="$arch" CGO_ENABLED=0 go build -o "s3mock-$arch" .)
  done
  if [ -n "$PLATFORMS" ]; then
    build_multi "$image:dev" "$dir" "$dir/Containerfile"
    return
  fi
  podman build --platform "linux/${arches[0]}" -t "${REGISTRY_PULL_HOST}/${image}:dev" "$dir"
  podman tag "${REGISTRY_PULL_HOST}/${image}:dev" "${REGISTRY_PUSH_HOST}/${image}:dev"
  podman push --tls-verify=false "${REGISTRY_PUSH_HOST}/${image}:dev" >/dev/null
  log "pushed ${REGISTRY_PULL_HOST}/${image}:dev"
}

# ladder (#71): the three rungs' COMPOSED indexes (amd64 + arm64 children,
# the release's verbatim payload digests) land in the registry's
# $OPERAND_REPO_NAME repo under the pinned digests. A rung the registry
# already serves whole (digest, both arches) is left alone; the rest are
# published by operand-pin.sh --offline (the cached component digests, the
# result asserted equal to the pinned index; the OpenShift pull secret
# authenticates the source pulls). The index lands WHOLE — the kind nodes
# are amd64, so containerd selects the amd64 child when a node pulls the
# index digest. A stale cache fails closed there: re-resolve (operand-pin.sh
# resolve), update lib.sh, then re-run.
ladder() {
  local want ver host
  host="$(registry_read_host)" || fail "registry $REGISTRY_NAME has no kind-network IP — run 'scripts/kind/registry.sh up' first (REGISTRY_READ_HOST overrides)"
  # The cached rungs: each channel's top, plus the bottom channel's
  # patch-pair "from" release (the update suites' chain starts there).
  while read -r ver want; do
    if index_verify "$host/$OPERAND_REPO_NAME" "$want" --tls-verify=false 2>/dev/null; then
      log "rung $ver $want already in the registry (both arches read back)"
      continue
    fi
    # The publish loop runs on the HOST: the pull secret lives there
    # (OCP_PULL_SECRET_FILE) and the devcontainer holds none, so an in-dev
    # run that finds a rung missing stops here by design.
    [ -r "$(pull_secret_file)" ] \
      || fail "rung $ver ($want) is not in the registry and the publish loop needs the pull secret, which lives on the HOST (OCP_PULL_SECRET_FILE, default ~/.docker/openshift.json), not in the devcontainer — publish from a host shell: 'make update-pairs' (resolved rungs) or 'scripts/kind/images.sh ladder', then re-run"
    require_pull_secret
    log "rung $ver: publishing $want"
    "$ROOT/scripts/operand-pin.sh" publish "$ver" --target kind-registry --offline >/dev/null
  done < <(ladder_rungs)
}

# Respin: delegate to the registry script (it owns the local registry
# and the skopeo copy with the digest-preservation check).
respin() { "$(dirname "$0")/registry.sh" respin; }

# warm_pull <cluster> <image-by-digest> — crictl-pull one image into the
# cluster's node (the kind node is the cluster's podman container)
warm_pull() {
  local node="$1$KIND_NODE_SUFFIX"
  podman container inspect "$node" >/dev/null 2>&1 \
    || fail "kind node $node is not running (make clusters-up first)"
  log "pulling ${2##*@} onto $node"
  podman exec "$node" crictl pull "$2" >/dev/null
}

# warm-ladder (#49): pre-pull the update ladder rungs the update suite
# lands on its planes — V1 on dp3, V2 on dp1..dp4 — so a cold registry pull
# never eats the suite's canary budget (CanaryTimedOut). The refs are the
# composed index digests; the amd64 kind node's containerd selects the
# amd64 child. Sequential: the nodes share one uplink, and a parallel burst
# is what times out. The pins are lib.sh's digests; a re-pinned rung needs
# no edit here (run `ladder` first so the index is in the registry).
warm_ladder() {
  local c f
  # The rungs the update suite lands are the RESOLVED chain's when
  # `make update-pairs` ran (state/operand-pairs.env), else the cache's.
  f="$(pairs_default_file)"
  if [ -r "$f" ]; then
    act_pairs_load "$f" "${OPERAND_PAIRS_MAX_AGE_H:-24}" \
      || fail "the act pairs at $f do not load — re-run make update-pairs"
  else
    log "no act pairs at $f — warming the committed cache's rungs (run make update-pairs for the resolved ones)"
  fi
  warm_pull dp3 "$ETCD_IMAGE_V1"
  for c in "${DATA_PLANES[@]}"; do
    warm_pull "$c" "$ETCD_IMAGE_V2"
  done
}

case "$VERB" in
  all)       build_operators; build_vip; build_oracle; build_s3mock; ladder; respin ;;
  operators) build_operators ;;
  vip)       build_vip ;;
  oracle)    build_oracle ;;
  s3mock)    build_s3mock ;;
  respin)    respin ;;
  ladder)    ladder ;;
  warm-ladder) warm_ladder ;;
  *) usage ;;
esac

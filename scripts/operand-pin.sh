#!/usr/bin/env bash
# operand-pin.sh — resolve an OpenShift release version (X.Y.Z) to the
# operand pin a quorum creator applies (#71): the composed multi-arch
# etcd index digest for spec.image and the matching spec.deliveredVersion.
# TEST TOOLING: the Cincinnati update graph is consulted here and in the
# suites only; runtime operator code never calls it (#71, D6).
#
#   operand-pin.sh resolve <X.Y.Z> [--offline]   resolve and emit the pin
#   operand-pin.sh latest <X.Y>                  the channel's top release
#   operand-pin.sh verify-cache                  re-resolve every cached entry
#   operand-pin.sh publish <X.Y.Z> --target <kind-registry|ecr> [--offline]
#                                                compose and PUBLISH the index
#   operand-pin.sh screen <X.Y.Z> [compose]      single-arch look: measured etcd, composability
#   operand-pin.sh pairs [--offline] [--publish <kind-registry|ecr>] [--out <file>]
#                                                resolve the update suites' ACT PAIRS
#
# resolve, live:
#   1. the public graph (api.openshift.com, no auth), per arch, for the
#      registry channel of X.Y: find the node whose version is X.Y.Z;
#   2. `oc adm release info <payload> --image-for=etcd` per arch (the
#      payload repo is public) -> the per-arch component digest;
#   3. pull both components (pull secret: OCP_PULL_SECRET_FILE, default
#      ~/.docker/openshift.json — a private file, never printed, never
#      copied into the tree) and compose a manifest list from THOSE
#      verbatim digests (podman manifest create/add);
#   4. compute the composed index digest LOCALLY by writing the list to
#      an OCI layout under /tmp (never a remote registry — publishing is
#      a separate, owner-gated step). The list is a Docker v2 manifest
#      list (`--format v2s2`), which keeps the children byte-identical:
#      an OCI-format push converts them and changes their digests. The
#      publish step MUST use the same format to land the same digest;
#   5. MEASURE etcd by running both arches (arm64 under qemu):
#      `etcd --version`. Labels and the graph carry the OCP version
#      only, never the etcd version (ADR-0042).
# Fails closed (exit 1) when: the version is absent from the channel;
# the measured etcd class contradicts the registry's expectation; the two
# arches disagree on the etcd version or build; or the composed index
# does not carry both components verbatim.
#
# Output: key=value lines on stdout (progress goes to stderr). The index
# digest is the same in every registry copy; spec.image names it under
# $ETCD_IMAGE_REPO (the kind registry's repo) unless OPERAND_PIN_REPO
# says where the quorum will pull it (e.g. the fleet's ECR repo):
#   operand.channel= operand.version= operand.source=(live|cache)
#   operand.payload.<arch>= operand.component.<arch>= operand.etcd.<arch>=
#   operand.etcd.sha= operand.index.digest=
#   spec.image= spec.deliveredVersion= spec.measuredEtcdVersion=
#
# publish: resolve (as above; --offline composes from the cached component
# digests instead and asserts the result equals the cached index), then
# push the composed list to the target with the SAME v2s2 format, so the
# published index digest EQUALS the digest the resolver computed — asserted
# here, along with a read-back of the pushed index (its bytes hash to the
# digest, BOTH arch children are present, retrievable and report their
# arch; index_verify in lib.sh). Targets:
#   kind-registry  the local kind registry: <push host>/$OPERAND_REPO_NAME,
#                  push host $OPERAND_KIND_PUSH_HOST (default
#                  $REGISTRY_PUSH_HOST, localhost:5001); loopback hosts
#                  only. Quorums pull it as $ETCD_IMAGE_REPO.
#   ecr            the fleet's private ECR repo $ECR_OPERAND_REPO, rendered
#                  from the AWS site binding (scripts/aws/site.env). Needs
#                  AWS credentials and the repo (registry.sh repos): it
#                  FAILS CLOSED without them, and is run only at the
#                  supervisor-owned AWS cue point (#71, Rev 4).
# The index is tagged with its digest's first 12 hex characters (a tag
# ECR's lifecycle cannot treat as untagged); pins are by digest only.
#
# --offline (or OPERAND_PIN_OFFLINE=1) emits the last-resolved cache
# entry from scripts/lib.sh instead — only for the cached release, with
# operand.source=cache so a cache run never passes for a fresh
# resolution. There is NO automatic fallback: a network failure fails.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/act-pairs.sh"

usage() {
  sed -n '2,/^source /p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
  exit 2
}

SECRET_FILE="$(pull_secret_file)"
WORK=""
LIST=""

cleanup() {
  if [ -n "$LIST" ]; then podman manifest rm "$LIST" >/dev/null 2>&1 || true; fi
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT

# need_tools [tool...] — default: everything a live resolution runs
need_tools() {
  local t tools=("$@")
  [ ${#tools[@]} -gt 0 ] || tools=(curl jq oc podman)
  for t in "${tools[@]}"; do
    command -v "$t" >/dev/null 2>&1 || fail "missing tool: $t"
  done
}

# Fail closed on an unset/unreadable pull secret (lib.sh): the path is
# named, the contents never are.
need_secret() { require_pull_secret; }

# parse_version <X.Y.Z> — sets V_XY; fails on a malformed or unregistered version.
parse_version() {
  [[ "$1" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]] \
    || fail "version '$1' is not X.Y.Z (e.g. 4.20.49)"
  V_XY="${BASH_REMATCH[1]}"
  [ -n "${OCP_CHANNEL_NAME[$V_XY]:-}" ] \
    || fail "$V_XY is not in the channel registry (scripts/lib.sh: ${OCP_CHANNELS[*]})"
}

# graph_file <channel> <arch> — fetch the public graph into $WORK
graph_file() {
  local channel="$1" arch="$2" out="$WORK/graph-$1-$2.json"
  if [ ! -s "$out" ]; then
    curl -fsS --retry 3 --retry-delay 2 -H 'Accept: application/json' \
      "$OCP_GRAPH_URL?channel=$channel&arch=$arch" -o "$out" \
      || fail "cannot read the update graph for $channel/$arch (network?) — re-run with --offline to use the committed cache explicitly"
  fi
  printf '%s\n' "$out"
}

# graph_versions <graph-file> — every node version, ascending. Numeric
# sort on the dotted part; a pre-release suffix (4.20.0-rc.1) is split
# off before the int-parse and sorts below the release it precedes.
graph_versions() {
  jq -r '[.nodes[].version] | unique
         | sort_by([ (split("-")[0] | split(".") | map(tonumber)),
                     (if contains("-") then 0 else 1 end),
                     (split("-")[1:] | join("-")) ])
         | .[]' "$1"
}

# graph_payload <graph-file> <version>
graph_payload() {
  jq -r --arg v "$2" '[.nodes[] | select(.version == $v) | .payload][0] // empty' "$1"
}

etcd_class() { # 3.5.26 -> 3.5.x
  [[ "$1" =~ ^([0-9]+\.[0-9]+)\.[0-9]+ ]] || return 1
  printf '%s.x\n' "${BASH_REMATCH[1]}"
}

# measure <image-ref> <arch> — run the pinned binary; prints "<version> <sha>"
measure() {
  local ref="$1" arch="$2" out v s
  out="$(podman run --rm --pull=never --platform "linux/$arch" \
    --entrypoint /usr/bin/etcd "$ref" --version)" \
    || fail "cannot execute etcd in $ref ($arch)"
  v="$(sed -n 's/^etcd Version: //p' <<<"$out")"
  s="$(sed -n 's/^Git SHA: //p' <<<"$out")"
  [ -n "$v" ] && [ -n "$s" ] || fail "unparseable 'etcd --version' output from $ref ($arch)"
  printf '%s %s\n' "$v" "$s"
}

# pull_component <arch> <art-repo> — authenticated pull of one arch's
# component (by its verbatim digest, R_COMP) into the local storage.
pull_component() {
  local arch="$1" art="$2" ref="$2@${R_COMP[$1]}"
  log "pulling $arch component ${R_COMP[$arch]:0:19}…"
  podman pull -q --authfile "$SECRET_FILE" --platform "linux/$arch" "$ref" >/dev/null \
    || fail "pull of $ref ($arch) failed — is the pull secret current?"
}

# compose_local <art-repo> — compose a manifest list from the SAME
# release's verbatim component digests (R_COMP) and compute the index
# digest locally (sets LIST, R_INDEX). Nothing is pushed to a registry.
compose_local() {
  local art="$1" arch
  WORK="${WORK:-$(mktemp -d /tmp/eqo-operand-pin.XXXXXX)}"
  LIST="eqo-operand-pin-$$"
  podman manifest rm "$LIST" >/dev/null 2>&1 || true
  podman manifest create "$LIST" >/dev/null
  for arch in "${OCP_ARCHES[@]}"; do
    podman manifest add "$LIST" "$art@${R_COMP[$arch]}" >/dev/null \
      || fail "cannot add the $arch component to the composed list"
  done
  local layout="$WORK/layout"
  rm -rf "$layout"
  podman manifest push --format v2s2 --all "$LIST" "oci:$layout" >/dev/null 2>&1 \
    || fail "cannot write the composed list to the local OCI layout (local only; nothing is pushed to a registry)"
  R_INDEX="$(jq -r '.manifests[0].digest' "$layout/index.json")"
  [[ "$R_INDEX" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "no index digest in the local layout"
  local idx="$layout/blobs/sha256/${R_INDEX#sha256:}"
  [ "$(sha256sum "$idx" | cut -d' ' -f1)" = "${R_INDEX#sha256:}" ] \
    || fail "index blob does not hash to its digest"
  for arch in "${OCP_ARCHES[@]}"; do
    [ "$(jq -r --arg a "$arch" '[.manifests[] | select(.platform.architecture == $a) | .digest][0] // empty' "$idx")" = "${R_COMP[$arch]}" ] \
      || fail "composed index does not carry the $arch component ${R_COMP[$arch]} verbatim"
  done
  [ "$(jq -r '.manifests | length' "$idx")" = "${#OCP_ARCHES[@]}" ] \
    || fail "composed index has unexpected children"
}

# resolve_core <X.Y.Z> — live resolution; fills R_* (see emit)
resolve_core() {
  local version="$1" arch channel gfile payload comp ref m
  parse_version "$version"
  need_tools
  need_secret
  WORK="${WORK:-$(mktemp -d /tmp/eqo-operand-pin.XXXXXX)}"
  channel="${OCP_CHANNEL_NAME[$V_XY]}"
  R_CHANNEL="$channel"
  R_VERSION="$version"
  R_SOURCE=live
  declare -gA R_PAYLOAD=() R_COMP=() R_ETCD=() R_SHA=()
  local art="${OCP_CHANNEL_ART_REPO[$V_XY]}"

  for arch in "${OCP_ARCHES[@]}"; do
    gfile="$(graph_file "$channel" "$arch")"
    payload="$(graph_payload "$gfile" "$version")"
    [ -n "$payload" ] \
      || fail "$version is not a node of $channel ($arch graph; channel top is $(graph_versions "$gfile" | tail -n 1))"
    R_PAYLOAD[$arch]="$payload"
    log "$channel/$arch: $version -> ${payload##*@}"
    comp="$(oc adm release info --registry-config "$SECRET_FILE" "$payload" --image-for=etcd)" \
      || fail "oc adm release info failed for $payload"
    [[ "$comp" == "$art"@sha256:* ]] \
      || fail "etcd component '$comp' is not in the registered art repo $art"
    R_COMP[$arch]="${comp##*@}"
  done
  [ "${R_COMP[amd64]}" != "${R_COMP[arm64]}" ] \
    || fail "amd64 and arm64 resolved to the SAME component digest — payloads are arch-specific, something is wrong"

  # Pull (authenticated) and measure each arch.
  for arch in "${OCP_ARCHES[@]}"; do
    pull_component "$arch" "$art"
    ref="$art@${R_COMP[$arch]}"
    m="$(measure "$ref" "$arch")"
    R_ETCD[$arch]="${m%% *}"
    R_SHA[$arch]="${m##* }"
    log "measured $arch: etcd ${R_ETCD[$arch]} (git ${R_SHA[$arch]})"
  done

  # Fail closed: version linkage across arches, and the registry's class.
  [ "${R_ETCD[amd64]}" = "${R_ETCD[arm64]}" ] \
    || fail "arch digests disagree on etcd version: amd64 ${R_ETCD[amd64]} vs arm64 ${R_ETCD[arm64]} ($version is not a linked release)"
  [ "${R_SHA[amd64]}" = "${R_SHA[arm64]}" ] \
    || fail "arch digests disagree on etcd build: amd64 ${R_SHA[amd64]} vs arm64 ${R_SHA[arm64]}"
  R_MEASURED="${R_ETCD[amd64]}"
  local class want="${OCP_CHANNEL_ETCD_CLASS[$V_XY]}"
  class="$(etcd_class "$R_MEASURED")" || fail "unparseable measured etcd version '$R_MEASURED'"
  [ "$class" = "$want" ] \
    || fail "measured etcd $R_MEASURED is class $class but the registry expects $want for $V_XY — update the registry only after deciding the ladder change is intended"

  compose_local "$art"
}

# cache_entry <X.Y.Z> — select the committed last-resolved entry for the
# version: a channel's resolved top (OCP_CACHE_*), else a rung of the
# committed act-pair chain (OCP_PAIRS_CACHE_FILE). Sets C_INDEX C_ETCD
# C_AMD64 C_ARM64; fails closed for any other version.
cache_entry() {
  local version="$1" role="" r have=""
  parse_version "$version"
  if [ "${OCP_CACHE_VERSION[$V_XY]}" = "$version" ]; then
    C_INDEX="${OCP_CACHE_INDEX[$V_XY]}"; C_ETCD="${OCP_CACHE_ETCD[$V_XY]}"
    C_AMD64="${OCP_CACHE_AMD64[$V_XY]}"; C_ARM64="${OCP_CACHE_ARM64[$V_XY]}"
  else
    for r in "${ACT_PAIR_ROLES[@]}"; do
      [ "$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$r.version")" = "$version" ] && role="$r"
    done
    if [ -n "$role" ]; then
      C_INDEX="$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$role.index")"
      C_ETCD="$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$role.etcd")"
      C_AMD64="$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$role.amd64")"
      C_ARM64="$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$role.arm64")"
    else
      for r in "${ACT_PAIR_ROLES[@]}"; do have+=" $(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$r.version")"; done
      fail "offline: the cache for $V_XY holds ${OCP_CACHE_VERSION[$V_XY]} (and the chain's${have}), not $version — resolve live"
    fi
  fi
  [[ "$C_INDEX" == sha256:* ]] || fail "offline: the $version cache entry is not populated"
}

# resolve_cache <X.Y.Z> — the committed last-resolved entry, labelled as cache
resolve_cache() {
  local version="$1" arch
  cache_entry "$version"
  R_CHANNEL="${OCP_CHANNEL_NAME[$V_XY]}"
  R_VERSION="$version"
  R_SOURCE=cache
  R_INDEX="$C_INDEX"
  R_MEASURED="$C_ETCD"
  declare -gA R_PAYLOAD=() R_COMP=() R_ETCD=() R_SHA=()
  for arch in "${OCP_ARCHES[@]}"; do
    case "$arch" in
      amd64) R_COMP[$arch]="$C_AMD64" ;;
      arm64) R_COMP[$arch]="$C_ARM64" ;;
    esac
    R_ETCD[$arch]="$R_MEASURED"
  done
  R_SHA[amd64]="" # not cached
  log "WARNING: OFFLINE — emitting the committed last-resolved CACHE for $version, not a fresh resolution"
}

emit() {
  local arch
  printf 'operand.channel=%s\n' "$R_CHANNEL"
  printf 'operand.version=%s\n' "$R_VERSION"
  printf 'operand.source=%s\n' "$R_SOURCE"
  for arch in "${OCP_ARCHES[@]}"; do
    [ -z "${R_PAYLOAD[$arch]:-}" ] || printf 'operand.payload.%s=%s\n' "$arch" "${R_PAYLOAD[$arch]}"
    printf 'operand.component.%s=%s\n' "$arch" "${R_COMP[$arch]}"
    printf 'operand.etcd.%s=%s\n' "$arch" "${R_ETCD[$arch]}"
  done
  [ -z "${R_SHA[amd64]:-}" ] || printf 'operand.etcd.sha=%s\n' "${R_SHA[amd64]}"
  printf 'operand.index.digest=%s\n' "$R_INDEX"
  printf 'spec.image=%s@%s\n' "${OPERAND_PIN_REPO:-$ETCD_IMAGE_REPO}" "$R_INDEX"
  printf 'spec.deliveredVersion=%s\n' "$R_VERSION"
  printf 'spec.measuredEtcdVersion=%s\n' "$R_MEASURED"
}

cmd_resolve() {
  local version="" offline="${OPERAND_PIN_OFFLINE:-}" a
  for a in "$@"; do
    case "$a" in
      --offline) offline=1 ;;
      -*) usage ;;
      *) [ -z "$version" ] || usage; version="$a" ;;
    esac
  done
  [ -n "$version" ] || usage
  if [ -n "$offline" ]; then resolve_cache "$version"; else resolve_core "$version"; fi
  emit
}

cmd_latest() {
  [ $# -eq 1 ] || usage
  [[ "$1" =~ ^[0-9]+\.[0-9]+$ ]] || fail "'$1' is not X.Y"
  [ -n "${OCP_CHANNEL_NAME[$1]:-}" ] || fail "$1 is not in the channel registry (${OCP_CHANNELS[*]})"
  need_tools
  WORK="$(mktemp -d /tmp/eqo-operand-pin.XXXXXX)"
  local gfile top
  gfile="$(graph_file "${OCP_CHANNEL_NAME[$1]}" amd64)"
  top="$(graph_versions "$gfile" | tail -n 1)" # lint-ok: pipefail
  [ -n "$top" ] || fail "${OCP_CHANNEL_NAME[$1]} has no nodes"
  printf '%s\n' "$top"
}

# verify-cache — re-resolve each cached release live (each channel's top
# and every rung of the committed act-pair chain); any drift fails.
cmd_verify_cache() {
  local xy bad=0 ver r
  local -a vers=()
  for xy in "${OCP_CHANNELS[@]}"; do vers+=("${OCP_CACHE_VERSION[$xy]}"); done
  for r in "${ACT_PAIR_ROLES[@]}"; do vers+=("$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$r.version")"); done
  local -A seen=()
  for ver in "${vers[@]}"; do
    [ -z "${seen[$ver]:-}" ] || continue
    seen[$ver]=1
    # Each release in a subshell: resolve_core fails closed with exit.
    if ( trap cleanup EXIT; resolve_core "$ver"; cache_entry "$ver"
         [ "$R_INDEX" = "$C_INDEX" ] \
           && [ "${R_COMP[amd64]}" = "$C_AMD64" ] \
           && [ "${R_COMP[arm64]}" = "$C_ARM64" ] \
           && [ "$R_MEASURED" = "$C_ETCD" ] ); then
      echo "cache $ver: matches a live resolution"
    else
      echo "cache $ver: STALE or unresolvable — re-run resolve and update scripts/lib.sh / scripts/operand-pairs.cache.env" >&2
      bad=$((bad + 1))
    fi
  done
  [ "$bad" -eq 0 ] || exit 1
}

# ---------------------------------------------------------------- publish

P_VERSION=""
P_TARGET=""
P_OFFLINE=""
T_PUSH_REPO=""   # where the index is pushed (host-side address)
T_READ_REPO=""   # where skopeo reads it back (same as the push repo unless the
                 # caller is the devcontainer, which reaches the kind registry
                 # over the kind network, lib.sh registry_api)
T_PIN_REPO=""    # the repo spec.image names (where quorums pull it)
T_FLAGS=()       # podman/skopeo flags shared by the push and the read-back

publish_parse() {
  P_OFFLINE="${OPERAND_PIN_OFFLINE:-}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --target) [ $# -ge 2 ] || usage; P_TARGET="$2"; shift ;;
      --target=*) P_TARGET="${1#--target=}" ;;
      --offline) P_OFFLINE=1 ;;
      -*) usage ;;
      *) [ -z "$P_VERSION" ] || usage; P_VERSION="$1" ;;
    esac
    shift
  done
  [ -n "$P_VERSION" ] && [ -n "$P_TARGET" ] || usage
  case "$P_TARGET" in
    kind-registry|ecr) ;;
    *) fail "unknown --target '$P_TARGET' (kind-registry|ecr)" ;;
  esac
}

# target_kind — the local kind registry. Loopback hosts only: this verb
# never publishes to a remote registry from the kind target.
target_kind() {
  local host="${OPERAND_KIND_PUSH_HOST:-$REGISTRY_PUSH_HOST}"
  case "$host" in
    localhost:[0-9]*|127.0.0.1:[0-9]*|\[::1\]:[0-9]*) ;;
    *) fail "the kind-registry target is local only: '$host' is not a loopback host:port (OPERAND_KIND_PUSH_HOST)" ;;
  esac
  local read="$host"
  if ! curl -fsS --max-time 5 "http://$host/v2/" >/dev/null 2>&1; then
    # The devcontainer's loopback is not the host's: podman pushes through
    # the host socket, but skopeo/curl read the registry over the kind net.
    read="$(registry_read_host 2>/dev/null || true)"
    { [ -n "$read" ] && curl -fsS --max-time 5 "http://$read/v2/" >/dev/null 2>&1; } \
      || fail "no registry answers at $host — run scripts/kind/registry.sh up, or point OPERAND_KIND_PUSH_HOST at a local registry"
  fi
  T_PUSH_REPO="$host/$OPERAND_REPO_NAME"
  T_READ_REPO="$read/$OPERAND_REPO_NAME"
  T_PIN_REPO="$ETCD_IMAGE_REPO"
  T_FLAGS=(--tls-verify=false)
}

# target_ecr — the fleet's private ECR repo, rendered from the AWS site
# binding (aws/lib.sh was sourced by the dispatcher). Fails closed without
# the binding, credentials or the repository: the live publish is run by
# the supervisor at the AWS cue point (#71, Rev 4).
target_ecr() {
  declare -F require_identity >/dev/null \
    || fail "the ecr target needs the AWS site binding (scripts/aws/site.env): it is owner-gated and runs at the AWS cue point"
  need_tools aws podman skopeo jq
  require_identity
  local reg
  reg="$(ecr_registry)"
  awsx ecr describe-repositories --repository-names "$ECR_OPERAND_REPO" >/dev/null 2>&1 \
    || fail "ECR repository $ECR_OPERAND_REPO does not exist in $reg — run scripts/aws/registry.sh repos first"
  WORK="${WORK:-$(mktemp -d /tmp/eqo-operand-pin.XXXXXX)}"
  # Seed the authfile from the pull secret, then add the ECR login on
  # top: podman treats an explicit --authfile as the WHOLE auth source,
  # so publish_push's child-manifest reads from quay.io (the composed
  # lists reference their verbatim quay digests) need the pull secret's
  # registry auth IN this file — an ECR-only authfile fails those reads
  # with "unauthorized" (found live: the mirror path compose pulled
  # both components fine and the ECR push still failed).
  need_secret
  cp "$SECRET_FILE" "$WORK/ecr-auth.json"
  awsx ecr get-login-password \
    | podman login --username AWS --password-stdin --authfile "$WORK/ecr-auth.json" "$reg" >/dev/null
  T_PUSH_REPO="$reg/$ECR_OPERAND_REPO"
  T_READ_REPO="$T_PUSH_REPO"
  T_PIN_REPO="$T_PUSH_REPO"
  T_FLAGS=(--authfile "$WORK/ecr-auth.json")
}

# publish_push — push the composed list in the SAME format the resolver
# hashed, then prove the registry holds exactly that index.
publish_push() {
  local arch pushed tag="${R_INDEX:7:12}"
  rm -f "$WORK/pushed.digest"
  log "pushing the composed index to $T_PUSH_REPO:$tag"
  podman manifest push --format v2s2 --all "${T_FLAGS[@]}" \
    --digestfile "$WORK/pushed.digest" "$LIST" "docker://$T_PUSH_REPO:$tag" >/dev/null 2>"$WORK/push.err" \
    || fail "push to $T_PUSH_REPO failed: $(tail -n 3 "$WORK/push.err" | tr '\n' ' ')"
  pushed="$(cat "$WORK/pushed.digest")"
  [ "$pushed" = "$R_INDEX" ] \
    || fail "the published index digest $pushed does not equal the resolver's $R_INDEX (a format drift rewrote the list)"
  # Read-back: the registry's own copy, by digest — not the push's word.
  index_verify "$T_READ_REPO" "$R_INDEX" "${T_FLAGS[@]}" \
    || fail "read-back of $T_READ_REPO@$R_INDEX failed — the registry does not serve the composed index whole"
  for arch in "${OCP_ARCHES[@]}"; do
    [ "${INDEX_CHILD[$arch]}" = "${R_COMP[$arch]}" ] \
      || fail "read-back: the $arch child is ${INDEX_CHILD[$arch]}, the resolver composed ${R_COMP[$arch]}"
  done
  log "read-back OK: $T_READ_REPO@$R_INDEX serves ${OCP_ARCHES[*]} (digest equals the resolver's)"
}

cmd_publish() {
  case "$P_TARGET" in
    kind-registry) need_tools curl jq podman skopeo; target_kind ;;
    ecr)           target_ecr ;;
  esac
  OPERAND_PIN_REPO="${OPERAND_PIN_REPO:-$T_PIN_REPO}"
  if [ -n "$P_OFFLINE" ]; then
    # Cache run: compose from the cached component digests and require the
    # result to equal the cached index (a stale cache fails closed). The
    # etcd line is the cache's, not measured — the output says source=cache.
    need_tools jq podman skopeo
    need_secret
    local want arch art
    resolve_cache "$P_VERSION"
    want="$R_INDEX"
    art="${OCP_CHANNEL_ART_REPO[$V_XY]}"
    for arch in "${OCP_ARCHES[@]}"; do pull_component "$arch" "$art"; done
    compose_local "$art"
    [ "$R_INDEX" = "$want" ] \
      || fail "offline: composing the cached components gives $R_INDEX, not the cached index $want — the cache is stale; resolve live and update scripts/lib.sh"
  else
    resolve_core "$P_VERSION"
  fi
  publish_push
  emit
  printf 'publish.target=%s\n' "$P_TARGET"
  printf 'publish.ref=%s@%s\n' "$T_READ_REPO" "$R_INDEX"
  printf 'publish.verified=digest-equal,archs=%s\n' "$(IFS=,; echo "${OCP_ARCHES[*]}")"
}

# ------------------------------------------------------------------ pairs
#
# `pairs` resolves the update suites' act chain (see act-pairs.sh):
#   v0 --replace--> pf --patch--> v1 --delivered--> v2
# v0/v1/v2 are the registry channels in ladder order (OCP_CHANNELS), each
# at its graph top unless the top has no compatible partner; pf is an
# older release of v1's channel. Endpoints are chosen from the public
# graph (nodes + edges = compatible endpoints) and every candidate is
# fully resolved — payload, both component digests, composed index, etcd
# MEASURED on both arches — because the mechanic of a pair is keyed by the
# measured etcd delta (ADR-0042), which the graph does not carry:
#   replace    v0 -> pf: v1's graph links them (a direct edge, or a path —
#              the 4.20 -> 4.22 route runs through 4.21: link=path) and the
#              measured etcd crosses a minor;
#   patch      pf -> v1: an in-channel direct edge whose measured etcd
#              differs at the PATCH level (newest composable candidate
#              first, found by bisecting the channel's etcd boundary);
#   delivered  v1 -> v2 with IDENTICAL measured etcd. stable-5.0's graph
#              holds no 4.x node, so no edge can link the majors: the step
#              is link=channel-step (the registry's own ladder order),
#              accepted only when the measured etcd is the same.
# No candidate satisfying an act => the run FAILS CLOSED naming the act;
# nothing falls back silently. --offline uses the committed cache (its
# edges are NOT re-verified) and labels the file pairs.source=cache.
# --publish makes each rung's composed index served by the target
# (skipped when already served, both arches read back) — host-side: the
# components need the pull secret.

PAIR_TRIES="${OPERAND_PAIR_TRIES:-8}"   # candidates fully resolved per act before failing closed
declare -gA EP_STATE=()                 # version -> ok|fail (each release resolved once per run)
declare -gA ORIGIN_LINK=()              # offline: the cached chain's original link kinds
CACHE_ORIGIN=""                         # offline: when the cached chain was resolved live
PUBLISH_TARGET=""

# jq: how two nodes of a graph relate -> absent | none | edge | path
# shellcheck disable=SC2016 # a jq program, not shell
JQ_LINK='
def reach($start): . as $g
  | ($g.edges | group_by(.[0]) | map({key: (.[0][0] | tostring), value: map(.[1])}) | from_entries) as $adj
  | {seen: [$start], frontier: [$start]}
  | until(.frontier | length == 0;
      ([.frontier[] | $adj[tostring] // [] | .[]] | unique) as $nx
      | ($nx - .seen) as $new
      | {seen: (.seen + $new), frontier: $new});
[.nodes[].version] as $v
| ([range(0; $v | length)] | map(select($v[.] == $from)) | .[0]) as $s
| ([range(0; $v | length)] | map(select($v[.] == $to)) | .[0]) as $t
| if $s == null or $t == null then "absent"
  elif ([.edges[] | select(.[0] == $s and .[1] == $t)] | length) > 0 then "edge"
  elif (reach($s).seen | index($t)) != null then "path"
  else "none" end'
graph_link() { jq -r --arg from "$2" --arg to "$3" "$JQ_LINK" "$1"; }

# graph_into <graph-file> <to> — release versions with a DIRECT edge into
# <to>, ascending. Same X.Y as <to> only (an in-channel z-edge).
graph_into() {
  jq -r --arg to "$2" '
    [.nodes[].version] as $v
    | ([range(0; $v | length)] | map(select($v[.] == $to)) | .[0]) as $t
    | if $t == null then empty else
        [.edges[] | select(.[1] == $t) | $v[.[0]]
         | select(contains("-") | not)
         | select((split(".")[0:2] | join(".")) == ($to | split(".")[0:2] | join(".")))]
        | unique
        | sort_by(split(".") | map(tonumber))
        | .[] end' "$1"
}

# graph_releases <graph-file> <X.Y> — release (non-prerelease) versions of
# one channel, DESCENDING.
graph_releases() {
  jq -r --arg xy "$2" '
    [.nodes[].version | select(contains("-") | not)
     | select((split(".")[0:2] | join(".")) == $xy)]
    | unique | sort_by(split(".") | map(tonumber)) | reverse | .[]' "$1"
}

# ep_resolve <version> — resolve one release (live, or the cache under
# --offline), publish it if asked, record it in $WORK/ep-<version>.env.
# Runs in a subshell so a fail-closed `fail` is a rejected candidate, not
# the end of the run; returns 1 (reason already logged) on rejection.
ep_resolve() {
  local v="$1" f
  f="$WORK/ep-$v.env"
  [ -z "${EP_STATE[$v]:-}" ] || { [ "${EP_STATE[$v]}" = ok ]; return; }
  # errexit is OFF around the subshell (an `if (...)` context would also
  # silence it INSIDE the subshell); the subshell turns it back on itself.
  local rc=0
  set +e
  ( set -e; ep_resolve_in "$v" "$f" )
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then EP_STATE[$v]=ok; else EP_STATE[$v]=fail; return 1; fi
}
ep_resolve_in() {
  local v="$1" f="$2" arch
  if [ -n "${PAIRS_OFFLINE:-}" ]; then
    resolve_cache "$v"
    if [ -n "$PUBLISH_TARGET" ] && ! index_verify "$T_READ_REPO" "$R_INDEX" "${T_FLAGS[@]}" 2>/dev/null; then
      # Not served yet: compose from the cached components (the same
      # check cmd_publish's offline path makes) and publish.
      need_tools jq podman skopeo
      need_secret
      local want="$R_INDEX" art="${OCP_CHANNEL_ART_REPO[$V_XY]}"
      for arch in "${OCP_ARCHES[@]}"; do pull_component "$arch" "$art"; done
      compose_local "$art"
      [ "$R_INDEX" = "$want" ] \
        || fail "offline: composing the cached components gives $R_INDEX, not the cached index $want — the cache is stale"
      publish_push
    fi
  else
    resolve_core "$v"
    if [ -n "$PUBLISH_TARGET" ]; then
      if index_verify "$T_READ_REPO" "$R_INDEX" "${T_FLAGS[@]}" 2>/dev/null; then
        log "$v: $R_INDEX already served by the $PUBLISH_TARGET target (both arches read back)"
      else
        publish_push
      fi
    fi
  fi
  {
    printf 'channel=%s\n' "$R_CHANNEL"
    printf 'index=%s\n' "$R_INDEX"
    printf 'etcd=%s\n' "$R_MEASURED"
    printf 'amd64=%s\n' "${R_COMP[amd64]}"
    printf 'arm64=%s\n' "${R_COMP[arm64]}"
  } > "$f"
  podman manifest rm "$LIST" >/dev/null 2>&1 || true
}
ep_get() { sed -n "/^$2=/{s///;p;q}" "$WORK/ep-$1.env"; }

# pair_skip <text> — log a rejected candidate
pair_skip() { log "  skip: $*"; }
FAIL_ACT=""   # the act whose search came up empty last (names the fail-closed message)

# pick_delivered <v1> — v1 -> v2 (the third channel's releases, top first)
# with IDENTICAL measured etcd. Sets V2, L_DELIVERED.
pick_delivered() {
  local v1="$1" c1="${OCP_CHANNELS[1]}" c2="${OCP_CHANNELS[2]}" g2 v2 n=0 link delta
  g2="$(graph_file "${OCP_CHANNEL_NAME[$c2]}" amd64)"
  for v2 in $(graph_releases "$g2" "$c2"); do
    n=$((n + 1)); [ "$n" -le "$PAIR_TRIES" ] || break
    link="$(graph_link "$g2" "$v1" "$v2")"
    case "$link" in
      edge|path) ;;
      absent) link="channel-step" ;;  # $c1 is not in $c2's graph: only the registry's ladder order links them
      *) pair_skip "delivered: $v1 -> $v2 is '$link' in ${OCP_CHANNEL_NAME[$c2]}"; continue ;;
    esac
    ep_resolve "$v2" || { pair_skip "delivered: $v2 unresolvable"; continue; }
    delta="$(etcd_delta "$(ep_get "$v1" etcd)" "$(ep_get "$v2" etcd)")"
    if [ "$delta" = same ]; then V2="$v2"; L_DELIVERED="$link"; return 0; fi
    pair_skip "delivered: $v1 (etcd $(ep_get "$v1" etcd)) -> $v2 (etcd $(ep_get "$v2" etcd)) is a '$delta' move, not delivered-only"
  done
  FAIL_ACT="delivered"
  return 1
}

# pick_replace_into <pf> — v0 -> pf: a release of the FIRST channel the
# second channel's graph links to <pf> (a direct edge, or a path — the
# 4.20 -> 4.22 route runs through 4.21), whose measured etcd crosses a
# minor to <pf>'s. Candidates descend from the channel top. Sets V0, L_REPLACE.
pick_replace_into() {
  local pf="$1" c0="${OCP_CHANNELS[0]}" c1="${OCP_CHANNELS[1]}" g0 g1 v0 n=0 link delta
  g0="$(graph_file "${OCP_CHANNEL_NAME[$c0]}" amd64)"
  g1="$(graph_file "${OCP_CHANNEL_NAME[$c1]}" amd64)"
  for v0 in $(graph_releases "$g0" "$c0"); do
    n=$((n + 1)); [ "$n" -le "$PAIR_TRIES" ] || break
    link="$(graph_link "$g1" "$v0" "$pf")"
    case "$link" in
      edge|path) ;;
      *) pair_skip "replace: $v0 -> $pf is '$link' in ${OCP_CHANNEL_NAME[$c1]}"; continue ;;
    esac
    ep_resolve "$v0" || { pair_skip "replace: $v0 unresolvable"; continue; }
    delta="$(etcd_delta "$(ep_get "$v0" etcd)" "$(ep_get "$pf" etcd)")"
    case "$delta" in
      minor|major) V0="$v0"; L_REPLACE="$link"; return 0 ;;
      *) pair_skip "replace: $v0 (etcd $(ep_get "$v0" etcd)) -> $pf (etcd $(ep_get "$pf" etcd)) is a '$delta' move, not a minor crossing" ;;
    esac
  done
  FAIL_ACT="replace"
  return 1
}

# screen_release <version> [compose] — a CHEAP single-arch look at one
# release: its amd64 component is pulled and measured (prints "<etcd> <sha>");
# with "compose" the component is also recomposed to prove its digest
# survives a local v2s2 push byte-identically (older ART builds recompress
# to different bytes and cannot be composed from local storage — such a
# release is not a usable endpoint). Subshell: a failure is a rejected
# candidate. Used only to narrow the patch pair's search; the endpoint
# that wins is then fully resolved (both arches) by ep_resolve.
screen_release() {
  local v="$1" mode="${2:-}" rc=0
  set +e
  (
    set -e
    local gfile payload comp art
    parse_version "$v"
    art="${OCP_CHANNEL_ART_REPO[$V_XY]}"
    declare -gA R_COMP=()
    gfile="$(graph_file "${OCP_CHANNEL_NAME[$V_XY]}" amd64)" || fail "no graph"
    payload="$(graph_payload "$gfile" "$v")"
    [ -n "$payload" ] || fail "$v is not a node of ${OCP_CHANNEL_NAME[$V_XY]}"
    comp="$(oc adm release info --registry-config "$SECRET_FILE" "$payload" --image-for=etcd)" \
      || fail "oc adm release info failed for $payload"
    [[ "$comp" == "$art"@sha256:* ]] || fail "etcd component '$comp' is not in the registered art repo $art"
    R_COMP[amd64]="${comp##*@}"
    pull_component amd64 "$art"
    measure "$art@${R_COMP[amd64]}" amd64
    if [ "$mode" = compose ]; then
      OCP_ARCHES=(amd64)
      compose_local "$art"
      podman manifest rm "$LIST" >/dev/null 2>&1 || true
    fi
  )
  rc=$?
  set -e
  return "$rc"
}

# pick_patch_replace <v1> — the pf rung: an in-channel DIRECT edge into
# <v1> (the second channel's top) from a release whose measured etcd
# differs at the patch level (the PATCH act pf -> v1), that ALSO has a
# compatible predecessor in the first channel (the REPLACE act v0 -> pf,
# pick_replace_into). The patch pair lives in the second channel because
# the first channel's older builds do not recompose byte-identically from
# local storage (screen_release) — a data fact, not a design rule: the
# search is by candidate, and fails closed when the channel offers none.
# etcd only moves forward along a channel, so the candidates (ascending)
# split at one boundary: those measuring below <v1>'s etcd, then those
# equal to it. Bisect that boundary with single-arch measurements, then
# walk DOWN from it (the newest differing releases first — the likeliest
# to recompose) until one composes, fully resolves (both arches), measures
# a patch delta and has a replace partner. PAIR_TRIES bounds the compose
# attempts. Sets PF, L_PATCH, V0, L_REPLACE.
pick_patch_replace() {
  local v1="$1" c1="${OCP_CHANNELS[1]}" g1 cands=() top_etcd m e lo hi mid i=-1 tries=0 delta
  g1="$(graph_file "${OCP_CHANNEL_NAME[$c1]}" amd64)"
  mapfile -t cands < <(graph_into "$g1" "$v1")
  [ "${#cands[@]}" -gt 0 ] || { FAIL_ACT="patch"; return 1; }
  top_etcd="$(ep_get "$v1" etcd)"
  lo=0; hi=$(( ${#cands[@]} - 1 ))
  while [ "$lo" -le "$hi" ]; do
    mid=$(( (lo + hi) / 2 ))
    if m="$(screen_release "${cands[$mid]}")"; then
      e="${m%% *}"
      delta="$(etcd_delta "$e" "$top_etcd")"
      log "  screen ${cands[$mid]}: etcd $e ($delta vs $v1's $top_etcd)"
      if [ "$delta" = patch ]; then i=$mid; lo=$((mid + 1)); else hi=$((mid - 1)); fi
    else
      # An unmeasurable candidate says nothing about the etcd line: look
      # for the boundary among the NEWER ones.
      pair_skip "patch: ${cands[$mid]} cannot be screened (see above)"
      lo=$((mid + 1))
    fi
  done
  if [ "$i" -lt 0 ]; then
    pair_skip "patch: no in-channel candidate measures below $v1's etcd $top_etcd"
    FAIL_ACT="patch"; return 1
  fi
  FAIL_ACT="patch"
  for (( ; i >= 0 && tries < PAIR_TRIES; i-- )); do
    tries=$((tries + 1))
    if ! screen_release "${cands[$i]}" compose >/dev/null; then
      pair_skip "patch: ${cands[$i]} does not recompose byte-identically (or is unmeasurable) — not a usable endpoint"
      continue
    fi
    ep_resolve "${cands[$i]}" || { pair_skip "patch: ${cands[$i]} unresolvable (see above)"; continue; }
    delta="$(etcd_delta "$(ep_get "${cands[$i]}" etcd)" "$top_etcd")"
    if [ "$delta" != patch ]; then
      pair_skip "patch: ${cands[$i]} (etcd $(ep_get "${cands[$i]}" etcd)) -> $v1 (etcd $top_etcd) is a '$delta' move, not a patch-level one"
      continue
    fi
    if pick_replace_into "${cands[$i]}"; then PF="${cands[$i]}"; L_PATCH=edge; return 0; fi
    pair_skip "patch: ${cands[$i]} has no replace predecessor in ${OCP_CHANNELS[0]} (see above)"
    FAIL_ACT="patch"
  done
  return 1
}

pairs_emit() { # <source>
  local role ver
  printf 'pairs.source=%s\n' "$1"
  printf 'pairs.resolved=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'pairs.channels=%s\n' "$(IFS=,; echo "${OCP_CHANNELS[*]}")"
  if [ "$1" = cache ]; then printf 'pairs.cache.resolved=%s\n' "$CACHE_ORIGIN"; fi
  for role in "${ACT_PAIR_ROLES[@]}"; do
    case "$role" in pf) ver="$PF" ;; v0) ver="$V0" ;; v1) ver="$V1" ;; v2) ver="$V2" ;; esac
    printf 'rung.%s.channel=%s\n' "$role" "$(ep_get "$ver" channel)"
    printf 'rung.%s.version=%s\n' "$role" "$ver"
    printf 'rung.%s.index=%s\n' "$role" "$(ep_get "$ver" index)"
    printf 'rung.%s.etcd=%s\n' "$role" "$(ep_get "$ver" etcd)"
    printf 'rung.%s.amd64=%s\n' "$role" "$(ep_get "$ver" amd64)"
    printf 'rung.%s.arm64=%s\n' "$role" "$(ep_get "$ver" arm64)"
  done
  local class spec from to
  for class in patch replace delivered; do
    spec="$(act_pair_expect "$class")"; from="${spec%% *}"; spec="${spec#* }"; to="${spec%% *}"
    printf 'pair.%s.from=%s\n' "$class" "$from"
    printf 'pair.%s.to=%s\n' "$class" "$to"
    case "$class" in
      patch) printf 'pair.patch.link=%s\n' "$L_PATCH" ;;
      replace) printf 'pair.replace.link=%s\n' "$L_REPLACE" ;;
      delivered) printf 'pair.delivered.link=%s\n' "$L_DELIVERED" ;;
    esac
    if [ "$1" = cache ]; then printf 'pair.%s.link.origin=%s\n' "$class" "${ORIGIN_LINK[$class]}"; fi
    local fv tv
    fv="$(rung_version "$from")"; tv="$(rung_version "$to")"
    printf 'pair.%s.delta=%s\n' "$class" "$(etcd_delta "$(ep_get "$fv" etcd)" "$(ep_get "$tv" etcd)")"
    printf 'pair.%s.mechanic=%s\n' "$class" "$(etcd_mechanic "$(ep_get "$fv" etcd)" "$(ep_get "$tv" etcd)")"
  done
}
rung_version() { case "$1" in pf) echo "$PF" ;; v0) echo "$V0" ;; v1) echo "$V1" ;; v2) echo "$V2" ;; esac; }

# pairs_cache — the committed last-resolved chain (OCP_PAIRS_CACHE_FILE)
# as the pairs: its rungs are loaded as endpoints, every link is labelled
# `cache` (the graph is not consulted, edges not re-verified; the original
# link kind is kept in pair.<class>.link.origin).
pairs_cache() {
  local r v ver c
  pairs_check "$OCP_PAIRS_CACHE_FILE" || fail "offline: the committed act-pair chain $OCP_PAIRS_CACHE_FILE is not valid — resolve live"
  for r in "${ACT_PAIR_ROLES[@]}"; do
    ver="$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$r.version")"
    case "$r" in v0) V0="$ver" ;; pf) PF="$ver" ;; v1) V1="$ver" ;; v2) V2="$ver" ;; esac
  done
  for v in "$V0" "$PF" "$V1" "$V2"; do
    ep_resolve "$v" || fail "offline: cache entry $v is not usable"
  done
  CACHE_ORIGIN="$(pairs_get "$OCP_PAIRS_CACHE_FILE" pairs.resolved)"
  L_PATCH=cache; L_REPLACE=cache; L_DELIVERED=cache
  for c in patch replace delivered; do
    ORIGIN_LINK[$c]="$(pairs_get "$OCP_PAIRS_CACHE_FILE" "pair.$c.link")"
  done
}

# pairs_live — the chain v0 -replace-> pf -patch-> v1 -delivered-> v2.
# v1 (the second channel's top, else the next release down) anchors the
# search; each act's search either finds its pair or names the act.
pairs_live() {
  local v1 n=0
  need_tools
  need_secret
  [ "${#OCP_CHANNELS[@]}" -ge 3 ] || fail "the pairs chain needs three registry channels (replace+patch+delivered), the registry has ${#OCP_CHANNELS[@]}"
  local c1="${OCP_CHANNELS[1]}" g1
  g1="$(graph_file "${OCP_CHANNEL_NAME[$c1]}" amd64)"
  for v1 in $(graph_releases "$g1" "$c1"); do
    n=$((n + 1)); [ "$n" -le "$PAIR_TRIES" ] || break
    ep_resolve "$v1" || { pair_skip "v1 candidate $v1 unresolvable"; continue; }
    pick_delivered "$v1" || { pair_skip "$v1 has no delivered-only partner"; continue; }
    pick_patch_replace "$v1" || { pair_skip "$v1 has no patch pair with a replace predecessor"; continue; }
    V1="$v1"
    PAIRS_SOURCE=live
    return 0
  done
  case "$FAIL_ACT" in
    delivered) fail "no DELIVERED-ONLY pair: no release of ${OCP_CHANNELS[2]} measures the SAME etcd as the top ${OCP_CHANNELS[1]} releases (${OCP_CHANNEL_NAME[${OCP_CHANNELS[2]}]}, tried $PAIR_TRIES candidates each) — the channel offers no compatible pair for the delivered-only act" ;;
    replace) fail "no REPLACE pair: no release of ${OCP_CHANNELS[0]} is linked by the ${OCP_CHANNEL_NAME[${OCP_CHANNELS[1]}]} graph (edge or path) to a patch-pair release of ${OCP_CHANNELS[1]} with a measured etcd minor crossing (tried $PAIR_TRIES candidates per side) — the channel offers no compatible pair for the replace act" ;;
    *) fail "no PATCH pair: no in-channel edge into a top ${OCP_CHANNELS[1]} release from a release whose measured etcd differs at the patch level and that composes byte-identically with a replace predecessor (tried $PAIR_TRIES candidates; uncomposable ones are skipped with their reason) — the channel offers no compatible pair for the patch act" ;;
  esac
}

cmd_pairs() {
  local offline="${OPERAND_PIN_OFFLINE:-}" out="" a
  while [ $# -gt 0 ]; do
    case "$1" in
      --offline) offline=1 ;;
      --publish) [ $# -ge 2 ] || usage; PUBLISH_TARGET="$2"; shift ;;
      --publish=*) PUBLISH_TARGET="${1#--publish=}" ;;
      --out) [ $# -ge 2 ] || usage; out="$2"; shift ;;
      --out=*) out="${1#--out=}" ;;
      *) usage ;;
    esac
    shift
  done
  case "$PUBLISH_TARGET" in
    ""|kind-registry|ecr) ;;
    *) fail "unknown --publish target '$PUBLISH_TARGET' (kind-registry|ecr)" ;;
  esac
  PAIRS_OFFLINE="$offline"
  need_tools jq
  WORK="$(mktemp -d /tmp/eqo-operand-pin.XXXXXX)"
  LIST="eqo-operand-pin-$$"
  P_TARGET="$PUBLISH_TARGET"
  case "$PUBLISH_TARGET" in
    kind-registry) need_tools curl jq podman skopeo; target_kind ;;
    ecr)           target_ecr ;;
  esac
  if [ -n "$offline" ]; then pairs_cache; PAIRS_SOURCE=cache; else pairs_live; fi
  local tmp="$WORK/pairs.env"
  pairs_emit "$PAIRS_SOURCE" > "$tmp"
  pairs_check "$tmp" || fail "the resolved chain does not validate (above) — nothing written"
  if [ -n "$out" ]; then
    mkdir -p "$(dirname "$out")"
    cp "$tmp" "$out.new" && mv "$out.new" "$out"
    log "act pairs ($PAIRS_SOURCE) written to $out"
  fi
  cat "$tmp"
  if [ "$PAIRS_SOURCE" = cache ]; then
    log "WARNING: these pairs are the committed CACHE (pairs.source=cache), not a fresh graph resolution; edges were not re-verified"
  fi
}

# aws_binding_path — the fleet binding that renders the ecr target's repo;
# fails closed when absent. aws/lib.sh itself is sourced at top level (its
# params.env declares arrays; inside a function they would be local) and
# fails closed when the binding is incomplete.
aws_binding_path() {
  local site="${MCO_SITE_ENV:-$(dirname "${BASH_SOURCE[0]}")/aws/site.env}"
  [ -f "$site" ] \
    || fail "the ecr target renders its repo from the AWS site binding ($site is absent) — publishing to the fleet ECR is owner-gated and runs at the AWS cue point (#71); use the kind-registry target locally"
  printf '%s\n' "$site"
}

case "${1:-}" in
  resolve)      shift; cmd_resolve "$@" ;;
  latest)       shift; cmd_latest "$@" ;;
  verify-cache) shift; cmd_verify_cache ;;
  publish)
    shift; publish_parse "$@"
    if [ "$P_TARGET" = ecr ]; then
      aws_binding_path >/dev/null
      # shellcheck source-path=SCRIPTDIR source=aws/lib.sh
      source "$(dirname "${BASH_SOURCE[0]}")/aws/lib.sh"
    fi
    cmd_publish ;;
  screen)
    # screen <X.Y.Z> [compose] — the cheap single-arch look pick_patch uses
    # (etcd measured, composability proven); a diagnostic, run by hand.
    shift; [ $# -ge 1 ] && [ $# -le 2 ] || usage
    parse_version "$1"; need_tools; need_secret
    WORK="$(mktemp -d /tmp/eqo-operand-pin.XXXXXX)"; LIST="eqo-operand-pin-$$"
    screen_release "$@" ;;
  pairs)
    shift
    # The ecr target needs the AWS binding sourced at top level.
    case " $* " in
      *" --publish ecr "*|*" --publish=ecr "*)
        aws_binding_path >/dev/null
        # shellcheck source-path=SCRIPTDIR source=aws/lib.sh
        source "$(dirname "${BASH_SOURCE[0]}")/aws/lib.sh" ;;
    esac
    cmd_pairs "$@" ;;
  *)            usage ;;
esac

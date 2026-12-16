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
# --offline (or OPERAND_PIN_OFFLINE=1) emits the last-resolved cache
# entry from scripts/lib.sh instead — only for the cached release, with
# operand.source=cache so a cache run never passes for a fresh
# resolution. There is NO automatic fallback: a network failure fails.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  sed -n '2,/^source /p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
  exit 2
}

SECRET_FILE="${OCP_PULL_SECRET_FILE:-$HOME/.docker/openshift.json}"
WORK=""
LIST=""

cleanup() {
  if [ -n "$LIST" ]; then podman manifest rm "$LIST" >/dev/null 2>&1 || true; fi
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT

need_tools() {
  local t
  for t in curl jq oc podman; do
    command -v "$t" >/dev/null 2>&1 || fail "missing tool: $t"
  done
}

# Fail closed on an unset/unreadable pull secret. The path is named, the
# contents never are.
need_secret() {
  [ -r "$SECRET_FILE" ] \
    || fail "pull secret not readable at $SECRET_FILE — save your OpenShift pull secret (console.redhat.com -> Pull Secret) to that private path, or point OCP_PULL_SECRET_FILE at it. Never commit it."
}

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
    ref="$art@${R_COMP[$arch]}"
    log "pulling $arch component ${R_COMP[$arch]:0:19}…"
    podman pull -q --authfile "$SECRET_FILE" --platform "linux/$arch" "$ref" >/dev/null \
      || fail "pull of $ref ($arch) failed — is the pull secret current?"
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

  # Compose from the same release's verbatim digests; index digest locally.
  LIST="eqo-operand-pin-$$"
  podman manifest rm "$LIST" >/dev/null 2>&1 || true
  podman manifest create "$LIST" >/dev/null
  for arch in "${OCP_ARCHES[@]}"; do
    podman manifest add "$LIST" "$art@${R_COMP[$arch]}" >/dev/null \
      || fail "cannot add the $arch component to the composed list"
  done
  local layout="$WORK/layout"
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

# resolve_cache <X.Y.Z> — the committed last-resolved entry, labelled as cache
resolve_cache() {
  local version="$1" arch
  parse_version "$version"
  [ "${OCP_CACHE_VERSION[$V_XY]}" = "$version" ] \
    || fail "offline: the cache for $V_XY holds ${OCP_CACHE_VERSION[$V_XY]}, not $version — resolve live"
  [[ "${OCP_CACHE_INDEX[$V_XY]}" == sha256:* ]] || fail "offline: the $V_XY cache entry is not populated"
  R_CHANNEL="${OCP_CHANNEL_NAME[$V_XY]}"
  R_VERSION="$version"
  R_SOURCE=cache
  R_INDEX="${OCP_CACHE_INDEX[$V_XY]}"
  R_MEASURED="${OCP_CACHE_ETCD[$V_XY]}"
  declare -gA R_PAYLOAD=() R_COMP=() R_ETCD=() R_SHA=()
  for arch in "${OCP_ARCHES[@]}"; do
    case "$arch" in
      amd64) R_COMP[$arch]="${OCP_CACHE_AMD64[$V_XY]}" ;;
      arm64) R_COMP[$arch]="${OCP_CACHE_ARM64[$V_XY]}" ;;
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

# verify-cache — re-resolve each cached release live; any drift fails.
cmd_verify_cache() {
  local xy bad=0
  for xy in "${OCP_CHANNELS[@]}"; do
    # Each channel in a subshell: resolve_core fails closed with exit.
    if ( trap cleanup EXIT; resolve_core "${OCP_CACHE_VERSION[$xy]}"
         [ "$R_INDEX" = "${OCP_CACHE_INDEX[$xy]}" ] \
           && [ "${R_COMP[amd64]}" = "${OCP_CACHE_AMD64[$xy]}" ] \
           && [ "${R_COMP[arm64]}" = "${OCP_CACHE_ARM64[$xy]}" ] \
           && [ "$R_MEASURED" = "${OCP_CACHE_ETCD[$xy]}" ] ); then
      echo "cache $xy (${OCP_CACHE_VERSION[$xy]}): matches a live resolution"
    else
      echo "cache $xy (${OCP_CACHE_VERSION[$xy]}): STALE or unresolvable — re-run resolve and update scripts/lib.sh" >&2
      bad=$((bad + 1))
    fi
  done
  [ "$bad" -eq 0 ] || exit 1
}

case "${1:-}" in
  resolve)      shift; cmd_resolve "$@" ;;
  latest)       shift; cmd_latest "$@" ;;
  verify-cache) shift; cmd_verify_cache ;;
  *)            usage ;;
esac

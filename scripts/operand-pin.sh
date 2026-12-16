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

case "${1:-}" in
  resolve)      shift; cmd_resolve "$@" ;;
  latest)       shift; cmd_latest "$@" ;;
  verify-cache) shift; cmd_verify_cache ;;
  publish)
    shift; publish_parse "$@"
    if [ "$P_TARGET" = ecr ]; then
      # The fleet binding is sourced at top level (params.env declares
      # arrays; inside a function they would be local). aws/lib.sh fails
      # closed itself when the binding is absent or incomplete.
      _site="${MCO_SITE_ENV:-$(dirname "${BASH_SOURCE[0]}")/aws/site.env}"
      [ -f "$_site" ] \
        || fail "the ecr target renders its repo from the AWS site binding ($_site is absent) — publishing to the fleet ECR is owner-gated and runs at the AWS cue point (#71); use --target kind-registry locally"
      # shellcheck source-path=SCRIPTDIR source=aws/lib.sh
      source "$(dirname "${BASH_SOURCE[0]}")/aws/lib.sh"
    fi
    cmd_publish ;;
  *)            usage ;;
esac

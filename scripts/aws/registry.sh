#!/usr/bin/env bash
# ECR images for the AWS fleet (#7). Run on the HOST.
#
#   scripts/aws/registry.sh repos      create the ECR repositories (idempotent)
#   scripts/aws/registry.sh login      podman login to the account's ECR
#   scripts/aws/registry.sh build [--platform P] [control-operator|member-operator|vip ...]
#                                      multi-arch build + push (default: all
#                                      components, IMAGE_PLATFORMS)
#   scripts/aws/registry.sh mirror     publish the composed operand index of
#                                      each ladder rung into ECR (#71)
#   scripts/aws/registry.sh respin     copy the mirrored rungs into the
#                                      respin repository (same digests)
#   scripts/aws/registry.sh digests    print the pushed digests (and write
#                                      the binding's images.env)
#   scripts/aws/registry.sh down       delete the binding's repositories
#                                      (#45, Task 0.6; fleet.sh down)
#   scripts/aws/registry.sh all        repos, login, build, mirror,
#                                      respin, digests
#
# Creates and pushes; the only delete is `down`, which removes the
# binding's own repositories (see below). EVERY verb needs AWS credentials
# for the binding's profile: without them the script stops at its first
# line of work with "no valid AWS credentials" (`all` included) — the
# ECR publish is run by the supervisor at the AWS cue point (#71).
#
# The operators and the VIP are built for IMAGE_PLATFORMS (or --platform;
# an EKS control member is arm64, a ROSA control cluster amd64-only, the
# data planes amd64 or Graviton) as a manifest list pushed with `podman
# manifest push --all`; each push is READ BACK per arch (index_verify:
# digest, both children present and reporting their arch).
#
# The operand is the COMPOSED index (#71): children are the official
# payload digests for one OCP release (amd64 + arm64), composed and
# published by `scripts/operand-pin.sh publish <X.Y.Z> --target ecr`.
# `mirror` runs that verb --offline (the cached component digests, the
# index asserted equal to the cache; the OpenShift pull secret,
# OCP_PULL_SECRET_FILE, authenticates the source pulls) for every rung not
# already served by ECR, so the index lands under the SAME digest the
# ladder pins. The respin copy (the same digest under a second repository
# name, #42 ADR-0038 ND7) is `skopeo copy --all --preserve-digests`
# ECR -> ECR, read back whole again: a respin is a new reference, never
# new content.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../lib.sh"
source "$(dirname "$0")/../act-pairs.sh"
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 repos|login|build [--platform P] [component...]|mirror|respin|digests|down|all" >&2; exit 2; }
[ $# -ge 1 ] || usage
CMD="$1"; shift

repo_name() { echo "$ECR_PREFIX-$1"; }

# source_dir <component> — build context for a component
source_dir() {
  case "$1" in
    control-operator) echo "$ROOT/control-operator" ;;
    member-operator)  echo "$ROOT/member-operator" ;;
    vip)              echo "$ROOT/kind/vip" ;;
    *) fail "unknown component $1 (${ECR_COMPONENTS[*]})" ;;
  esac
}

repos() {
  local r
  for r in "${ECR_COMPONENTS[@]/#/$ECR_PREFIX-}" "$ECR_OPERAND_REPO" "$ECR_RESPIN_REPO"; do
    if awsx ecr describe-repositories --repository-names "$r" >/dev/null 2>&1; then
      log "repository $r exists"
    else
      awsx ecr create-repository --repository-name "$r" \
        --tags "Key=eqo:fleet,Value=$FLEET" >/dev/null
      log "repository $r created"
    fi
  done
}

login() {
  awsx ecr get-login-password \
    | podman login --username AWS --password-stdin "$(ecr_registry)" >/dev/null
  log "logged in to $(ecr_registry)"
}

build_one() { # build_one <component> <platforms>
  local c="$1" platforms="$2" dir repo ref manifest digestfile tmp
  dir="$(source_dir "$c")"
  repo="$(repo_name "$c")"
  ref="$(ecr_registry)/$repo:$IMAGE_TAG"
  manifest="localhost/$repo:$IMAGE_TAG"
  tmp="$(mktemp -d)"
  digestfile="$tmp/digest"
  # shellcheck disable=SC2064 # intentional: tmp is local and gone at RETURN
  trap "rm -rf '$tmp'" RETURN # expanded now: tmp is local

  local dockerfile="$dir/Dockerfile"
  if [ "$c" = vip ]; then
    dockerfile="$dir/Containerfile"
  fi

  # A stale local manifest list would be appended to, not replaced.
  podman manifest rm "$manifest" >/dev/null 2>&1 || true
  log "building $c for $platforms (arm64 legs run under qemu, one platform after the other: expect 10-30 min per Go module)"
  podman build --platform "$platforms" --manifest "$manifest" \
    ${BASE_IMAGE:+--build-arg "BASE_IMAGE=$BASE_IMAGE"} \
    -f "$dockerfile" "$dir"
  podman manifest push --all --digestfile "$digestfile" "$manifest" "docker://$ref"
  log "pushed $ref ($(cat "$digestfile"))"
  # Digest read-back per arch: what ECR serves is the index, whole, with
  # every requested platform present and reporting its arch.
  INDEX_VERIFY_ARCHES="$(platform_arches "$platforms")" \
    index_verify "${ref%:*}" "$(cat "$digestfile")" --creds "AWS:$(awsx ecr get-login-password)" \
    || fail "read-back of $ref failed: ECR does not serve the pushed index for $platforms"
  log "read-back OK: $c serves $(platform_arches "$platforms")"
}

build() {
  local platforms="$IMAGE_PLATFORMS" comps=() c
  while [ $# -gt 0 ]; do
    case "$1" in
      --platform) [ $# -ge 2 ] || usage; platforms="$2"; shift ;;
      --platform=*) platforms="${1#--platform=}" ;;
      -*) usage ;;
      *) comps+=("$1") ;;
    esac
    shift
  done
  [ ${#comps[@]} -gt 0 ] || comps=("${ECR_COMPONENTS[@]}")
  # Red Hat Hardened Images FIPS builder (#14, ADR-0033) — the same default
  # the operator Dockerfiles carry. Unqualified base names must not stop an
  # unattended build on a prompt.
  export BASE_IMAGE="${BASE_IMAGE:-registry.access.redhat.com/hi/go:1.26-fips-builder}"
  # shellcheck disable=SC2086 # platforms is a comma-separated list
  require_binfmt ${platforms//,/ }
  for c in "${comps[@]}"; do build_one "$c" "$platforms"; done
}

# mirror — put each ladder rung's COMPOSED index into the fleet's ECR repo
# (#71). A rung ECR already serves whole (digest, both arches: index_verify)
# is left alone; any other is composed from the rung's cached component
# digests and published by operand-pin.sh (same v2s2 format, so the digest
# ECR holds IS the pinned one — the verb asserts it and reads it back). The
# composition source pulls need the OpenShift pull secret, checked before
# the first one. Idempotent: a second run publishes nothing.
mirror() {
  local reg creds want ver todo=0
  reg="$(ecr_registry)"
  creds="AWS:$(awsx ecr get-login-password)"
  # V0 (the bottom channel) is the ladder's bottom rung (#42, ADR-0038): the
  # etcd-dimension rule needs the real minor crossing on AWS too. The cached
  # rungs are each channel's top plus the patch-pair "from" release (the
  # update suite's chain walks it, #71); releases a LIVE resolution picks
  # beyond the cache are published by `operand-pin.sh pairs --publish ecr`.
  while read -r ver want; do
    if index_verify "$reg/$ECR_OPERAND_REPO" "$want" --creds "$creds" 2>/dev/null; then
      log "operand $ver $want already mirrored (both arches read back)"
      continue
    fi
    if [ "$todo" = 0 ]; then require_pull_secret; todo=1; fi
    log "operand $ver: composing and publishing $want"
    "$ROOT/scripts/operand-pin.sh" publish "$ver" --target ecr --offline >/dev/null
    log "mirrored operand $ver $want"
  done < <(ladder_rungs)
}

# Respin publishing (#42, ADR-0038 ND7): copy the mirrored rungs into
# the respin repository — the same digest under a second ECR name, so a
# live patch-level move can change the image reference without changing
# the delivered version. The digest MUST be preserved: a respin is a new
# reference, never new content. Copies ECR -> ECR (never quay), so the
# data planes keep pulling over the NAT instance. Run after mirror.
respin() {
  local reg creds v tag
  reg="$(ecr_registry)"
  creds="AWS:$(awsx ecr get-login-password)"
  # The respin set: the resolved chain's V0/V1 (state/operand-pairs.env)
  # and the cache's (act-pairs.sh respin_digests).
  for v in $(respin_digests); do
    if index_verify "$reg/$ECR_RESPIN_REPO" "$v" --creds "$creds" 2>/dev/null; then
      log "respin $v already published (both arches read back)"
      continue
    fi
    # Tag with the digest's first 12 hex characters so the image has a
    # tag ECR's lifecycle cannot treat as untagged (same convention as
    # mirror); the suites reference the respin by digest.
    tag="${v:7:12}"
    skopeo copy --all --preserve-digests --src-creds "$creds" --dest-creds "$creds" \
      "docker://$reg/$ECR_OPERAND_REPO@$v" "docker://$reg/$ECR_RESPIN_REPO:$tag"
    index_verify "$reg/$ECR_RESPIN_REPO" "$v" --creds "$creds" \
      || fail "respin of $v is not the whole composed index (digest or an arch child changed in transit)"
    log "respinned $v into $ECR_RESPIN_REPO (digest preserved)"
  done
}

# image_digest <repo> <tag> — manifest digest ECR holds for the tag
image_digest() {
  awsx ecr describe-images --repository-name "$1" --image-ids "imageTag=$2" \
    --query 'imageDetails[0].imageDigest' --output text
}

digests() {
  local reg c d out
  reg="$(ecr_registry)"
  out="$(mktemp)"
  {
    echo "# Written by scripts/aws/registry.sh digests — do not edit."
    echo "ECR_REGISTRY=$reg"
    for c in "${ECR_COMPONENTS[@]}"; do
      d="$(image_digest "$(repo_name "$c")" "$IMAGE_TAG")"
      [[ "$d" =~ ^sha256:[0-9a-f]+$ ]] \
        || { rm -f "$out"; fail "missing or invalid digest for $(repo_name "$c"):$IMAGE_TAG ('${d:-empty}')"; }
      printf 'IMAGE_%s=%s/%s@%s\n' "$(echo "$c" | tr 'a-z-' 'A-Z_')" \
        "$reg" "$(repo_name "$c")" "$d"
    done
    printf 'ECR_ETCD_IMAGE_V0=%s/%s@%s\n' "$reg" "$ECR_OPERAND_REPO" "$ETCD_IMAGE_V0_DIGEST"
    printf 'ECR_ETCD_IMAGE_V1=%s/%s@%s\n' "$reg" "$ECR_OPERAND_REPO" "$ETCD_IMAGE_V1_DIGEST"
    printf 'ECR_ETCD_IMAGE_V2=%s/%s@%s\n' "$reg" "$ECR_OPERAND_REPO" "$ETCD_IMAGE_V2_DIGEST"
    printf 'ECR_ETCD_RESPIN_REPO=%s/%s\n' "$reg" "$ECR_RESPIN_REPO"
  } > "$out"
  mv "$out" "$AWS_IMAGES_ENV"
  cat "$AWS_IMAGES_ENV"
}

# down — delete the binding's ECR repositories (#45, Task 0.6; fleet.sh
# down's verb). Only repositories named $ECR_PREFIX-* AND tagged
# eqo:fleet for THIS fleet (or carrying no fleet tag — repos the harness
# created before it tagged): a prefix-matching repository tagged for a
# DIFFERENT fleet belongs to that fleet and is left alone with a log
# line. The account is shared; names are the scope, tags are the proof.
down() {
  local account r tagged
  account="$(awsx sts get-caller-identity --query Account --output text)"
  while read -r r; do
    [ -n "$r" ] || continue
    # shellcheck disable=SC2016 # JMESPath literal with backticks
    tagged="$(awsx ecr list-tags-for-resource \
      --resource-arn "arn:aws:ecr:$AWS_REGION:$account:repository/$r" \
      --query 'Tags[?Key==`eqo:fleet`].Value' --output text 2>/dev/null || true)"
    if [ -n "$tagged" ] && [ "$tagged" != None ] && [ "$tagged" != "$FLEET" ]; then
      log "repository $r is tagged for fleet '$tagged' — leaving it alone"
      continue
    fi
    awsx ecr delete-repository --repository-name "$r" --force >/dev/null
    log "repository $r deleted"
  done < <(awsx ecr describe-repositories --query 'repositories[].repositoryName' \
             --output text | tr '\t' '\n' | grep "^$ECR_PREFIX-" || true)
}

# Every verb below touches ECR. Stop at this boundary, before any build,
# when the binding has no AWS credentials (the live phase is the
# supervisor's AWS cue point, #71): nothing has been built or pushed yet.
awsx sts get-caller-identity >/dev/null 2>&1 \
  || fail "registry.sh $CMD needs AWS credentials for profile $AWS_PROFILE (aws login?) — the ECR build/publish/mirror runs at the AWS cue point; nothing was built or pushed"
require_identity
case "$CMD" in
  repos)   repos ;;
  login)   login ;;
  build)   login; build "$@" ;;
  mirror)  mirror ;;
  respin)  respin ;;
  digests) digests ;;
  down)    down ;;
  all)     repos; login; build; mirror; respin; digests ;;
  *) usage ;;
esac

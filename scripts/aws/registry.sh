#!/usr/bin/env bash
# ECR images for the AWS fleet (#7). Run on the HOST.
#
#   scripts/aws/registry.sh repos      create the ECR repositories (idempotent)
#   scripts/aws/registry.sh login      podman login to the account's ECR
#   scripts/aws/registry.sh build [control-operator|member-operator|vip ...]
#                                      multi-arch build + push (default: all)
#   scripts/aws/registry.sh mirror     copy the origin-etcd ladder into ECR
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
# binding's own repositories (see below). The operators and the VIP are
# built for IMAGE_PLATFORMS (an EKS control member is arm64, a ROSA
# control cluster amd64-only, the data planes amd64) as a manifest
# list and pushed with `podman
# manifest push --all`. The operand keeps the digests pinned in
# scripts/lib.sh: `skopeo copy --all --preserve-digests` makes the ECR
# copy addressable by the very same digest — and the respin copy (the
# same digest under a second repository name, #42 ADR-0038 ND7) keeps it
# again, because a respin is a new reference, never new content.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 repos|login|build [component...]|mirror|respin|digests|down|all" >&2; exit 2; }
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

# The operator images are cgo builds now (#14, ADR-0033): the Red Hat FIPS
# builder carries no aarch64 cross toolchain, so the arm64 leg can no longer
# be cross-compiled from an amd64 builder (the old
# `--platform=${BUILDPLATFORM}` sed). Each platform builds under emulation,
# which needs qemu binfmt registered on the build host.
require_binfmt() { # require_binfmt <platform...>
  local p
  for p in "$@"; do
    case "$p" in
      linux/amd64) : ;;
      linux/arm64)
        if [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] ||
           ! grep -q '^enabled' /proc/sys/fs/binfmt_misc/qemu-aarch64; then
          fail "arm64 operator builds run under emulation (cgo, #14) but qemu-aarch64 binfmt is not registered — install qemu-user-static and restart systemd-binfmt"
        fi
        ;;
      *) fail "no emulation check for platform $p" ;;
    esac
  done
}

build_one() { # build_one <component>
  local c="$1" dir repo ref manifest digestfile tmp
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
  log "building $c for $IMAGE_PLATFORMS"
  podman build --platform "$IMAGE_PLATFORMS" --manifest "$manifest" \
    ${BASE_IMAGE:+--build-arg "BASE_IMAGE=$BASE_IMAGE"} \
    -f "$dockerfile" "$dir"
  podman manifest push --all --digestfile "$digestfile" "$manifest" "docker://$ref"
  log "pushed $ref ($(cat "$digestfile"))"
}

build() {
  local comps=("$@") c
  [ ${#comps[@]} -gt 0 ] || comps=("${ECR_COMPONENTS[@]}")
  # Red Hat Hardened Images FIPS builder (#14, ADR-0033) — the same default
  # the operator Dockerfiles carry. Unqualified base names must not stop an
  # unattended build on a prompt.
  export BASE_IMAGE="${BASE_IMAGE:-registry.access.redhat.com/hi/go:1.26-fips-builder}"
  # shellcheck disable=SC2086 # IMAGE_PLATFORMS is a comma-separated list
  require_binfmt ${IMAGE_PLATFORMS//,/ }
  for c in "${comps[@]}"; do build_one "$c"; done
}

# shellcheck disable=SC2317 # the body is unreachable by design until Chunk 2
mirror() {
  local reg creds v digest
  # The ladder's operand is now a composed index (#71): there is no
  # public source repo to copy from any more (Rev 4). The compose-publish
  # step that fills the fleet's ECR repo lands with #71 Chunk 2. The
  # body below stays as the shape that step replaces.
  fail "operand mirror needs the compose-publish step (#71 Chunk 2): the ladder is composed indexes, not copyable origin-etcd tags"
  reg="$(ecr_registry)"
  creds="AWS:$(awsx ecr get-login-password)"
  # V0 (4.20 / etcd 3.5.26) joined the ladder as its bottom rung (#42,
  # ADR-0038): the etcd-dimension rule needs the real 3.5 -> 3.6
  # crossing on AWS too.
  for v in "$ETCD_IMAGE_V0_DIGEST" "$ETCD_IMAGE_V1_DIGEST" "$ETCD_IMAGE_V2_DIGEST"; do
    if skopeo inspect --raw --creds "$creds" \
         "docker://$reg/$ECR_OPERAND_REPO@$v" >/dev/null 2>&1; then
      log "operand $v already mirrored"
      continue
    fi
    # Copy by digest, tag with the digest's first 12 hex characters so the
    # image has a tag ECR's lifecycle cannot treat as untagged.
    skopeo copy --all --preserve-digests --dest-creds "$creds" \
      "docker://$ETCD_IMAGE_REPO@$v" "docker://$reg/$ECR_OPERAND_REPO:${v:7:12}"
    digest="$(skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_OPERAND_REPO:${v:7:12}" \
      | sha256sum | cut -d' ' -f1)" # lint-ok: pipefail
    [ "sha256:$digest" = "$v" ] \
      || fail "operand digest changed in transit: want $v, ECR has sha256:$digest"
    log "mirrored operand $v"
  done
}

# Respin publishing (#42, ADR-0038 ND7): copy the mirrored rungs into
# the respin repository — the same digest under a second ECR name, so a
# live patch-level move can change the image reference without changing
# the delivered version. The digest MUST be preserved: a respin is a new
# reference, never new content. Copies ECR -> ECR (never quay), so the
# data planes keep pulling over the NAT instance. Run after mirror.
respin() {
  local reg creds v digest tag
  reg="$(ecr_registry)"
  creds="AWS:$(awsx ecr get-login-password)"
  for v in "$ETCD_IMAGE_V0_DIGEST" "$ETCD_IMAGE_V1_DIGEST"; do
    if skopeo inspect --raw --creds "$creds" \
         "docker://$reg/$ECR_RESPIN_REPO@$v" >/dev/null 2>&1; then
      log "respin $v already published"
      continue
    fi
    # Tag with the digest's first 12 hex characters so the image has a
    # tag ECR's lifecycle cannot treat as untagged (same convention as
    # mirror); the suites reference the respin by digest.
    tag="${v:7:12}"
    skopeo copy --all --preserve-digests --src-creds "$creds" --dest-creds "$creds" \
      "docker://$reg/$ECR_OPERAND_REPO@$v" "docker://$reg/$ECR_RESPIN_REPO:$tag"
    digest="$(skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_RESPIN_REPO@$v" \
      | sha256sum | cut -d' ' -f1)" # lint-ok: pipefail
    [ "sha256:$digest" = "$v" ] \
      || fail "respin digest changed in transit: want $v, ECR has sha256:$digest"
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

require_identity
case "$CMD" in
  repos)   repos ;;
  login)   login ;;
  build)   login; build "$@" ;;
  mirror)  mirror ;;
  respin)  respin ;;
  digests) digests ;;
  down)    down ;;
  # shellcheck disable=SC2317 # mirror fails closed until #71 Chunk 2
  all)     repos; login; build; mirror; respin; digests ;;
  *) usage ;;
esac

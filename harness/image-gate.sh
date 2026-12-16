#!/usr/bin/env bash
# Image gate (#16, #71): nothing the system runs may reference gcr.io,
# docker.io or upstream etcd-development images, and the operand has ONE
# source — the official OCP release-payload etcd, composed into a
# digest-pinned multi-arch index in a registry the project runs (the
# harness registry, the fleet ECR; the repo name is OPERAND_REPO_NAME in
# scripts/lib.sh). The ALLOWED operand surface is therefore:
#   - the composed index repo, named only through lib.sh's variables;
#   - the composition sources scripts/operand-pin.sh reads, which are
#     Red Hat's own: quay.io/openshift-release-dev/ocp-release (payloads)
#     and ocp-v4.0-art-dev / ocp-v5.0-art-dev (components) — the registry
#     in lib.sh names them, and nothing here bans them.
# The retired OKD tag source (quay.io/openshift/origin-etcd, mutable —
# it drifted three times) is BANNED for the same surface. The operators,
# VIP and oracle build on Red Hat bases, and the cleaner is gone — this
# gate keeps it that way. Scans the first-party surface of the
# superproject (harness/, scripts/, aws/, kind/, kustomize/) and both
# operator submodules: shell scripts, manifests, Makefiles, Go code and
# Containerfiles. Not scanned: docs/ (ADRs are immutable history and name
# the images they retired), vendored and generated code, rendered state
# and build output.
#
# Secret hygiene (#71, D4a): the whole worktree — tracked files AND the
# gitignored state/artifact dirs — is also checked for pull-secret-shaped
# files (docker `auths` JSON carrying a cloud.openshift.com or
# registry.redhat.io entry). The OpenShift pull secret is a private
# prerequisite file (OCP_PULL_SECRET_FILE, outside the tree); one that
# lands in the repo or under state/ fails the gate.
#
# Every exception below is documented in this file with the work item
# that owns it; anything else fails the gate. Runs in the chain before
# the e2e suites (the image-gate make target / the e2e chain).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BANNED='gcr\.io|docker\.io|etcd-development'
# The retired operand source (#71): the OKD origin-etcd tags.
RETIRED='quay\.io/openshift/origin-etcd'

# exception_for <repo-relative-path> <matched text> — exit 0 when the
# hit is one of the documented, owned exceptions.
exception_for() {
  case "$1" in
    scripts/kind/registry.sh)
      # The harness's own local registry container — test
      # infrastructure every component image is pushed TO, never an
      # image the delivered system runs. #16 tracks replacing it with
      # a Red Hat-sourced registry image.
      [[ "$2" == *docker.io/library/registry* ]]
      ;;
    control-operator/config/samples/etcd-multicluster_v1alpha1_etcdcluster.yaml|member-operator/config/samples/etcd-multicluster_v1alpha1_member.yaml)
      # The submodule samples still carry the stale origin-etcd digest
      # (b525b63b…). Submodules are not edited from the superproject
      # chunk; the re-pin to the resolved channel top is the #71
      # submodule follow-up, which removes this exception.
      [[ "$2" == *origin-etcd@sha256:b525b63b* ]]
      ;;
    *)
      return 1
      ;;
  esac
}

# The scanned file set: first-party sources only.
FILES=()
while IFS= read -r f; do
  FILES+=("$f")
done < <(find "$ROOT/harness" "$ROOT/scripts" "$ROOT/aws" "$ROOT/kind" \
            "$ROOT/kustomize" "$ROOT/Makefile" \
            \( -name '*.sh' -o -name '*.yaml' -o -name '*.tpl' \
               -o -name 'Makefile' -o -name 'Containerfile' \) \
            -type f ! -path '*/state/*' ! -name image-gate.sh \
         && find "$ROOT/control-operator" "$ROOT/member-operator" \
            \( -name '*.go' -o -name '*.yaml' -o -name 'Makefile' \
               -o -name 'Dockerfile' -o -name '*.yml' \) \
            -type f ! -path '*/vendor/*' ! -path '*/bin/*' \
            ! -path '*/zz_generated*' ! -path '*/config/crd/bases/*' \
            ! -name '*_test.go' 2>/dev/null || true)

hits=0
exceptions=0
# scan <pattern> <label> — grep the scanned set; report every hit that is
# not a documented exception
scan() {
  local pattern="$1" label="$2" hit file rest text rel
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    file="${hit%%:*}"
    rest="${hit#*:}"
    text="${rest#*:}"
    rel="${file#"$ROOT"/}"
    if exception_for "$rel" "$text"; then
      exceptions=$((exceptions + 1))
      continue
    fi
    printf '%s: %s: %s\n' "$rel" "$label" "$text"
    hits=$((hits + 1))
  done < <(grep -InE "$pattern" "${FILES[@]}" 2>/dev/null || true)
}
scan "$BANNED" "banned image reference"
scan "$RETIRED" "retired operand source (OKD origin-etcd tags; use the composed payload index, scripts/operand-pin.sh)"

# D4a: no pull-secret-shaped file anywhere in the worktree (tracked or
# state/artifact output). Size-capped: a docker auths file is a few KB.
secret_hits=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  grep -q '"auths"' "$f" 2>/dev/null || continue
  printf '%s: pull-secret-shaped file (docker auths JSON with a Red Hat registry entry) in the repo/state tree — keep the pull secret at OCP_PULL_SECRET_FILE, outside the checkout\n' "${f#"$ROOT"/}"
  secret_hits=$((secret_hits + 1))
done < <(find "$ROOT" \( -name .git -o -name vendor -o -name node_modules \) -prune \
           -o -type f -size -1024k -print0 \
         | xargs -0 -r grep -lIE '"(cloud\.openshift\.com|registry\.redhat\.io)"[[:space:]]*:' 2>/dev/null || true)

if [ "$secret_hits" -gt 0 ]; then
  printf 'image-gate: %d pull-secret-shaped file(s) in the repo/state tree (never commit or copy the OpenShift pull secret)\n' "$secret_hits" >&2
  exit 1
fi
if [ "$hits" -gt 0 ]; then
  printf 'image-gate: %d banned image reference(s) (gcr.io, docker.io, upstream etcd or the retired origin-etcd source)\n' "$hits" >&2
  exit 1
fi
echo "image-gate: no gcr.io/docker.io/upstream etcd or origin-etcd references, no pull-secret files (${#FILES[@]} files scanned, $exceptions documented exception(s))"

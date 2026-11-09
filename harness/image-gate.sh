#!/usr/bin/env bash
# Image gate (#16): nothing the system runs may reference gcr.io,
# docker.io or upstream etcd-development images. Members run the
# digest-pinned OKD origin-etcd image (quay.io), the operators, VIP and
# oracle build on Red Hat bases, and the cleaner is gone — this gate
# keeps it that way. Scans the first-party surface of the superproject
# harness and both operator submodules: scripts, manifests, Makefiles,
# Go code and Containerfiles. Not scanned: docs/ (ADRs are immutable
# history and name the images they retired), vendored and generated
# code, rendered state and build output.
#
# Every exception below is documented in this file with the work item
# that owns it; anything else fails the gate. Runs in the chain before
# the e2e suites (make image-gate / make e2e).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BANNED='gcr\.io|docker\.io|etcd-development'

# exception_for <repo-relative-path> <matched text> — exit 0 when the
# hit is one of the documented, owned exceptions.
exception_for() {
  case "$1" in
    control-operator/Dockerfile|member-operator/Dockerfile)
      # Operator runtime base gcr.io/distroless/static and the builder
      # base documentation (docker.io/library/golang): the FIPS
      # runtime/base swap is owned by #14, not #16.
      [[ "$2" == *gcr.io/distroless* || "$2" == *docker.io/library/golang* ]]
      ;;
    harness/aws/registry.sh)
      # Fleet image builds pin the same builder default the operator
      # Makefiles do (docker.io/library/golang): the FIPS base swap is
      # #14's scope, exactly as for control-operator/member-operator.
      [[ "$2" == *docker.io/library/golang* ]]
      ;;
    control-operator/Makefile|member-operator/Makefile)
      # BASE_IMAGE override documentation (docker.io/library/golang):
      # the builder base is #14's scope alongside the runtime base.
      [[ "$2" == *docker.io/library/golang* ]]
      ;;
    harness/registry.sh)
      # The harness's own local registry container — test
      # infrastructure every component image is pushed TO, never an
      # image the delivered system runs. #16 tracks replacing it with
      # a Red Hat-sourced registry image.
      [[ "$2" == *docker.io/library/registry* ]]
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
done < <(find "$ROOT/harness" "$ROOT/Makefile" \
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
  printf '%s: banned image reference: %s\n' "$rel" "$text"
  hits=$((hits + 1))
done < <(grep -InE "$BANNED" "${FILES[@]}" 2>/dev/null || true)

if [ "$hits" -gt 0 ]; then
  printf 'image-gate: %d banned image reference(s) (gcr.io, docker.io or upstream etcd)\n' "$hits" >&2
  exit 1
fi
echo "image-gate: no gcr.io/docker.io/upstream etcd references (${#FILES[@]} files scanned, $exceptions documented exception(s))"

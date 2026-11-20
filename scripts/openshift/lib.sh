#!/usr/bin/env bash
# Shared helpers for the ROSA PoC (#9 ad-hoc). Sources the kind lib (log,
# fail, wait_for, the operand ladder) and the AWS fleet lib (awsx,
# stack_output, iam_role_arn — which loads the AWS site binding and the
# fleet shape), then this PoC's own site binding and the ROSA-side
# wrappers. Run on the HOST: it needs oc (authenticated to the ROSA
# cluster), kubectl with the fleet kubeconfig, the AWS CLI and skopeo.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/../aws/lib.sh"
# The ROSA site binding (#45, D2): this PoC's params were entirely site
# identifiers, so they live in a gitignored site.env; the example
# documents the shape and MCO_OPENSHIFT_SITE_ENV redirects.
ROSA_SITE_ENV="${MCO_OPENSHIFT_SITE_ENV:-$(dirname "${BASH_SOURCE[0]}")/site.env}"
if [ ! -f "$ROSA_SITE_ENV" ]; then
  printf '[%s] FAIL: no ROSA site binding: cp scripts/openshift/site.env.example scripts/openshift/site.env and fill it in\n' \
    "$(basename "$0")" >&2
  exit 1
fi
# shellcheck disable=SC1090,SC1091 # the binding is site-local and gitignored
source "$ROSA_SITE_ENV"

# Account ID for ARN composition (deploy.sh resolves the same value; the
# libs leave it to callers).
ACCOUNT_ID="${ACCOUNT_ID:-$(aws --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  sts get-caller-identity --query Account --output text 2>/dev/null || true)}"
[ -n "$ACCOUNT_ID" ] || fail "cannot resolve the AWS account ID"

# rc <args...> — oc against the ROSA cluster (explicit context).
# scripts/lib.sh exports KUBECONFIG to the KIND fleet's state file, which
# hides the ROSA context from oc; this harness talks to the fleet through
# kc() (--kubeconfig, explicit) and to ROSA through oc, so the user's own
# kubeconfig is the right one for oc.
export KUBECONFIG="${HOME}/.kube/config"
rc() { oc --context "$ROSA_CONTEXT" "$@"; }

# kc <member> <args...> — kubectl against one fleet cluster. The kubeconfig
# is the binding's (state keyed by fleet.region, #45 Task 0.2).
kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }
KCFG="$AWS_STATE_DIR/kubeconfig"
[ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG"

# rosa_images — source the resolved ROSA-side image refs.
rosa_images() {
  [ -f "$ROSA_IMAGES_ENV" ] || fail "no $ROSA_IMAGES_ENV — run rosa.sh images first"
  # shellcheck source=/dev/null
  source "$ROSA_IMAGES_ENV"
}

# rosa_registry — the internal registry's in-cluster service DNS name.
rosa_registry() { echo "image-registry.openshift-image-registry.svc.cluster.local:5000"; }

# rosa_role_arn — the PoC control role's ARN.
rosa_role_arn() { printf 'arn:aws:iam::%s:role/%s' "$ACCOUNT_ID" "$ROSA_CONTROL_ROLE"; }

# iam_role_arn / dp_admin_name — the same helpers scripts/aws/{lbc,sts}.sh
# define (not sourced here: those are verb scripts, not libraries).
iam_role_arn()  { printf 'arn:aws:iam::%s:role/%s' "$ACCOUNT_ID" "$1"; }
dp_admin_name() { echo "$DP_ADMIN_ROLE"; }

# oidc_provider_arn_rosa — the ROSA cluster's IAM OIDC provider (created by
# ROSA itself; already registered with clientIDs sts.amazonaws.com).
oidc_provider_arn_rosa() {
  printf 'arn:aws:iam::%s:oidc-provider/%s' "$ACCOUNT_ID" "$(oidc_issuer_host_rosa)"
}
oidc_issuer_host_rosa() { echo "oidc.op1.openshiftapps.com/2b8liop09i0i1o80l7kspcb100ankcai"; }

# overlay_rosa <name> <operator-dir> <image> [patch...] — render a kustomize
# overlay for an operator's default config with its manager image swapped to
# the ROSA internal-registry copy, plus optional JSON6902 Deployment patches
# (mirrors scripts/aws/deploy.sh's overlay()).
overlay_rosa() {
  local name="$1" base="$2" image="$3"; shift 3
  local dir="$ROSA_STATE/kustomize/$name"
  mkdir -p "$dir"
  cat > "$dir/kustomization.yaml" <<YAML
resources:
  - $(realpath --relative-to="$dir" "$ROOT/$base/config/default")
images:
  - name: controller
    newName: ${image%:*}
    newTag: ${image##*:}
YAML
  if [ $# -gt 0 ]; then
    printf 'patches:\n' >> "$dir/kustomization.yaml"
    for patch in "$@"; do
      cp "$patch" "$dir/$(basename "$patch")"
      printf '  - path: %s\n    target:\n      kind: Deployment\n      name: controller-manager\n' \
        "$(basename "$patch")" >> "$dir/kustomization.yaml"
    done
  fi
  echo "$dir"
}

ROSA_STATE="$ROOT/state/rosa"
mkdir -p "$ROSA_STATE"

# wait_for predicates run as `bash -c` strings in CHILD shells, which cannot
# see this shell's functions (the known wait_for pitfall): export the
# wrappers and the variables they close over.
export ROSA_CONTEXT KCFG FLEET QUORUM_NAMESPACE
export -f rc kc

#!/usr/bin/env bash
# OpenShift layer images (#9). Run on the HOST.
#
#   scripts/openshift/images.sh up       copy the fleet ECR images into the
#                                        ROSA internal registry + pull secrets
#   scripts/openshift/images.sh verify   read-only read-back of the copies
#
# ROSA nodes cannot pull from the fleet ECR (no node-role credentials),
# so the operator/VIP/operand images are copied (skopeo, digest- and
# arch-preserving --all) into the ROSA internal registry, and a
# docker-registry pull secret — fronted by one SA granted image-puller
# on the image namespace, its token cached (90d) — is linked into every
# consumer namespace. The registry's default route is enabled for the
# host-side push (reverted at teardown).
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 up|verify" >&2; exit 2; }
[ $# -eq 1 ] || usage
cmd="$1"

images_up() {
  source "$AWS_IMAGES_ENV"
  local route pass name
  # Expose the internal registry's default route (reverted at teardown).
  rc patch configs.imageregistry.operator.openshift.io cluster \
    --type merge -p '{"spec":{"defaultRoute":true}}' >/dev/null
  wait_for "registry default route" 300 \
    bash -c "rc -n openshift-image-registry get route default-route >/dev/null 2>&1"
  route="$(rc -n openshift-image-registry get route default-route --template='{{.spec.host}}')"
  log "registry route: $route"

  # The image namespace must exist before the first push (the registry
  # denies manifest uploads into a missing namespace), and the destination
  # needs explicit creds: skopeo resolves the route's auth realm against
  # the INTERNAL registry hostname, so an `oc registry login` auth.json
  # entry keyed by the route host is never matched.
  ensure_ns "$OPENSHIFT_IMAGE_NS"
  local dest_creds
  dest_creds="$(rc whoami):$(oc --context "$ROSA_CONTEXT" whoami -t)"
  pass="$(awsx ecr get-login-password)"

  mkdir -p "$ROSA_STATE"
  local -A src=(
    [member-operator]="$IMAGE_MEMBER_OPERATOR"
    [control-operator]="$IMAGE_CONTROL_OPERATOR"
    [vip]="$IMAGE_VIP"
    [origin-etcd]="$ECR_ETCD_IMAGE_V3"
  )
  for name in member-operator control-operator vip origin-etcd; do
    if rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$name" >/dev/null 2>&1; then
      log "$name: already copied to the internal registry"
    else
      skopeo copy --all --retry-times 3 \
        --src-creds "AWS:$pass" \
        --dest-creds "$dest_creds" \
        "docker://${src[$name]}" \
        "docker://$route/$OPENSHIFT_IMAGE_NS/$name:main" >/dev/null
      log "$name: copied ECR -> internal registry"
    fi
  done

  # Pull identity: one SA granted image-puller on the image namespace, its
  # token cached (90d) and referenced by a docker-registry secret per
  # consumer namespace (linked by link_pull_secret).
  rc -n "$OPENSHIFT_IMAGE_NS" create serviceaccount "$OPENSHIFT_PULLER_SA" \
    --dry-run=client -o yaml | rc apply -f - >/dev/null
  rc adm policy add-role-to-user system:image-puller -z "$OPENSHIFT_PULLER_SA" \
    -n "$OPENSHIFT_IMAGE_NS" >/dev/null
  rc adm policy add-role-to-group system:image-puller system:serviceaccounts \
    -n "$OPENSHIFT_IMAGE_NS" >/dev/null
  oc --context "$ROSA_CONTEXT" -n "$OPENSHIFT_IMAGE_NS" create token "$OPENSHIFT_PULLER_SA" \
    --duration=2160h > "$ROSA_STATE/puller-token"
  chmod 600 "$ROSA_STATE/puller-token"

  # The operand ref is DIGEST-PINNED: the EtcdCluster CRD rejects mutable
  # tags on spec.image (#44 OD-2 CEL). skopeo copy preserves the source
  # digest, so the tag's digest IS the ladder rung's — read it back from the
  # imagestream (the internal registry's service DNS only resolves in-cluster,
  # but the imagestream records the digest the tag resolved to). The operator
  # and vip refs stay on :main — Deployments may carry tags; the CEL pin is
  # EtcdCluster.spec.image only.
  local operand_digest
  operand_digest="$(rc -n "$OPENSHIFT_IMAGE_NS" get imagestream origin-etcd \
    -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}')"
  case "$operand_digest" in
    sha256:*) ;;
    *) fail "no digest recorded for the origin-etcd main tag (imagestream status empty)" ;;
  esac

  cat > "$ROSA_IMAGES_ENV" <<EOF
# Written by scripts/openshift/images.sh up — do not edit.
ROSA_IMAGE_MEMBER_OPERATOR=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/member-operator:main
ROSA_IMAGE_CONTROL_OPERATOR=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/control-operator:main
ROSA_IMAGE_VIP=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/vip:main
ROSA_IMAGE_OPERAND=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/origin-etcd@$operand_digest
EOF
  log "wrote $ROSA_IMAGES_ENV (operand pinned at $operand_digest)"
}

images_verify() {
  local name digest missing=0 total=6
  for name in member-operator control-operator vip origin-etcd; do
    digest="$(rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$name" \
      -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}' 2>/dev/null || true)"
    if [ -n "$digest" ]; then
      log "imagestream $name: main tag resolved (${digest##*@})"
    else
      log "FAIL: imagestream $name absent or its main tag unresolved"
      missing=$((missing + 1))
    fi
  done
  if ! rc -n "$OPENSHIFT_IMAGE_NS" get serviceaccount "$OPENSHIFT_PULLER_SA" >/dev/null 2>&1; then
    log "FAIL: puller serviceaccount absent"
    missing=$((missing + 1))
  fi
  if [ ! -f "$ROSA_STATE/puller-token" ]; then
    log "FAIL: no puller token in state"
    missing=$((missing + 1))
  fi
  [ "$missing" = 0 ] || fail "images verify: $missing of $total checks failed"
  log "images verify: $((total - missing))/$total ok"
}

case "$cmd" in
  up)     images_up ;;
  verify) images_verify ;;
  *)      usage ;;
esac

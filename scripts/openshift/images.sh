#!/usr/bin/env bash
# OpenShift layer images (#9). Run on the HOST.
#
#   scripts/openshift/images.sh up       copy the fleet ECR images into the
#                                        ROSA internal registry + pull secrets
#   scripts/openshift/images.sh verify   read-only read-back of the copies
#
# ROSA nodes cannot pull from the fleet ECR (no node-role credentials),
# so the operator/VIP/operand images are copied (skopeo, digest- and
# arch-preserving --all --preserve-digests) into the ROSA internal
# registry, and a
# docker-registry pull secret — fronted by one SA granted image-puller
# on the image namespace, its token cached (90d) — is linked into every
# consumer namespace. The registry's default route is enabled for the
# host-side push (reverted at teardown).
#
# The operand is the COMPOSED multi-arch etcd index (#71): the host-side
# copy sources the fleet ECR's composed repo (ECR_ETCD_IMAGE_V2, the
# digest-pinned ref registry.sh digests wrote) and lands it in the
# imagestream named $OPERAND_REPO_NAME (scripts/lib.sh) under the SAME
# index digest — `ROSA_IMAGE_OPERAND` pins that mirrored digest, so the
# ROSA-only quorum's spec.image is the ECR rung's digest on the internal
# registry. IMAGESTREAM RULE: a stream for the composed repo whose main tag
# is not exactly that index (a single-arch tag, another digest — e.g. a
# child copied alone, or a leftover of the retired origin-etcd mirror) is
# DELETED and re-copied, never patched: an imagestream tag keeps the
# manifest it first resolved, and a patched single-arch tag would serve
# one arch to a mixed-arch member.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 up|verify" >&2; exit 2; }
[ $# -eq 1 ] || usage
cmd="$1"

# stream_main_digest <imagestream> — the digest the stream's main tag resolved to
stream_main_digest() {
  rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$1" \
    -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}' 2>/dev/null || true
}

# stream_main_archs <imagestream> — the arches the stream's main tag lists
# for a manifest list (status...dockerImageManifests), sorted, space-
# separated; EMPTY when the cluster records no list (the digest equality
# the callers also require is then the proof: a single-arch child has a
# different digest than the index).
stream_main_archs() {
  rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$1" -o json 2>/dev/null \
    | jq -r '[.status.tags[]? | select(.tag == "main") | .items[0].dockerImageManifests[]?.architecture] | unique | join(" ")' \
    || true # lint-ok: pipefail
}

# stream_serves_both <arch list> — the list covers every OCP_ARCHES arch
stream_serves_both() {
  local a
  for a in "${OCP_ARCHES[@]}"; do
    [[ " $1 " == *" $a "* ]] || return 1
  done
}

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
    [$OPERAND_REPO_NAME]="$ECR_ETCD_IMAGE_V2"
  )
  local want="${ECR_ETCD_IMAGE_V2##*@}" have archs
  [[ "$want" == sha256:* ]] || fail "ECR_ETCD_IMAGE_V2 ($ECR_ETCD_IMAGE_V2) is not digest-pinned — run scripts/aws/registry.sh digests"
  for name in member-operator control-operator vip "$OPERAND_REPO_NAME"; do
    if rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$name" >/dev/null 2>&1; then
      if [ "$name" = "$OPERAND_REPO_NAME" ]; then
        have="$(stream_main_digest "$name")"
        archs="$(stream_main_archs "$name")"
        if [ "$have" = "$want" ] && { [ -z "$archs" ] || stream_serves_both "$archs"; }; then
          log "$name: already copied to the internal registry (the composed index $want)"
          continue
        fi
        # Not the composed index (single-arch, another digest, the retired
        # origin-etcd leftover): delete and re-copy — never patch the tag.
        log "$name: imagestream carries '${have:-no main tag}' (${archs:-no arch list}), not the composed index $want — deleting and re-copying"
        rc -n "$OPENSHIFT_IMAGE_NS" delete imagestream "$name" >/dev/null
      else
        log "$name: already copied to the internal registry"
        continue
      fi
    fi
    skopeo copy --all --preserve-digests --retry-times 3 \
      --src-creds "AWS:$pass" \
      --dest-creds "$dest_creds" \
      "docker://${src[$name]}" \
      "docker://$route/$OPENSHIFT_IMAGE_NS/$name:main" >/dev/null
    log "$name: copied ECR -> internal registry"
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
  # digest, so the tag's digest IS the ladder rung's composed index — read
  # it back from the imagestream (the internal registry's service DNS only
  # resolves in-cluster, but the imagestream records the digest the tag
  # resolved to) and require it to EQUAL the ECR rung's: a registry that
  # converted the list would pin a different, single-arch-capable digest.
  # The operator and vip refs stay on :main — Deployments may carry tags;
  # the CEL pin is EtcdCluster.spec.image only.
  local operand_digest
  operand_digest="$(stream_main_digest "$OPERAND_REPO_NAME")"
  case "$operand_digest" in
    sha256:*) ;;
    *) fail "no digest recorded for the $OPERAND_REPO_NAME main tag (imagestream status empty)" ;;
  esac
  [ "$operand_digest" = "$want" ] \
    || fail "the internal registry holds the operand at $operand_digest, not the ECR rung's composed index $want (digest changed in transit)"
  archs="$(stream_main_archs "$OPERAND_REPO_NAME")"
  if [ -n "$archs" ]; then
    stream_serves_both "$archs" \
      || fail "the $OPERAND_REPO_NAME imagestream lists only '$archs' — both arches must be served; delete the imagestream and re-run up"
  fi

  cat > "$ROSA_IMAGES_ENV" <<EOF
# Written by scripts/openshift/images.sh up — do not edit.
ROSA_IMAGE_MEMBER_OPERATOR=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/member-operator:main
ROSA_IMAGE_CONTROL_OPERATOR=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/control-operator:main
ROSA_IMAGE_VIP=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/vip:main
ROSA_IMAGE_OPERAND=$(rosa_registry)/$OPENSHIFT_IMAGE_NS/$OPERAND_REPO_NAME@$operand_digest
EOF
  log "wrote $ROSA_IMAGES_ENV (operand pinned at $operand_digest)"
}

images_verify() {
  local name digest missing=0 total=7 want archs
  for name in member-operator control-operator vip "$OPERAND_REPO_NAME"; do
    digest="$(rc -n "$OPENSHIFT_IMAGE_NS" get imagestream "$name" \
      -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}' 2>/dev/null || true)"
    if [ -n "$digest" ]; then
      log "imagestream $name: main tag resolved (${digest##*@})"
    else
      log "FAIL: imagestream $name absent or its main tag unresolved"
      missing=$((missing + 1))
    fi
  done
  # The operand is the composed index, whole: the main tag's digest is the
  # ECR rung's, and a recorded manifest list serves both arches.
  # shellcheck source=/dev/null
  source "$AWS_IMAGES_ENV"
  want="${ECR_ETCD_IMAGE_V2##*@}"
  digest="$(stream_main_digest "$OPERAND_REPO_NAME")"
  archs="$(stream_main_archs "$OPERAND_REPO_NAME")"
  if [ "$digest" != "$want" ]; then
    log "FAIL: imagestream $OPERAND_REPO_NAME main is '${digest:-unresolved}', not the composed index $want"
    missing=$((missing + 1))
  elif [ -n "$archs" ] && ! stream_serves_both "$archs"; then
    log "FAIL: imagestream $OPERAND_REPO_NAME lists only '$archs' (single-arch tag: delete and re-copy)"
    missing=$((missing + 1))
  else
    log "imagestream $OPERAND_REPO_NAME: composed index $want (${archs:-digest-equal})"
  fi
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

#!/usr/bin/env bash
# OpenShift layer deploy (#9). Run on the HOST.
#
#   scripts/openshift/deploy.sh member          part A: member-operator on
#                                               ROSA, Dataplane rosa on the
#                                               control-plane target
#   scripts/openshift/deploy.sh control         part B: control-operator on
#                                               ROSA, Dataplanes (sts)
#   scripts/openshift/deploy.sh cert-manager    cert-manager on the ACTIVE
#                                               record's cluster (before
#                                               either operator)
#   scripts/openshift/deploy.sh vip up|down|sync  the HAProxy VIP on ROSA
#                                               (part A endpoint tier)
#
# Part A registers the ROSA cluster (the ACTIVE record's — the member
# side) as a Dataplane on the fleet's CONTROL PLANE through the
# kubeconfigSecret profile (OpenShift has no EKS access entries — the
# recorded deviation). The control-plane target resolves the way
# scripts/aws/deploy.sh resolves its own (D2a, ADR-0047 — a parameter,
# never a fork): the shape's EKS control member (phase 1, byte-identical
# — kcc issues the same kubectl `kc mgmt` did), an explicit
# CONTROL_PLANE_CTX, or the CONTROL RECORD (cluster-mgmt.env — the
# mixed fleet's created ROSA control cluster, whose quorum namespace is
# this layer's own: no fleet launch ran there). Part B runs the control
# operator on ROSA — the control side's cluster: the standing cluster
# (binding mode) or the control record's (hydrate mode; run it with the
# hydration pointer re-pointed at cluster-mgmt.env, `cp
# $AWS_STATE_DIR/rosa/cluster-mgmt.env $AWS_STATE_DIR/rosa/cluster.env`)
# — on real web identity (projected SA token -> the control role ->
# dp-admin -> the planes' access entries) with its OWN NLB pool, never
# the fleet's (two operators must not co-own one NLB).
#
# The cert-manager verb is STANDALONE, not folded into member/control:
# both existing deploy layers (kind, EKS) carry it as its own verb, and
# the mixed fleet needs it on BOTH ROSA clusters before EITHER
# operator starts (the admission webhooks and the member certificate
# issuance) — one call per hydration, aimed at the active record's
# cluster the way member and control are (see cert_manager below for
# the manifest choice).
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() {
  cat >&2 <<EOF
usage: $0 <verb>
  member            part A: member-operator on ROSA, Dataplane rosa on the control-plane target
  control           part B: control-operator on ROSA, Dataplanes (sts)
  cert-manager      cert-manager on the ACTIVE record's cluster (before either operator)
  vip up|down|sync  the HAProxy VIP on ROSA (part A endpoint tier)
EOF
  exit 2
}
[ $# -ge 1 ] || usage
cmd="$1"; shift
case "$cmd" in
  member|control) [ $# -eq 0 ] || usage ;;
  cert-manager)   [ $# -eq 0 ] || usage ;;
  vip)            [ $# -eq 1 ] || usage ;;
  *)              usage ;;
esac

# cert_manager — cert-manager on the ACTIVE record's cluster (rc): the
# cluster being hydrated, whichever record the pointer names — the
# mixed fleet runs the verb once per record (mgmt then dp), the way
# mco-rosa-hydrate sequences it. The operators' admission webhooks and
# the member certificate issuance need it at operator start on BOTH
# sides, so the hydrate path installs it BEFORE launch (#9 C3e — the
# gap Phase 1 never hit: the standing dev cluster already carried it).
#
# Method — the same pinned UPSTREAM manifest the kind and EKS layers
# apply (scripts/lib.sh's CERT_MANAGER_VERSION, never latest), NOT the
# OLM packaging: preflight.sh's log line and mco-rosa-preflight Step 7
# read back the upstream object names (deployment/cert-manager in
# namespace cert-manager), which the packaged operator's own names
# (cert-manager-operator namespace) would not satisfy — one shape, one
# read-back. The manifest's securityContexts satisfy OpenShift's
# restricted-v2 SCC and its images are public (quay.io), so no
# internal-registry copy: images.sh's ECR detour exists because ROSA
# nodes cannot authenticate to the fleet ECR, not for public pulls.
#
# The namespace and CRDs carry NO layer label, deliberately: they are
# upstream-owned infrastructure applied verbatim (the standing
# cluster's pre-existing install is indistinguishable from this
# verb's), so teardown's label sweep rightly leaves them — a created
# cluster's deletion removes them with the cluster.
cert_manager() {
  if rc -n cert-manager get deployment cert-manager >/dev/null 2>&1; then
    log "cert-manager already installed"
  else
    rc apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml" >/dev/null
  fi
  local d
  for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
    rc -n cert-manager rollout status "deployment/$d" --timeout=300s >/dev/null
  done
  log "cert-manager ${CERT_MANAGER_VERSION} ready on ROSA (${ROSA_CONTEXT})"
}

member() {
  rosa_images
  local plane token ca kubeconfig
  plane="$(rosa_plane)"

  # 0. The control-plane target (D2a, ADR-0047, mirrored): part A
  #    registers THIS cluster — the active record's, the member side —
  #    as a member plane ON the fleet's control plane. Fail closed when
  #    none stands, and when the active record IS the control record (a
  #    control plane does not register under itself — re-point the
  #    hydration pointer at the dp record).
  control_target_resolved || fail "part A has no control-plane target: the shape has no EKS control member (AWS_CLUSTERS=${AWS_CLUSTERS[*]}), CONTROL_PLANE_CTX is unset and no control record stands at $(control_record) — create the mgmt cluster (scripts/openshift/create.sh create mgmt), pass CONTROL_PLANE_CTX, or add the control member back to the shape"
  if control_is_active; then
    fail "the active record is the CONTROL record — part A registers a member plane: re-point the hydration pointer at the dp record (cp $ROSA_STATE/cluster-dp.env $ROSA_STATE/cluster.env)"
  fi

  # 1. member-operator on ROSA. The operator SA is pre-created so the pull
  #    secret can be linked before the first pod starts.
  ensure_ns etcd-multicluster-member-operator
  rc -n etcd-multicluster-member-operator create serviceaccount \
    etcd-multicluster-member-operator-controller-manager \
    --dry-run=client -o yaml | rc apply -f - >/dev/null
  link_pull_secret etcd-multicluster-member-operator
  local dir; dir="$(overlay_rosa member-operator-rosa member-operator "$ROSA_IMAGE_MEMBER_OPERATOR")"
  rc apply -k "$dir" >/dev/null
  # #9 live finding (2026-11-26): the product default 128Mi limit OOM-kills
  # the member-operator on a busy cluster — its Pod/PVC/Service/ConfigMap
  # informers cache every object cluster-wide, and a standing ROSA dev
  # (228 pods) plus #44's webhook/drift machinery exceed it; the empty EKS
  # planes never notice. #36 control-operator precedent: requests-only on
  # the harness side, live reading taken.
  rc -n etcd-multicluster-member-operator patch deploy \
    etcd-multicluster-member-operator-controller-manager --type=strategic \
    -p '{"spec":{"template":{"spec":{"containers":[{"name":"manager","resources":{"requests":{"cpu":"100m","memory":"256Mi"},"limits":{"cpu":null,"memory":null}}}]}}}}' >/dev/null
  rc -n etcd-multicluster-member-operator rollout status \
    deployment/etcd-multicluster-member-operator-controller-manager --timeout=300s >/dev/null
  log "member-operator ready on ROSA (256Mi request, no limit — busy-cluster OOM fix)"

  # 2. control identity on ROSA (the kind profile's dp-rbac: SA + ClusterRole
  #    + long-lived token Secret in the shared etcd-multicluster namespace).
  ensure_ns etcd-multicluster
  rc -n etcd-multicluster apply -f "$ROOT/kind/manifests/dp-rbac.yaml" >/dev/null
  wait_for "quorum-control token on ROSA" 60 \
    bash -c "[ -n \"\$(rc -n etcd-multicluster get secret quorum-control-token -o jsonpath='{.data.token}')\" ]"
  token="$(rc -n etcd-multicluster get secret quorum-control-token -o jsonpath='{.data.token}' | base64 -d)"
  ca="$(oc --context "$ROSA_CONTEXT" config view --raw --minify --flatten \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"

  # 3. kubeconfig Secret on the control-plane target (the member's public
  #    API; an EKS control's egress rides the fleet bastion). An EXTERNAL
  #    control cluster's quorum namespace is THIS layer's own — no fleet
  #    launch ran there (the EKS control member's is mco-launch-eks's).
  if ! control_is_fleet_eks; then
    kcc create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true
    kcc label namespace "$QUORUM_NAMESPACE" --overwrite "$OPENSHIFT_LABEL_KEY=$plane" >/dev/null
  fi
  kubeconfig="$(mktemp)"
  cat > "$kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: rosa
  cluster:
    server: $ROSA_API
    certificate-authority-data: $ca
users:
- name: quorum-control
  user:
    token: $token
contexts:
- name: rosa
  context:
    cluster: rosa
    user: quorum-control
current-context: rosa
EOF
  kcc -n "$QUORUM_NAMESPACE" create secret generic rosa-kubeconfig \
    --from-file=kubeconfig="$kubeconfig" --dry-run=client -o yaml > "$ROSA_STATE/rosa-kubeconfig.yaml"
  kcc apply -f "$ROSA_STATE/rosa-kubeconfig.yaml" >/dev/null
  kcc -n "$QUORUM_NAMESPACE" label secret rosa-kubeconfig --overwrite "$OPENSHIFT_LABEL_KEY=$plane" >/dev/null
  rm -f "$kubeconfig"
  log "rosa-kubeconfig secret on the control plane $CONTROL_CTX ($ROSA_API)"

  # 4. Dataplane on the control-plane target: kubeconfigSecret profile
  #    (OpenShift has no EKS access entries, so the sts profile cannot
  #    apply — recorded as the deviation), gp3-csi PVC backing (ROSA's
  #    default StorageClass). The CRD itself: on the fleet's EKS control
  #    member the fleet launch installed it (a precondition), but on an
  #    EXTERNAL control target running part A before part B nothing has —
  #    `no matches for kind Dataplane` killed the apply (found live
  #    2026-11-28 on the fresh eqo-rosa-mgmt). Apply the repo's own CRD
  #    manifests first then: idempotent, byte-identical to what part B's
  #    kustomize carries, so the CR lands and defers to part B's operator
  #    exactly as the Ready-wait gate below designs.
  if ! control_is_fleet_eks \
     && ! kcc -n etcd-multicluster-operator get deployment \
          etcd-multicluster-operator-controller-manager >/dev/null 2>&1; then
    kcc apply -f "$ROOT/control-operator/config/crd/bases/" >/dev/null
    log "CRDs applied on the external control target $CONTROL_CTX (no control operator there yet — part B carries the rest)"
  fi
  cat <<EOF | kcc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Dataplane
metadata:
  name: $plane
  labels: {"$OPENSHIFT_LABEL_KEY": "$plane"}
spec:
  kubeconfigSecret:
    name: rosa-kubeconfig
    namespace: $QUORUM_NAMESPACE
  volumeClaimTemplates:
  - name: data
    spec:
      accessModes: [ReadWriteOnce]
      storageClassName: gp3-csi
      resources:
        requests:
          storage: 8Gi
EOF
  # The Ready wait's reconciler is the CONTROL PLANE's operator. On the
  # fleet's EKS control member it is the fleet launch's (a precondition)
  # — phase 1's unconditional wait, byte-identical. On an EXTERNAL
  # control target the reconciler is part B's control operator
  # (deploy.sh control; mco-rosa-launch orders it first): when it is
  # not deployed there yet the CR stays applied and the wait defers to
  # it — logged, never silent.
  if control_is_fleet_eks \
     || kcc -n etcd-multicluster-operator get deployment \
          etcd-multicluster-operator-controller-manager >/dev/null 2>&1; then
    wait_for "Dataplane $plane Ready on the control plane" 300 \
      mgmt_cond_true dataplane "$plane" Ready
    log "Dataplane $plane Ready on $CONTROL_CTX (kubeconfigSecret profile)"
  else
    log "Dataplane $plane applied on $CONTROL_CTX — no control operator deployed there yet; it reconciles when part B runs (scripts/openshift/deploy.sh control) and is proved by mco-rosa-verify"
  fi
}

control() {
  rosa_images
  local vpc subnets dir patch_args patch_wi plane
  plane="$(rosa_plane)"

  # The control operator's flags: aws-nlb provider for its OWN NLB (never
  # the fleet's pool — two operators must not co-own one NLB), the
  # dp-admin assume for sts Dataplanes, and the VIP VPC placement.
  vpc="$(stack_output "$(vpc_stack vip)" VpcId)"
  subnets="$(stack_output "$(vpc_stack vip)" PrivateSubnetIds | tr '\t' ',')"
  [ -n "$vpc" ] && [ "$vpc" != None ] || fail "no VIP VPC — run scripts/aws/network.sh create vip"
  patch_args="$ROSA_STATE/control-rosa-args.yaml"
  cat > "$patch_args" <<YAML
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-region=$AWS_REGION
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-sts-role-arn=$(iam_role_arn "$(dp_admin_name)")
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-name=$ROSA_NLB_NAME
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-vpc-id=$vpc
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-subnets=$subnets
YAML

  # Web identity: the pod's projected service-account token + the role ARN
  # are all the AWS SDK default chain needs (IRSA's mechanism on OpenShift).
  patch_wi="$ROSA_STATE/control-rosa-webidentity.yaml"
  cat > "$patch_wi" <<YAML
- op: add
  path: /spec/template/spec/volumes/-
  value:
    name: aws-token
    projected:
      sources:
      - serviceAccountToken:
          path: aws-token
          audience: sts.amazonaws.com
          expirationSeconds: 3600
- op: add
  path: /spec/template/spec/containers/0/volumeMounts/-
  value:
    name: aws-token
    mountPath: /var/run/secrets/tokens
    readOnly: true
- op: add
  path: /spec/template/spec/containers/0/env
  value:
  - name: AWS_ROLE_ARN
    value: "$(rosa_role_arn)"
  - name: AWS_WEB_IDENTITY_TOKEN_FILE
    value: /var/run/secrets/tokens/aws-token
YAML

  ensure_ns etcd-multicluster-operator
  ensure_ns "$QUORUM_NAMESPACE"
  rc -n etcd-multicluster-operator create serviceaccount \
    etcd-multicluster-operator-controller-manager \
    --dry-run=client -o yaml | rc apply -f - >/dev/null
  link_pull_secret etcd-multicluster-operator
  dir="$(overlay_rosa control-operator-rosa control-operator "$ROSA_IMAGE_CONTROL_OPERATOR" \
          "$patch_args" "$patch_wi")"
  rc apply -k "$dir" >/dev/null
  rc -n etcd-multicluster-operator rollout status \
    deployment/etcd-multicluster-operator-controller-manager --timeout=300s >/dev/null
  log "control-operator ready on ROSA (web identity -> $(rosa_role_arn))"

  # Dataplanes on ROSA: the REAL sts profile, in the fleet's standing
  # shape — the gp3 volumeClaimTemplates the mgmt-side Dataplanes carry
  # (scripts/aws/deploy.sh's dataplanes step), so members land on etcd-gp3
  # PVCs, not the hostPath default. The planes' access entries map the
  # assumed dp-admin role to the control group; the ROSA control
  # reaches the public endpoints through the ROSA bastion EIP (network.sh
  # up allowlisted it).
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    cat <<EOF | rc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Dataplane
metadata:
  name: $dp
  labels: {"$OPENSHIFT_LABEL_KEY": "$plane"}
spec:
  sts:
    clusterName: $FLEET-$dp
    region: $AWS_REGION
  volumeClaimTemplates:
  - name: data
    spec:
      accessModes: [ReadWriteOnce]
      storageClassName: $MEMBER_STORAGE_CLASS
      resources:
        requests:
          storage: 8Gi
EOF
  done
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "Dataplane $dp Ready on ROSA" 600 rosa_cond_true dataplane "$dp" Ready
  done
  log "Dataplanes ${DATA_PLANES[*]} Ready on ROSA (sts profile, web identity)"
}

vip() {
  local cmd="$1"
  rosa_images
  local name="$ROSA_VIP_NAME" ns="$QUORUM_NAMESPACE" cm="${ROSA_VIP_NAME}-cfg"
  case "$cmd" in
    up)
      # hostNetwork on OpenShift needs an SCC grant for the namespace's
      # default SA (the VIP pod declares no ServiceAccount).
      rc adm policy add-scc-to-user hostnetwork-v2 -z default -n "$ns" >/dev/null 2>&1 \
        || rc adm policy add-scc-to-user hostnetwork -z default -n "$ns" >/dev/null
      link_pull_secret "$ns"
      # The ConfigMap must exist before the Deployment: the pod mounts it,
      # and the populated config only arrives with the first `vip sync`.
      # Seed it with the empty template (no sections yet).
      sed "s/__SECTIONS__//" "$ROOT/kind/vip/haproxy.cfg.tpl" > "$ROSA_STATE/haproxy.cfg"
      if ! rc -n "$ns" get configmap "$cm" >/dev/null 2>&1; then
        rc -n "$ns" create configmap "$cm" \
          --from-file=haproxy.cfg="$ROSA_STATE/haproxy.cfg" >/dev/null
      fi
      sed -e "s/__VIP_NAME__/$name/g" -e "s/__VIP_NAMESPACE__/$ns/g" \
          -e "s/__VIP_CONFIGMAP__/$cm/g" \
          -e "s|kind-registry:5000/etcd-quorum-vip:dev|$ROSA_IMAGE_VIP|" \
          -e '/nodeSelector:/,+1d' -e '/tolerations:/,+3d' \
          "$ROOT/kind/vip/deployment.yaml" > "$ROSA_STATE/vip-deployment.yaml"
      rc apply -f "$ROSA_STATE/vip-deployment.yaml" >/dev/null
      rc -n "$ns" rollout status "deployment/$name" --timeout=180s >/dev/null
      log "VIP up on ROSA node $(vip_node)"
      ;;
    down)
      rc -n "$ns" delete deployment "$name" configmap "$cm" --ignore-not-found >/dev/null
      log "VIP down"
      ;;
    sync)
      # Render one frontend/backend pair per live control-plane quorum that
      # declares an external endpoint, binding the port the operator
      # published in status.endpoint (#36; mirrors scripts/kind/vip.sh for
      # the ROSA side). The quorum inventory reads through kcc — the
      # control-plane target (phase 1: the EKS control member; the mixed
      # fleet: the ROSA control record's cluster).
      local sections="" name_ port endpoints host sport
      while IFS=$'\t' read -r name_ port endpoints; do
        [ -n "$name_" ] || continue
        sections+="frontend $name_$port"$'\n'"  bind *:$port"$'\n'"  default_backend $name_$port"$'\n'
        sections+="backend $name_$port"$'\n'
        for host in $endpoints; do
          sections+="  server member-$(echo "${host#https://}" | tr '.:' '--') ${host#https://} check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions"$'\n'
        done
      done < <(kcc get etcdclusters -A -o json 2>/dev/null | jq -r '
        .items[]
        | select((.metadata.deletionTimestamp // null) == null)
        | select((.spec.endpoint.host // "") != "")
        | select((.status.endpoint // "") != "")
        | select(((.status.endpoints // []) | length) > 0)
        | [ ((.metadata.namespace + "-" + .metadata.name) | gsub("[^A-Za-z0-9_-]"; "_")),
            (.status.endpoint | sub("^.*:"; "")),
            ((.status.endpoints // []) | join(" ")) ]
        | @tsv' || true)
      if [ -z "$sections" ]; then
        log "VIP sync: no quorum with endpoints yet — nothing to render"
        return 0
      fi
      # Render: the template's __SECTIONS__ placeholder line is REPLACED by
      # the rendered section pairs (a literal placeholder left in place
      # makes haproxy -c reject the whole config and the pod's watch loop
      # silently never reloads).
      sed '/__SECTIONS__/d' "$ROOT/kind/vip/haproxy.cfg.tpl" > "$ROSA_STATE/haproxy.cfg"
      printf '%s' "$sections" >> "$ROSA_STATE/haproxy.cfg"
      rc -n "$ns" create configmap "$cm" \
        --from-file=haproxy.cfg="$ROSA_STATE/haproxy.cfg" \
        --dry-run=client -o yaml | rc apply -f - >/dev/null
      log "VIP sync: config rendered"
      ;;
  esac
}

case "$cmd" in
  member)       member ;;
  control)      control ;;
  cert-manager) cert_manager ;;
  vip)          vip "$1" ;;
esac

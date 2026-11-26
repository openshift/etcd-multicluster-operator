#!/usr/bin/env bash
# OpenShift layer deploy (#9). Run on the HOST.
#
#   scripts/openshift/deploy.sh member          part A: member-operator on
#                                               ROSA, Dataplane rosa on mgmt
#   scripts/openshift/deploy.sh control         part B: control-operator on
#                                               ROSA, Dataplanes (sts)
#   scripts/openshift/deploy.sh vip up|down|sync  the HAProxy VIP on ROSA
#                                               (part A endpoint tier)
#
# Part A registers the ROSA cluster as a Dataplane on the fleet's EKS
# mgmt through the kubeconfigSecret profile (OpenShift has no EKS access
# entries — the recorded deviation); part B runs the control operator on
# ROSA on real web identity (projected SA token -> the control role ->
# dp-admin -> the planes' access entries) with its OWN NLB pool, never
# the fleet's (two operators must not co-own one NLB).
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() {
  cat >&2 <<EOF
usage: $0 <verb>
  member            part A: member-operator on ROSA, Dataplane rosa on mgmt
  control           part B: control-operator on ROSA, Dataplanes (sts)
  vip up|down|sync  the HAProxy VIP on ROSA (part A endpoint tier)
EOF
  exit 2
}
[ $# -ge 1 ] || usage
cmd="$1"; shift
case "$cmd" in
  member|control) [ $# -eq 0 ] || usage ;;
  vip)            [ $# -eq 1 ] || usage ;;
  *)              usage ;;
esac

member() {
  rosa_images
  local token ca kubeconfig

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

  # 3. kubeconfig Secret on mgmt (ROSA's public API; mgmt egress rides the
  #    fleet bastion).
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
  kc mgmt -n "$QUORUM_NAMESPACE" create secret generic rosa-kubeconfig \
    --from-file=kubeconfig="$kubeconfig" --dry-run=client -o yaml > "$ROSA_STATE/rosa-kubeconfig.yaml"
  kc mgmt apply -f "$ROSA_STATE/rosa-kubeconfig.yaml" >/dev/null
  kc mgmt -n "$QUORUM_NAMESPACE" label secret rosa-kubeconfig --overwrite "$OPENSHIFT_LABEL_KEY=$ROSA_PLANE" >/dev/null
  rm -f "$kubeconfig"
  log "rosa-kubeconfig secret on mgmt ($ROSA_API)"

  # 4. Dataplane rosa on mgmt: kubeconfigSecret profile (OpenShift has no
  #    EKS access entries, so the sts profile cannot apply — recorded as the
  #    deviation), gp3-csi PVC backing (ROSA's default StorageClass).
  cat <<EOF | kc mgmt apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Dataplane
metadata:
  name: $ROSA_PLANE
  labels: {"$OPENSHIFT_LABEL_KEY": "$ROSA_PLANE"}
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
  wait_for "Dataplane $ROSA_PLANE Ready on mgmt" 300 \
    mgmt_cond_true dataplane "$ROSA_PLANE" Ready
  log "Dataplane $ROSA_PLANE Ready on mgmt (kubeconfigSecret profile)"
}

control() {
  rosa_images
  local vpc subnets dir patch_args patch_wi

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
  labels: {"$OPENSHIFT_LABEL_KEY": "$ROSA_PLANE"}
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
      # Render one frontend/backend pair per live mgmt quorum that declares
      # an external endpoint, binding the port the operator published in
      # status.endpoint (#36; mirrors scripts/kind/vip.sh for the ROSA side).
      local sections="" name_ port endpoints host sport
      while IFS=$'\t' read -r name_ port endpoints; do
        [ -n "$name_" ] || continue
        sections+="frontend $name_$port"$'\n'"  bind *:$port"$'\n'"  default_backend $name_$port"$'\n'
        sections+="backend $name_$port"$'\n'
        for host in $endpoints; do
          sections+="  server member-$(echo "${host#https://}" | tr '.:' '--') ${host#https://} check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions"$'\n'
        done
      done < <(kc mgmt get etcdclusters -A -o json 2>/dev/null | jq -r '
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
  member)  member ;;
  control) control ;;
  vip)     vip "$1" ;;
esac

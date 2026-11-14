#!/usr/bin/env bash
# Deploy the fleet software (ADR-0013/0014): cert-manager on mgmt, the
# quorum-control identity + kubeconfig Secrets on mgmt, and both operators
# on their clusters. Run INSIDE the devcontainer.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 all|cert-manager|rbac|operators|vip | dataplanes [dp...]" >&2; exit 2; }
[ $# -ge 1 ] || usage
CMD="$1"; shift
# Only the dataplanes step takes further arguments (the planes to register).
[ "$CMD" = dataplanes ] || [ $# -eq 0 ] || usage

MGMT_CTX="$(kctx mgmt)"

cert_manager() {
  if kubectl --context "$MGMT_CTX" -n cert-manager get deployment cert-manager >/dev/null 2>&1; then
    log "cert-manager already installed"
  else
    kubectl --context "$MGMT_CTX" apply -f \
      "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml" >/dev/null
  fi
  for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
    kubectl --context "$MGMT_CTX" -n cert-manager rollout status "deployment/$d" --timeout=300s >/dev/null
  done
  log "cert-manager ${CERT_MANAGER_VERSION} ready on mgmt"
}

rbac() {
  kubectl --context "$MGMT_CTX" create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true
  for dp in "${DATA_PLANES[@]}"; do
    local ctx; ctx="$(kctx "$dp")"
    kubectl --context "$ctx" create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true
    kubectl --context "$ctx" apply -f "$ROOT/harness/manifests/dp-rbac.yaml" >/dev/null

    # Long-lived SA token (harness scope; see ADR-0014 production notes).
    wait_for "SA token on $dp" 60 \
      kubectl --context "$ctx" -n "$QUORUM_NAMESPACE" get secret quorum-control-token -o jsonpath='{.data.token}'
    local token ca server kubeconfig
    token="$(kubectl --context "$ctx" -n "$QUORUM_NAMESPACE" get secret quorum-control-token -o jsonpath='{.data.token}' | base64 -d)"
    ca="$(kubectl config view --raw --minify --flatten --context "$ctx" -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
    server="https://$(node_ip "$dp"):6443"

    kubeconfig="$(mktemp)"
    cat > "$kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: $dp
  cluster:
    server: $server
    certificate-authority-data: $ca
users:
- name: quorum-control
  user:
    token: $token
contexts:
- name: $dp
  context:
    cluster: $dp
    user: quorum-control
current-context: $dp
EOF
    kubectl --context "$MGMT_CTX" -n "$QUORUM_NAMESPACE" create secret generic "${dp}-kubeconfig" \
      --from-file=kubeconfig="$kubeconfig" --dry-run=client -o yaml \
      | kubectl --context "$MGMT_CTX" apply -f - >/dev/null
    rm -f "$kubeconfig"
    log "$dp: quorum-control identity + ${dp}-kubeconfig secret on mgmt ($server)"
  done
}

operators() {
  # The harness reuses the mutable :dev tag, so always restart after
  # applying — an unchanged manifest would otherwise keep the old pods
  # (imagePullPolicy: Always only matters when a pod starts).
  #
  # The operator namespaces are platform-owned and created here: kustomize's
  # `namespace:` field places objects in a namespace, it does not create it,
  # so a fresh cluster has nothing for the Deployment to land in.
  for dp in "${DATA_PLANES[@]}"; do
    local ctx; ctx="$(kctx "$dp")"
    prune_legacy_operators kubectl --context "$ctx"
    kubectl --context "$ctx" create namespace etcd-multicluster-member-operator >/dev/null 2>&1 || true
    kubectl --context "$ctx" apply -k "$ROOT/harness/kustomize/member-operator" >/dev/null
    kubectl --context "$ctx" -n etcd-multicluster-member-operator rollout restart \
      deployment/etcd-multicluster-member-operator-controller-manager >/dev/null
    kubectl --context "$ctx" -n etcd-multicluster-member-operator rollout status \
      deployment/etcd-multicluster-member-operator-controller-manager --timeout=180s >/dev/null
    # The member webhook (ADR-0037) fails closed: until the freshly
    # restarted operator has patched the CA into its configuration, every
    # Member write in scope is rejected. Wait for the bundle before
    # anything can project a Member (same shape as the control-side
    # cert-manager wait below).
    wait_for "member webhook CA injected on $dp" 120 bash -c "
      [ -n \"\$(kubectl --context $ctx get validatingwebhookconfiguration \
          etcd-multicluster-member-operator-validating-webhook-configuration \
          -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)\" ]"
  done
  for dp in "${DATA_PLANES[@]}"; do
    assert_single_operator etcd-multicluster-member-operator kubectl --context "$(kctx "$dp")"
  done
  log "member operators ready on ${DATA_PLANES[*]}"

  prune_legacy_operators kubectl --context "$MGMT_CTX"
  kubectl --context "$MGMT_CTX" create namespace etcd-multicluster-operator >/dev/null 2>&1 || true
  kubectl --context "$MGMT_CTX" apply -k "$ROOT/harness/kustomize/control-operator" >/dev/null
  kubectl --context "$MGMT_CTX" -n etcd-multicluster-operator rollout restart \
    deployment/etcd-multicluster-operator-controller-manager >/dev/null
  kubectl --context "$MGMT_CTX" -n etcd-multicluster-operator rollout status \
    deployment/etcd-multicluster-operator-controller-manager --timeout=180s >/dev/null

  # The validating webhook (ADR-0018) only serves once cert-manager has
  # injected the CA into its configuration.
  wait_for "webhook CA injected" 120 bash -c "
    [ -n \"\$(kubectl --context $MGMT_CTX get validatingwebhookconfiguration \
        etcd-multicluster-operator-validating-webhook-configuration \
        -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)\" ]"
  assert_single_operator etcd-multicluster-operator kubectl --context "$MGMT_CTX"
  log "control operator ready on mgmt (webhook live)"
}

dataplanes() { # dataplanes [dp...] — register the named planes (default: all)
  # Register the fleet's Dataplane objects (ADR-0027) once the control
  # operator has installed the CRD; clusters reference them by name and
  # the webhook rejects references to Dataplanes that do not exist. A
  # Dataplane reports Ready once its kubeconfig Secret resolves and its
  # apiserver answers — which also proves the Dataplane controller is up.
  # Naming planes re-registers just those (the e2e replace suite deletes
  # and restores planes); each manifest carries a harness-dataplane label
  # for that.
  local planes=("$@") dp
  [ ${#planes[@]} -gt 0 ] || planes=("${DATA_PLANES[@]}")
  kubectl --context "$MGMT_CTX" wait --for=condition=Established \
    crd/dataplanes.etcd-multicluster.managed.openshift.io --timeout=60s >/dev/null
  for dp in "${planes[@]}"; do
    # The Dataplane webhook answers only once the freshly restarted
    # operator pod is reachable through the Service; a call in the first
    # seconds can hit the apiserver's 10s webhook timeout (seen on every
    # clean-slate deploy in the #8 run), so admission is retried.
    wait_for "Dataplane $dp admitted" 120 kubectl --context "$MGMT_CTX" apply \
      -f "$ROOT/harness/manifests/dataplanes.yaml" -l "harness-dataplane=$dp"
    wait_for "Dataplane $dp Ready" 120 bash -c "
      [ \"\$(kubectl --context $MGMT_CTX get dataplane $dp \
          -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
  done
  log "Dataplanes ${planes[*]} registered and Ready"
}

vip() {
  # Render the quorum CR from the template — spec.endpoint must carry the
  # live mgmt node IP, which the checked-in control-operator/ sample cannot, and
  # the operand image/version/delivered rung come from the ladder pin map
  # in lib.sh (#16/#42) — then bring up the VIP and its retarget watch
  # loop (ADR-0022).
  sed -e "s/__VIP_HOST__/$(node_ip mgmt)/" -e "s/__VIP_PORT__/$(quorum_endpoint_port 0)/" \
      -e "s|__ETCD_IMAGE_V0__|$ETCD_IMAGE_V0|" -e "s/__ETCD_VERSION_V0__/$ETCD_VERSION_V0/" \
      -e "s/__ETCD_DELIVERED_V0__/$ETCD_DELIVERED_V0/" \
    "$ROOT/harness/manifests/cluster1.yaml.tpl" > "$ROOT/harness/state/cluster1.yaml"
  log "cluster1 rendered to harness/state/cluster1.yaml (endpoint $(vip_url "$(quorum_endpoint_port 0)"))"
  "$ROOT/harness/vip/vip.sh" up
  if [ -f "$VIP_WATCH_PIDFILE" ] && kill -0 "$(cat "$VIP_WATCH_PIDFILE")" 2>/dev/null \
     && grep -q "vip.sh" "/proc/$(cat "$VIP_WATCH_PIDFILE")/cmdline" 2>/dev/null; then
    log "VIP watch loop already running (pid $(cat "$VIP_WATCH_PIDFILE"))"
  else
    nohup "$ROOT/harness/vip/vip.sh" watch >> "$VIP_WATCH_LOG" 2>&1 &
    log "VIP watch loop started (pid $!)"
  fi
}

case "$CMD" in
  all)         cert_manager; rbac; operators; dataplanes; vip ;;
  cert-manager) cert_manager ;;
  rbac)        rbac ;;
  operators)   operators ;;
  dataplanes)  dataplanes "$@" ;;
  vip)         vip ;;
  *) usage ;;
esac

#!/usr/bin/env bash
# Deploy the fleet software (ADR-0013/0014): cert-manager on mgmt, the
# quorum-control identity + kubeconfig Secrets on mgmt, and both operators
# on their clusters. Run INSIDE the devcontainer.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 all|cert-manager|rbac|operators" >&2; exit 2; }
[ $# -eq 1 ] || usage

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
  for dp in "${DATA_PLANES[@]}"; do
    local ctx; ctx="$(kctx "$dp")"
    kubectl --context "$ctx" apply -k "$ROOT/harness/kustomize/member-operator" >/dev/null
    kubectl --context "$ctx" -n quorum-member-operator-system rollout restart \
      deployment/quorum-member-operator-controller-manager >/dev/null
    kubectl --context "$ctx" -n quorum-member-operator-system rollout status \
      deployment/quorum-member-operator-controller-manager --timeout=180s >/dev/null
  done
  log "member operators ready on ${DATA_PLANES[*]}"

  kubectl --context "$MGMT_CTX" apply -k "$ROOT/harness/kustomize/control-operator" >/dev/null
  kubectl --context "$MGMT_CTX" -n quorum-control-operator-system rollout restart \
    deployment/quorum-control-operator-controller-manager >/dev/null
  kubectl --context "$MGMT_CTX" -n quorum-control-operator-system rollout status \
    deployment/quorum-control-operator-controller-manager --timeout=180s >/dev/null

  # The validating webhook (ADR-0018) only serves once cert-manager has
  # injected the CA into its configuration.
  wait_for "webhook CA injected" 120 bash -c "
    [ -n \"\$(kubectl --context $MGMT_CTX get validatingwebhookconfiguration \
        quorum-control-operator-validating-webhook-configuration \
        -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)\" ]"
  log "control operator ready on mgmt (webhook live)"
}

case "$1" in
  all)         cert_manager; rbac; operators ;;
  cert-manager) cert_manager ;;
  rbac)        rbac ;;
  operators)   operators ;;
  *) usage ;;
esac

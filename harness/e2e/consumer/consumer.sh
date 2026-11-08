#!/usr/bin/env bash
# Consumer for #17: run a second kube-apiserver on the mgmt node whose
# only storage is the quorum, reached through the single stable VIP
# (ADR-0022). Renders the static-pod template (the node's own
# kube-apiserver manifest with the etcd client surface rewired), copies
# it and the quorum client cert/key/CA onto the node, and waits for
# durable evidence that the consumer is writing through the VIP: its
# bootstrap data appearing under /registry-quorum17, read back through
# the same endpoint. (AlwaysAllow disables anonymous auth on this
# apiserver, so /readyz cannot gate an anonymous poll and the template
# ships no kubelet probes — the harness is this pod's health manager;
# /readyz answers authenticated requests.) The kubelet (re)starts the
# pod when the manifest file changes — the same recovery path as plane
# recovery (M11). Run INSIDE the devcontainer.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

MGMT_NODE="mgmt${KIND_NODE_SUFFIX}"
CONSUMER_NAME="kube-apiserver-quorum17"
# Must match --secure-port (and the named probe port) in the template;
# the node's own apiserver owns 6443.
CONSUMER_PORT=6444
NODE_MANIFEST_DIR="/etc/kubernetes/manifests"
NODE_CERT_DIR="/etc/quorum-client"
RENDERED="$ROOT/harness/state/$CONSUMER_NAME.yaml" # gitignored, like quorum1.yaml

# 1. Render the manifest with the live VIP address.
sed -e "s/__VIP_HOST__/$(vip_host)/" -e "s/__VIP_PORT__/$VIP_PORT/" \
  "$ROOT/harness/e2e/consumer/kube-apiserver.yaml.tpl" > "$RENDERED"
log "rendered $CONSUMER_NAME: --etcd-servers=$(vip_url)"

# 2. Quorum client cert/key/CA onto the node; the template mounts
# $NODE_CERT_DIR (hostPath) into the pod for the etcd client flags.
CERTDIR="$(client_cert_dir)"
podman exec "$MGMT_NODE" mkdir -p "$NODE_CERT_DIR"
podman cp "$CERTDIR/ca.crt"  "$MGMT_NODE:$NODE_CERT_DIR/ca.crt"
podman cp "$CERTDIR/tls.crt" "$MGMT_NODE:$NODE_CERT_DIR/tls.crt"
podman cp "$CERTDIR/tls.key" "$MGMT_NODE:$NODE_CERT_DIR/tls.key"
log "client certs installed on $MGMT_NODE:$NODE_CERT_DIR"

# 3. Install the manifest; the kubelet picks it up and starts the pod.
podman cp "$RENDERED" "$MGMT_NODE:$NODE_MANIFEST_DIR/$CONSUMER_NAME.yaml"
log "manifest installed on $MGMT_NODE:$NODE_MANIFEST_DIR/$CONSUMER_NAME.yaml"

# 4. Wait for durable evidence that the consumer is writing through the
# VIP: keys under its --etcd-prefix in the quorum, read back through
# the same VIP. The consumer's only storage is the VIP, so keys under
# the prefix can only have arrived through the endpoint.
deadline=$(( $(date +%s) + 300 ))
while true; do
  keys="$(etcd_client "$CERTDIR" "$(vip_url)" get /registry-quorum17 --prefix --keys-only 2>/dev/null | wc -l || true)"
  if [ "${keys:-0}" -gt 0 ]; then
    break
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    fail "no keys under /registry-quorum17 through $(vip_url) within 300s — \
check: kubectl --context $(kctx mgmt) -n kube-system describe pod $CONSUMER_NAME-$MGMT_NODE"
  fi
  sleep 2
done
rm -rf "$CERTDIR"
log "consumer writing through the VIP: $keys keys under /registry-quorum17 ($(vip_url))"

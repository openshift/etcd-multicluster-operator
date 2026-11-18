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
# recovery (M11). Run INSIDE the devcontainer. Constants and teardown
# live in ../lib.sh, shared with the consumer e2e suite.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

# 1. Render the manifest with the quorum's published endpoint. The port is
# the operator's pick (#36, ADR-0043), read from status.endpoint, never
# computed here.
VIP_URL="$(quorum_endpoint "$QUORUM_NAMESPACE" "$QUORUM_NAME")"
sed -e "s|__ETCD_SERVERS__|$VIP_URL|" \
  "$ROOT/harness/e2e/consumer/kube-apiserver.yaml.tpl" > "$CONSUMER_RENDERED"
log "rendered $CONSUMER_NAME: --etcd-servers=$VIP_URL"

# 2. Quorum client cert/key/CA onto the node; the template mounts
# $CONSUMER_CERT_DIR (hostPath) into the pod for the etcd client flags.
CERTDIR="$(client_cert_dir)"
podman exec "$MGMT_NODE" mkdir -p "$CONSUMER_CERT_DIR"
podman cp "$CERTDIR/ca.crt"  "$MGMT_NODE:$CONSUMER_CERT_DIR/ca.crt"
podman cp "$CERTDIR/tls.crt" "$MGMT_NODE:$CONSUMER_CERT_DIR/tls.crt"
podman cp "$CERTDIR/tls.key" "$MGMT_NODE:$CONSUMER_CERT_DIR/tls.key"
log "client certs installed on $MGMT_NODE:$CONSUMER_CERT_DIR"

# 3. Install the manifest atomically: cp to a dotfile the kubelet
# ignores, then rename into place. A direct cp onto the live manifest
# is read mid-write as an empty file and the kubelet needlessly kills
# and recreates the static pod on every bring-up.
podman cp "$CONSUMER_RENDERED" "$MGMT_NODE:$CONSUMER_MANIFEST_DIR/.$CONSUMER_NAME.yaml.part"
podman exec "$MGMT_NODE" mv "$CONSUMER_MANIFEST_DIR/.$CONSUMER_NAME.yaml.part" \
  "$CONSUMER_MANIFEST_DIR/$CONSUMER_NAME.yaml"
log "manifest installed on $MGMT_NODE:$CONSUMER_MANIFEST_DIR/$CONSUMER_NAME.yaml"

# 4. Wait for the consumer to be up and writing through the VIP. The
# kubelet must have the static pod Running — a cold boot takes seconds,
# and the keys under /registry-quorum17 persist across runs, so they
# alone cannot gate a re-run — and /readyz must answer an authenticated
# request (AlwaysAllow disables anonymous auth on this apiserver). The
# durable evidence, keys under the --etcd-prefix read back through the
# same VIP, is asserted last: the consumer's only storage is the VIP,
# so keys under the prefix can only have arrived through the endpoint.
wait_for "consumer static pod Running" 300 bash -c "
  [ \"\$(kubectl --context $(kctx mgmt) -n kube-system get pod $CONSUMER_NAME-$MGMT_NODE \
      -o jsonpath='{.status.phase}')\" = Running ]"
ADMINS="$(consumer_admin_certs)"
wait_for "consumer /readyz ok (authenticated)" 300 consumer_readyz "$ADMINS"
rm -rf "$ADMINS"
deadline=$(( $(date +%s) + 300 ))
while true; do
  keys="$(etcd_client "$CERTDIR" "$VIP_URL" get /registry-quorum17 --prefix --keys-only 2>/dev/null | wc -l || true)"
  if [ "${keys:-0}" -gt 0 ]; then
    break
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    fail "no keys under /registry-quorum17 through $VIP_URL within 300s — \
check: kubectl --context $(kctx mgmt) -n kube-system describe pod $CONSUMER_NAME-$MGMT_NODE"
  fi
  sleep 2
done
rm -rf "$CERTDIR"
log "consumer writing through the VIP: $keys keys under /registry-quorum17 ($VIP_URL)"

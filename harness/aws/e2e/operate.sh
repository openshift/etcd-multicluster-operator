#!/usr/bin/env bash
# AWS fleet e2e: operation — use a launched EtcdCluster the way a consumer
# does (#7): mTLS client with the cluster's client Secret, from a pod on
# dp4 (a plane hosting no member), across the Transit Gateway.
# Usage: operate.sh one|three   (run launch.sh first)
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"
profile "${1:-}"

[ "$(condition_status QuorumHealthy)" = True ] || fail "$NAME is not healthy — run launch.sh $1 first"
N="${#PLANES[@]}"
# Whatever policy launch.sh created the cluster under (cluster, or
# clusterZone), it must still hold before the consumer checks run.
assert_placement "before operation"
ENDPOINTS="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o jsonpath='{.status.endpoints[*]}')"
EPS="${ENDPOINTS// /,}"
# The consumer URL is the one a kube-apiserver would be wired to: the
# operator-resolved fleet NLB listener in status.endpoint (ADR-0031 D1).
VIP="$(status_endpoint)"
[ -n "$VIP" ] || fail "$NAME publishes no status.endpoint — run launch.sh $1 first"
log "consumer endpoint: $VIP (from status.endpoint)"

TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
  kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Client material: the cluster's client Secret on mgmt, copied to dp4.
for k in ca.crt tls.crt tls.key; do
  kc mgmt -n "$QUORUM_NAMESPACE" get secret "$NAME-client-tls" -o jsonpath="{.data.${k//./\\.}}" \
    | base64 -d > "$TMP/$k"
  [ -s "$TMP/$k" ] || fail "client secret $NAME-client-tls lacks $k"
done
kc "$CLIENT_DP" delete namespace "$CLIENT_NS" --ignore-not-found --wait >/dev/null
kc "$CLIENT_DP" create namespace "$CLIENT_NS" >/dev/null
kc "$CLIENT_DP" -n "$CLIENT_NS" create secret generic client-tls \
  --from-file="$TMP/ca.crt" --from-file="$TMP/tls.crt" --from-file="$TMP/tls.key" >/dev/null
kc "$CLIENT_DP" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: etcd-client
  namespace: $CLIENT_NS
spec:
  terminationGracePeriodSeconds: 0
  containers:
  - name: etcdctl
    image: $OPERAND
    command: ["/bin/sh", "-c", "sleep 3600"]
    volumeMounts:
    - {name: certs, mountPath: /certs, readOnly: true}
  volumes:
  - name: certs
    secret: {secretName: client-tls}
YAML
# dp4 keeps no warm node (ADR-0036): the pending client pod makes Karpenter
# launch one, so the wait includes a node launch.
wait_for "client pod Ready on $CLIENT_DP" "$((2 * NODE_LAUNCH_S))" \
  kc "$CLIENT_DP" -n "$CLIENT_NS" wait --for=condition=Ready pod/etcd-client --timeout=5s

# cl <endpoints> <etcdctl args...> — etcdctl in the client pod, client mTLS
cl() {
  local eps="$1"; shift
  kc "$CLIENT_DP" -n "$CLIENT_NS" exec etcd-client -- /usr/bin/etcdctl \
    --endpoints="$eps" --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key "$@"
}

KEY="/eqo/e2e/$NAME"
VAL="v-$(date +%s)"
log "client endpoints: $EPS (from $CLIENT_DP)"

# Checks that need a pipeline are small functions, so assert runs them in
# this shell with cl() in scope.
voters()   { cl "$EPS" member list -w json | jq -e "(.members | length) == $N"; }
txn_cas()  { # swap KEY from VAL to "swapped" only if it still holds VAL
  printf 'value("%s") = "%s"\n\nput %s swapped\n\nput %s lost\n\n' "$KEY" "$VAL" "$KEY" "$KEY" \
    | kc "$CLIENT_DP" -n "$CLIENT_NS" exec -i etcd-client -- /usr/bin/etcdctl \
        --endpoints="$EPS" --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key txn \
    | grep -q SUCCESS
}
delete_key() { [ "$(cl "$EPS" del "$KEY")" = 1 ] && [ -z "$(cl "$EPS" get "$KEY" --print-value-only)" ]; }
no_cert()  { ! kc "$CLIENT_DP" -n "$CLIENT_NS" exec etcd-client -- /usr/bin/etcdctl \
               --endpoints="$VIP" --cacert=/certs/ca.crt --command-timeout=5s get "$KEY"; }
plain_http() { ! kc "$CLIENT_DP" -n "$CLIENT_NS" exec etcd-client -- /usr/bin/etcdctl \
               --endpoints="${VIP/https:/http:}" --command-timeout=5s get "$KEY"; }

# A fresh pool NLB is EndpointReady (its target healthy) before every
# zone's NLB node serves: wait for the VIP to answer steadily before
# asserting through it (#45 L3: the race launch.sh -> operate.sh's
# gap used to hide).
# One answer can come from a ready NLB node and the next from one that is
# not: require 5 consecutive answers (fresh client each, fresh DNS pick).
vip_steady() {
  local _
  for _ in 1 2 3 4 5; do
    cl "$VIP" endpoint health --dial-timeout=3s --command-timeout=5s || return 1
    sleep 1
  done
}
wait_for "the published status.endpoint answers 5 times in a row" 300 vip_steady

# The published consumer URL, not the member list, is what a hosted
# kube-apiserver is wired to; exercise it through the same L4 VIP.
assert "a PUT through the published status.endpoint verifies TLS and succeeds" \
  cl "$VIP" put "$KEY" "$VAL"
got="$(cl "$VIP" get "$KEY" --print-value-only)"
assert "get through the published status.endpoint returns the value (got '$got')" test "$got" = "$VAL"

assert "client sees $N voter(s) over the endpoint list" voters
assert "put through the endpoint list" cl "$EPS" put "$KEY" "$VAL"
got="$(cl "$EPS" get "$KEY" --print-value-only)"
assert "get through the endpoint list returns the value (got '$got')" test "$got" = "$VAL"

# Every member answers a linearizable read of the write — replication
# across the VPCs, one endpoint at a time.
for ep in $ENDPOINTS; do
  got="$(cl "$ep" get "$KEY" --print-value-only)"
  assert "linearizable read of the write via $ep (got '$got')" test "$got" = "$VAL"
done

assert "txn compare-and-swap succeeds" txn_cas
got="$(cl "$EPS" get "$KEY" --print-value-only)"
assert "value after the txn is 'swapped' (got '$got')" test "$got" = swapped
assert "delete removes the key" delete_key
assert "client without a certificate is rejected" no_cert
assert "plain HTTP is rejected" plain_http

finish

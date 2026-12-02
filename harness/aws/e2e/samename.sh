#!/usr/bin/env bash
# AWS fleet e2e: samename — the W2 witness for #54 (ADR-0049).
#
# Two EtcdClusters with the SAME name in two DIFFERENT management
# namespaces, on one shared fleet. Before #54 the quorum name keyed every
# fleet-global object — the plane namespace, the target group and the
# etcdcluster listener tag — so the second quorum would have taken the
# first one's target group and listener over. The fleet identity
# (management cluster, management namespace, name) separates all three.
#
# Shape: two 1-member quorums named eqo-same — one in the suite's
# management namespace, one in a second management namespace this suite
# creates. Asserted:
#   - both healthy with published endpoints, and the endpoints differ;
#   - distinct fleet identities, and each quorum's members live in its own
#     identity's namespace on the planes (never one shared namespace);
#   - distinct target groups (one per identity) and distinct listener
#     (NLB, port) slots;
#   - deleting one leaves the other's members, target group, listener and
#     health untouched — the takeover that motivated #54, witnessed absent.
#
# Usage: samename.sh   (FAILURE_DOMAIN=cluster default; builds and removes
#                       its own quorums)
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

NAME=eqo-same
NS2=samename-w2
NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"
FAILURE_DOMAIN="$(policy_arg "${FAILURE_DOMAIN:-cluster}")"

# present <value> — a non-empty, non-None AWS query answer (nlb.sh's rule;
# defined here so the suite stands alone).
present() { [ -n "$1" ] && [ "$1" != None ]; }

# fleet_id_of <mgmt-namespace> — this quorum's fleet identity. Read while
# the CR lives; held by the caller across the deletion acts.
fleet_id_of() {
  kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$1" \
    get etcdcluster "$NAME" -o jsonpath='{.status.fleet.id}' 2>/dev/null || true
}

apply_quorum() { # <mgmt-namespace>
  kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$1" apply -f - >/dev/null <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $NAME
  namespace: $1
  labels:
    harness-quorum: "true"
spec:
  members: 1
  image: $OPERAND
  deliveredVersion: "$OPERAND_DELIVERED_VERSION"
  failureDomain: $FAILURE_DOMAIN
  endpoint:
    provider: aws-nlb
YAML
}

delete_quorum() { # <mgmt-namespace>
  kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$1" \
    delete etcdcluster "$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

wait_healthy() { # <mgmt-namespace>
  wait_for "$NAME in $1 QuorumHealthy=True" "$((5 * NODE_LAUNCH_S))" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n '$1' get etcdcluster $NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
}

# --- clean slate: neither namespace holds a same-name quorum ----------------
for ns in "$QUORUM_NAMESPACE" "$NS2"; do
  if kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$ns" \
      get etcdcluster "$NAME" >/dev/null 2>&1; then
    # The CR is about to go; nothing else here needs its identity first —
    # the residue sweep below is label-driven, so it needs no report.
    delete_quorum "$ns"
  fi
done
for ns in "$QUORUM_NAMESPACE" "$NS2"; do
  wait_for "prior $NAME in $ns removed" 300 bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n '$ns' get etcdcluster '$NAME' 2>/dev/null"
done
# Sweep any identity namespaces a crashed prior run left (labelled, so
# enumerable without the CR): only this suite's quorum name, on every plane.
for dp in "${DPS[@]}"; do
  for fn in $(kubectl --kubeconfig "$KCFG" --context "$FLEET-$dp" get ns \
      -l "etcd-multicluster.managed.openshift.io/quorum-name=$NAME" \
      -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    kubectl --kubeconfig "$KCFG" --context "$FLEET-$dp" delete namespace "$fn" --wait=false >/dev/null 2>&1 || true
  done
  wait_for "prior $NAME plane namespaces gone on $dp" 300 bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get ns \
        -l 'etcd-multicluster.managed.openshift.io/quorum-name=$NAME' 2>/dev/null | grep -q ."
done
kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" create namespace "$NS2" --dry-run=client \
  -o yaml | kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" apply -f - >/dev/null

# --- Act 1: both quorums, same name, different management namespaces --------
log "creating $NAME in $QUORUM_NAMESPACE and in $NS2 (same name, two hubs)"
apply_quorum "$QUORUM_NAMESPACE"
apply_quorum "$NS2"
wait_healthy "$QUORUM_NAMESPACE"
wait_healthy "$NS2"
wait_endpoint_ready 600   # quorum A's endpoint (NAME keys the lib's helpers)
FID_A="$(fleet_id_of "$QUORUM_NAMESPACE")"
FID_B="$(fleet_id_of "$NS2")"

assert "both quorums publish a fleet identity" test -n "$FID_A" -a -n "$FID_B"
assert "the two same-named quorums carry DISTINCT fleet identities" test "$FID_A" != "$FID_B"

EP_A="$(quorum_endpoint "$NAME")"
EP_B="$(kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$NS2" \
  get etcdcluster "$NAME" -o jsonpath='{.status.endpoint}')"
assert "both publish an endpoint" test -n "$EP_A" -a -n "$EP_B"
assert "the two endpoints differ (a listener each, not a shared one)" test "$EP_A" != "$EP_B"

# Members live in each identity's own namespace on the planes, never one
# shared namespace: enumerate each quorum's member by its own status.
member_ns() { # <mgmt-namespace> — the plane namespace its member was
              # projected into. The Member is looked up IN the quorum's
              # fleet-identity namespace, never with -A: two same-named
              # quorums can legitimately place same-named members on one
              # plane, and -A matches both, concatenating their
              # namespaces in the jsonpath output (found live in run 5
              # of the #54 chain). The lookup succeeds iff the operator
              # projected this quorum's member into its identity.
  local dp m fid
  fid="$(fleet_id_of "$1")"
  [ -n "$fid" ] || return 0
  dp="$(kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$1" get etcdcluster "$NAME" \
    -o jsonpath='{.status.placement.current[0].name}')"
  m="$(kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$1" get etcdcluster "$NAME" \
    -o jsonpath='{.status.placement.current[0].member}')"
  kubectl --kubeconfig "$KCFG" --context "$FLEET-$dp" -n "$fid" get member "$m" \
    -o jsonpath='{.metadata.namespace}' 2>/dev/null || true
}
NS_A="$(member_ns "$QUORUM_NAMESPACE")"
NS_B="$(member_ns "$NS2")"
assert "quorum A's member lives in its identity's namespace ($FID_A)" test "$NS_A" = "$FID_A"
assert "quorum B's member lives in its identity's namespace ($FID_B)" test "$NS_B" = "$FID_B"
assert "the two members live in DISTINCT plane namespaces" test "$NS_A" != "$NS_B"

# One target group per identity, both real, and distinct listener slots.
TG_A="$(awsx elbv2 describe-target-groups --names "$FID_A-tg" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
TG_B="$(awsx elbv2 describe-target-groups --names "$FID_B-tg" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
assert "quorum A has its own target group ($FID_A-tg)" present "$TG_A"
assert "quorum B has its own target group ($FID_B-tg)" present "$TG_B"
assert "the two target groups differ" test "$TG_A" != "$TG_B"

SLOT_A="$("$NLB" slot "$NAME" 2>/dev/null | head -1 || true)"
SLOT_B="$(QUORUM_NAMESPACE="$NS2" "$NLB" slot "$NAME" 2>/dev/null | head -1 || true)"
assert "each identity holds its own listener slot" bash -c "
  [ -n '$SLOT_A' ] && [ -n '$SLOT_B' ] && [ '$SLOT_A' != '$SLOT_B' ]"

# --- Act 2: deleting one leaves the other untouched -------------------------
log "deleting $NAME in $NS2 — quorum A must not notice"
# B's identity and slot, held before the delete for the residue checks.
FID_B_HELD="$FID_B"
SLOT_B_HELD="$SLOT_B"
delete_quorum "$NS2"
wait_for "$NAME in $NS2 removed (finalizer retired its listener and TG)" \
  "$((5 * NODE_LAUNCH_S))" bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n '$NS2' get etcdcluster '$NAME' 2>/dev/null"

# B's residue is gone: its plane namespace and its target group.
for dp in "${DPS[@]}"; do
  assert "B's plane namespace $FID_B_HELD gone on $dp" bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace '$FID_B_HELD' 2>/dev/null"
done
TG_B_GONE="$(awsx elbv2 describe-target-groups --names "$FID_B_HELD-tg" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
assert "B's target group is retired" bash -c "! present '$TG_B_GONE'"

# A is untouched: still healthy, members present, TG and slot unchanged.
assert "quorum A is still healthy after B's deletion" wait_healthy "$QUORUM_NAMESPACE"
assert "quorum A's member still lives in its namespace" test "$(member_ns "$QUORUM_NAMESPACE")" = "$FID_A"
TG_A_AFTER="$(awsx elbv2 describe-target-groups --names "$FID_A-tg" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
assert "quorum A's target group is unchanged" test "$TG_A_AFTER" = "$TG_A"
SLOT_A_AFTER="$("$NLB" slot "$NAME" 2>/dev/null | head -1 || true)"
assert "quorum A's listener slot is unchanged" test "$SLOT_A_AFTER" = "$SLOT_A"
"$NLB" wait "$NAME" >/dev/null
assert "quorum A's target is still healthy" bash -c "
  s=\"\$(aws --profile '$AWS_PROFILE' --region '$AWS_REGION' elbv2 describe-target-health \
      --target-group-arn '$TG_A' --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)\"
  [ -n \"\$s\" ] && ! echo \"\$s\" | tr '\t' '\n' | grep -qv '^healthy$'"

# --- cleanup -----------------------------------------------------------------
delete_quorum "$QUORUM_NAMESPACE"
wait_for "$NAME in $QUORUM_NAMESPACE removed" "$((5 * NODE_LAUNCH_S))" bash -c "
  ! kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n '$QUORUM_NAMESPACE' get etcdcluster '$NAME' 2>/dev/null"
for dp in "${DPS[@]}"; do
  wait_for "A's plane namespace $FID_A gone on $dp" 300 bash -c "
    ! kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get namespace '$FID_A' 2>/dev/null"
done
kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" delete namespace "$NS2" --wait=false >/dev/null 2>&1 || true

finish

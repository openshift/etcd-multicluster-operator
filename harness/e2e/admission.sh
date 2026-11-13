#!/usr/bin/env bash
# E2E suite: admission — the member operator's validating webhook (ADR-0037)
# denies in-place corruption of a projected Member and admits exactly the
# writes the control operator legitimately makes (#41). Runs against the
# quorum e2e-create leaves.
#
# Every DENIED assertion patches the live member cluster1-dp1 and is
# side-effect-free by construction: admission rejects the write, nothing
# lands, the control operator never sees it. Every ADMITTED mutation that
# would actually land (advertisement replacement, delete) runs on a scratch
# Member in a scratch namespace instead — the scratch form the plan
# prescribes for the delete — because a replaced advertisement on the live
# member races the control operator's own reconcile down the re-advertise
# path (ADR-0036 D11) and disturbs the quorum the later suites need.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
DP="dp1"
DCTX="$(kctx "$DP")"
MEMBER="$QUORUM_NAME-$DP" # cluster1-dp1, the member e2e-create leaves

# rejected <description> <expected-message-substring> <command...> — PASS
# iff the command fails AND its output names the substring: an admission
# denial is proven by both the failure and the webhook's message, not by
# the failure alone (a CRD or connection error would fail too).
rejected() {
  local desc="$1" want="$2"; shift 2
  local out=""
  if out="$("$@" 2>&1)"; then
    printf 'FAIL  %s (unexpectedly accepted)\n' "$desc"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  elif printf '%s' "$out" | grep -q "$want"; then
    printf 'PASS  %s\n' "$desc"
  else
    printf 'FAIL  %s (denied without naming %q)\n' "$desc" "$want"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}

# Preconditions: the quorum's member exists and the webhook the operator
# serves is actually live on the plane (deploy.sh waited for this).
wait_for "$MEMBER exists on $DP" 300 \
  kubectl --context "$DCTX" -n "$QUORUM_NAME" get member "$MEMBER"
assert "the ValidatingWebhookConfiguration carries the operator's caBundle" bash -c "
  [ -n \"\$(kubectl --context $DCTX get validatingwebhookconfiguration \
      etcd-multicluster-member-operator-validating-webhook-configuration \
      -o jsonpath='{.webhooks[0].clientConfig.caBundle}')\" ]"

# --- denied: in-place corruption of the live member -------------------------
# Image mutations are the plane-side downgrade guard: Member carries no
# etcdVersion (#41's corrected premise) — the version rides the digest, and
# the ladder rungs in lib.sh give two digests different from the live one.
rejected "patching spec.image on $MEMBER is denied (message names spec.image)" \
  "spec.image is immutable" \
  kubectl --context "$DCTX" -n "$QUORUM_NAME" patch member "$MEMBER" --type=merge \
    -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V2\"}}"
rejected "patching spec.image to a different digest is denied (the downgrade class)" \
  "spec.image is immutable" \
  kubectl --context "$DCTX" -n "$QUORUM_NAME" patch member "$MEMBER" --type=merge \
    -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V3\"}}"
rejected "patching spec.dataDir on $MEMBER is denied" \
  "spec.dataDir is immutable" \
  kubectl --context "$DCTX" -n "$QUORUM_NAME" patch member "$MEMBER" --type=merge \
    -p "{\"spec\":{\"dataDir\":\"/var/lib/kubelet/etcd-multicluster/$QUORUM_NAME/elsewhere\"}}"
# A JSON merge patch with null removes the field — the omitzero shape means
# "cleared", which the grammar rejects (an empty {} would die in CRD
# validation first and prove nothing about the webhook).
rejected "clearing spec.advertisement on $MEMBER is denied" \
  "spec.advertisement may be replaced" \
  kubectl --context "$DCTX" -n "$QUORUM_NAME" patch member "$MEMBER" --type=merge \
    -p '{"spec":{"advertisement":null}}'
assert "none of the denied writes landed ($MEMBER still runs $ETCD_IMAGE_V1)" bash -c "
  [ \"\$(kubectl --context $DCTX -n $QUORUM_NAME get member $MEMBER \
      -o jsonpath='{.spec.image}')\" = '$ETCD_IMAGE_V1' ]"

# --- admitted: control's own re-publish of the live member ------------------
LIVE="$(mktemp /tmp/quorum-admission-member-XXXXXX.json)"
trap 'rm -f "$LIVE"' EXIT
kubectl --context "$DCTX" -n "$QUORUM_NAME" get member "$MEMBER" -o json > "$LIVE"
assert "re-applying the unmodified live object is admitted (control's re-publish path)" \
  kubectl --context "$DCTX" -n "$QUORUM_NAME" apply -f "$LIVE"

# --- admitted mutations run on a scratch Member, not the quorum -------------
# The scratch Member satisfies the projection contract (namespace is the
# quorum, name is the member), so it also proves the create rule. The
# member operator gives it a Service and a gated pod that never starts
# (no bootstrap, no TLS secrets) — nothing joins anything.
SCRATCH_NS="admission-e2e"
SCRATCH="admission-e2e-scratch"
kubectl --context "$DCTX" create namespace "$SCRATCH_NS" >/dev/null 2>&1 || true
kubectl --context "$DCTX" -n "$SCRATCH_NS" apply -f - >/dev/null <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Member
metadata:
  name: $SCRATCH
spec:
  quorumName: $SCRATCH_NS
  memberName: $SCRATCH
  image: $ETCD_IMAGE_V1
  dataDir: /var/lib/kubelet/etcd-multicluster/$SCRATCH_NS/$SCRATCH
  clientPort: 2379
  peerPort: 2380
  tls:
    caSecretName: $SCRATCH_NS-ca
    certSecretName: $SCRATCH-tls
EOF
assert "creating a projection-shaped scratch Member is admitted" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" get member "$SCRATCH"

assert "replacing spec.advertisement (the re-advertise shape) is admitted" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" patch member "$SCRATCH" --type=merge \
    -p '{"spec":{"advertisement":{"address":"192.0.2.10","nodeName":"dp1-control-plane"}}}'
assert "replacing spec.advertisement again (the restore shape) is admitted" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" patch member "$SCRATCH" --type=merge \
    -p '{"spec":{"advertisement":{"address":"192.0.2.11","nodeName":"dp1-control-plane"}}}'
rejected "clearing spec.advertisement on the scratch Member is denied" \
  "spec.advertisement may be replaced" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" patch member "$SCRATCH" --type=merge \
    -p '{"spec":{"advertisement":null}}'

# --- delete is not blocked ---------------------------------------------------
# Deleting a Member is the replacement path's own operation; admission must
# not stand in its way. The API call returning is the assertion — the
# cleanup finalizer releases asynchronously afterwards.
assert "deleting the scratch Member is admitted (the delete path is unguarded)" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" delete member "$SCRATCH"
wait_for "scratch Member removed (cleanup finalizer released)" "$CLEANUP_BUDGET_S" \
  bash -c "! kubectl --context $DCTX -n $SCRATCH_NS get member $SCRATCH 2>/dev/null"
kubectl --context "$DCTX" delete namespace "$SCRATCH_NS" >/dev/null
wait_for "scratch namespace gone" 120 \
  bash -c "! kubectl --context $DCTX get namespace $SCRATCH_NS 2>/dev/null"

# The suite must leave the quorum exactly as it found it.
assert "the quorum is still healthy after the admission probe" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

finish

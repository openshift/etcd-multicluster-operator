#!/usr/bin/env bash
# E2E suite: admission — the member operator's validating webhook (ADR-0037)
# denies in-place corruption of a projected Member and admits exactly the
# writes the control operator legitimately makes (#41). Runs against the
# quorum e2e-create leaves.
#
# Every DENIED assertion patches the live dp1 member (read from
# status.placement.current — its name is not its plane, ND11) and is
# side-effect-free by construction: admission rejects the write, nothing
# lands, the control operator never sees it. Every ADMITTED mutation that
# would actually land (create, advertisement replacement, delete) runs on
# a scratch Member in a scratch namespace instead — the scratch form the
# plan prescribes for the delete — because a replaced advertisement on the
# live member races the control operator's own reconcile down the
# re-advertise path (ADR-0036 D11) and disturbs the quorum the later
# suites need.
#
# The scratch Member is DERIVED from the live one, never hand-written: the
# live spec copied verbatim (image, ports, TLS names, the CRD-required
# bootstrap fields), with only the identity changed — metadata.name and
# namespace, memberName, quorumName — plus the dataDir, which embeds the
# quorum and member names and must follow them: a scratch Member keeping
# the live dataDir would have its cleanup finalizer wipe the LIVE member's
# data directory (cleanup.go mounts spec.dataDir on the advertised node).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
DP="dp1"
DCTX="$(kctx "$DP")"
# A member's name is not its plane (ND11, #42): the member e2e-create
# leaves on dp1 carries the control operator's -a/-b suffix, so it is
# read from status.placement.current, never derived from the plane name.
MEMBER="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath="{.status.placement.current[?(@.name==\"$DP\")].member}")"
[ -n "$MEMBER" ] || fail "no member placed on $DP (status.placement.current)"
SCRATCH_NS="admission-e2e"
SCRATCH="admission-e2e-scratch"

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
assert "none of the denied writes landed ($MEMBER still runs $ETCD_IMAGE_V0)" bash -c "
  [ \"\$(kubectl --context $DCTX -n $QUORUM_NAME get member $MEMBER \
      -o jsonpath='{.spec.image}')\" = '$ETCD_IMAGE_V0' ]"

# --- admitted: control's own re-publish of the live member ------------------
LIVE="$(mktemp /tmp/quorum-admission-member-XXXXXX.json)"
SCRATCH_JSON="$(mktemp /tmp/quorum-admission-scratch-XXXXXX.json)"
scratch_down() { # best-effort, safe in an EXIT trap: remove the temp files
  # and initiate the scratch namespace delete without waiting, so a failed
  # run leaves nothing behind; on a passing run the inline teardown below
  # has already removed the namespace and this is a no-op.
  rm -f "$LIVE" "$SCRATCH_JSON"
  kubectl --context "$DCTX" delete namespace "$SCRATCH_NS" --ignore-not-found --wait=false \
    >/dev/null 2>&1 || true
}
trap scratch_down EXIT
kubectl --context "$DCTX" -n "$QUORUM_NAME" get member "$MEMBER" -o json > "$LIVE"
assert "re-applying the unmodified live object is admitted (control's re-publish path)" \
  kubectl --context "$DCTX" -n "$QUORUM_NAME" apply -f "$LIVE"

# --- admitted mutations run on a scratch Member, not the quorum -------------
# Idempotent slate: a failed previous run may have left the scratch objects
# behind; clear them before deriving anew (the quorum's objects are never
# touched).
if kubectl --context "$DCTX" -n "$SCRATCH_NS" get member "$SCRATCH" >/dev/null 2>&1; then
  log "deleting leftover scratch Member from a previous run"
  kubectl --context "$DCTX" -n "$SCRATCH_NS" delete member "$SCRATCH" --wait=false >/dev/null
  wait_for "leftover scratch Member removed (cleanup finalizer released)" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context $DCTX -n $SCRATCH_NS get member $SCRATCH 2>/dev/null"
fi
# A crash between the member delete and the namespace delete of an earlier
# run can leave the namespace terminating; wait that out (or its
# disappearance) before (re)creating, so the derived Member has an active
# namespace to land in.
wait_for "scratch namespace gone or active" 180 bash -c "
  ! kubectl --context $DCTX get namespace $SCRATCH_NS >/dev/null 2>&1 ||
  [ \"\$(kubectl --context $DCTX get namespace $SCRATCH_NS \
      -o jsonpath='{.status.phase}')\" = Active ]"
kubectl --context "$DCTX" create namespace "$SCRATCH_NS" >/dev/null 2>&1 || true

# Derive the scratch Member from the live one: spec verbatim, identity
# renamed, status dropped. The dataDir rewrite rewrites the two trailing
# path segments (quorum, member) the way DefaultDataDir builds them.
LIVE_DATADIR="$(kubectl --context "$DCTX" -n "$QUORUM_NAME" get member "$MEMBER" -o jsonpath='{.spec.dataDir}')"
kubectl --context "$DCTX" -n "$QUORUM_NAME" get member "$MEMBER" -o json | jq \
  --arg ns "$SCRATCH_NS" --arg name "$SCRATCH" '
  .metadata = {name: $name, namespace: $ns}
  | .spec.memberName = $name
  | .spec.quorumName = $ns
  | .spec.dataDir |= sub("/[^/]+/[^/]+$"; "/" + $ns + "/" + $name)
  | del(.status)' > "$SCRATCH_JSON"
# The dataDir guard is the safety line of this fixture: a scratch Member
# whose dataDir still aliases the live member's would have its cleanup
# finalizer wipe the live member's data.
[ -z "$LIVE_DATADIR" ] || [ "$(jq -r .spec.dataDir "$SCRATCH_JSON")" = "${LIVE_DATADIR%/*/*}/$SCRATCH_NS/$SCRATCH" ] \
  || fail "scratch dataDir does not follow the scratch names (live: $LIVE_DATADIR)"
kubectl --context "$DCTX" -n "$SCRATCH_NS" apply -f "$SCRATCH_JSON" >/dev/null
assert "creating the derived scratch Member is admitted" \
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
# not stand in its way. --wait=false keeps the assertion about admission
# (the request returning), not the asynchronous cleanup finalizer.
assert "deleting the scratch Member is admitted (the delete path is unguarded)" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" delete member "$SCRATCH" --wait=false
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

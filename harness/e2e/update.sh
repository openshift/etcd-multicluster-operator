#!/usr/bin/env bash
# E2E suite: update — flip the operand image (3.5.35 -> 3.6.16) under a
# continuous writer and assert availability is maintained (M5 gate).
# Requires a healthy quorum1 (run create.sh first).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
OLD_IMAGE="kind-registry:5000/etcd-member:${ETCD_IMAGE_V1}"
NEW_IMAGE="kind-registry:5000/etcd-member:${ETCD_IMAGE_V2}"

# Preconditions: quorum healthy on the old image.
wait_for "quorum1 healthy on ${ETCD_IMAGE_V1}" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdquorum $QUORUM_NAME \
      -o jsonpath='{.status.appliedImage}')\" = '$OLD_IMAGE' ]"

CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdquorum "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"

# Membership invariance baseline.
BEFORE_IDS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json | jq -r '.members[].id' | sort | tr '\n' ',')"

# Continuous writer: puts a counter with retries; counts hard failures.
RESULTS="$(mktemp /tmp/quorum-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$ENDPOINTS" "$RESULTS" &
WRITER_PID=$!
trap 'kill -TERM $WRITER_PID 2>/dev/null || true' EXIT
log "writer started (pid $WRITER_PID)"

# Flip the image.
log "patching spec.image -> ${ETCD_IMAGE_V2}"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdquorum "$QUORUM_NAME" --type merge \
  -p "{\"spec\":{\"image\":\"$NEW_IMAGE\"}}" >/dev/null

# Wait for the roll to complete (per-member gate is 180s inside control).
wait_for "appliedImage=${ETCD_IMAGE_V2}" 600 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdquorum $QUORUM_NAME \
      -o jsonpath='{.status.appliedImage}')\" = '$NEW_IMAGE' ]"
wait_for "QuorumHealthy=True on ${ETCD_IMAGE_V2}" 120 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdquorum $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

# Stop the writer and collect results.
kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2)"
FAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2)"
LAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2)"
log "writer finished: writes=${WRITES:-0} failures=${FAILURES:-unknown} last=${LAST:-?}"

# --- assertions -----------------------------------------------------------
assert "writer made progress (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 10
assert "write failures bounded (got ${FAILURES:-unknown})" bash -c "[ '${FAILURES:-99}' -le 3 ]"

FINAL="$(etcd_client "$CERTDIR" "$ENDPOINTS" get counter --print-value-only)"
assert "no lost writes: last acknowledged counter durable (got '$FINAL', expected '${LAST:-?}')" \
  test "$FINAL" = "${LAST:-}"

AFTER_IDS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json | jq -r '.members[].id' | sort | tr '\n' ',')"
assert "membership unchanged by the roll" test "$BEFORE_IDS" = "$AFTER_IDS"

VERSIONS="$(etcd_client "$CERTDIR" "https://$(node_ip dp1):12379" endpoint status --cluster -w json)"
expected_version="${ETCD_IMAGE_V2#v}" # etcd reports versions without the tag's v prefix
version_ok="$(echo "$VERSIONS" | jq -r "[.[] | .Status.version] | all(. == \"${expected_version}\")")"
assert "all members report ${expected_version} ($(echo "$VERSIONS" | jq -c '[.[] | .Status.version]'))" \
  test "$version_ok" = "true"

# Downgrade attempts must be rejected at admission (ADR-0018). The
# rejections happen before any pull, so the fabricated major-decrease
# image tag never needs to exist.
MINOR_ERR="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdquorum "$QUORUM_NAME" --type merge \
  -p "{\"spec\":{\"image\":\"kind-registry:5000/etcd-member:${ETCD_IMAGE_V1}\"}}" 2>&1 || true)"
assert "minor downgrade denied at admission" \
  bash -c "echo '$MINOR_ERR' | grep -q 'downgrade from ${ETCD_IMAGE_V2#v} to ${ETCD_IMAGE_V1#v}'"

MAJOR_ERR="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdquorum "$QUORUM_NAME" --type merge \
  -p '{"spec":{"image":"kind-registry:5000/etcd-member:v2.0.0"}}' 2>&1 || true)"
assert "major downgrade denied at admission" \
  bash -c "echo '$MAJOR_ERR' | grep -q 'downgrade from ${ETCD_IMAGE_V2#v} to 2.0.0'"

assert "spec.image unchanged after denied downgrades" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdquorum $QUORUM_NAME \
      -o jsonpath='{.spec.image}')\" = '$NEW_IMAGE' ]"

finish

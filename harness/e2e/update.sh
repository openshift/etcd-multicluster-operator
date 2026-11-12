#!/usr/bin/env bash
# E2E suite: update — roll the operand up the origin-etcd ladder
# (4.22/3.6.5 -> 5.0/3.6.13 -> 5.1/3.6.16, the top rung — #27) under a
# continuous writer and assert availability is maintained (M5 gate,
# re-based for #16). Requires a healthy cluster1 (run create.sh first).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"

# Preconditions: quorum healthy on the bottom rung.
wait_for "cluster1 healthy on ${ETCD_VERSION_V1}" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.appliedImage}')\" = '$ETCD_IMAGE_V1' ]"

CERTDIR="$(client_cert_dir)"
ENDPOINTS="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" -o jsonpath='{.status.endpoints[*]}')"

# Membership invariance baseline.
BEFORE_IDS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json | jq -r '.members[].id' | sort | tr '\n' ',')"

# Continuous writer: puts a counter with retries; counts hard failures.
RESULTS="$(mktemp /tmp/quorum-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$CERTDIR" "$ENDPOINTS" "$RESULTS" &
WRITER_PID=$!
trap 'kill -TERM $WRITER_PID 2>/dev/null || true' EXIT
log "writer started (pid $WRITER_PID)"

# roll_to <rung-image> <rung-version> — one ladder rung: flip spec.image
# and spec.etcdVersion together (ADR-0025) and wait out the controlled
# roll (per-member gate is 180s inside control).
roll_to() {
  local image="$1" version="$2"
  log "patching spec.image -> ${image##*@} / etcdVersion -> $version"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
    -p "{\"spec\":{\"image\":\"$image\",\"etcdVersion\":\"$version\"}}" >/dev/null
  wait_for "appliedImage=${image##*@}" 600 bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.appliedImage}')\" = '$image' ]"
  wait_for "QuorumHealthy=True on $version" 120 bash -c "
    [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
        -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
}

# The re-based version path: both rungs of the ladder, ending at the
# top (5.1 / 3.6.16, #27).
roll_to "$ETCD_IMAGE_V2" "$ETCD_VERSION_V2"
roll_to "$ETCD_IMAGE_V3" "$ETCD_VERSION_V3"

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
assert "no lost writes: last acknowledged counter durable (got '$FINAL', >= '${LAST:-?}')" \
  test "$FINAL" -ge "${LAST:-0}"

AFTER_IDS="$(etcd_client "$CERTDIR" "$ENDPOINTS" member list -w json | jq -r '.members[].id' | sort | tr '\n' ',')"
assert_placement "after the rolling updates"
assert "membership unchanged by the rolls" test "$BEFORE_IDS" = "$AFTER_IDS"

VERSIONS="$(etcd_client "$CERTDIR" "$ENDPOINTS" endpoint status --cluster -w json)"
version_ok="$(echo "$VERSIONS" | jq -r "[.[] | .Status.version] | all(. == \"${ETCD_VERSION_V3}\")")"
assert "all members report ${ETCD_VERSION_V3} ($(echo "$VERSIONS" | jq -c '[.[] | .Status.version]'))" \
  test "$version_ok" = "true"

# Downgrade attempts must be rejected at admission (ADR-0018/0025). The
# guard compares spec.etcdVersion, so the denials never reference an
# image and happen before any pull.
MINOR_ERR="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
  -p "{\"spec\":{\"etcdVersion\":\"${ETCD_VERSION_V1}\"}}" 2>&1 || true)"
assert "minor downgrade denied at admission" \
  bash -c "echo '$MINOR_ERR' | grep -q 'downgrade from ${ETCD_VERSION_V3} to ${ETCD_VERSION_V1}'"

MAJOR_ERR="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$QUORUM_NAME" --type merge \
  -p '{"spec":{"etcdVersion":"2.0.0"}}' 2>&1 || true)"
assert "major downgrade denied at admission" \
  bash -c "echo '$MAJOR_ERR' | grep -q 'downgrade from ${ETCD_VERSION_V3} to 2.0.0'"

assert "spec.image unchanged after denied downgrades" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.spec.image}')\" = '$ETCD_IMAGE_V3' ]"
assert "spec.etcdVersion unchanged after denied downgrades" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.spec.etcdVersion}')\" = '${ETCD_VERSION_V3}' ]"

finish

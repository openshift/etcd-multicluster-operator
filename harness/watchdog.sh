#!/usr/bin/env bash
# Opt-in watchdog for unattended runs (ADR-0021 operational notes).
#
# CONTRACT — read before using:
#   The operators reconcile their own failures, and the harness models an
#   external operator driving the fleet. This watchdog is NOT part of
#   that contract. Its only purpose is to keep an unattended run from
#   hanging forever: when it detects a stuck state (a node whose
#   kubeconfig wiring has gone stale, a control operator wedged in
#   error backoff), it remediates so the run can continue — and it
#   RECORDS the intervention. An intervention is a finding to fix in
#   the project codebase, never acceptable steady state.
#
#   Every intervention is appended to harness/state/watchdog.log.
#   `watchdog.sh --report` prints the log and exits NONZERO if any
#   interventions occurred, so an automated run that leaned on the
#   watchdog fails loudly at the end instead of passing silently.
#   `watchdog.sh --clear` empties the log (run --report first).
#
# usage:
#   watchdog.sh [interval-seconds]   monitor + remediate (default 60s)
#   watchdog.sh --report            print interventions; exit 1 if any
#   watchdog.sh --clear             empty the intervention log
set -euo pipefail
source "$(dirname "$0")/lib.sh"

INTERVENTIONS="$ROOT/harness/state/watchdog.log"

case "${1:-}" in
  --report)
    if [ -s "$INTERVENTIONS" ]; then
      echo "WATCHDOG INTERVENTIONS (each is a genuine issue to fix):" >&2
      cat "$INTERVENTIONS" >&2
      exit 1
    fi
    echo "no watchdog interventions recorded"
    exit 0
    ;;
  --clear)
    : > "$INTERVENTIONS"
    echo "intervention log cleared"
    exit 0
    ;;
esac

INTERVAL="${1:-60}"
mkdir -p "$(dirname "$INTERVENTIONS")"
touch "$INTERVENTIONS"
echo "watchdog started (interval ${INTERVAL}s; interventions logged to $INTERVENTIONS)"

wlog() { printf '[%s] %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$INTERVENTIONS" >&2; }

needs_remediation() { # a plane is running-but-unreachable via kubeconfig
  local dp node status
  for dp in "${DATA_PLANES[@]}"; do
    node="${dp}${KIND_NODE_SUFFIX}"
    status="$(podman inspect "$node" --format '{{.State.Status}}' 2>/dev/null || echo missing)"
    if [ "$status" != "running" ]; then
      continue # intentional outage (replace act) or missing node
    fi
    if ! kubectl --context "$(kctx "$dp")" get --raw /readyz >/dev/null 2>&1; then
      echo "$dp: node running but apiserver unreachable (stale kubeconfig)"
      return 0
    fi
  done
  return 1
}

operator_dials_unreachable() { # control operator's own secret path is stale
  kubectl --context "$(kctx mgmt)" -n quorum-control-operator-system \
    logs deployment/quorum-control-operator-controller-manager -c manager --since=10m 2>/dev/null \
    | grep -q "no route to host"
}

while true; do
  trigger=""
  if reason="$(needs_remediation)"; then
    trigger="$reason"
  elif operator_dials_unreachable; then
    trigger="control operator dialing unreachable kubeconfig Secret"
  fi
  if [ -n "$trigger" ]; then
    wlog "INTERVENTION: $trigger — refreshing kubeconfig wiring (clusters.sh create + deploy.sh rbac)"
    "$(dirname "$0")/clusters.sh" create >/dev/null 2>&1
    "$(dirname "$0")/deploy.sh" rbac >/dev/null 2>&1
    if operator_dials_unreachable; then
      wlog "INTERVENTION: restarting control operator to clear error backoff (investigate why it was failing)"
      kubectl --context "$(kctx mgmt)" -n quorum-control-operator-system \
        rollout restart deployment/quorum-control-operator-controller-manager >/dev/null 2>&1
      kubectl --context "$(kctx mgmt)" -n quorum-control-operator-system \
        rollout status deployment/quorum-control-operator-controller-manager --timeout=120s >/dev/null 2>&1
    fi
    wlog "intervention complete — the run continues, but this counts against it: run 'watchdog.sh --report' to fail the suite"
  fi
  sleep "$INTERVAL"
done

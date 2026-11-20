#!/usr/bin/env bash
# FIPS runtime proof (#14, ADR-0033). The operators build on the Red Hat
# Hardened Images Go FIPS builder with the certified Go FIPS 140-3 module
# compiled in; this script proves the *runtime* mode is active, which is the
# half a Dockerfile cannot guarantee (GODEBUG in a pod environment can turn
# it off, and --require-fips turns that into a crash loop rather than a
# silent non-compliant start).
#
#   harness/fips-check.sh                       # the kind fleet
#   harness/fips-check.sh <ctx>:<ns>:<dep> ...  # explicit operator deployments
#
# Reads each operator's own startup log line
#   setup  FIPS 140-3 mode  {"enabled": true, "required": true, "module": "v1.0.0"}
# so the assertion is made against what the process reported, not against
# what the manifest claims. Prints PASS/FAIL per operator and exits nonzero
# on any FAIL. Run inside the devcontainer (kind) or on the host (AWS fleet).
set -euo pipefail

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  echo "usage: $0 [<context>:<namespace>:<deployment> ...]" >&2
  exit 2
fi

if [ $# -gt 0 ]; then
  TARGETS=("$@")
else
  # shellcheck source-path=SCRIPTDIR
  source "$(dirname "$0")/../scripts/lib.sh"
  TARGETS=()
  for dp in "${DATA_PLANES[@]}"; do
    TARGETS+=("$(kctx "$dp"):etcd-multicluster-member-operator:etcd-multicluster-member-operator-controller-manager")
  done
  TARGETS+=("$(kctx mgmt):etcd-multicluster-operator:etcd-multicluster-operator-controller-manager")
fi

FAILURES=0
for t in "${TARGETS[@]}"; do
  ctx="${t%%:*}"; rest="${t#*:}"
  ns="${rest%%:*}"; dep="${rest#*:}"
  printf 'checking %s/%s on %s: ' "$ns" "$dep" "$ctx"

  line=""
  for _ in $(seq 1 12); do
    line="$(kubectl --context "$ctx" -n "$ns" logs "deployment/$dep" -c manager --tail=-1 2>/dev/null \
            | grep -m1 'FIPS 140-3 mode' || true)"
    [ -n "$line" ] && break
    sleep 5
  done

  if [ -z "$line" ]; then
    printf 'FAIL (no FIPS startup line in the pod log — operator not running?)\n'
    FAILURES=$((FAILURES + 1))
  elif printf '%s' "$line" | grep -qE '"enabled": *true'; then
    printf 'PASS  %s\n' "$(printf '%s' "$line" | sed 's/^[^\t]*\t//')"
  else
    printf 'FAIL (FIPS mode not active: %s)\n' "$line"
    FAILURES=$((FAILURES + 1))
  fi
done

if [ "$FAILURES" -gt 0 ]; then
  echo "fips-check: $FAILURES operator(s) without an active FIPS 140-3 mode" >&2
  exit 1
fi
echo "fips-check: every operator reports FIPS 140-3 mode active"

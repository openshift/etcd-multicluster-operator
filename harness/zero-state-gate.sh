#!/usr/bin/env bash
# Zero-state gate (#39): the fleet's zero-state queries and helpers live
# ONLY in harness/aws/e2e/lib.sh. Every creator suite's clean slate and
# tail, the chain runner's EXIT trap and fleet.sh park collapsed onto
# clear_harness_quorums / assert_fleet_zero; this gate fails if a suite
# re-inlines any of the query strings or redefines the helpers, so the
# one-definition rule cannot drift back into per-suite copies.
#
# What it bans outside lib.sh, in harness/aws/e2e/*.sh:
#   - the available-EBS-orphan query (the CSI pvc-name tag filter);
#   - the fleet-wide harness-quorum listing (the kubectl label-selector
#     form `harness-quorum=true`; the YAML label `harness-quorum: "true"`
#     the suites apply is a different string and never matches);
#   - the fleet-wide pvc/pv zero listings;
#   - definitions of the shared zero-state helpers.
#
# Bite-tested: a scratch suite carrying the EBS-orphan query fails the
# gate (see the #39 chunk report). Runs inside the devcontainer
# (make lint).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
E2E="$ROOT/harness/aws/e2e"

hits=0
while IFS= read -r hit; do
  [ -n "$hit" ] || continue
  printf 'zero-state-gate: %s\n' "$hit"
  hits=$((hits + 1))
done < <(grep -nE \
    -e 'Name=tag:kubernetes\.io/created-for/pvc/name' \
    -e 'harness-quorum=true' \
    -e 'get pvc -A --no-headers' \
    -e 'get pv --no-headers' \
    -e '^(clear_harness_quorums|assert_fleet_zero|no_harness_quorums|no_canary_pods|no_orphan_volumes|pool_empty)\(\)' \
    "$E2E"/*.sh 2>/dev/null \
  | grep -v '/lib\.sh:' || true)

if [ "$hits" -gt 0 ]; then
  printf 'zero-state-gate: %d zero-state query/helper(s) outside lib.sh (they live only in harness/aws/e2e/lib.sh)\n' \
    "$hits" >&2
  exit 1
fi
echo "zero-state-gate: the zero-state queries and helpers live only in harness/aws/e2e/lib.sh"

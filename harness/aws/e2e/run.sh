#!/usr/bin/env bash
# AWS fleet e2e: launch -> operate -> stop for each named profile (#7).
# Usage: run.sh one|three [one|three ...]   (default: one three)
# The failure-domain policy (#8) is FAILURE_DOMAIN=cluster|clusterZone in
# the environment (default cluster); launch.sh creates the cluster with it
# and every later step validates whatever policy the cluster carries.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
profiles=("$@")
[ ${#profiles[@]} -gt 0 ] || profiles=(one three)
for p in "${profiles[@]}"; do
  for step in launch operate stop; do
    echo "=== $step $p ==="
    "$dir/$step.sh" "$p"
  done
done

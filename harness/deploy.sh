#!/usr/bin/env bash
# Deploy the fleet software: cert-manager on mgmt, per-dp service accounts
# and kubeconfig secrets on mgmt, CRDs + operators on their clusters
# (ADR-0013/0014). Filled in at M2–M4.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 all|cert-manager|rbac|crds|operators" >&2; exit 2; }
[ $# -eq 1 ] || usage

fail "not implemented yet (lands with milestones M2-M4)"

case "$1" in
  *) usage ;;
esac

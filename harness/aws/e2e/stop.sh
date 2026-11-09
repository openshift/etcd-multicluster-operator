#!/usr/bin/env bash
# AWS fleet e2e: stop — delete the EtcdCluster and assert everything it
# created is gone: member pods and Member objects on every plane, the
# per-cluster namespaces, the Secrets on mgmt, and the member data (#7).
# Usage: stop.sh one|three
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"
profile "${1:-}"

if cluster_exists; then
  for dp in "${PLANES[@]}"; do
    assert "$dp: member pod $(member_pod "$dp") exists before the stop" \
      kc "$dp" -n "$NAME" get pod "$(member_pod "$dp")"
  done
  log "deleting EtcdCluster $NAME"
  START="$(date +%s)"
  teardown_cluster
  log "stopped $(( $(date +%s) - START ))s after delete"
else
  log "$NAME does not exist — checking for leftovers only"
fi

gone() { ! "$@"; }
assert "EtcdCluster $NAME is gone" gone cluster_exists
for dp in "${PLANES[@]}"; do
  assert "$dp: member pod terminated" gone kc "$dp" -n "$NAME" get pod "$(member_pod "$dp")"
  assert "$dp: Member object gone" gone kc "$dp" -n "$NAME" get member "$(member_pod "$dp")"
  assert "$dp: namespace $NAME gone" gone kc "$dp" get namespace "$NAME"
  assert "$dp: no member pod left in any namespace" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pods -A \
        -l etcd-multicluster.managed.openshift.io/cluster=$NAME -o name | wc -l)\" = 0 ]"
done

leftover="$(kc mgmt -n "$QUORUM_NAMESPACE" get secret,certificate,issuer -o name | grep -c "/$NAME-" || true)"
assert "mgmt: no Secret/Certificate/Issuer of $NAME left (got $leftover)" test "$leftover" -eq 0

# hostPath member data outlives the CRs (ADR-0016): nothing in the stop
# removes it, and the kind harness clears it from the harness side
# (clean_member_data). Report what the stop left behind — a NOTE, not an
# assertion, so the gap stays visible — then clear it the same way and
# assert that the clear worked, so the next run starts clean.
for dp in "${PLANES[@]}"; do
  state="$(data_dir_state "$dp")"
  if [ "$state" = present ]; then
    echo "NOTE  $dp: member data dir persists after the stop (ADR-0016); wiping from the harness"
    wipe_data_dir "$dp"
  else
    echo "NOTE  $dp: member data dir already absent after the stop"
  fi
  assert "$dp: member data dir absent after the harness wipe" test "$(data_dir_state "$dp")" = absent
done
finish

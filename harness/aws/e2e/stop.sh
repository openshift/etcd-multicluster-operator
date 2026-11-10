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

# The member operator wipes the member's hostPath data before it releases
# the Member (a finalizer plus a cleaner pod), so by now the namespace is
# gone the data must be too. If it is not, fail — and clear it anyway so
# the next run starts clean.
for dp in "${PLANES[@]}"; do
  state="$(data_dir_state "$dp")"
  log "$dp: member data dir after stop: $state"
  assert "$dp: member data dir removed by the stop" test "$state" = absent
  if [ "$state" = present ]; then wipe_data_dir "$dp"; fi
  # A PVC-backed member's data is a claim (#13): the claim and its bound
  # volume must be gone with the member (reclaim Delete on the class).
  assert "$dp: no data claim of $NAME left" bash -c "
    [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pvc -A -o name 2>/dev/null | grep \"/$NAME-\")\" ]"
  assert "$dp: no PersistentVolume of $NAME left" bash -c "
    [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pv \
        -o jsonpath='{range .items[*]}{.spec.claimRef.namespace}/{.spec.claimRef.name}{\"\n\"}{end}' 2>/dev/null | grep \"^$NAME/\")\" ]"
done
finish

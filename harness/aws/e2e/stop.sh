#!/usr/bin/env bash
# AWS fleet e2e: stop — delete the EtcdCluster and assert everything it
# created is gone: member pods and Member objects on every plane, the
# per-cluster namespaces, the Secrets on mgmt, and the member data (#7):
# claims and volumes on PVC-backed planes, and no hostPath leakage (ADR-0050).
# Usage: stop.sh one|three
#
# Placement is load-aware (#53, ADR-0048): the quorum's members sit on
# whatever planes were least loaded at launch, so the planes and member
# names are SNAPSHOTTED from status.placement.current before the delete
# (once the EtcdCluster is gone, the status that names them is gone with
# it); without a standing cluster the snapshot falls back to every data
# plane. The leftover checks themselves — namespaces, member pods,
# claims and volumes — run across EVERY data plane, placed or not.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"
profile "${1:-}"

# STOP_ROWS — "<plane> <member>" per settled member, snapshotted before
# the delete. Member names carry the -a/-b suffix (ND11) and are not
# derivable from the plane; the plane set is not the profile's names.
STOP_ROWS=()
if cluster_exists; then
  mapfile -t STOP_ROWS < <(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" \
    -o jsonpath='{range .status.placement.current[*]}{.name}{" "}{.member}{"\n"}{end}' 2>/dev/null || true)
fi
if [ "${#STOP_ROWS[@]}" -eq 0 ]; then
  for dp in "${DATA_PLANES[@]}"; do STOP_ROWS+=("$dp "); done
fi

if cluster_exists; then
  for row in "${STOP_ROWS[@]}"; do
    read -r dp member <<< "$row"
    [ -n "$member" ] || continue
    assert "$dp: member pod $member exists before the stop" \
      kc "$dp" -n "$(fleet_ns_of)" get pod "$member"
  done
  STOP_PLANES="$(printf '%s\n' "${STOP_ROWS[@]}" | cut -d' ' -f1 | paste -sd' ' -)"
  log "deleting EtcdCluster $NAME (placed on: $STOP_PLANES)"
  START="$(date +%s)"
  teardown_cluster
  log "stopped $(( $(date +%s) - START ))s after delete"
else
  log "$NAME does not exist — checking for leftovers only"
fi

gone() { ! "$@"; }
assert "EtcdCluster $NAME is gone" gone cluster_exists
for row in "${STOP_ROWS[@]}"; do
  read -r dp member <<< "$row"
  [ -n "$member" ] || continue
  assert "$dp: member pod $member terminated" gone kc "$dp" -n "$(fleet_ns_of)" get pod "$member"
  assert "$dp: Member object $member gone" gone kc "$dp" -n "$(fleet_ns_of)" get member "$member"
done
for dp in "${DATA_PLANES[@]}"; do
  assert "$dp: namespace $NAME gone" gone kc "$dp" get namespace "$(fleet_ns_of)"
  assert "$dp: no member pod left in any namespace" settle 120 bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pods -A \
        -l etcd-multicluster.managed.openshift.io/cluster=$NAME -o name | wc -l)\" = 0 ]"
done

leftover="$(kc mgmt -n "$QUORUM_NAMESPACE" get secret,certificate,issuer -o name | grep -c "/$NAME-" || true)"
assert "mgmt: no Secret/Certificate/Issuer of $NAME left (got $leftover)" test "$leftover" -eq 0

# Member data on the node after the stop. A PVC-backed plane (the AWS
# default) keeps member data on the claim, which the finalizer deletes (the
# claim checks below): a hostPath data dir for the quorum there is hostPath
# leakage, a FAIL — cleared anyway so the next run starts clean. A hostPath
# plane (dev-only) keeps its dir by design: the deletion cleaner pod was
# retired (ADR-0050, #4), so nothing removes it when the Member goes; the
# next member pod at that path would wipe it at start, and wipe_data_dir is
# the backstop that clears it here — asserted absent afterwards. The data
# dir only ever exists on a plane that hosted a member, so the loop is the
# snapshot's planes.
for row in "${STOP_ROWS[@]}"; do
  read -r dp _member <<< "$row"
  state="$(data_dir_state "$dp")"
  if plane_pvc_backed "$dp"; then
    log "$dp: PVC-backed plane, hostPath member data dir after stop: $state"
    assert "$dp: PVC-backed plane holds no hostPath member data (no hostPath leakage)" \
      test "$state" = absent
    if [ "$state" = present ]; then wipe_data_dir "$dp"; fi
  else
    log "$dp: hostPath plane, member data dir after stop: $state (no deletion cleaner since ADR-0050; clearing with the backstop)"
    if [ "$state" = present ]; then wipe_data_dir "$dp"; fi
    assert "$dp: hostPath member data dir cleared by the wipe_data_dir backstop" \
      test "$(data_dir_state "$dp")" = absent
  fi
done
# A PVC-backed member's data is a claim (#13): the claim and its bound
# volume must be gone with the member (reclaim Delete on the class) —
# on EVERY data plane, placed or not, so a move or an earlier shape's
# placement cannot hide a leftover.
for dp in "${DATA_PLANES[@]}"; do
  assert "$dp: no data claim of $NAME left" settle 120 bash -c "
    [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pvc -A -o name 2>/dev/null | grep \"/$NAME-\")\" ]"
  assert "$dp: no PersistentVolume of $NAME left" settle 120 bash -c "
    [ -z \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp get pv \
        -o jsonpath='{range .items[*]}{.spec.claimRef.namespace}/{.spec.claimRef.name}{\"\n\"}{end}' 2>/dev/null | grep \"^$NAME/\")\" ]"
done
finish

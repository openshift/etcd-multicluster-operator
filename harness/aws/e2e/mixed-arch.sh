#!/usr/bin/env bash
# AWS fleet e2e: mixed-arch — the #71 witness that ONE quorum runs on BOTH
# architectures from ONE composed index: three members, at least one on an
# amd64 node and at least one on an arm64 (Graviton) node, every member pod
# pinned to the SAME index digest (the fleet ECR's composed operand,
# ECR_ETCD_IMAGE_V2), the quorum healthy, every member reporting the SAME
# measured etcd line (version linkage across arches is real, not assumed),
# and a write on one member read back through another across the
# architecture boundary.
#
# The composed index carries both arches' official payload components
# (scripts/operand-pin.sh), so no member needs its own ref: containerd on
# each node selects its architecture's child of the one digest. What this
# suite proves live is the SUPPLY and the MIX, never a placement it forces:
# the control operator places by load (#53, ADR-0048) and member pods set no
# nodeSelector, so which nodes host the members is the fleet's NodePool
# shape (params.env's per-plane MEMBER_INSTANCE_TYPES gives a plane Graviton
# member capacity, #71). The suite
# therefore (a) gates on the fleet OFFERING both architectures to member
# pods and (b) asserts the placement it got IS mixed, failing closed — never
# green on a single-architecture run — and naming each member's plane, node
# and architecture so the shape can be corrected.
#
# Preconditions: scripts/aws/registry.sh all (the operand rung mirrored as
# the composed index, both arches read back), scripts/aws/deploy.sh all, every
# Dataplane Ready, and member capacity of BOTH architectures on the data
# planes (MEMBER_INSTANCE_TYPES, e.g. dp1-dp3 i4i.large + dp4 i8g.large; see
# scripts/aws/params.env and skills/mco-aws-eks-cluster).
#
# Usage: mixed-arch.sh        (no arguments; builds and removes its own quorum)
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

NAME=eqo-mixed
# shellcheck disable=SC2034 # read by the sourced lib's dump_state
PLANES=(dp1 dp2 dp3)
MEMBER_COUNT=3
NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
assert "all data planes registered Ready" bash -c "
  for dp in ${DATA_PLANES[*]}; do
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt get dataplane \$dp \
        -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ] || exit 1
  done"

# The ONE operand ref the quorum pins, and the index behind it: ECR must
# serve that index digest whole, both arches (index_verify reads every child
# back). The children are what each architecture's node resolves to.
OPERAND_REPO="${OPERAND%@*}"
OPERAND_INDEX="${OPERAND##*@}"
[[ "$OPERAND_INDEX" == sha256:* ]] || fail "operand $OPERAND is not digest-pinned"
creds="AWS:$(awsx ecr get-login-password)"
index_verify "$OPERAND_REPO" "$OPERAND_INDEX" --creds "$creds" \
  || fail "ECR does not serve the composed index $OPERAND_INDEX with both arches — scripts/aws/registry.sh mirror (the supervisor-owned AWS-phase publish)"
declare -A CHILD
for a in "${OCP_ARCHES[@]}"; do CHILD[$a]="${INDEX_CHILD[$a]}"; done
log "operand $OPERAND_REPO@$OPERAND_INDEX serves ${OCP_ARCHES[*]} (children: amd64 ${CHILD[amd64]:0:19}… arm64 ${CHILD[arm64]:0:19}…)"

# plane_arches <dp> — the architectures a member pod can land on: the
# plane's schedulable nodes' architectures, plus the architectures its
# Karpenter NodePools may launch (best effort: a plane without NodePool
# read access contributes its nodes only). One per line, sorted, unique.
plane_arches() {
  {
    kc "$1" get nodes -o json 2>/dev/null \
      | jq -r '.items[] | select(.spec.unschedulable != true) | .status.nodeInfo.architecture' || true
    kc "$1" get nodepools.karpenter.sh -o json 2>/dev/null \
      | jq -r '.items[].spec.template.spec.requirements[]? | select(.key == "kubernetes.io/arch") | .values[]' || true
  } | sort -u
}
FLEET_ARCHES=""
for dp in "${DATA_PLANES[@]}"; do
  pa="$(plane_arches "$dp" | tr '\n' ' ')"
  log "$dp offers architectures: ${pa:-none}"
  FLEET_ARCHES+="$pa "
done
for a in "${OCP_ARCHES[@]}"; do
  [[ " $FLEET_ARCHES " == *" $a "* ]] \
    || fail "no data plane offers $a member capacity (offered: ${FLEET_ARCHES:-none}) — the mixed-arch witness needs both architectures on the fleet: give a plane a Graviton type in MEMBER_INSTANCE_TYPES (scripts/aws/params.env), converge with clusters.sh member-pools, and re-run"
done

# ---------------------------------------------------------------------------
# Clean slate, then the quorum: three members on the one composed ref.
# ---------------------------------------------------------------------------
clear_harness_quorums

log "creating EtcdCluster $NAME ($MEMBER_COUNT members, image $OPERAND_REPO@${OPERAND_INDEX:0:19}…, placement load-aware and control-selected)"
START="$(date +%s)"
kc mgmt -n "$QUORUM_NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $NAME
  namespace: $QUORUM_NAMESPACE
  labels:
    harness-quorum: "true"
spec:
  members: $MEMBER_COUNT
  image: $OPERAND
  deliveredVersion: "$OPERAND_DELIVERED_VERSION"
  failureDomain: cluster
  endpoint:
    provider: aws-nlb
YAML
wait_for "QuorumHealthy=True" "$((5 * NODE_LAUNCH_S))" bash -c "
  [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-mgmt -n $QUORUM_NAMESPACE get etcdcluster $NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"
log "healthy $(( $(date +%s) - START ))s after apply"
wait_endpoint_ready 600
"$NLB" wait "$NAME" >/dev/null

# ---------------------------------------------------------------------------
# The witness
# ---------------------------------------------------------------------------
assert "status.placement.current counts spec.members and equals target (settled)" \
  placement_settled "$NAME"
assert_placement "mixed-arch launch"
assert "QuorumHealthy=True" test "$(condition_status QuorumHealthy)" = True
mapfile -t PLACED < <(placement_planes "$NAME")
[ "${#PLACED[@]}" -eq "$MEMBER_COUNT" ] \
  || fail "$NAME placed ${#PLACED[@]} member(s), expected $MEMBER_COUNT (status.placement.current: ${PLACED[*]:-none})"

declare -A MEMBER_ARCH
MIX=""
for dp in "${PLACED[@]}"; do
  pod="$(member_pod "$dp")"
  node="$(member_pod_node "$dp")"
  arch="$(kc "$dp" get node "$node" -o jsonpath='{.status.nodeInfo.architecture}')"
  MEMBER_ARCH[$dp]="$arch"
  MIX+="$arch "
  log "member $pod on $dp runs on node $node ($arch)"
  # One ref per quorum: the member pod's etcd container names the quorum's
  # ONE composed index, not a per-arch image.
  assert "$dp: member pod $pod pins the quorum's one composed ref ($OPERAND_INDEX)" bash -c "
    [ \"\$(kubectl --kubeconfig '$KCFG' --context $FLEET-$dp -n $(fleet_ns_of) get pod $pod \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].image}')\" = '$OPERAND' ]"
  # What the node actually ran: the container's resolved image is the index
  # digest, or the child of the index for THIS node's architecture — never
  # the other architecture's child (that would be a wrong-arch pull).
  image_id="$(kc "$dp" -n "$(fleet_ns_of)" get pod "$pod" \
    -o jsonpath='{.status.containerStatuses[?(@.name=="etcd")].imageID}')"
  other="amd64"; [ "$arch" = amd64 ] && other="arm64"
  assert "$dp: etcd ran the index (or its $arch child ${CHILD[$arch]:0:19}…), never the $other child (imageID ${image_id##*@})" bash -c "
    case '${image_id##*@}' in
      '$OPERAND_INDEX'|'${CHILD[$arch]}') exit 0 ;;
      *) exit 1 ;;
    esac"
done

assert "the placement is MIXED: members on both architectures (${MIX})" bash -c "
  [[ ' $MIX ' == *' amd64 '* ]] && [[ ' $MIX ' == *' arm64 '* ]]"
if [[ " $MIX " != *" amd64 "* ]] || [[ " $MIX " != *" arm64 "* ]]; then
  note "mixed-arch placement not achieved: $(for dp in "${PLACED[@]}"; do printf '%s=%s ' "$dp" "${MEMBER_ARCH[$dp]}"; done) — the NodePool shape decides the architecture a member lands on; give at least one data plane Graviton-only member capacity and another amd64-only (MEMBER_INSTANCE_TYPES in scripts/aws/params.env, then clusters.sh member-pools); with one member per plane, every placement of $MEMBER_COUNT members is mixed only when two planes are Graviton and two amd64 (#71)"
fi

# One measured etcd line across the architectures: each member reports its
# own server version; they must all agree (and equal the rung's measured
# version) — the composed index's version linkage, observed live.
versions=""
for dp in "${PLACED[@]}"; do
  v="$(etcdctl_in "$dp" endpoint status -w json | jq -r '.[0].Status.version')"
  log "member on $dp (${MEMBER_ARCH[$dp]}) reports etcd $v"
  versions+="$v "
done
assert "every member reports the SAME etcd line across architectures ($versions)" bash -c "
  [ \"\$(printf '%s\n' $versions | sort -u | wc -l)\" = 1 ] &&
  [ \"\$(printf '%s\n' $versions | sort -u)\" = '$OPERAND_VERSION' ]"

# The quorum works across the architecture boundary: a write acknowledged on
# one member is read back (linearizably) through another.
writer="${PLACED[0]}"; reader="${PLACED[$((${#PLACED[@]} - 1))]}"
KEY="/eqo/e2e/$NAME"; VAL="v-$(date +%s)"
assert "put on $writer (${MEMBER_ARCH[$writer]}) is acknowledged" etcdctl_in "$writer" put "$KEY" "$VAL"
got="$(etcdctl_in "$reader" get "$KEY" --print-value-only)"
assert "the value read through $reader (${MEMBER_ARCH[$reader]}) equals the one written on $writer (${MEMBER_ARCH[$writer]})" \
  test "$got" = "$VAL"
assert "member list has exactly $MEMBER_COUNT voter(s), no learners" bash -c "
  echo '$(etcdctl_in "$writer" member list -w json)' \
    | jq -e '(.members | length) == $MEMBER_COUNT and ([.members[] | select(.isLearner)] | length) == 0' >/dev/null"

# ---------------------------------------------------------------------------
# Tail: the suite leaves the fleet with zero harness quorums.
# ---------------------------------------------------------------------------
log "tail: deleting $NAME"
teardown_cluster
assert_fleet_zero

finish

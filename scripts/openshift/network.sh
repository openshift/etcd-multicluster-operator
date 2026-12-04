#!/usr/bin/env bash
# OpenShift layer network (#9). Run on the HOST.
#
#   scripts/openshift/network.sh attach   attach the ROSA VPC to the fleet TGW
#   scripts/openshift/network.sh detach   detach the ROSA VPC from the fleet TGW
#   scripts/openshift/network.sh up       ROSA node SG ingress + EKS publicAccessCidrs (the data planes)
#   scripts/openshift/network.sh down     revert both openings
#
# attach/detach delegate to scripts/aws/tgw.sh — one path: any VPC ID
# attaches the same way (one subnet per AZ, the fleet summary CIDR
# routed to the TGW in every route table, an existing 10/8 route never
# replaced). up/down are the additive openings the ROSA cluster needs
# beside the attachment: the mgmt control operator (and mgmt consumer
# pods) reach the member NodePorts and the VIP over the TGW, so only the
# mgmt VPC needs into the node SG (narrower than the fleet's 10/8
# convention); the ROSA control operator reaches the planes' public API
# endpoints through the ROSA VPC's NAT instance, so its EIP is APPENDED
# to publicAccessCidrs — every existing entry belongs to another
# network.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 attach|detach|up|down" >&2; exit 2; }
[ $# -eq 1 ] || usage
cmd="$1"

network_up() {
  # 1. ROSA node SG: let the mgmt control operator (and mgmt consumer pods)
  #    reach the member NodePorts and the VIP over the TGW. Narrower than
  #    the fleet's 10/8 convention: only the mgmt VPC needs in. The VIP port
  #    is the operator's pick (#36): the pilot's single external quorum is the
  #    first on the VIP host, so it takes the range's first port, 2379.
  local sg="$ROSA_NODE_SG" cidr="$MGMT_CIDR"
  for spec in "2379" "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
    if awsx ec2 describe-security-groups --group-ids "$sg" --output json \
      | jq -e --arg c "$cidr" --arg p "$spec" \
        '.SecurityGroups[0].IpPermissions[] | select(.FromPort==($p|split("-")[0]|tonumber) and .ToPort==($p|split("-")[-1]|tonumber)) | .IpRanges[] | select(.CidrIp==$c)' >/dev/null; then
      log "SG $sg already allows $spec from $cidr"
    else
      awsx ec2 authorize-security-group-ingress --group-id "$sg" \
        --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null
      log "SG $sg: allowed tcp/$spec from $cidr"
    fi
  done

  # 2. EKS public endpoint allowlist: the ROSA control operator reaches the
  #    planes' public API endpoints through the ROSA VPC's NAT instance.
  #    APPEND ONLY — every existing entry belongs to another network.
  #    update-cluster-config is asynchronous on EKS: settle any in-progress
  #    update before reading cur, submit in parallel across planes, then wait
  #    for every plane's update and publicAccessCidrs read-back to converge.
  local dp cur updated
  for dp in "${DATA_PLANES[@]}"; do
    wait_eks_updates_settled "$FLEET-$dp"
    cur="$(awsx eks describe-cluster --name "$FLEET-$dp" \
      --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
    if [[ ",$cur," == *",$ROSA_BASTION_EIP/32,"* ]]; then
      log "$dp: $ROSA_BASTION_EIP/32 already in publicAccessCidrs"
      continue
    fi
    updated="$cur,$ROSA_BASTION_EIP/32"
    awsx eks update-cluster-config --name "$FLEET-$dp" \
      --resources-vpc-config "publicAccessCidrs=[$updated]" >/dev/null
    log "$dp: appending $ROSA_BASTION_EIP/32 to publicAccessCidrs"
  done
  for dp in "${DATA_PLANES[@]}"; do
    wait_eks_updates_settled "$FLEET-$dp"
    wait_for "$dp publicAccessCidrs includes $ROSA_BASTION_EIP/32" 180 5 \
      eks_has_cidr "$FLEET-$dp" "$ROSA_BASTION_EIP/32"
  done
}

eks_has_cidr() {
  local cur
  cur="$(awsx eks describe-cluster --name "$1" \
    --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
  [[ ",$cur," == *",$2,"* ]]
}

eks_lacks_cidr() {
  ! eks_has_cidr "$1" "$2"
}

wait_eks_updates_settled() {
  local cluster="$1" uid st i
  for uid in $(awsx eks list-updates --name "$cluster" --query 'updateIds[]' --output text 2>/dev/null); do
    [ -n "$uid" ] || continue
    for i in $(seq 1 60); do
      st="$(awsx eks describe-update --name "$cluster" --update-id "$uid" --query 'update.status' --output text 2>/dev/null || echo Unknown)"
      [ "$st" = "InProgress" ] || break
      sleep 5
    done
  done
}

network_down() {
  local dp cur spec
  for spec in "2379" "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
    awsx ec2 revoke-security-group-ingress --group-id "$ROSA_NODE_SG" \
      --protocol tcp --port "$spec" --cidr "$MGMT_CIDR" >/dev/null 2>&1 || true
  done
  for dp in "${DATA_PLANES[@]}"; do
    wait_eks_updates_settled "$FLEET-$dp"
    cur="$(awsx eks describe-cluster --name "$FLEET-$dp" \
      --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
    if [[ ",$cur," == *",$ROSA_BASTION_EIP/32,"* ]]; then
      cur="${cur/,$ROSA_BASTION_EIP\/32/}"; cur="${cur/$ROSA_BASTION_EIP\/32,/}"
      awsx eks update-cluster-config --name "$FLEET-$dp" \
        --resources-vpc-config "publicAccessCidrs=[$cur]" >/dev/null
      log "$dp: removing $ROSA_BASTION_EIP/32 from publicAccessCidrs"
    fi
  done
  for dp in "${DATA_PLANES[@]}"; do
    wait_eks_updates_settled "$FLEET-$dp"
    wait_for "$dp publicAccessCidrs lacks $ROSA_BASTION_EIP/32" 180 5 \
      eks_lacks_cidr "$FLEET-$dp" "$ROSA_BASTION_EIP/32"
  done
}

case "$cmd" in
  attach) exec "$AWS_DIR/tgw.sh" attach "$ROSA_VPC" ;;
  detach) exec "$AWS_DIR/tgw.sh" detach "$ROSA_VPC" ;;
  up)     network_up ;;
  down)   network_down ;;
  *)      usage ;;
esac

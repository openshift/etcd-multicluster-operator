#!/usr/bin/env bash
# AWS test fleet Transit Gateway (#7). Run on the HOST.
#
#   scripts/aws/tgw.sh up                  create the TGW (idempotent)
#   scripts/aws/tgw.sh attach <target>...  attach VPCs and add routes
#   scripts/aws/tgw.sh detach <target>...  remove routes and attachments
#   scripts/aws/tgw.sh down                detach everything, delete the TGW
#   scripts/aws/tgw.sh status
#
# A <target> is a fleet VPC name (any AWS_CLUSTERS member — mgmt when
# the shape has one, dp1, ... — or vip for the cluster-less VIP VPC
# that hosts the fleet NLB), "fleet" for every VPC whose stack exists,
# or any VPC ID (vpc-...) — an existing VPC outside the
# fleet attaches the same way and is left otherwise untouched.
#
# One TGW route table (the TGW default): every attachment is associated
# with it and propagates its CIDR into it, so the TGW needs no static
# routes. In each attached VPC, every route table gets
# FLEET_SUMMARY_CIDR -> TGW; the VPC's own CIDR is more specific and stays
# local. The attachment uses one subnet per AZ, preferring private
# subnets (no direct IGW route) and falling back to any subnet in an AZ
# that has none. Attachment subnets only host the TGW ENIs.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 up|down|status | attach|detach <member|fleet|vpc-id>..." >&2; exit 2; }
[ $# -ge 1 ] || usage
cmd="$1"; shift

# tgw_id — the fleet TGW's ID, empty if none (deleted TGWs are ignored)
tgw_id() {
  local id
  id="$(awsx ec2 describe-transit-gateways \
    --filters "Name=tag:Name,Values=$TGW_NAME" \
      "Name=state,Values=pending,available,modifying" \
    --query 'TransitGateways[0].TransitGatewayId' --output text)"
  if [ "$id" = None ]; then id=""; fi
  echo "$id"
}

require_tgw() {
  local id; id="$(tgw_id)"
  [ -n "$id" ] || fail "no Transit Gateway '$TGW_NAME' — run '$0 up' first"
  echo "$id"
}

# wait_state <describe-fn> <id> <state> <timeout>
wait_state() {
  local fn="$1" id="$2" want="$3" timeout="$4" deadline now
  deadline=$(( $(date +%s) + timeout ))
  until [ "$("$fn" "$id")" = "$want" ]; do
    now="$(date +%s)"
    [ "$now" -lt "$deadline" ] || fail "$id did not reach '$want' within ${timeout}s (now $("$fn" "$id"))"
    sleep 10
  done
}
tgw_state() {
  awsx ec2 describe-transit-gateways --transit-gateway-ids "$1" \
    --query 'TransitGateways[0].State' --output text
}
att_state() {
  awsx ec2 describe-transit-gateway-vpc-attachments --transit-gateway-attachment-ids "$1" \
    --query 'TransitGatewayVpcAttachments[0].State' --output text
}

# resolve_targets <target>... — print one VPC ID per line
resolve_targets() {
  local t c vpc
  for t in "$@"; do
    case "$t" in
      vpc-*) echo "$t" ;;
      fleet)
        for c in "${FLEET_VPCS[@]}"; do
          if [ "$(stack_status "$(vpc_stack "$c")")" != NONE ]; then
            stack_output "$(vpc_stack "$c")" VpcId
          fi
        done ;;
      *)
        known_vpc_target "$t" || fail "unknown target '$t' (fleet VPC name, 'fleet', or vpc-id)"
        vpc="$(stack_output "$(vpc_stack "$t")" VpcId 2>/dev/null || true)"
        [ -n "$vpc" ] || fail "$t: no VPC stack — run network.sh create $t first"
        echo "$vpc" ;;
    esac
  done
}

vpc_cidr()  { awsx ec2 describe-vpcs --vpc-ids "$1" --query 'Vpcs[0].CidrBlock' --output text; }
vpc_label() {
  local name
  name="$(awsx ec2 describe-vpcs --vpc-ids "$1" \
    --query "Vpcs[0].Tags[?Key=='Name'].Value | [0]" --output text)"
  if [ "$name" = None ]; then name="$(vpc_cidr "$1")"; fi
  echo "$1 ($name)"
}

# attachment_for <tgw> <vpc> — the live attachment ID, empty if none
attachment_for() {
  local id
  id="$(awsx ec2 describe-transit-gateway-vpc-attachments \
    --filters "Name=transit-gateway-id,Values=$1" "Name=vpc-id,Values=$2" \
      "Name=state,Values=pendingAcceptance,pending,available,modifying" \
    --query 'TransitGatewayVpcAttachments[0].TransitGatewayAttachmentId' --output text)"
  if [ "$id" = None ]; then id=""; fi
  echo "$id"
}

# attach_subnets <vpc> — one subnet per AZ, private preferred. A subnet is
# public when its route table (explicit association, else the VPC main
# table) has a route to an internet gateway.
attach_subnets() {
  local vpc="$1" main sub az rtb igw
  declare -A pick=() kind=()
  main="$(awsx ec2 describe-route-tables \
    --filters "Name=vpc-id,Values=$vpc" "Name=association.main,Values=true" \
    --query 'RouteTables[0].RouteTableId' --output text)"
  while read -r sub az; do
    [ -n "$sub" ] || continue
    rtb="$(awsx ec2 describe-route-tables \
      --filters "Name=association.subnet-id,Values=$sub" \
      --query 'RouteTables[0].RouteTableId' --output text)"
    if [ "$rtb" = None ]; then rtb="$main"; fi
    igw="$(awsx ec2 describe-route-tables --route-table-ids "$rtb" \
      --query "RouteTables[0].Routes[?starts_with(GatewayId || '', 'igw-')] | length(@)" \
      --output text)"
    if [ "$igw" = 0 ]; then
      if [ "${kind[$az]:-}" != private ]; then pick[$az]="$sub"; kind[$az]=private; fi
    elif [ -z "${pick[$az]:-}" ]; then
      pick[$az]="$sub"; kind[$az]=public
    fi
  done < <(awsx ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" \
             --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text)
  [ ${#pick[@]} -gt 0 ] || fail "$vpc has no subnets"
  printf '%s\n' "${pick[@]}"
}

# vpc_route_tables <vpc> — every route table in the VPC
vpc_route_tables() {
  awsx ec2 describe-route-tables --filters "Name=vpc-id,Values=$1" \
    --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'
}

# summary_target <rtb> — current target of FLEET_SUMMARY_CIDR, empty if none
summary_target() {
  local t
  t="$(awsx ec2 describe-route-tables --route-table-ids "$1" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].[TransitGatewayId || GatewayId || InstanceId || NatGatewayId || VpcPeeringConnectionId || NetworkInterfaceId]" \
    --output text)"
  if [ "$t" = None ]; then t=""; fi
  echo "$t"
}

up() {
  local id
  id="$(tgw_id)"
  if [ -n "$id" ]; then log "TGW $id already exists"; return 0; fi
  id="$(awsx ec2 create-transit-gateway --description "$FLEET test fleet" \
    --options DefaultRouteTableAssociation=enable,DefaultRouteTablePropagation=enable,DnsSupport=enable,VpnEcmpSupport=enable,AutoAcceptSharedAttachments=disable \
    --tag-specifications "ResourceType=transit-gateway,Tags=[{Key=Name,Value=$TGW_NAME},{Key=eqo:fleet,Value=$FLEET}]" \
    --query 'TransitGateway.TransitGatewayId' --output text)"
  log "TGW $id created; waiting for available"
  wait_state tgw_state "$id" available 900
  log "TGW $id available"
}

attach_one() {
  local tgw="$1" vpc="$2" att rtb cur subnets
  att="$(attachment_for "$tgw" "$vpc")"
  if [ -z "$att" ]; then
    mapfile -t subnets < <(attach_subnets "$vpc")
    att="$(awsx ec2 create-transit-gateway-vpc-attachment \
      --transit-gateway-id "$tgw" --vpc-id "$vpc" --subnet-ids "${subnets[@]}" \
      --options DnsSupport=enable \
      --tag-specifications "ResourceType=transit-gateway-attachment,Tags=[{Key=Name,Value=$FLEET-$vpc},{Key=eqo:fleet,Value=$FLEET}]" \
      --query 'TransitGatewayVpcAttachment.TransitGatewayAttachmentId' --output text)"
    log "$(vpc_label "$vpc"): attachment $att (${subnets[*]}); waiting"
  else
    log "$(vpc_label "$vpc"): attachment $att exists"
  fi
  wait_state att_state "$att" available 600

  for rtb in $(vpc_route_tables "$vpc"); do
    cur="$(summary_target "$rtb")"
    if [ "$cur" = "$tgw" ]; then continue; fi
    if [ -n "$cur" ]; then
      fail "$rtb already routes $FLEET_SUMMARY_CIDR to $cur — refusing to replace it"
    fi
    awsx ec2 create-route --route-table-id "$rtb" \
      --destination-cidr-block "$FLEET_SUMMARY_CIDR" --transit-gateway-id "$tgw" >/dev/null
    log "$(vpc_label "$vpc"): $rtb $FLEET_SUMMARY_CIDR -> $tgw"
  done
}

detach_one() {
  local tgw="$1" vpc="$2" att rtb
  for rtb in $(vpc_route_tables "$vpc"); do
    if [ "$(summary_target "$rtb")" = "$tgw" ]; then
      awsx ec2 delete-route --route-table-id "$rtb" --destination-cidr-block "$FLEET_SUMMARY_CIDR"
      log "$(vpc_label "$vpc"): $rtb route removed"
    fi
  done
  att="$(attachment_for "$tgw" "$vpc")"
  if [ -z "$att" ]; then log "$(vpc_label "$vpc"): not attached"; return 0; fi
  awsx ec2 delete-transit-gateway-vpc-attachment --transit-gateway-attachment-id "$att" >/dev/null
  log "$(vpc_label "$vpc"): deleting attachment $att"
  # Wait for THIS attachment to reach `deleted`: attachment_for() stops
  # matching it as soon as it enters `deleting`, and delete-transit-gateway
  # refuses (IncorrectState: non-deleted VPC Attachments) until every
  # attachment is fully `deleted` — the first live `fleet.sh down` (#45 L6)
  # hit exactly that on the last attachment detached.
  local deadline=$(( $(date +%s) + 600 )) state
  while :; do
    state="$(awsx ec2 describe-transit-gateway-vpc-attachments \
      --transit-gateway-attachment-ids "$att" \
      --query 'TransitGatewayVpcAttachments[0].State' --output text 2>/dev/null || true)"
    case "$state" in deleted|None|"") break ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || fail "attachment $att did not delete within 600s (state $state)"
    sleep 10
  done
}

# attached_vpcs <tgw> — VPC IDs with a live attachment
attached_vpcs() {
  awsx ec2 describe-transit-gateway-vpc-attachments \
    --filters "Name=transit-gateway-id,Values=$1" \
      "Name=state,Values=pendingAcceptance,pending,available,modifying" \
    --query 'TransitGatewayVpcAttachments[].VpcId' --output text | tr '\t' '\n'
}

down() {
  local tgw vpc
  tgw="$(tgw_id)"
  if [ -z "$tgw" ]; then log "no TGW '$TGW_NAME'"; return 0; fi
  for vpc in $(attached_vpcs "$tgw"); do detach_one "$tgw" "$vpc"; done
  awsx ec2 delete-transit-gateway --transit-gateway-id "$tgw" >/dev/null
  log "TGW $tgw deleting"
}

status() {
  local tgw rt vpc rtb total ok
  tgw="$(tgw_id)"
  if [ -z "$tgw" ]; then echo "TGW $TGW_NAME: absent"; return 0; fi
  rt="$(awsx ec2 describe-transit-gateways --transit-gateway-ids "$tgw" \
    --query 'TransitGateways[0].Options.AssociationDefaultRouteTableId' --output text)"
  echo "TGW $TGW_NAME: $tgw ($(tgw_state "$tgw")), route table $rt"
  printf '%-44s %-15s %-10s %s\n' VPC CIDR ATTACHMENT ROUTES
  for vpc in $(attached_vpcs "$tgw"); do
    total=0; ok=0
    for rtb in $(vpc_route_tables "$vpc"); do
      total=$((total + 1))
      if [ "$(summary_target "$rtb")" = "$tgw" ]; then ok=$((ok + 1)); fi
    done
    printf '%-44s %-15s %-10s %s\n' "$(vpc_label "$vpc")" "$(vpc_cidr "$vpc")" \
      "$(att_state "$(attachment_for "$tgw" "$vpc")")" "$ok/$total"
  done
  echo "TGW routes (propagated):"
  awsx ec2 search-transit-gateway-routes --transit-gateway-route-table-id "$rt" \
    --filters Name=state,Values=active \
    --query 'Routes[].[DestinationCidrBlock,TransitGatewayAttachments[0].ResourceId,Type]' \
    --output text | sort | sed 's/^/  /'
}

require_identity
case "$cmd" in
  up)     up ;;
  down)   down ;;
  status) status ;;
  attach|detach)
    [ $# -ge 1 ] || usage
    tgw="$(require_tgw)"
    mapfile -t vpcs < <(resolve_targets "$@")
    [ ${#vpcs[@]} -gt 0 ] || fail "no VPCs resolved from: $*"
    for vpc in "${vpcs[@]}"; do
      if [ "$cmd" = attach ]; then attach_one "$tgw" "$vpc"; else detach_one "$tgw" "$vpc"; fi
    done ;;
  *) usage ;;
esac

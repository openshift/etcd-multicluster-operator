#!/usr/bin/env bash
# AWS test fleet network (#7, #35): one VPC + one bastion/NAT instance per
# fleet member, plus the cluster-less VIP VPC that hosts the fleet NLB,
# from the vendored cuppett/aws-cloudformation-examples templates
# (harness/aws/cfn/). Run on the HOST.
#
#   harness/aws/network.sh create  [vpc...]   default: all of AWS_CLUSTERS
#   harness/aws/network.sh destroy [vpc...]
#   harness/aws/network.sh status
#
# Each cluster gets two stacks: <fleet>-<cluster>-vpc (vpc.yaml, NAT
# gateways off) and <fleet>-<cluster>-bastion (bastion.yaml in NAT-instance
# mode, adding 0.0.0.0/0 -> instance to the VPC's private route tables).
# The VIP VPC (default name "vip", ADR-0031 D9) gets the VPC stack only —
# no bastion and no cluster; its only tenant is the fleet NLB. create is
# idempotent (cloudformation deploy with no-op changesets allowed).
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 create|destroy [vpc...] | status" >&2; exit 2; }
[ $# -ge 1 ] || usage
cmd="$1"; shift

targets=("$@")
if [ ${#targets[@]} -eq 0 ]; then targets=("${AWS_CLUSTERS[@]}"); fi
for c in "${targets[@]}"; do
  known_vpc_target "$c" || fail "unknown VPC '$c' (known: ${FLEET_VPCS[*]})"
done

# check_cidr_free <cluster> — refuse to create a VPC whose CIDR overlaps a
# VPC that is not already this cluster's (TGW routing needs disjoint /16s)
check_cidr_free() {
  local c="$1" cidr="${VPC_CIDR[$1]}" own clash
  own="$(stack_output "$(vpc_stack "$c")" VpcId 2>/dev/null || true)"
  clash="$(awsx ec2 describe-vpcs --filters "Name=cidr,Values=$cidr" \
    --query "Vpcs[?VpcId!='${own:-none}'].VpcId" --output text)"
  if [ -n "$clash" ] && [ "$clash" != "None" ]; then
    fail "$c: CIDR $cidr already used by $clash"
  fi
}

# private_rtbs <cluster> — the VPC stack's private route table IDs,
# comma-separated (the stack outputs them as az=rtb,az=rtb,...)
private_rtbs() {
  local raw
  raw="$(stack_output "$(vpc_stack "$1")" PrivateRouteTableIds)"
  [ -n "$raw" ] || fail "$1: VPC stack has no PrivateRouteTableIds output"
  echo "$raw" | tr ',' '\n' | sed 's/^.*=//' | paste -sd, -
}

create_one() {
  local c="$1" vs bs vpc_id pub_subnet rtbs
  vs="$(vpc_stack "$c")"; bs="$(bastion_stack "$c")"
  check_cidr_free "$c"

  log "$c: deploying $vs (${VPC_CIDR[$c]})"
  awsx cloudformation deploy --no-fail-on-empty-changeset \
    --template-file "$AWS_DIR/cfn/vpc.yaml" --stack-name "$vs" \
    --tags "eqo:fleet=$FLEET" "eqo:cluster=$c" \
    --parameter-overrides \
      "VpcCidr=${VPC_CIDR[$c]}" \
      "AvailabilityZoneCount=$VPC_AZ_COUNT" \
      "SubnetBits=$VPC_SUBNET_BITS" \
      EnableNatGateways=false EnableS3Endpoint=true \
      "EnableSsmEndpoints=$VPC_ENABLE_SSM_ENDPOINTS" \
      "EnableEcrEndpoints=$VPC_ENABLE_ECR_ENDPOINTS" >/dev/null

  vpc_id="$(stack_output "$vs" VpcId)"
  [ -n "$vpc_id" ] && [ "$vpc_id" != None ] \
    || fail "$c: VPC stack has no VpcId output"
  if [ "$c" = "$VIP_VPC_NAME" ]; then
    # Cluster-less by design: private subnets for the NLB's ENIs, a TGW
    # attachment (tgw.sh attach vip), and nothing else (ADR-0031 D9).
    log "$c: ready — $vpc_id, VPC only (no bastion, no cluster; hosts the fleet NLB)"
    return 0
  fi

  pub_subnet="$(stack_output "$vs" PublicSubnetIds | cut -d, -f1)"
  rtbs="$(private_rtbs "$c")"
  [ -n "$pub_subnet" ] || fail "$c: VPC stack outputs incomplete"

  log "$c: deploying $bs (NAT instance for $rtbs)"
  awsx cloudformation deploy --no-fail-on-empty-changeset \
    --template-file "$AWS_DIR/cfn/bastion.yaml" --stack-name "$bs" \
    --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND \
    --tags "eqo:fleet=$FLEET" "eqo:cluster=$c" \
    --parameter-overrides \
      "Name=$FLEET-$c-bastion" \
      "InstanceType=$BASTION_INSTANCE_TYPE" \
      "VpcId=$vpc_id" "PublicSubnet=$pub_subnet" \
      EnableNat=true "VpcCidr=${VPC_CIDR[$c]}" \
      "PrivateRouteTableIds=$rtbs" >/dev/null

  log "$c: ready — $vpc_id, bastion $(stack_output "$bs" BastionInstanceId)"
}

destroy_one() {
  local c="$1" s
  local stacks=("$(vpc_stack "$c")")
  # bastion first: it owns the NAT routes in the VPC's route tables. The
  # VIP VPC has no bastion stack (ADR-0031 D9).
  if [ "$c" != "$VIP_VPC_NAME" ]; then
    stacks=("$(bastion_stack "$c")" "${stacks[@]}")
  fi
  for s in "${stacks[@]}"; do
    if [ "$(stack_status "$s")" = NONE ]; then
      log "$c: $s absent"
      continue
    fi
    log "$c: deleting $s"
    awsx cloudformation delete-stack --stack-name "$s"
    awsx cloudformation wait stack-delete-complete --stack-name "$s" \
      || fail "$c: $s did not delete cleanly ($(stack_status "$s"))"
  done
}

# nat_routes_ok <cluster> <instance> — every private route table sends
# 0.0.0.0/0 to the bastion instance
nat_routes_ok() {
  local c="$1" inst="$2" rtb target
  for rtb in $(private_rtbs "$c" | tr ',' ' '); do
    target="$(awsx ec2 describe-route-tables --route-table-ids "$rtb" \
      --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'].InstanceId" \
      --output text)"
    [ "$target" = "$inst" ] || return 1
  done
}

status() {
  local c vs bs vst bst vpc_id inst state nat
  printf '%-5s %-14s %-22s %-16s %-21s %-8s %s\n' \
    VPC CIDR VPC VPC-STACK BASTION STATE NAT
  for c in "${FLEET_VPCS[@]}"; do
    vs="$(vpc_stack "$c")"; bs="$(bastion_stack "$c")"
    vst="$(stack_status "$vs")"; bst="$(stack_status "$bs")"
    vpc_id="-"; inst="-"; state="-"; nat="-"
    if [ "$vst" != NONE ]; then vpc_id="$(stack_output "$vs" VpcId)"; fi
    if [ "$bst" != NONE ]; then
      inst="$(stack_output "$bs" BastionInstanceId)"
      state="$(awsx ec2 describe-instances --instance-ids "$inst" \
        --query 'Reservations[0].Instances[0].State.Name' --output text)"
      if nat_routes_ok "$c" "$inst"; then nat=ok; else nat=MISSING; fi
    fi
    printf '%-5s %-14s %-22s %-16s %-21s %-8s %s\n' \
      "$c" "${VPC_CIDR[$c]}" "$vpc_id" "$vst" "$inst" "$state" "$nat"
  done
  printf 'VPCs in %s: %s (quota %s)\n' "$AWS_REGION" \
    "$(awsx ec2 describe-vpcs --query 'length(Vpcs)' --output text)" \
    "$(awsx service-quotas get-service-quota --service-code vpc \
        --quota-code L-F678F1CE --query 'Quota.Value' --output text)"
}

require_identity
case "$cmd" in
  create)  for c in "${targets[@]}"; do create_one "$c"; done ;;
  destroy) for c in "${targets[@]}"; do destroy_one "$c"; done ;;
  status)  status ;;
  *) usage ;;
esac

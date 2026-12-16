#!/usr/bin/env bash
# Pre-flight for a fleet build (#45, Task 0.4). Run on the HOST, against
# the site binding, BEFORE any create verb (fleet.sh up runs it first):
#
#   scripts/aws/preflight.sh
#
# Checks identity, the tool chain, the region's shape (AZs, the member
# instance type, the EKS version's support state), the account's Auto
# Mode roles, quota arithmetic (used + fleet need <= quota, so a build
# cannot die half-way on a limit), fleet-name collisions (the account is
# shared: a $FLEET-* IAM role or CFN stack that is not tagged for this
# fleet means another fleet owns the name), and that this host's egress
# IP is on the admin allowlist (WARN, not FAIL — the build still works,
# only the operator's own kubectl does not).
#
# One PASS|FAIL|WARN line per check; exit non-zero on any FAIL.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

failures=0
pass() { printf 'PASS  %s\n' "$1"; }
warn_line() { printf 'WARN  %s\n' "$1"; }
bad()  { printf 'FAIL  %s\n' "$1"; failures=$((failures + 1)); }

require_identity

# --- identity ---------------------------------------------------------------
arn="$(awsx sts get-caller-identity --query Arn --output text)"
if [ -n "$arn" ] && [ "$arn" != None ]; then
  pass "identity: $arn"
else
  bad "identity: no caller identity for profile $AWS_PROFILE"
fi

# --- tool chain (version print; a missing tool fails the build later) -------
# tool_ok <bin> <version-command...>
tool_ok() {
  local bin="$1"; shift
  local out
  if out="$("$@" 2>&1 | head -1)"; then
    pass "tool: $bin ($out)"
  else
    bad "tool: $bin is required by the fleet scripts — install it and re-run"
  fi
}
tool_ok aws     aws --version
tool_ok eksctl  eksctl version
tool_ok helm    helm version --short
tool_ok kubectl kubectl version --client=true
tool_ok skopeo  skopeo --version
tool_ok jq      jq --version
tool_ok envsubst envsubst --version
tool_ok podman  podman --version

# --- region shape -----------------------------------------------------------
az_count="$(awsx ec2 describe-availability-zones --query 'length(AvailabilityZones)' --output text)"
if [ "${az_count:-0}" -ge "$VPC_AZ_COUNT" ] 2>/dev/null; then
  pass "region: $az_count availability zones >= VPC_AZ_COUNT ($VPC_AZ_COUNT)"
else
  bad "region: only $az_count availability zones < VPC_AZ_COUNT ($VPC_AZ_COUNT)"
fi

# The first VPC_AZ_COUNT zone names by Fn::GetAZs order (alphabetical),
# then each member instance type's offerings in this region.
first_azs="$(awsx ec2 describe-availability-zones \
  --query 'AvailabilityZones[].ZoneName' --output json \
  | jq -r "sort | .[0:$VPC_AZ_COUNT] | join(\" \")")"
# One check per DISTINCT member instance type of the effective shape
# (MEMBER_INSTANCE_TYPES per plane, else the single MEMBER_INSTANCE_TYPE):
# every type must be offered in every one of the first VPC_AZ_COUNT zones,
# since the dynamic pool may launch a node in any of them.
member_types="$(member_instance_types_distinct)"
log "member instance shape: $(member_instance_shape)"
for itype in $member_types; do
  offerings="$(awsx ec2 describe-instance-type-offerings --location-type availability-zone \
    --filters "Name=instance-type,Values=$itype" \
    --query 'InstanceTypeOfferings[].Location' --output text | tr '\t' '\n' | sort -u | paste -sd' ' -)"
  missing_az=""
  for az in $first_azs; do
    case " $offerings " in
      *" $az "*) ;;
      *) missing_az+=" $az" ;;
    esac
  done
  if [ -z "$missing_az" ]; then
    pass "region: $itype offered in the first $VPC_AZ_COUNT AZs ($first_azs)"
  else
    bad "region: $itype not offered in:$missing_az (first $VPC_AZ_COUNT AZs: $first_azs)"
  fi
done

eks_status="$(awsx eks describe-cluster-versions --cluster-versions "$EKS_VERSION" \
  --query 'clusterVersions[0].status' --output text 2>/dev/null || echo None)"
if [ "$eks_status" = "STANDARD_SUPPORT" ]; then
  pass "eks: version $EKS_VERSION in STANDARD_SUPPORT"
else
  bad "eks: version $EKS_VERSION support status is $eks_status (need STANDARD_SUPPORT)"
fi

for role in "$EKS_CLUSTER_ROLE" "$EKS_NODE_ROLE"; do
  if awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
    pass "iam: Auto Mode role $role exists"
  else
    bad "iam: Auto Mode role $role missing — clusters.sh cannot create clusters"
  fi
done

# --- quota arithmetic (used + fleet need <= quota) ---------------------------
# quota_check <label> <used> <need> <service-code> <quota-code>
quota_check() {
  local label="$1" used="$2" need="$3" service="$4" code="$5" quota
  quota="$(awsx service-quotas get-service-quota --service-code "$service" \
    --quota-code "$code" --query 'Quota.Value' --output text 2>/dev/null || echo 0)"
  if [ "$(( used + need ))" -le "${quota%.*}" ] 2>/dev/null; then
    pass "quota: $label used $used + fleet $need <= $quota"
  else
    bad "quota: $label used $used + fleet $need > $quota — request an increase (service-code $service, quota $code)"
  fi
}
# "used" excludes what this fleet already holds (tag eqo:fleet=$FLEET):
# a re-run of up over a parked or half-built fleet must not count its own
# VPCs/IGWs/EIPs as foreign usage (#45 L6: a resumed up failed preflight
# with "VPCs used 7 + fleet 6 > 10", six of the seven being its own).
foreign() { # <total> <fleet-held>
  local t="${1:-0}" f="${2:-0}"
  echo $(( t - f ))
}
FLEET_TAG_FILTER="Name=tag:eqo:fleet,Values=$FLEET"
quota_check VPCs "$(foreign \
    "$(awsx ec2 describe-vpcs --query 'length(Vpcs)' --output text)" \
    "$(awsx ec2 describe-vpcs --filters "$FLEET_TAG_FILTER" --query 'length(Vpcs)' --output text)")" \
  "${#FLEET_VPCS[@]}" vpc L-F678F1CE
quota_check IGWs "$(foreign \
    "$(awsx ec2 describe-internet-gateways --query 'length(InternetGateways)' --output text)" \
    "$(awsx ec2 describe-internet-gateways --filters "$FLEET_TAG_FILTER" --query 'length(InternetGateways)' --output text)")" \
  "${#FLEET_VPCS[@]}" vpc L-A4707A72
quota_check EIPs "$(foreign \
    "$(awsx ec2 describe-addresses --query 'length(Addresses)' --output text)" \
    "$(awsx ec2 describe-addresses --filters "$FLEET_TAG_FILTER" --query 'length(Addresses)' --output text)")" \
  "${#AWS_CLUSTERS[@]}" ec2 L-0263D0A3

# --- fleet-name collisions (the account is shared) ---------------------------
# Every $FLEET-* IAM role and CFN stack (including the eksctl-$FLEET-*
# stacks clusters.sh creates) must be tagged for THIS fleet — the harness
# tags what it creates (eqo:fleet on stacks, fleet on IAM roles); a name
# match without the tag means a different fleet owns the name.
role_tagged_for_fleet() { # <role>
  local tags
  tags="$(awsx iam list-role-tags --role-name "$1" --query 'Tags' --output json 2>/dev/null || echo '[]')"
  # list-role-tags returns [{Key,Value},...]: the old object-index form
  # ('.["eqo:fleet"]') errors on an array, so EVERY $FLEET-* role read as
  # untagged and a re-run over the fleet's own bastion roles failed
  # "name ... taken" (#45 L6).
  jq -e --arg fleet "$FLEET" \
    'any(.[]?; (.Key == "eqo:fleet" or .Key == "fleet") and .Value == $fleet)' <<<"$tags" >/dev/null 2>&1
}
stack_tagged_for_fleet() { # <stack>
  local tags
  tags="$(awsx cloudformation describe-stacks --stack-name "$1" \
    --query 'Stacks[0].Tags' --output json 2>/dev/null || echo '[]')"
  jq -e --arg fleet "$FLEET" '.[]? | select(.Key == "eqo:fleet" and .Value == $fleet)' <<<"$tags" >/dev/null 2>&1
}
collisions=""
while read -r name; do
  [ -n "$name" ] || continue
  role_tagged_for_fleet "$name" || collisions+=" iam-role:$name"
done < <(awsx iam list-roles --query 'Roles[].RoleName' --output text | tr '\t' '\n' | grep "^$FLEET-" || true)
while read -r id; do
  [ -n "$id" ] || continue
  stack_tagged_for_fleet "$id" || collisions+=" cfn-stack:$id"
done < <(awsx cloudformation list-stacks \
  --stack-status-filter CREATE_IN_PROGRESS CREATE_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE \
  --query 'StackSummaries[].StackName' --output text | tr '\t' '\n' \
  | grep -E "^($FLEET-|eksctl-$FLEET-)" || true)
if [ -z "$collisions" ]; then
  pass "name: no untagged $FLEET-* IAM role or CFN stack (account shared, names unique)"
else
  bad "name: $FLEET is taken by resources not tagged for this fleet:$collisions"
fi

# --- this host's egress is on the admin allowlist (WARN only) -----------------
egress="$(curl -s -m 10 https://checkip.amazonaws.com || true)"
if [ -n "$egress" ]; then
  if python3 - "$egress" "$EKS_ADMIN_CIDRS" <<'PY'
import sys, ipaddress
ip = ipaddress.ip_address(sys.argv[1].strip())
for cidr in sys.argv[2].replace(',', ' ').split():
    if ip in ipaddress.ip_network(cidr, strict=False):
        sys.exit(0)
sys.exit(1)
PY
  then
    pass "egress: $egress is inside EKS_ADMIN_CIDRS ($EKS_ADMIN_CIDRS)"
  else
    warn_line "egress: $egress is OUTSIDE EKS_ADMIN_CIDRS ($EKS_ADMIN_CIDRS) — the build works, but kubectl from this host will not reach the public API endpoints until the binding adds it"
  fi
else
  warn_line "egress: could not resolve this host's egress IP (checkip unreachable) — skipping the allowlist check"
fi

if [ "$failures" -gt 0 ]; then
  printf 'preflight: %d FAIL(s)\n' "$failures" >&2
  exit 1
fi
printf 'preflight: all checks passed\n'

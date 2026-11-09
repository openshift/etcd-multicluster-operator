#!/usr/bin/env bash
# Harness-driven quorum VIP on AWS (#7, ADR-0010): one internal Network
# Load Balancer per EtcdCluster, TCP passthrough (no TLS termination,
# ADR-0003), with IP targets that are the members' client endpoints. Run
# on the HOST. The operator only declares and health-reports the endpoint
# (spec.endpoint.provider: external); this script owns the NLB and keeps
# its targets in step with the cluster:
#
#   harness/aws/nlb.sh up <name>          create TG + NLB + listener; print DNS
#   harness/aws/nlb.sh sync <name>        targets := EtcdCluster status.endpoints
#   harness/aws/nlb.sh wait <name>        until every registered target is healthy
#   harness/aws/nlb.sh status <name>      target health table
#   harness/aws/nlb.sh dns <name>         the NLB's DNS name (empty if absent)
#   harness/aws/nlb.sh down <name>        delete listener, NLB, TG
#
# <name> is the EtcdCluster name (also the NLB and TG name stem). The
# cluster is read from QUORUM_NAMESPACE on the fleet's mgmt cluster.
#
# Placement (ADR-0010 durability rule): the NLB lives in a member VPC,
# never only in mgmt's — NLB_VPC (default dp1) — across that VPC's private
# subnets, cross-zone on. Members in other VPCs are IP targets over the
# TGW, registered with AvailabilityZone=all as AWS requires for addresses
# outside the NLB's VPC; source IPs are the NLB's (client IP preservation
# is off for IP targets), which the fleet SGs admit from 10.0.0.0/8.
#
# Health checks are the fastest NLB allows: TCP every 5s, 2 failures to
# unhealthy, 2 successes to healthy. That floor, not etcd, bounds how fast
# a NEW consumer connection stops landing on a dead member (#17's 5000 ms
# bound is recorded against it, not moved). Deregistration delay is 0 so
# a retarget takes effect at once.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../lib.sh"     # wait_for, log, fail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"        # awsx, stack_output, fleet params
set -euo pipefail

usage() { echo "usage: $0 up|sync|wait|status|dns|down <etcdcluster-name>" >&2; exit 2; }
[ $# -eq 2 ] || usage
CMD="$1"; NAME="$2"

NLB_VPC="${NLB_VPC:-dp1}"
NLB_PORT="${NLB_PORT:-2379}"          # the VIP's client port (spec.endpoint.port)
TARGET_PORT=12379                     # members' client port on their nodes
QUORUM_NAMESPACE="${QUORUM_NAMESPACE:-etcd-multicluster}"
KCFG="$AWS_STATE_DIR/kubeconfig"
LB_NAME="$NAME"
TG_NAME="$NAME-$TARGET_PORT"
[ ${#TG_NAME} -le 32 ] || fail "target group name $TG_NAME exceeds 32 characters"

kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

vpc_id()     { stack_output "$(vpc_stack "$NLB_VPC")" VpcId; }
subnets()    { stack_output "$(vpc_stack "$NLB_VPC")" PrivateSubnetIds | tr ',' ' '; }
lb_arn()     { awsx elbv2 describe-load-balancers --names "$LB_NAME" \
                 --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true; }
tg_arn()     { awsx elbv2 describe-target-groups --names "$TG_NAME" \
                 --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true; }
present()    { [ -n "$1" ] && [ "$1" != None ]; }

# in_nlb_vpc <ip> — exit 0 iff the address is inside the NLB's VPC CIDR
in_nlb_vpc() {
  python3 -c 'import ipaddress,sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]) else 1)' \
    "$1" "${VPC_CIDR[$NLB_VPC]}"
}

up() {
  local tg lb
  tg="$(tg_arn)"
  if ! present "$tg"; then
    tg="$(awsx elbv2 create-target-group --name "$TG_NAME" --protocol TCP --port "$TARGET_PORT" \
      --target-type ip --vpc-id "$(vpc_id)" \
      --health-check-protocol TCP --health-check-interval-seconds 5 \
      --health-check-timeout-seconds 2 \
      --healthy-threshold-count 2 --unhealthy-threshold-count 2 \
      --tags Key=fleet,Value="$FLEET" Key=etcdcluster,Value="$NAME" \
      --query 'TargetGroups[0].TargetGroupArn' --output text)"
    log "target group $TG_NAME created"
  fi
  awsx elbv2 modify-target-group-attributes --target-group-arn "$tg" --attributes \
    Key=deregistration_delay.timeout_seconds,Value=0 \
    Key=deregistration_delay.connection_termination.enabled,Value=true >/dev/null

  lb="$(lb_arn)"
  if ! present "$lb"; then
    # shellcheck disable=SC2046 # one subnet ID per word
    lb="$(awsx elbv2 create-load-balancer --name "$LB_NAME" --type network --scheme internal \
      --subnets $(subnets) \
      --tags Key=fleet,Value="$FLEET" Key=etcdcluster,Value="$NAME" \
      --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
    log "NLB $LB_NAME created in $NLB_VPC's private subnets"
  fi
  awsx elbv2 modify-load-balancer-attributes --load-balancer-arn "$lb" --attributes \
    Key=load_balancing.cross_zone.enabled,Value=true >/dev/null
  if [ "$(awsx elbv2 describe-listeners --load-balancer-arn "$lb" \
          --query "length(Listeners[?Port==\`$NLB_PORT\`])" --output text)" = 0 ]; then
    awsx elbv2 create-listener --load-balancer-arn "$lb" --protocol TCP --port "$NLB_PORT" \
      --default-actions Type=forward,TargetGroupArn="$tg" >/dev/null
  fi
  awsx elbv2 wait load-balancer-available --load-balancer-arns "$lb"
  log "NLB $LB_NAME active: $(dns) TCP/$NLB_PORT -> members TCP/$TARGET_PORT"
}

dns() {
  local lb; lb="$(lb_arn)"
  present "$lb" || return 0
  awsx elbv2 describe-load-balancers --load-balancer-arns "$lb" \
    --query 'LoadBalancers[0].DNSName' --output text
}

# sync — register the cluster's member client endpoints and deregister
# anything else. The cluster's status.endpoints is the operator's truth
# for where members are, so a member move is retargeted by re-running
# this; nothing in the NLB is derived independently.
sync() {
  local tg want have ip args
  tg="$(tg_arn)"; present "$tg" || fail "no target group $TG_NAME — run '$0 up $NAME' first"
  want="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$NAME" -o jsonpath='{.status.endpoints[*]}' \
    | tr ' ' '\n' | sed -E 's#^https://([^:]+):.*#\1#' | grep -E '^[0-9.]+$' | sort -u || true)"
  [ -n "$want" ] || fail "EtcdCluster $NAME publishes no member endpoints yet"
  have="$(awsx elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].Target.Id' --output text | tr '\t' '\n' | grep . | sort -u || true)"
  for ip in $want; do
    if ! grep -qx "$ip" <<<"$have"; then
      args="Id=$ip,Port=$TARGET_PORT"
      in_nlb_vpc "$ip" || args="$args,AvailabilityZone=all"
      awsx elbv2 register-targets --target-group-arn "$tg" --targets "$args"
      log "registered $ip"
    fi
  done
  for ip in $have; do
    if ! grep -qx "$ip" <<<"$want"; then
      args="Id=$ip,Port=$TARGET_PORT"
      in_nlb_vpc "$ip" || args="$args,AvailabilityZone=all"
      awsx elbv2 deregister-targets --target-group-arn "$tg" --targets "$args"
      log "deregistered $ip"
    fi
  done
  log "targets for $NAME: $(echo "$want" | paste -sd' ' -)"
}

status() {
  local tg; tg="$(tg_arn)"; present "$tg" || { log "no target group $TG_NAME"; return 0; }
  awsx elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.AvailabilityZone,TargetHealth.State,TargetHealth.Reason]' \
    --output text
}

wait_healthy() {
  local tg; tg="$(tg_arn)"; present "$tg" || fail "no target group $TG_NAME"
  wait_for "every $TG_NAME target healthy" 300 bash -c "
    s=\"\$(aws --profile '$AWS_PROFILE' --region '$AWS_REGION' elbv2 describe-target-health \
        --target-group-arn '$tg' --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)\"
    [ -n \"\$s\" ] && ! echo \"\$s\" | tr '\t' '\n' | grep -qv '^healthy$'"
}

down() {
  local lb tg
  lb="$(lb_arn)"
  if present "$lb"; then
    awsx elbv2 delete-load-balancer --load-balancer-arn "$lb"
    awsx elbv2 wait load-balancers-deleted --load-balancer-arns "$lb"
    log "NLB $LB_NAME deleted"
  fi
  tg="$(tg_arn)"
  if present "$tg"; then
    # A TG stays "in use" briefly after its NLB is gone; retry.
    local _
    for _ in 1 2 3 4 5 6; do
      awsx elbv2 delete-target-group --target-group-arn "$tg" 2>/dev/null && { log "target group $TG_NAME deleted"; return 0; }
      sleep 10
    done
    fail "could not delete target group $TG_NAME"
  fi
}

# The identity banner goes to stderr so `dns` prints only the name and can
# be captured directly.
require_identity >&2
case "$CMD" in
  up)     up ;;
  sync)   sync ;;
  wait)   wait_healthy ;;
  status) status ;;
  dns)    dns ;;
  down)   down ;;
  *) usage ;;
esac

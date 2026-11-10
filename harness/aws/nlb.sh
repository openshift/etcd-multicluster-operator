#!/usr/bin/env bash
# Harness-driven fleet VIP on AWS (#7, ADR-0010/0030): ONE internal
# Network Load Balancer shared by every EtcdCluster, TCP passthrough (no
# TLS termination, ADR-0003), with one target group and listener per
# quorum. Targets are the members' advertised client endpoints
# (nodeIP:clientNodePort from status.endpoints), registered with the
# per-target Port — member NodePorts are unrelated, so the target group's
# health check MUST follow the traffic port. Run on the HOST. The operator
# only declares and health-reports the endpoint (spec.endpoint.provider:
# external); this script owns the NLB and keeps its targets in step:
#
#   harness/aws/nlb.sh up                 ensure the fleet NLB; print its DNS
#   harness/aws/nlb.sh attach <quorum>    TG <quorum>-tg + listener on the
#                                         quorum's spec.endpoint.port
#   harness/aws/nlb.sh sync <quorum>      targets := status.endpoints, each
#                                         registered with its parsed Port
#   harness/aws/nlb.sh wait <quorum>      until every target of that quorum is healthy
#   harness/aws/nlb.sh status <quorum>    target health table (id, port, state)
#   harness/aws/nlb.sh tg <quorum>        the quorum's target-group ARN
#   harness/aws/nlb.sh dns                the fleet NLB's DNS name
#   harness/aws/nlb.sh detach <quorum>    delete the quorum's listener + TG
#   harness/aws/nlb.sh down               delete the NLB only when it has
#                                         zero listeners; otherwise list the
#                                         quorums still attached and fail
#
# <quorum> is the EtcdCluster name, read from QUORUM_NAMESPACE on the
# fleet's mgmt cluster. Per-quorum objects are tagged
# fleet=<fleet>,etcdcluster=<quorum> so detach/down can find them.
#
# Placement (ADR-0010 durability rule): the NLB lives in a member VPC,
# never only in mgmt's — NLB_VPC (default dp1) — across that VPC's private
# subnets, cross-zone on. Members in other VPCs are IP targets over the
# TGW, registered with AvailabilityZone=all as AWS requires for addresses
# outside the NLB's VPC; source IPs are the NLB's (client IP preservation
# is off for IP targets), which the fleet SGs admit from 10.0.0.0/8.
#
# Health checks are the fastest NLB allows: TCP every 5s, 2 failures to
# unhealthy, 2 successes to healthy, against each target's registered
# port (traffic-port). That floor, not etcd, bounds how fast a NEW
# consumer connection stops landing on a dead member (#17's 5000 ms bound
# is recorded against it, not moved). Deregistration delay is 0 so a
# retarget takes effect at once.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../lib.sh"     # wait_for, log, fail
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"        # awsx, stack_output, fleet params
set -euo pipefail

usage() {
  echo "usage: $0 up|dns | attach|sync|wait|status|tg|detach <quorum> | down" >&2
  exit 2
}
[ $# -ge 1 ] || usage
CMD="$1"
NAME=""
case "$CMD" in
  up|dns|down|listeners) [ $# -eq 1 ] || usage ;;
  attach|sync|wait|status|tg|detach) [ $# -eq 2 ] || usage; NAME="$2" ;;
  *) usage ;;
esac

NLB_VPC="${NLB_VPC:-dp1}"
QUORUM_NAMESPACE="${QUORUM_NAMESPACE:-etcd-multicluster}"
KCFG="$AWS_STATE_DIR/kubeconfig"
LB_NAME="$FLEET-vip"
[ ${#LB_NAME} -le 32 ] || fail "NLB name $LB_NAME exceeds 32 characters"

kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

# tg_name <quorum> — the quorum's target-group name, at most 32 chars
# (a hash suffix keeps long quorum names valid without collisions).
tg_name() {
  local n="$1-tg"
  if [ ${#n} -le 32 ]; then
    printf '%s' "$n"
  else
    printf '%s-%s' "${n:0:23}" "$(printf '%s' "$1" | sha256sum | cut -c1-8)"
  fi
}

# listener_port <quorum> — the port the quorum declares in spec.endpoint
listener_port() {
  local p
  p="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath='{.spec.endpoint.port}' 2>/dev/null || true)"
  printf '%s' "${p:-2379}"
}

vpc_id()   { stack_output "$(vpc_stack "$NLB_VPC")" VpcId; }
subnets()  { stack_output "$(vpc_stack "$NLB_VPC")" PrivateSubnetIds | tr ',' ' '; }
lb_arn()   { awsx elbv2 describe-load-balancers --names "$LB_NAME" \
               --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true; }
tg_arn()   { awsx elbv2 describe-target-groups --names "$(tg_name "$1")" \
               --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true; }
present()  { [ -n "$1" ] && [ "$1" != None ]; }

# in_nlb_vpc <ip> — exit 0 iff the address is inside the NLB's VPC CIDR
in_nlb_vpc() {
  python3 -c 'import ipaddress,sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]) else 1)' \
    "$1" "${VPC_CIDR[$NLB_VPC]}"
}

# ensure_tg <quorum> — create or converge the quorum's target group
ensure_tg() {
  local name="$1" tg port
  tg="$(tg_arn "$name")"
  port="$(listener_port "$name")"
  if ! present "$tg"; then
    tg="$(awsx elbv2 create-target-group --name "$(tg_name "$name")" \
      --protocol TCP --port "$port" --target-type ip --vpc-id "$(vpc_id)" \
      --health-check-protocol TCP --health-check-port traffic-port \
      --health-check-interval-seconds 5 --health-check-timeout-seconds 2 \
      --healthy-threshold-count 2 --unhealthy-threshold-count 2 \
      --tags Key=fleet,Value="$FLEET" Key=etcdcluster,Value="$name" \
      --query 'TargetGroups[0].TargetGroupArn' --output text)"
    log "target group $(tg_name "$name") created (port $port, health check traffic-port)"
  else
    awsx elbv2 modify-target-group --target-group-arn "$tg" \
      --health-check-protocol TCP --health-check-port traffic-port \
      --health-check-interval-seconds 5 --health-check-timeout-seconds 2 \
      --healthy-threshold-count 2 --unhealthy-threshold-count 2 >/dev/null
  fi
  awsx elbv2 modify-target-group-attributes --target-group-arn "$tg" --attributes \
    Key=deregistration_delay.timeout_seconds,Value=0 \
    Key=deregistration_delay.connection_termination.enabled,Value=true >/dev/null
  printf '%s' "$tg"
}

# ensure_listener <quorum> <tg> — one listener per quorum on the fleet NLB
ensure_listener() {
  local name="$1" tg="$2" port existing
  port="$(listener_port "$name")"
  existing="$(awsx elbv2 describe-listeners --load-balancer-arn "$(lb_arn)" \
    --query "Listeners[?Port==\`$port\`].ListenerArn" --output text)"
  if present "$existing"; then
    # A listener on this port must already forward to this quorum's TG;
    # anything else means two quorums declared the same endpoint port.
    local current
    current="$(awsx elbv2 describe-listeners --load-balancer-arn "$(lb_arn)" \
      --query "Listeners[?Port==\`$port\`].DefaultActions[0].TargetGroupArn" --output text)"
    [ "$current" = "$tg" ] \
      || fail "listener :$port already forwards to $current, not $tg — two quorums share an endpoint port"
    log "listener :$port for $name already attached"
    return 0
  fi
  awsx elbv2 create-listener --load-balancer-arn "$(lb_arn)" --protocol TCP --port "$port" \
    --default-actions Type=forward,TargetGroupArn="$tg" \
    --tags Key=fleet,Value="$FLEET" Key=etcdcluster,Value="$name" >/dev/null
  log "listener :$port for $name attached to $(tg_name "$name")"
}

# want_targets <quorum> — "ip port" lines from the cluster's
# status.endpoints (https://nodeIP:clientNodePort)
want_targets() {
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath='{.status.endpoints[*]}' \
    | tr ' ' '\n' | sed -nE 's#^https://([^:]+):([0-9]+).*#\1 \2#p' | sort -u
}

# have_targets <tg> — "ip port" lines currently registered
have_targets() {
  awsx elbv2 describe-target-health --target-group-arn "$1" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.Port]' --output text \
    | tr '\t' ' ' | grep -v '^None ' | sort -u || true
}

up() {
  local lb
  lb="$(lb_arn)"
  if ! present "$lb"; then
    # shellcheck disable=SC2046 # one subnet ID per word
    lb="$(awsx elbv2 create-load-balancer --name "$LB_NAME" --type network --scheme internal \
      --subnets $(subnets) \
      --tags Key=fleet,Value="$FLEET" \
      --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
    log "fleet NLB $LB_NAME created in $NLB_VPC's private subnets"
  fi
  awsx elbv2 modify-load-balancer-attributes --load-balancer-arn "$lb" --attributes \
    Key=load_balancing.cross_zone.enabled,Value=true >/dev/null
  awsx elbv2 wait load-balancer-available --load-balancer-arns "$lb"
  dns
}

dns() {
  local lb; lb="$(lb_arn)"
  present "$lb" || return 0
  awsx elbv2 describe-load-balancers --load-balancer-arns "$lb" \
    --query 'LoadBalancers[0].DNSName' --output text
}

attach() {
  local lb tg
  lb="$(lb_arn)"; present "$lb" || fail "no fleet NLB $LB_NAME — run '$0 up' first"
  tg="$(ensure_tg "$NAME")"
  ensure_listener "$NAME" "$tg"
  awsx elbv2 wait load-balancer-available --load-balancer-arns "$lb"
  log "attached $NAME: TCP/$(listener_port "$NAME") -> $(tg_name "$NAME")"
  log "health checks follow each target's registered port (traffic-port)"
}

# sync — register each member's advertised nodeIP:nodePort and deregister
# anything else. status.endpoints is the operator's truth for where the
# members are, so a member move is retargeted by re-running this.
sync() {
  local tg want have pair ip port args
  tg="$(tg_arn "$NAME")"; present "$tg" || fail "no target group for $NAME — run '$0 attach $NAME' first"
  want="$(want_targets "$NAME")"
  [ -n "$want" ] || fail "EtcdCluster $NAME publishes no member endpoints yet"
  have="$(have_targets "$tg")"
  while read -r ip port; do
    [ -n "$ip" ] || continue
    if ! grep -qx "$ip $port" <<<"$have"; then
      args="Id=$ip,Port=$port"
      in_nlb_vpc "$ip" || args="$args,AvailabilityZone=all"
      awsx elbv2 register-targets --target-group-arn "$tg" --targets "$args"
      log "registered $ip:$port"
    fi
  done <<<"$want"
  while read -r ip port; do
    [ -n "$ip" ] || continue
    if ! grep -qx "$ip $port" <<<"$want"; then
      args="Id=$ip,Port=$port"
      in_nlb_vpc "$ip" || args="$args,AvailabilityZone=all"
      awsx elbv2 deregister-targets --target-group-arn "$tg" --targets "$args"
      log "deregistered $ip:$port"
    fi
  done <<<"$have"
  log "targets for $NAME: $(printf '%s' "$want" | paste -sd' ' -)"
}

status() {
  local tg; tg="$(tg_arn "$NAME")"
  present "$tg" || { log "no target group for $NAME"; return 0; }
  awsx elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,Target.AvailabilityZone,TargetHealth.State,TargetHealth.Reason]' \
    --output text
}

tg_cmd() {
  local tg; tg="$(tg_arn "$NAME")"
  present "$tg" || fail "no target group for $NAME — run '$0 attach $NAME' first"
  printf '%s\n' "$tg"
}

wait_healthy() {
  local tg; tg="$(tg_arn "$NAME")"; present "$tg" || fail "no target group for $NAME"
  wait_for "every $(tg_name "$NAME") target healthy" 300 bash -c "
    s=\"\$(aws --profile '$AWS_PROFILE' --region '$AWS_REGION' elbv2 describe-target-health \
        --target-group-arn '$tg' --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)\"
    [ -n \"\$s\" ] && ! echo \"\$s\" | tr '\t' '\n' | grep -qv '^healthy$'"
}

# detach — delete the quorum's listener(s) (found by tag) and its TG,
# retrying the TG while AWS still reports it in use.
detach() {
  local lb tg arn tagval _
  lb="$(lb_arn)"
  if present "$lb"; then
    for arn in $(awsx elbv2 describe-listeners --load-balancer-arn "$lb" \
                   --query 'Listeners[].ListenerArn' --output text 2>/dev/null || true); do
      [ -n "$arn" ] && [ "$arn" != None ] || continue
      tagval="$(awsx elbv2 describe-tags --resource-arns "$arn" \
        --query "TagDescriptions[0].Tags[?Key=='etcdcluster'].Value" --output text 2>/dev/null || true)"
      if [ "$tagval" = "$NAME" ]; then
        awsx elbv2 delete-listener --listener-arn "$arn" >/dev/null
        log "listener for $NAME deleted"
      fi
    done
  fi
  tg="$(tg_arn "$NAME")"
  if present "$tg"; then
    for _ in 1 2 3 4 5 6; do
      if awsx elbv2 delete-target-group --target-group-arn "$tg" 2>/dev/null; then
        log "target group $(tg_name "$NAME") deleted"
        return 0
      fi
      sleep 10
    done
    fail "could not delete target group $(tg_name "$NAME")"
  fi
  log "no target group for $NAME"
}

# down — the fleet NLB may only go when it fronts nothing. Otherwise list
# the quorums still attached (by listener tag) and fail: deleting it would
# silently break their consumers.
down() {
  local lb count remaining arn tagval
  lb="$(lb_arn)"
  if ! present "$lb"; then log "no fleet NLB $LB_NAME"; return 0; fi
  count="$(awsx elbv2 describe-listeners --load-balancer-arn "$lb" \
    --query 'length(Listeners)' --output text)"
  if [ "${count:-0}" != 0 ]; then
    remaining=""
    for arn in $(awsx elbv2 describe-listeners --load-balancer-arn "$lb" \
                   --query 'Listeners[].ListenerArn' --output text 2>/dev/null || true); do
      [ -n "$arn" ] && [ "$arn" != None ] || continue
      tagval="$(awsx elbv2 describe-tags --resource-arns "$arn" \
        --query "TagDescriptions[0].Tags[?Key=='etcdcluster'].Value" --output text 2>/dev/null || true)"
      remaining+="${tagval:-untagged} "
    done
    fail "NLB $LB_NAME still fronts $count listener(s): ${remaining:-unknown} — detach each quorum first"
  fi
  awsx elbv2 delete-load-balancer --load-balancer-arn "$lb"
  awsx elbv2 wait load-balancers-deleted --load-balancer-arns "$lb"
  log "fleet NLB $LB_NAME deleted"
}

# The identity banner goes to stderr so `up`/`dns` stdout stays clean.
require_identity >&2
case "$CMD" in
  up)        up ;;
  dns)       dns ;;
  attach)    attach ;;
  sync)      sync ;;
  wait)      wait_healthy ;;
  status)    status ;;
  tg)        tg_cmd ;;
  detach)    detach ;;
  down)      down ;;
  # listeners — print how many listeners the fleet NLB fronts (one per
  # attached quorum). The e2e multi suite asserts on this count.
  listeners) awsx elbv2 describe-listeners --load-balancer-arn "$(lb_arn)" \
               --query 'length(Listeners)' --output text ;;
  *) usage ;;
esac

#!/usr/bin/env bash
# Read-only fleet NLB helpers (#7, #35; ADR-0010/0029/0030/0031). The
# control operator owns the fleet endpoint tier now: it creates the single
# internal NLB (in the dedicated, cluster-less VIP VPC — ADR-0031 D9 —
# cross-zone on), one target group + listener
# per quorum, and renders a TargetGroupBinding per member that each data
# plane's AWS Load Balancer Controller reconciles into registrations of
# the member pod IPs. Nothing here mutates the fleet; these verbs read AWS
# state, which stays the truth the AWS e2e suites assert on:
#
#   harness/aws/nlb.sh dns                the fleet NLB's DNS name
#   harness/aws/nlb.sh tg <quorum>        the quorum's target-group ARN
#   harness/aws/nlb.sh status <quorum>    target health table
#                                         (id, port, zone, state, reason)
#   harness/aws/nlb.sh wait <quorum>      until every target of that quorum
#                                         is healthy
#
# <quorum> is the EtcdCluster name. The operator names target groups
# <quorum>-tg (sha256-suffixed past 32 chars) and registers member pod IPs
# on port 2379; targets outside the NLB's VPC carry AvailabilityZone=all.
# TCP passthrough, health check follows the traffic port (every 5s, 2/2),
# and deregistration delay is 0 (ADR-0029 floor). Run on the HOST.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/../lib.sh"     # wait_for, log, fail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"        # awsx, fleet params
set -euo pipefail

usage() { echo "usage: $0 dns | status|tg|wait <quorum>" >&2; exit 2; }
[ $# -ge 1 ] || usage
CMD="$1"
NAME=""
case "$CMD" in
  dns) [ $# -eq 1 ] || usage ;;
  status|tg|wait) [ $# -eq 2 ] || usage; NAME="$2" ;;
  *) usage ;;
esac

LB_NAME="$FLEET-vip"

# tg_name <quorum> — the quorum's target-group name, at most 32 chars
# (a hash suffix keeps long quorum names valid without collisions). This
# must match the control operator's naming (ADR-0031 D2).
tg_name() {
  local n="$1-tg"
  if [ ${#n} -le 32 ]; then
    printf '%s' "$n"
  else
    printf '%s-%s' "${n:0:23}" "$(printf '%s' "$1" | sha256sum | cut -c1-8)"
  fi
}

lb_arn() { awsx elbv2 describe-load-balancers --names "$LB_NAME" \
             --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true; }
tg_arn() { awsx elbv2 describe-target-groups --names "$(tg_name "$1")" \
             --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true; }
present() { [ -n "$1" ] && [ "$1" != None ]; }

dns() {
  local lb; lb="$(lb_arn)"
  present "$lb" || return 0
  awsx elbv2 describe-load-balancers --load-balancer-arns "$lb" \
    --query 'LoadBalancers[0].DNSName' --output text
}

status() {
  local tg; tg="$(tg_arn "$NAME")"
  present "$tg" || { log "no target group for $NAME yet (the control operator creates it on reconcile)"; return 0; }
  awsx elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.Port,Target.AvailabilityZone,TargetHealth.State,TargetHealth.Reason]' \
    --output text
}

tg_cmd() {
  local tg; tg="$(tg_arn "$NAME")"
  present "$tg" || fail "no target group $(tg_name "$NAME") — the control operator creates it when the quorum reconciles"
  printf '%s\n' "$tg"
}

wait_healthy() {
  local tg; tg="$(tg_arn "$NAME")"; present "$tg" || fail "no target group for $NAME"
  wait_for "every $(tg_name "$NAME") target healthy" 300 bash -c "
    s=\"\$(aws --profile '$AWS_PROFILE' --region '$AWS_REGION' elbv2 describe-target-health \
        --target-group-arn '$tg' --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)\"
    [ -n \"\$s\" ] && ! echo \"\$s\" | tr '\t' '\n' | grep -qv '^healthy$'"
}

# The identity banner goes to stderr so `dns` stdout stays clean.
require_identity >&2
case "$CMD" in
  dns)    dns ;;
  status) status ;;
  tg)     tg_cmd ;;
  wait)   wait_healthy ;;
  *)      usage ;;
esac

#!/usr/bin/env bash
# Read-only fleet NLB pool helpers (#7, #35, #36; ADR-0010/0029/0030/0031/
# 0043). The control operator owns the fleet endpoint tier: it creates an
# NLB POOL <fleet>-vip-0, -1, ... (internal, in the dedicated, cluster-less
# VIP VPC — ADR-0031 D9 — cross-zone on, at most 50 listeners each — the
# quota), one target group + listener per quorum on the lowest slot with
# room, and renders a TargetGroupBinding per member that each data plane's
# AWS Load Balancer Controller reconciles into registrations of the member
# pod IPs. The operator picks every listener port (--endpoint-port-range)
# and publishes the consumer URL in status.endpoint. Nothing here mutates
# the fleet; these verbs read AWS state (and the published status.endpoint),
# which stay the truth the AWS e2e suites assert on:
#
#   harness/aws/nlb.sh pool               one line per pool NLB:
#                                         <name> <state> <listeners>
#   harness/aws/nlb.sh dns <quorum>       the NLB DNS name in the quorum's
#                                         status.endpoint
#   harness/aws/nlb.sh slot <quorum>      "<nlb-name> <dns> <port>" of the
#                                         listener TAGGED with the quorum —
#                                         what AWS holds, independent of
#                                         what status.endpoint publishes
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

usage() { echo "usage: $0 pool | dns|slot|status|tg|wait <quorum>" >&2; exit 2; }
[ $# -ge 1 ] || usage
CMD="$1"
NAME=""
case "$CMD" in
  pool) [ $# -eq 1 ] || usage ;;
  dns|slot|status|tg|wait) [ $# -eq 2 ] || usage; NAME="$2" ;;
  *) usage ;;
esac

# The pool base (--aws-nlb-name): members are <base>-<n>.
LB_BASE="$FLEET-vip"
KCFG="$AWS_STATE_DIR/kubeconfig"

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

# pool_rows — one "<name> <arn> <dns> <state>" line per pool NLB, in name
# order. The name filter mirrors the operator's (^<base>-<digits>$), so an
# unrelated NLB that merely shares the prefix is never counted.
pool_rows() {
  awsx elbv2 describe-load-balancers \
      --query "LoadBalancers[?starts_with(LoadBalancerName, '$LB_BASE-')].[LoadBalancerName,LoadBalancerArn,DNSName,State.Code]" \
      --output text 2>/dev/null \
    | grep -E "^$LB_BASE-[0-9]+[[:space:]]" | sort -V || true
}

tg_arn() { awsx elbv2 describe-target-groups --names "$(tg_name "$1")" \
             --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true; }
present() { [ -n "$1" ] && [ "$1" != None ]; }

# quorum_status_endpoint — the quorum's published consumer URL
quorum_status_endpoint() {
  kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$QUORUM_NAMESPACE" \
    get etcdcluster "$NAME" -o jsonpath='{.status.endpoint}' 2>/dev/null || true
}

pool() {
  local name arn dns state n
  while read -r name arn dns state; do
    [ -n "$name" ] || continue
    n="$(awsx elbv2 describe-listeners --load-balancer-arn "$arn" \
      --query 'length(Listeners)' --output text)"
    printf '%s %s %s\n' "$name" "$state" "$n"
  done < <(pool_rows)
}

# dns — the host of status.endpoint (https://<dns>:<port>)
dns() {
  local ep; ep="$(quorum_status_endpoint)"
  [ -n "$ep" ] || return 0
  ep="${ep#*://}"
  printf '%s\n' "${ep%:*}"
}

# slot — the pool NLB, DNS name and port of the listener tagged
# etcdcluster=<quorum>. describe-tags takes at most 20 ARNs per call, so the
# listeners of each NLB (<= 50) go through in batches of 20.
slot() {
  local name arn dns state larn lport tagged
  while read -r name arn dns state; do
    [ -n "$name" ] || continue
    tagged="$(awsx elbv2 describe-listeners --load-balancer-arn "$arn" \
        --query 'Listeners[].ListenerArn' --output text \
      | tr '\t' '\n' | grep . \
      | xargs -r -n 20 aws --profile "$AWS_PROFILE" --region "$AWS_REGION" elbv2 describe-tags \
          --query "TagDescriptions[?Tags[?Key=='etcdcluster' && Value=='$NAME']].ResourceArn" \
          --output text --resource-arns \
      | tr '\t' '\n' | grep . || true)"
    for larn in $tagged; do
      lport="$(awsx elbv2 describe-listeners --listener-arns "$larn" \
        --query 'Listeners[0].Port' --output text)"
      printf '%s %s %s\n' "$name" "$dns" "$lport"
    done
  done < <(pool_rows)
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

# The identity banner goes to stderr so stdout stays clean for the verbs.
require_identity >&2
case "$CMD" in
  pool)   pool ;;
  dns)    dns ;;
  slot)   slot ;;
  status) status ;;
  tg)     tg_cmd ;;
  wait)   wait_healthy ;;
  *)      usage ;;
esac

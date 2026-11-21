#!/usr/bin/env bash
# shellcheck disable=SC2016 # the AWS --query JMESPath literals carry backticks
# Whole-fleet lifecycle (#45, Task 0.6). Run on the HOST, against the
# site binding. Every step is idempotent and re-runnable: a failed step
# stops the run with its exit code and the fix-and-re-run hint, and the
# step markers (=== STEP / === STEP EXIT) land in the binding's state
# dir fleet.log.
#
#   scripts/aws/fleet.sh up     preflight -> cluster VPCs (parallel) ->
#                               vip VPC -> TGW -> attach (vip included) ->
#                               clusters (mgmt first, data planes parallel)
#                               -> registry -> deploy -> verify
#   scripts/aws/fleet.sh park   zero harness quorums (operators live, so
#                               their finalizers clean up) -> LBC down ->
#                               STS down -> record the fleet clusters'
#                               OIDC provider ARNs -> clusters destroy ->
#                               delete exactly those providers -> assert
#                               no cluster, no fleet NLB, no orphan EBS.
#                               Keeps VPCs/TGW/bastions (D7: ~$10/day).
#   scripts/aws/fleet.sh down   park -> TGW down (attachments drained) ->
#                               network destroy (vip included) -> registry
#                               down -> runner role down -> mgmt control
#                               role down -> status --expect-empty
#   scripts/aws/fleet.sh status [--expect-empty]
#                               one line per resource class, in down's
#                               teardown order, everything scoped to the
#                               fleet's names or tags (the oidc count is
#                               the union of the live issuers, the
#                               recorded ARNs and the eksctl-tagged
#                               providers); with --expect-empty any
#                               non-zero count exits 1
#
# The account is shared (a ROSA cluster, other fleets, ~50 OIDC
# providers that are not ours): park/down only ever touch resources
# NAMED for $FLEET or tagged eqo:fleet=$FLEET, plus OIDC providers whose
# exact ARNs were recorded in state before the clusters were deleted —
# never a pattern delete.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../lib.sh"     # log, fail, wait_for
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"        # awsx, fleet params, binding state dir
set -euo pipefail

usage() {
  cat >&2 <<EOF
usage: $0 up|park|down|status [--expect-empty]
planes: ${AWS_CLUSTERS[*]}
EOF
  exit 2
}
[ $# -ge 1 ] || usage
CMD="$1"; shift
case "$CMD" in
  up|park|down) [ $# -eq 0 ] || usage ;;
  status) case "${1:-}" in ""|--expect-empty) ;; *) usage ;; esac ;;
  *) usage ;;
esac

DPS=()
for c in "${AWS_CLUSTERS[@]}"; do
  if is_data_plane "$c"; then DPS+=("$c"); fi
done
NLB_NAME="$FLEET-vip"
FLEET_LOG="$AWS_STATE_DIR/fleet.log"
OIDC_STATE="$AWS_STATE_DIR/oidc-providers"
ACCOUNT_ID=""

account_id() {
  if [ -z "$ACCOUNT_ID" ]; then
    ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
    [ -n "$ACCOUNT_ID" ] || fail "could not resolve the AWS account id"
  fi
  printf '%s' "$ACCOUNT_ID"
}

# --- step runner -------------------------------------------------------------
# step <name> <argv...> — run one step, its output teed to $FLEET_LOG
# between the marker pair; a failed step stops the run (every step is
# idempotent, so re-running the verb resumes at the failure). The
# pipeline's status is the step's (pipefail: the rightmost nonzero — tee
# does not fail).
step() {
  local name="$1"; shift
  local rc=0
  printf '=== STEP %s\n' "$name" | tee -a "$FLEET_LOG"
  "$@" 2>&1 | tee -a "$FLEET_LOG" || rc=$?
  printf '=== STEP EXIT %s rc=%d\n' "$name" "$rc" | tee -a "$FLEET_LOG"
  [ "$rc" -eq 0 ] \
    || fail "step $name failed (rc=$rc) — fix and re-run '$0 $CMD'; every step is idempotent"
}

# --- up ----------------------------------------------------------------------
preflight_step()   { "$AWS_DIR/preflight.sh"; }
network_fleet()    { "$AWS_DIR/network.sh" create fleet; }
network_vip()      { "$AWS_DIR/network.sh" create "$VIP_VPC_NAME"; }
tgw_up_step()      { "$AWS_DIR/tgw.sh" up; }
tgw_attach_step()  { "$AWS_DIR/tgw.sh" attach fleet; }

# clusters_step — mgmt first (the control plane every data plane's
# deploy talks to), then every data plane in parallel, all waited.
clusters_step() {
  local c pid rc=0
  local -a pids=()
  "$AWS_DIR/clusters.sh" create mgmt
  for c in "${DPS[@]}"; do
    "$AWS_DIR/clusters.sh" create "$c" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || rc=1
  done
  [ "$rc" -eq 0 ] || fail "one or more data-plane cluster creates failed (see the logs above)"
  log "every cluster created (mgmt first, data planes parallel)"
}
registry_step()    { "$AWS_DIR/registry.sh" all; }
deploy_step()      { "$AWS_DIR/deploy.sh" all; }
verify_step()      { "$AWS_DIR/verify.sh"; }

up() {
  log "fleet up: $FLEET in $AWS_REGION (profile $AWS_PROFILE); log: ${FLEET_LOG#"$ROOT"/}"
  step preflight     preflight_step
  step network-fleet network_fleet
  step network-vip   network_vip
  step tgw           tgw_up_step
  step tgw-attach    tgw_attach_step
  step clusters      clusters_step
  step registry      registry_step
  step deploy        deploy_step
  step verify        verify_step
  log "fleet up: complete ($FLEET in $AWS_REGION)"
}

# --- park --------------------------------------------------------------------
# Zero harness quorums with the operators live (their finalizers retire
# the NLB listeners/target groups, the quorum namespaces and the member
# PVCs); the shared helper lives in the e2e lib (#39 owns its collapse).
quorums_zero_step() {
  # shellcheck disable=SC1091 # the suite lib (sourced, not run)
  source "$ROOT/harness/aws/e2e/lib.sh"
  clear_harness_quorums
}
lbc_down_step() { "$AWS_DIR/lbc.sh" down; }
sts_down_step()  { "$AWS_DIR/sts.sh" down; }

# record_oidc_providers — BEFORE the clusters go: the exact ARNs of the
# IAM OIDC providers of $FLEET-* clusters, saved to state. Deletion later
# touches only these ARNs — the account holds ~50 providers that belong
# to other people, so OIDC providers are never pattern-deleted.
record_oidc_providers() {
  local name issuer
  : > "$OIDC_STATE"
  while read -r name; do
    [ -n "$name" ] || continue
    issuer="$(awsx eks describe-cluster --name "$name" \
      --query 'cluster.identity.oidc.issuer' --output text 2>/dev/null || true)"
    [ -n "$issuer" ] && [ "$issuer" != None ] || continue
    printf 'arn:aws:iam::%s:oidc-provider/%s\n' "$(account_id)" "${issuer#https://}" >> "$OIDC_STATE"
  done < <(awsx eks list-clusters --query 'clusters' --output text \
             | tr '\t' '\n' | grep "^$FLEET-" || true)
  log "recorded $(grep -c . "$OIDC_STATE" || true) fleet OIDC provider ARN(s) to ${OIDC_STATE#"$ROOT"/}"
}
oidc_record_step() { record_oidc_providers; }

clusters_destroy_step() { "$AWS_DIR/clusters.sh" destroy; }

# delete_recorded_oidc_providers — exactly the ARNs recorded above, each
# checked before deletion; an absent provider is reported, not failed.
delete_recorded_oidc_providers() {
  local arn
  if [ ! -f "$OIDC_STATE" ]; then
    log "no recorded OIDC providers (park never ran here)"
    return 0
  fi
  while read -r arn; do
    [ -n "$arn" ] || continue
    if awsx iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" >/dev/null 2>&1; then
      awsx iam delete-open-id-connect-provider --open-id-connect-provider-arn "$arn"
      log "OIDC provider $arn deleted (recorded for this fleet)"
    else
      log "OIDC provider $arn already gone"
    fi
  done < "$OIDC_STATE"
}
oidc_delete_step() { delete_recorded_oidc_providers; }

# park_asserts — the parked shape: no cluster, no fleet NLB, no member
# EBS volume left available (the CSI driver's residue).
park_asserts() {
  local n
  n="$(awsx eks list-clusters --query 'clusters' --output text \
         | tr '\t' '\n' | grep -c "^$FLEET-" || true)"
  [ "$n" = 0 ] || fail "park: $n $FLEET-* cluster(s) remain"
  log "park: no $FLEET-* cluster remains"
  n="$("$AWS_DIR/nlb.sh" pool 2>/dev/null | grep -c . || true)"
  [ "$n" = 0 ] || fail "park: $n fleet NLB(s) remain ($NLB_NAME-*)"
  log "park: no fleet NLB remains ($NLB_NAME-*)"
  n="$(awsx ec2 describe-volumes \
         --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
         --query 'length(Volumes[?State==`available`])' --output text)"
  [ "$n" = 0 ] || fail "park: $n available member EBS volume(s) remain"
  log "park: no available member EBS volume remains"
}
park_asserts_step() { park_asserts; }

park() {
  log "park: zeroing the fleet but keeping VPC/TGW/bastions ($FLEET in $AWS_REGION)"
  step quorums-zero      quorums_zero_step
  step lbc-down          lbc_down_step
  step sts-down          sts_down_step
  step oidc-record       oidc_record_step
  step clusters-destroy  clusters_destroy_step
  step oidc-delete       oidc_delete_step
  step park-asserts      park_asserts_step
  log "park: complete — network intact, clusters gone (re-up: '$0 up' resumes at clusters)"
}

# --- down --------------------------------------------------------------------
# tgw_down_step — tgw.sh down detaches every attachment (waiting per
# attachment) and deletes the TGW; the belt is a bounded wait for ZERO
# attachments in any state on the fleet TGW before the VPCs go.
wait_attachments_gone() {
  local tgw n deadline
  tgw="$(awsx ec2 describe-transit-gateways \
    --filters "Name=tag:Name,Values=$TGW_NAME" \
      "Name=state,Values=pending,available,modifying" \
    --query 'TransitGateways[0].TransitGatewayId' --output text 2>/dev/null || true)"
  if [ -z "$tgw" ] || [ "$tgw" = None ]; then
    log "no TGW $TGW_NAME"
    return 0
  fi
  deadline=$(( $(date +%s) + 600 ))
  while :; do
    n="$(awsx ec2 describe-transit-gateway-vpc-attachments \
      --filters "Name=transit-gateway-id,Values=$tgw" \
      --query 'length(TransitGatewayVpcAttachments)' --output text 2>/dev/null || true)"
    if [ "${n:-0}" = 0 ]; then return 0; fi
    [ "$(date +%s)" -lt "$deadline" ] || fail "TGW $tgw still has $n attachment(s) after 600s"
    sleep 10
  done
}
tgw_down_step() {
  "$AWS_DIR/tgw.sh" down
  wait_attachments_gone
}
network_destroy_step() { "$AWS_DIR/network.sh" destroy fleet; }
registry_down_step()  { "$AWS_DIR/registry.sh" down; }
runner_down_step()    { "$AWS_DIR/sts.sh" runner-down; }
mgmt_role_down_step() { "$AWS_DIR/lbc.sh" mgmt-role-down; }

down() {
  log "down: full teardown of $FLEET in $AWS_REGION (park, then the network and the identities)"
  park
  step tgw-down          tgw_down_step
  step network-destroy   network_destroy_step
  step registry-down     registry_down_step
  step runner-down       runner_down_step
  step mgmt-role-down    mgmt_role_down_step
  step status-expect-empty status_fleet --expect-empty
  log "down: complete — $FLEET is gone from $AWS_REGION"
}

# --- status ------------------------------------------------------------------
# One line per resource class, in `down`'s TEARDOWN ORDER (a reader sees
# what park removes first and what only a full down retires), everything
# scoped to the fleet's names or tags; --expect-empty exits 1 when any
# count is non-zero. The account is shared (a ROSA cluster, other
# fleets, ~50 OIDC providers that are not ours), so where a tag exists
# the count is by TAG, never by bare prefix.

# fleet_cluster_names — "$FLEET-<c>" for every member, comma-joined (the
# EC2/ELB tag-filter Values form)
fleet_cluster_names() {
  printf '%s\n' "${AWS_CLUSTERS[@]/#/$FLEET-}" | paste -sd, -
}

# fleet_vpc_ids — the VPCs tagged eqo:fleet=$FLEET (the VPC stacks tag
# their resources); gone stacks mean gone VPCs and an empty answer.
fleet_vpc_ids() {
  awsx ec2 describe-vpcs --filters "Name=tag:eqo:fleet,Values=$FLEET" \
    --query 'Vpcs[].VpcId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
}

# oidc_provider_union — the fleet's IAM OIDC providers, one ARN per line,
# as the UNION of:
#   (a) the providers of the LIVE $FLEET-* clusters' issuers (read
#       straight off the clusters, before any park could record them);
#   (b) the ARNs recorded in $OIDC_STATE that still exist (park's record
#       — the only list deletion ever touches);
#   (c) providers eksctl tagged alpha.eksctl.io/cluster-name=$FLEET-*,
#       the tag every eksctl-created cluster provider carries.
# The union is what makes the count honest: the state file is written
# only by park, so before any park the recorded-only count read 0 while
# every fleet issuer was registered (found by the supervisor reading the
# live account, 2026-11-21). (c) is a scoped TAG READ, never a pattern
# delete: deletion still touches only the exact recorded ARNs — the
# never-pattern-delete rule is unchanged.
oidc_provider_union() {
  local c issuer arn tagged
  for c in "${AWS_CLUSTERS[@]}"; do
    issuer="$(awsx eks describe-cluster --name "$FLEET-$c" \
      --query 'cluster.identity.oidc.issuer' --output text 2>/dev/null || true)"
    if [ -n "$issuer" ] && [ "$issuer" != None ]; then
      printf 'arn:aws:iam::%s:oidc-provider/%s\n' "$(account_id)" "${issuer#https://}"
    fi
  done
  if [ -f "$OIDC_STATE" ]; then
    while read -r arn; do
      [ -n "$arn" ] || continue
      if awsx iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" >/dev/null 2>&1; then
        printf '%s\n' "$arn"
      fi
    done < "$OIDC_STATE"
  fi
  while read -r arn; do
    [ -n "$arn" ] || continue
    tagged="$(awsx iam list-open-id-connect-provider-tags \
      --open-id-connect-provider-arn "$arn" \
      --query 'Tags[?Key==`alpha.eksctl.io/cluster-name`].Value' --output text 2>/dev/null || true)"
    # AWS text output: fold tabs and newlines, pad the haystack
    case " $(printf '%s' "$tagged" | tr '\t\n' '  ') " in
      *" $FLEET-"*) printf '%s\n' "$arn" ;;
    esac
  done < <(awsx iam list-open-id-connect-providers \
             --query 'OpenIDConnectProviderArns' --output text 2>/dev/null \
    | tr '\t' '\n' | grep . || true)
}

status_fleet() {
  local expect_empty=0 n tgw bad=0 ct vpcs vpcf ids
  if [ "${1:-}" = --expect-empty ]; then expect_empty=1; fi

  line() { # line <class> <count>
    printf '%-24s %s\n' "$1" "$2"
    [ "$2" = 0 ] || bad=$((bad + 1))
  }
  count_ids() { # count_ids <newline-joined ids> — the union's size
    printf '%s' "$1" | grep -c . || true
  }

  ct="$(fleet_cluster_names)"
  vpcs="$(fleet_vpc_ids)"
  vpcf=""
  if [ -n "$vpcs" ]; then vpcf="$(printf '%s\n' "$vpcs" | paste -sd, -)"; fi

  # park's order: the quorum tier (its NLBs), the fleet's IAM, then the
  # clusters (instances, volumes, ENIs, log groups), then the OIDC
  # providers. down continues with the TGW, the VPC stacks (security
  # groups, target groups, the stacks, the Elastic IPs), ECR and the key
  # material.

  n="$(awsx elbv2 describe-load-balancers \
         --query 'LoadBalancers[].LoadBalancerName' --output text 2>/dev/null \
    | tr '\t' '\n' | grep -cE "^$FLEET-vip-[0-9]+$" || true)"
  line "nlbs (pool)" "${n:-0}"

  # every $FLEET-* role: the plane LBCs, dp-admin, the mgmt control
  # operator AND the harness runner ($FLEET-harness-runner is a $FLEET-*
  # role; runner-down retires it with the rest of them).
  n="$(awsx iam list-roles --query 'Roles[].RoleName' --output text \
         | tr '\t' '\n' | grep -c "^$FLEET-" || true)"
  line "iam-roles" "${n:-0}"

  # EC2 instances in any non-terminated state tagged for the fleet: the
  # bastions (eqo:fleet) and the Auto Mode nodes (eks:eks-cluster-name).
  ids="$({ awsx ec2 describe-instances \
             --filters "Name=tag:eqo:fleet,Values=$FLEET" \
               "Name=instance-state-name,Values=pending,running,stopping,stopped" \
             --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
           awsx ec2 describe-instances \
             --filters "Name=tag:eks:eks-cluster-name,Values=$ct" \
               "Name=instance-state-name,Values=pending,running,stopping,stopped" \
             --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
         } | sort -u)"
  line "ec2-instances" "$(count_ids "$ids")"

  # EBS volumes in ANY state tagged for a fleet cluster — not only
  # `available`: a volume another state hides today would be invisible
  # to the old available-only count.
  ids="$({ awsx ec2 describe-volumes \
             --filters "Name=tag:kubernetes.io/cluster,Values=$ct" \
             --query 'Volumes[].VolumeId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
           awsx ec2 describe-volumes \
             --filters "Name=tag:eks:eks-cluster-name,Values=$ct" \
             --query 'Volumes[].VolumeId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
         } | sort -u)"
  line "ebs-volumes" "$(count_ids "$ids")"

  # ENIs whose description names a fleet cluster (the EKS API ENIs) or
  # the pool NLB (the ELB's data-plane ENIs).
  ids="$({ awsx ec2 describe-network-interfaces \
             --filters "Name=description,Values=Amazon EKS $FLEET-*" \
             --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
           awsx ec2 describe-network-interfaces \
             --filters "Name=description,Values=ELB net/$NLB_NAME-*" \
             --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
         } | sort -u)"
  line "enis" "$(count_ids "$ids")"

  n="$(awsx eks list-clusters --query 'clusters' --output text \
         | tr '\t' '\n' | grep -c "^$FLEET-" || true)"
  line "eks-clusters" "${n:-0}"

  n="$(awsx logs describe-log-groups --log-group-name-prefix "/aws/eks/$FLEET-" \
         --query 'logGroups[].logGroupName' --output text 2>/dev/null \
    | tr '\t' '\n' | grep -c . || true)"
  line "cloudwatch-log-groups" "${n:-0}"

  n="$(oidc_provider_union | sort -u | grep -c . || true)"
  line "oidc-providers" "${n:-0}"

  tgw="$(awsx ec2 describe-transit-gateways \
    --filters "Name=tag:Name,Values=$TGW_NAME" \
      "Name=state,Values=pending,available,modifying" \
    --query 'TransitGateways[0].TransitGatewayId' --output text 2>/dev/null || true)"
  if [ -n "$tgw" ] && [ "$tgw" != None ]; then
    n="$(awsx ec2 describe-transit-gateway-vpc-attachments \
      --filters "Name=transit-gateway-id,Values=$tgw" \
      --query 'length(TransitGatewayVpcAttachments)' --output text 2>/dev/null || true)"
    line "tgw + attachments" "1 (${tgw}, ${n:-0} attachments)"
  else
    line "tgw + attachments" 0
  fi

  # security groups: LBC/EKS-tagged for a fleet cluster, plus every SG in
  # a fleet VPC other than the VPC default (which dies with the VPC).
  ids="$({ awsx ec2 describe-security-groups \
             --filters "Name=tag:elbv2.k8s.aws/cluster,Values=$ct" \
             --query 'SecurityGroups[].GroupId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
           awsx ec2 describe-security-groups \
             --filters "Name=tag:aws:eks:cluster-name,Values=$ct" \
             --query 'SecurityGroups[].GroupId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
           if [ -n "$vpcf" ]; then
             awsx ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpcf" \
               --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null \
               | tr '\t' '\n' | grep . || true
           fi
         } | sort -u)"
  line "security-groups" "$(count_ids "$ids")"

  if [ -n "$vpcf" ]; then
    n="$(awsx elbv2 describe-target-groups --filters "Name=vpc-id,Values=$vpcf" \
           --query 'TargetGroups[].TargetGroupArn' --output text 2>/dev/null \
      | tr '\t' '\n' | grep -c . || true)"
  else
    n=0
  fi
  line "target-groups" "${n:-0}"

  n="$(awsx cloudformation list-stacks \
    --stack-status-filter CREATE_IN_PROGRESS CREATE_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE ROLLBACK_IN_PROGRESS ROLLBACK_COMPLETE \
    --query 'StackSummaries[].StackName' --output text | tr '\t' '\n' \
    | grep -cE "^($FLEET-|eksctl-$FLEET-)" || true)"
  line "cfn-stacks" "${n:-0}"

  n="$(awsx ec2 describe-addresses --filters "Name=tag:eqo:fleet,Values=$FLEET" \
         --query 'length(Addresses)' --output text 2>/dev/null || true)"
  line "elastic-ips" "${n:-0}"

  n="$(awsx kms list-aliases --query 'Aliases[].AliasName' --output text 2>/dev/null \
         | tr '\t' '\n' | grep -c "$FLEET" || true)"
  line "kms-aliases" "${n:-0}"

  n="$(awsx ecr describe-repositories --query 'repositories[].repositoryName' \
         --output text | tr '\t' '\n' | grep -c "^$ECR_PREFIX-" || true)"
  line "ecr-repositories" "${n:-0}"

  if [ "$expect_empty" = 1 ] && [ "$bad" -gt 0 ]; then
    fail "status --expect-empty: $bad resource class(es) not empty"
  fi
}

require_identity
case "$CMD" in
  up)     up ;;
  park)   park ;;
  down)   down ;;
  status) status_fleet "${1:-}" ;;
  *)      usage ;;
esac

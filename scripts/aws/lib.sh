#!/usr/bin/env bash
# Shared library for the AWS test fleet scripts (#7). Source this from
# every scripts/aws/*.sh script.
#
# These scripts run on the HOST, not in the devcontainer: they need the
# host's AWS CLI credentials (the site binding's profile), and nothing in
# them touches podman or kind.

# Safety net for callers that forget; see ADR-0023.
set -euo pipefail

AWS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$AWS_DIR/../.." && pwd)"

# Site binding first (#45, D2): profile, region, fleet name, admin CIDRs
# — WHO and WHERE, as opposed to params.env's WHAT SHAPE. The binding is
# gitignored (a private copy would let the shape drift); the example
# documents it, and MCO_SITE_ENV redirects (tests, other checkouts).
SITE_ENV="${MCO_SITE_ENV:-$AWS_DIR/site.env}"
if [ ! -f "$SITE_ENV" ]; then
  printf '[%s] FAIL: no site binding: cp scripts/aws/site.env.example scripts/aws/site.env and fill it in\n' \
    "$(basename "$0")" >&2
  exit 1
fi
# shellcheck disable=SC1090,SC1091 # the binding is site-local and gitignored
source "$SITE_ENV"
# params.env derives the operand repo name from scripts/lib.sh (#71): a
# caller that sourced this file first still gets it.
if [ -z "${OPERAND_REPO_NAME:-}" ]; then
  # shellcheck source-path=SCRIPTDIR source=../lib.sh
  source "$AWS_DIR/../lib.sh"
fi
# shellcheck source-path=SCRIPTDIR source=params.env
source "$AWS_DIR/params.env"
for _v in AWS_PROFILE AWS_REGION FLEET EKS_ADMIN_CIDRS; do
  if [ -z "${!_v:-}" ]; then
    printf '[%s] FAIL: site binding variable %s is empty — fill in %s\n' \
      "$(basename "$0")" "$_v" "$SITE_ENV" >&2
    exit 1
  fi
done
unset _v
# kubectl's exec credential plugin runs `aws eks get-token` with the
# profile it was minted under unless AWS_PROFILE is in its environment
# (update-kubeconfig pins it): export the binding's profile so every
# kubectl call in the harness authenticates as the binding — the L4
# runner profile included (#45).
export AWS_PROFILE AWS_REGION

# Run state keyed by binding (#45, Task 0.2): a second fleet (or the same
# fleet in a second region) gets its own kubeconfig, eksctl configs and
# rendered IAM documents instead of overwriting the first one's.
AWS_STATE_DIR="$ROOT/state/aws/$FLEET.$AWS_REGION"
mkdir -p "$AWS_STATE_DIR"
# Resolved image digests (registry.sh digests writes them; sourced by
# deploy.sh and the e2e/perf libs, which source this file).
# shellcheck disable=SC2034
AWS_IMAGES_ENV="$AWS_STATE_DIR/images.env"

# Progress goes to stderr so subcommands that print data (render, status)
# keep stdout clean.
log()  { printf '[%s] %s\n' "$(basename "$0")" "$*" >&2; }
fail() { printf '[%s] FAIL: %s\n' "$(basename "$0")" "$*" >&2; exit 1; }

# awsx <aws args...> — the AWS CLI pinned to the fleet profile and region
awsx() { aws --profile "$AWS_PROFILE" --region "$AWS_REGION" "$@"; }

# awsx_iam_principal_retry <aws iam args...> — an IAM write whose policy
# names a principal (role/OIDC provider) created moments earlier. IAM is
# eventually consistent: the new principal can read as "Invalid principal
# in policy" (MalformedPolicyDocument) for seconds after its create. Retry
# that one error for up to ~60 s; any other error fails at once. (#45 L6:
# cycle 1/2's deploy created eqo-usw2-mgmt-control-operator, then
# sts.sh's dp-admin trust naming it was refused seconds later.)
awsx_iam_principal_retry() {
  local attempt out rc
  for attempt in 1 2 3 4 5 6 7; do
    out="$(awsx "$@" 2>&1)" && { [ -n "$out" ] && printf '%s\n' "$out"; return 0; }
    rc=$?
    if ! grep -q 'Invalid principal in policy' <<<"$out" || [ "$attempt" = 7 ]; then
      printf '%s\n' "$out" >&2
      return "$rc"
    fi
    echo "[lib.sh] IAM has not propagated a new principal yet (attempt $attempt); retrying in 10s" >&2
    sleep 10
  done
}

# eksctlx <eksctl args...> — eksctl on credentials the AWS CLI resolved.
# eksctl's SDK cannot load an assume-role profile whose source_profile is
# an `aws login` session (login_session): under the harness-runner profile
# it fails "failed to load assume role ... of profile <source>" (#45 L4's
# merge-batch stopped at pool-deploy on exactly this). The AWS CLI resolves
# every profile kind, so export its credentials for this one call and drop
# AWS_PROFILE so eksctl reads only them. Exported credentials are static
# for the call: use this for SHORT calls (OIDC association) — the long
# create/delete cluster calls run under the build profile natively.
eksctlx() {
  (
    eval "$(aws configure export-credentials --profile "$AWS_PROFILE" --format env)" \
      || fail "could not resolve credentials for profile $AWS_PROFILE (aws login?)"
    unset AWS_PROFILE
    exec eksctl "$@" --region "$AWS_REGION"
  )
}

vpc_stack()     { echo "$FLEET-$1-vpc"; }
bastion_stack() { echo "$FLEET-$1-bastion"; }

# Fleet VPCs: every cluster plus the dedicated, cluster-less VIP VPC that
# hosts the fleet NLB (#35, ADR-0031 D9). Shared with the scripts that
# source this library.
# shellcheck disable=SC2034
FLEET_VPCS=("${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME")

# known_cluster <name> — exit 0 iff <name> is a fleet member
known_cluster() {
  local c
  for c in "${AWS_CLUSTERS[@]}"; do
    if [ "$c" = "$1" ]; then return 0; fi
  done
  return 1
}

# is_data_plane <name> — exit 0 iff <name> is a fleet data plane (#8:
# replaces the retired per-plane DP_ZONE map as the data-plane predicate)
is_data_plane() {
  local c
  for c in "${DATA_PLANES[@]}"; do
    if [ "$c" = "$1" ]; then return 0; fi
  done
  return 1
}

# member_instance_type <plane> — the EC2 instance type the plane's member
# NodePool is pinned to (#71 Chunk 5). params.env's MEMBER_INSTANCE_TYPES is
# a per-plane list aligned with DATA_PLANES (a bash array, or one
# whitespace-separated string from the environment); UNSET or empty, every
# plane takes the single MEMBER_INSTANCE_TYPE, so a binding or a leg that
# flips only the single var keeps working. A list whose length is not
# ${#DATA_PLANES[@]}, or an entry that is not an instance type, fails
# closed — a short list must never silently leave a plane on a guess.
# Callers capture these helpers in $(...), which does not inherit errexit:
# each helper propagates a failed lookup with an explicit `|| return 1`.
member_instance_type() {
  local plane="$1" i t=""
  local -a list=()
  is_data_plane "$plane" || fail "member_instance_type: '$plane' is not a data plane (${DATA_PLANES[*]})"
  read -r -a list <<< "${MEMBER_INSTANCE_TYPES[*]:-}"
  if [ "${#list[@]}" -eq 0 ]; then
    t="${MEMBER_INSTANCE_TYPE:-}"
    [ -n "$t" ] || fail "shape: neither MEMBER_INSTANCE_TYPES nor MEMBER_INSTANCE_TYPE is set"
  else
    [ "${#list[@]}" -eq "${#DATA_PLANES[@]}" ] \
      || fail "shape: MEMBER_INSTANCE_TYPES has ${#list[@]} entr(ies) (${list[*]}) but DATA_PLANES has ${#DATA_PLANES[@]} (${DATA_PLANES[*]}) — one type per data plane, in DATA_PLANES order"
    for i in "${!DATA_PLANES[@]}"; do
      if [ "${DATA_PLANES[$i]}" = "$plane" ]; then t="${list[$i]}"; fi
    done
  fi
  [[ "$t" =~ ^[a-z][a-z0-9-]*\.[a-z0-9-]+$ ]] \
    || fail "shape: member instance type '$t' for $plane is not an EC2 instance type (e.g. i4i.large)"
  printf '%s\n' "$t"
}

# member_instance_types_distinct — every DISTINCT member instance type in
# the effective shape, first-seen order, one per line (preflight checks each
# one's AZ offerings).
member_instance_types_distinct() {
  local dp t
  local -A seen=()
  for dp in "${DATA_PLANES[@]}"; do
    t="$(member_instance_type "$dp")" || return 1
    if [ -z "${seen[$t]:-}" ]; then seen[$t]=1; printf '%s\n' "$t"; fi
  done
}

# member_instance_shape — "dp1=i4i.large dp2=i4i.large …": the effective
# per-plane shape on one line, for logs and read-backs.
member_instance_shape() {
  local dp t out=""
  for dp in "${DATA_PLANES[@]}"; do
    t="$(member_instance_type "$dp")" || return 1
    out+="${out:+ }$dp=$t"
  done
  printf '%s\n' "$out"
}

# render_member_nodepool <plane> — the plane's ONE dynamic eqo-member
# NodePool on stdout (pure: no cloud call). The instance type is the
# plane's own (member_instance_type), always on-demand — quorum members are
# never spot. clusters.sh's apply_member_pool applies exactly this text.
render_member_nodepool() {
  local itype
  itype="$(member_instance_type "$1")" || return 1
  cat <<YAML
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: $MEMBER_DYNAMIC_POOL
spec:
  limits:
    nodes: $MEMBER_DYNAMIC_MAX_NODES
  disruption:
    consolidationPolicy: WhenEmpty
    consolidateAfter: 5m
  template:
    spec:
      nodeClassRef:
        group: eks.amazonaws.com
        kind: NodeClass
        name: eqo-member
      expireAfter: $MEMBER_EXPIRE_AFTER
      requirements:
        - key: node.kubernetes.io/instance-type
          operator: In
          values: ["$itype"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
YAML
}

# known_vpc_target <name> — a fleet VPC name: a cluster or the VIP VPC
known_vpc_target() {
  known_cluster "$1" && return 0
  [ "$1" = "$VIP_VPC_NAME" ]
}

# MGMT_CLUSTER — the fleet's EKS control-plane member: the one
# AWS_CLUSTERS entry that is not a data plane (the standard shape's
# "mgmt"). EMPTY in a mgmt-optional shape (#9 D2a, ADR-0047): the
# fleet's control plane is then external — a ROSA control cluster,
# supplied to deploy.sh as CONTROL_PLANE_CTX — and every step that
# assumed $FLEET-mgmt must either skip or take the target explicitly.
# Exactly one non-data-plane member is allowed; the standing shape has
# exactly one and a shape with two is a params defect, not a fallback.
MGMT_CLUSTER=""
for _m in "${AWS_CLUSTERS[@]}"; do
  if ! is_data_plane "$_m"; then
    if [ -n "$MGMT_CLUSTER" ]; then
      fail "shape: AWS_CLUSTERS has two non-data-plane members ($_m, $MGMT_CLUSTER) — the fleet carries exactly one EKS control plane, or none (mgmt-optional, ADR-0047)"
    fi
    MGMT_CLUSTER="$_m"
  fi
done
unset _m

# has_mgmt — exit 0 iff the shape carries the EKS control-plane member
has_mgmt() { [ -n "$MGMT_CLUSTER" ]; }

# stack_status <stack> — CloudFormation status, or NONE if absent
stack_status() {
  awsx cloudformation describe-stacks --stack-name "$1" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo NONE
}

# stack_output <stack> <key> — one output value (empty if absent)
stack_output() {
  awsx cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

# require_identity — fail fast with a clear message on expired credentials
require_identity() {
  local arn
  arn="$(awsx sts get-caller-identity --query Arn --output text 2>/dev/null)" \
    || fail "no valid AWS credentials for profile $AWS_PROFILE (aws login?)"
  log "AWS identity: $arn ($AWS_REGION)"
}

# ecr_registry — the account's private registry host in the fleet region
ecr_registry() {
  printf '%s.dkr.ecr.%s.amazonaws.com\n' \
    "$(awsx sts get-caller-identity --query Account --output text)" "$AWS_REGION"
}

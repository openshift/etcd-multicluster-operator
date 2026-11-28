#!/usr/bin/env bash
# Per-plane AWS Load Balancer Controller + IRSA wiring (#35, ADR-0031).
# Run on the HOST.
#
# The control operator owns the fleet's NLB pool (#36: <fleet>-vip-0, -1, ...
# — up to 50 listeners each — their per-quorum target groups and listeners)
# through the ELB API; the mgmt IAM policy is scoped to the pool's names
# (<fleet>-vip-*). Each data plane runs an AWS
# Load Balancer Controller (helm chart aws-load-balancer-controller) whose
# only job is TargetGroupBinding reconciliation: it registers and
# deregisters member pod IPs in the fleet's target groups as the members'
# EndpointSlices churn. The split is enforced in IAM:
#
#   - plane role (one per data plane, for the kube-system
#     aws-load-balancer-controller ServiceAccount): target-group membership
#     only — DescribeTargetGroups, DescribeTargetHealth, RegisterTargets,
#     DeregisterTargets on the fleet's target groups, plus ec2:DescribeVpcs
#     (the cross-VPC availability-zone lookup). No load-balancer actions.
#   - mgmt role (for the control operator's ServiceAccount): NLB/TG/listener
#     lifecycle — Create*/Modify*/Delete*/Describe*, DescribeTargetHealth and
#     AddTags/RemoveTags on the fleet's endpoint objects. Deliberately NOT
#     RegisterTargets/DeregisterTargets: target membership belongs to the
#     plane LBCs.
#
# Verbs:
#   scripts/aws/lbc.sh up [plane...]     OIDC provider association, IAM role,
#                                        helm upgrade --install (default: every
#                                        data plane)
#   scripts/aws/lbc.sh down [plane...]   helm uninstall + delete the plane's
#                                        role and inline policy
#   scripts/aws/lbc.sh mgmt-role         mgmt OIDC + control-operator IAM role
#                                        and ServiceAccount annotation
#   scripts/aws/lbc.sh mgmt-role-down    delete the control-operator role and
#                                        both its inline policies (fleet.sh
#                                        down; #45 Task 0.6)
#   scripts/aws/lbc.sh status            LBC release and IAM role per plane,
#                                        plus the mgmt role/annotation
#   scripts/aws/lbc.sh render [plane...] print the eksctl/helm/IAM commands and
#                                        the policy JSON, changing nothing
#                                        (mirrors clusters.sh render)
#
# MGMT-OPTIONAL (D2a, ADR-0047): when the shape has no EKS control
# member, the control operator's IRSA identity lives on the EXTERNAL
# control cluster (phase-1 part B: web-identity trust on the ROSA
# cluster's OIDC provider, its own NLB pool). mgmt-role and the mgmt
# half of status then skip themselves with a pointer to the OpenShift
# layer (scripts/openshift/iam.sh); the per-plane LBC roles and helm
# installs are unchanged.
#
# Optional: LBC_TGB_CONCURRENCY=<n> sets the chart's
# targetgroupbindingMaxConcurrentReconciles on `up` (unset = chart default 3).
#
# Every IAM document is a versioned template (#45, R3) rendered by
# scripts/aws/iam-render.sh: the plane role's in aws/roles/, the mgmt
# role's in the control-operator submodule (whose coverage test renders
# them too).
#
# Kubeconfig contexts are <fleet>-<plane> in the binding's state dir
# kubeconfig (clusters.sh). Generated policy documents are written under
# state lbc/ for audit; they are run state, never checked in.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/../lib.sh"     # log, fail, wait_for
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"        # awsx, stack_output, cluster params
set -euo pipefail

usage() {
  cat >&2 <<EOF
usage: $0 up|down|render [plane...]
       $0 mgmt-role
       $0 mgmt-role-down
       $0 status
planes: every data plane in the shape (default: all of them)
EOF
  exit 2
}
[ $# -ge 1 ] || usage
CMD="$1"; shift
case "$CMD" in
  up|down|render) ;;
  mgmt-role|mgmt-role-down|status) [ $# -eq 0 ] || usage ;;
  *) usage ;;
esac

# Default to every data plane, in fleet order.
PLANES=("$@")
if [ ${#PLANES[@]} -eq 0 ]; then
  for c in "${AWS_CLUSTERS[@]}"; do
    if is_data_plane "$c"; then PLANES+=("$c"); fi
  done
fi
for plane in "${PLANES[@]}"; do
  known_cluster "$plane" || fail "unknown cluster '$plane' (known: ${AWS_CLUSTERS[*]})"
  is_data_plane "$plane" \
    || fail "'$plane' is not a data plane — LBC runs on the data planes; the control plane gets only the control-operator role"
done

KCFG="$AWS_STATE_DIR/kubeconfig"
DOCS_DIR="$AWS_STATE_DIR/lbc"
LBC_RELEASE="aws-load-balancer-controller"
LBC_SA="$LBC_RELEASE"
CONTROL_NS="etcd-multicluster-operator"
CONTROL_SA="etcd-multicluster-operator-controller-manager"
NLB_NAME="$FLEET-vip"
DRY=0
ACCOUNT_ID=""

cluster_name()  { echo "$FLEET-$1"; }
ctx_name()      { echo "$FLEET-$1"; }
plane_role()    { echo "$FLEET-$1-lbc"; }
# The control operator's role name derives from the shape's control
# member (byte-identical on the standing shape); a mgmt-optional shape
# keeps the conventional name so the absence paths report it cleanly.
mgmt_role_name() { echo "$FLEET-${MGMT_CLUSTER:-mgmt}-control-operator"; }
iam_role_arn()  { printf 'arn:aws:iam::%s:role/%s' "$ACCOUNT_ID" "$1"; }

# Versioned IAM templates (#45, R3): the control operator's documents
# live in the submodule, the plane LBC's beside the fleet's other AWS
# artifacts. iam-render.sh substitutes the closed placeholder set.
IAM_RENDER="$AWS_DIR/iam-render.sh"
TPL_CONTROL="$ROOT/control-operator/config/aws/iam"
TPL_ROLES="$ROOT/aws/roles"

# show <command...> — print a command without running it (render mode)
show() { printf '+ %s\n' "$*"; }

# run <command...> — execute, or print when rendering
run() {
  if [ "$DRY" = 1 ]; then show "$@"; else "$@"; fi
}

# aws_run <aws args...> — same, but rendering prints the fully pinned CLI
aws_run() {
  if [ "$DRY" = 1 ]; then
    show aws --profile "$AWS_PROFILE" --region "$AWS_REGION" "$@"
  else
    awsx "$@"
  fi
}

# kc <cluster> <kubectl args...> — kubectl against one fleet cluster
kc() {
  local c="$1"; shift
  if [ "$DRY" = 1 ]; then
    show kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$c")" "$@"
  else
    kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$c")" "$@"
  fi
}

# oidc_provider_arn <cluster> — the cluster's IAM OIDC provider ARN
oidc_provider_arn() {
  local c="$1" issuer id
  issuer="$(awsx eks describe-cluster --name "$(cluster_name "$c")" \
    --query 'cluster.identity.oidc.issuer' --output text)"
  [ -n "$issuer" ] && [ "$issuer" != None ] \
    || fail "$(cluster_name "$c"): no OIDC issuer — is the cluster ACTIVE?"
  id="${issuer##*/}"
  printf 'arn:aws:iam::%s:oidc-provider/oidc.eks.%s.amazonaws.com/id/%s' \
    "$ACCOUNT_ID" "$AWS_REGION" "$id"
}

# plane_trust_text <sub> <provider-arn> — IRSA assume-role trust policy
# for the plane LBC's ServiceAccount subject, rendered from the versioned
# template in aws/roles/ (#45, R3). The condition key is the provider ARN
# after oidc-provider/.
plane_trust_text() {
  "$IAM_RENDER" "$TPL_ROLES/plane-lbc.trust.json.tpl" \
    "OIDC_PROVIDER_ARN=$2" \
    "OIDC_ISSUER=${2##*oidc-provider/}" \
    "LBC_SERVICE_ACCOUNT_SUBJECT=$1"
}

# mgmt_trust_text <sub> <provider-arn> — the control operator's IRSA
# trust, rendered from the versioned template in the control-operator
# submodule (#45, R3).
mgmt_trust_text() {
  "$IAM_RENDER" "$TPL_CONTROL/control-operator.trust.json.tpl" \
    "OIDC_PROVIDER_ARN=$2" \
    "OIDC_ISSUER=${2##*oidc-provider/}" \
    "CONTROL_SERVICE_ACCOUNT_SUBJECT=$1"
}

# plane_policy_text <plane> — D6: target-group membership only. The
# control operator names quorum target groups <quorum>-tg (not
# fleet-prefixed), so the mutation scope carries both <fleet>-* (D6's
# literal wording, and any fleet-prefixed group) and *-tg/* (the names
# the operator creates — the trailing /* is REQUIRED: real target-group
# ARNs end in a random id segment, e.g. targetgroup/eqo-one-tg/84cff..., so
# a *-tg glob never matched them). Read-only describes are wildcarded in
# their own statement: the LBC's TargetGroupBinding admission webhook
# calls DescribeTargetGroups to infer the protocol, and describe-style
# calls do not evaluate against target-group ARN resources — a scoped
# statement yields AccessDenied and every TGB create is denied at
# admission (gate-found at the #35 AWS cue point: zero targets, zero
# members, MembersReady=False/ProjectionFailed). Versioned in
# aws/roles/plane-lbc.policy.json.tpl since #45.
plane_policy_text() {
  "$IAM_RENDER" "$TPL_ROLES/plane-lbc.policy.json.tpl" \
    "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$ACCOUNT_ID" \
    "RESOURCE_PREFIX=$FLEET"
}

# mgmt_policy_text — D5: endpoint-tier lifecycle only. Register/Deregister
# are intentionally absent; they belong to the plane LBC roles. Versioned
# in the control-operator submodule since #45 (R3: the operator's own
# coverage test renders it).
mgmt_policy_text() {
  "$IAM_RENDER" "$TPL_CONTROL/control-operator-nlb.policy.json.tpl" \
    "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$ACCOUNT_ID" \
    "RESOURCE_PREFIX=$FLEET" "NLB_NAME=$NLB_NAME"
}

# check_json <file> — the generated policy documents must parse; a broken
# heredoc would otherwise only fail at AWS.
check_json() {
  python3 -m json.tool "$1" >/dev/null || fail "generated JSON is invalid: $1"
}

# vpc_id <plane> — the plane's own VPC (the chart's vpcId, not the NLB's)
vpc_id() {
  local v
  v="$(stack_output "$(vpc_stack "$1")" VpcId)"
  [ -n "$v" ] && [ "$v" != None ] \
    || fail "$(cluster_name "$1"): no VpcId output — run network.sh create $1"
  printf '%s' "$v"
}

# ensure_oidc <cluster> — associate the IAM OIDC provider (eksctl is
# idempotent; the provider is kept on `down` because other IRSA roles may
# depend on it)
ensure_oidc() {
  if [ "$DRY" = 1 ]; then
    show eksctl utils associate-iam-oidc-provider --cluster "$(cluster_name "$1")" \
      --region "$AWS_REGION" --profile "$AWS_PROFILE" --approve
  else
    eksctlx utils associate-iam-oidc-provider --cluster "$(cluster_name "$1")" --approve
  fi
}

# ensure_role <role> <trust-file> <policy-name> <policy-file> — converge
# the IRSA role and its inline policy. Inline policies avoid the managed
# policy version limit while staying idempotent (put-role-policy replaces).
ensure_role() {
  local role="$1" trust="$2" policy="$3" policy_doc="$4"
  if [ "$DRY" = 1 ]; then
    show aws --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      iam create-role --role-name "$role" \
      --assume-role-policy-document "file://$trust" \
      --tags Key=fleet,Value="$FLEET"
  elif awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
    log "IAM role $role exists; converging trust + policy"
    awsx_iam_principal_retry iam update-assume-role-policy --role-name "$role" \
      --policy-document "file://$trust"
  else
    awsx_iam_principal_retry iam create-role --role-name "$role" \
      --assume-role-policy-document "file://$trust" \
      --tags Key=fleet,Value="$FLEET"
  fi
  aws_run iam put-role-policy --role-name "$role" \
    --policy-name "$policy" --policy-document "file://$policy_doc"
}

# install_lbc <plane> <role-arn> — helm release in LBC_NAMESPACE, pinned to
# the chart that carries multiClusterTargetGroup (>= v2.12.0)
install_lbc() {
  local c="$1" arn="$2" tgb=()
  # LBC_TGB_CONCURRENCY (#36 R5): the chart's TargetGroupBinding worker
  # count; unset keeps the chart default (3). The density run measures
  # whether registration lag at 110 quorums needs more.
  [ -z "${LBC_TGB_CONCURRENCY:-}" ] \
    || tgb=(--set "targetgroupbindingMaxConcurrentReconciles=$LBC_TGB_CONCURRENCY")
  run helm upgrade --install "$LBC_RELEASE" eks/aws-load-balancer-controller \
    --version "$LBC_CHART_VERSION" \
    --namespace "$LBC_NAMESPACE" --create-namespace \
    --kubeconfig "$KCFG" --kube-context "$(ctx_name "$c")" \
    --set "clusterName=$(cluster_name "$c")" \
    --set "region=$AWS_REGION" \
    --set "vpcId=$(vpc_id "$c")" \
    --set "serviceAccount.create=true" \
    --set "serviceAccount.name=$LBC_SA" \
    --set "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=$arn" \
    ${tgb[@]+"${tgb[@]}"} \
    --wait --timeout 5m
  log "$c: AWS Load Balancer Controller $LBC_CHART_VERSION -> $LBC_NAMESPACE"
}

plane_up() {
  local c="$1" role trust_doc policy_doc provider sub arn
  role="$(plane_role "$c")"
  trust_doc="$DOCS_DIR/$c-lbc-trust.json"
  policy_doc="$DOCS_DIR/$c-lbc-targets.json"
  provider="$(oidc_provider_arn "$c")"
  sub="system:serviceaccount:$LBC_NAMESPACE:$LBC_SA"
  arn="$(iam_role_arn "$role")"

  plane_trust_text "$sub" "$provider" > "$trust_doc"
  plane_policy_text > "$policy_doc"
  check_json "$trust_doc"
  check_json "$policy_doc"

  if [ "$DRY" = 1 ]; then
    printf '\n## %s: IRSA trust policy (%s)\n' "$c" "$role"
    cat "$trust_doc"
    printf '\n## %s: target-group membership policy\n' "$c"
    cat "$policy_doc"
    printf '\n## %s: commands\n' "$c"
  fi

  log "$c: OIDC association + IRSA role $role for $sub"
  ensure_oidc "$c"
  ensure_role "$role" "$trust_doc" targetgroup-membership "$policy_doc"
  install_lbc "$c" "$arn"
}

up() {
  [ "$DRY" = 1 ] || [ -f "$KCFG" ] \
    || fail "no fleet kubeconfig at $KCFG — run clusters.sh kubeconfig first"
  run helm repo add eks https://aws.github.io/eks-charts --force-update
  local c
  for c in "${PLANES[@]}"; do
    plane_up "$c"
  done
}

# mgmt_role — the control operator's IRSA identity and NLB lifecycle role.
# deploy.sh runs this before applying the operator, so the ServiceAccount
# is created here when absent (the kustomize apply then adopts it and
# leaves the annotation in place). A mgmt-optional shape (D2a, ADR-0047)
# has no EKS control member: the control identity is the external
# control cluster's (the OpenShift layer's), and this verb is a no-op.
mgmt_role() {
  local role trust_doc policy_doc provider sub arn
  if ! has_mgmt; then
    log "no EKS control member in this shape — no control-operator IRSA role to build; the external control cluster's identity is the OpenShift layer's (scripts/openshift/iam.sh)"
    return 0
  fi
  role="$(mgmt_role_name)"
  trust_doc="$DOCS_DIR/mgmt-control-operator-trust.json"
  policy_doc="$DOCS_DIR/mgmt-control-operator-nlb.json"
  provider="$(oidc_provider_arn "$MGMT_CLUSTER")"
  sub="system:serviceaccount:$CONTROL_NS:$CONTROL_SA"
  arn="$(iam_role_arn "$role")"

  mgmt_trust_text "$sub" "$provider" > "$trust_doc"
  mgmt_policy_text > "$policy_doc"
  check_json "$trust_doc"
  check_json "$policy_doc"

  if [ "$DRY" = 1 ]; then
    printf '\n## mgmt: IRSA trust policy (%s)\n' "$role"
    cat "$trust_doc"
    printf '\n## mgmt: NLB lifecycle policy\n'
    cat "$policy_doc"
    printf '\n## mgmt: commands\n'
  fi

  log "$MGMT_CLUSTER: OIDC association + IAM role $role for $sub"
  ensure_oidc "$MGMT_CLUSTER"
  ensure_role "$role" "$trust_doc" nlb-lifecycle "$policy_doc"

  if [ "$DRY" = 1 ]; then
    show kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$MGMT_CLUSTER")" \
      get namespace "$CONTROL_NS"
    show kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$MGMT_CLUSTER")" \
      create namespace "$CONTROL_NS"
    show kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$MGMT_CLUSTER")" -n "$CONTROL_NS" \
      create serviceaccount "$CONTROL_SA"
    show kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$MGMT_CLUSTER")" -n "$CONTROL_NS" \
      annotate serviceaccount "$CONTROL_SA" \
      "eks.amazonaws.com/role-arn=$arn" --overwrite
    return 0
  fi
  [ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG — run clusters.sh kubeconfig first"
  kc "$MGMT_CLUSTER" get namespace "$CONTROL_NS" >/dev/null 2>&1 \
    || kc "$MGMT_CLUSTER" create namespace "$CONTROL_NS" >/dev/null
  kc "$MGMT_CLUSTER" -n "$CONTROL_NS" get serviceaccount "$CONTROL_SA" >/dev/null 2>&1 \
    || kc "$MGMT_CLUSTER" -n "$CONTROL_NS" create serviceaccount "$CONTROL_SA" >/dev/null
  kc "$MGMT_CLUSTER" -n "$CONTROL_NS" annotate serviceaccount "$CONTROL_SA" \
    "eks.amazonaws.com/role-arn=$arn" --overwrite >/dev/null
  log "$MGMT_CLUSTER: control-operator SA $CONTROL_NS/$CONTROL_SA -> $arn"
  log "$MGMT_CLUSTER: restart the operator after a first-time annotation so IRSA is injected"
}

# mgmt_role_down — remove the control operator's mgmt IRSA role and BOTH
# its inline policies: nlb-lifecycle (this script) and sts-assume-role
# (sts.sh mgmt-policy; the role cannot be deleted while any policy is
# attached). fleet.sh down owns the call (#45, Task 0.6); the ServiceAccount
# annotation it leaves behind dies with the mgmt cluster. On a
# mgmt-optional shape the role was never built and the absence path
# below reports exactly that.
mgmt_role_down() {
  local role
  role="$(mgmt_role_name)"
  if [ "$DRY" = 1 ] || awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
    local policy
    for policy in nlb-lifecycle sts-assume-role; do
      if [ "$DRY" = 1 ] || awsx iam get-role-policy --role-name "$role" \
          --policy-name "$policy" >/dev/null 2>&1; then
        aws_run iam delete-role-policy --role-name "$role" --policy-name "$policy"
      else
        log "mgmt: no $policy policy on $role"
      fi
    done
    aws_run iam delete-role --role-name "$role"
    log "IAM role $role removed (with nlb-lifecycle and sts-assume-role)"
  else
    log "no IAM role $role"
  fi
}

down() {
  [ "$DRY" = 1 ] || [ -f "$KCFG" ] \
    || fail "no fleet kubeconfig at $KCFG — run clusters.sh kubeconfig first"
  local c role
  for c in "${PLANES[@]}"; do
    role="$(plane_role "$c")"
    if [ "$DRY" = 1 ] || helm status "$LBC_RELEASE" -n "$LBC_NAMESPACE" \
        --kubeconfig "$KCFG" --kube-context "$(ctx_name "$c")" >/dev/null 2>&1; then
      run helm uninstall "$LBC_RELEASE" -n "$LBC_NAMESPACE" \
        --kubeconfig "$KCFG" --kube-context "$(ctx_name "$c")" --wait
    else
      log "$c: no $LBC_RELEASE release in $LBC_NAMESPACE"
    fi
    if [ "$DRY" = 1 ] || awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
      aws_run iam delete-role-policy --role-name "$role" \
        --policy-name targetgroup-membership
      aws_run iam delete-role --role-name "$role"
    else
      log "$c: no IAM role $role"
    fi
    log "$c: LBC removed (OIDC provider kept — other IRSA roles may share it)"
  done
}

status() {
  [ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG — run clusters.sh kubeconfig first"
  local c rel role ann
  printf '%-5s %-14s %s\n' CLUSTER LBC-RELEASE IAM-ROLE
  for c in "${PLANES[@]}"; do
    if helm status "$LBC_RELEASE" -n "$LBC_NAMESPACE" \
        --kubeconfig "$KCFG" --kube-context "$(ctx_name "$c")" >/dev/null 2>&1; then
      rel=installed
    else
      rel=absent
    fi
    if awsx iam get-role --role-name "$(plane_role "$c")" >/dev/null 2>&1; then
      role=present
    else
      role=missing
    fi
    printf '%-5s %-14s %s\n' "$c" "$rel" "$role"
  done
  if has_mgmt; then
    if awsx iam get-role --role-name "$(mgmt_role_name)" >/dev/null 2>&1; then
      role=present
    else
      role=missing
    fi
    ann="$(kc "$MGMT_CLUSTER" -n "$CONTROL_NS" get serviceaccount "$CONTROL_SA" \
      -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null || true)"
    printf '%-5s %-14s %s (SA %s)\n' "$MGMT_CLUSTER" - "$role" "${ann:-unannotated}"
  else
    printf '%-5s %-14s %s\n' control - "no EKS control member in this shape (the external control cluster's identity is the OpenShift layer's)"
  fi
}

require_identity
# Prerequisites: helm (brew install helm) and eksctl drive up/down; fail
# fast with the remedy instead of dying mid-deploy. Found at the #35 AWS
# cue point: deploy.sh all reached lbc.sh on a host without helm and the
# run ended with "helm: command not found" after the credential phase.
for bin in helm eksctl; do
  command -v "$bin" >/dev/null 2>&1 \
    || fail "$bin is required by this script — install it (brew install $bin) and re-run"
done
ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
[ -n "$ACCOUNT_ID" ] || fail "could not resolve the AWS account id"
mkdir -p "$DOCS_DIR"

case "$CMD" in
  up)              up ;;
  down)            down ;;
  mgmt-role)       mgmt_role ;;
  mgmt-role-down)  mgmt_role_down ;;
  status)          status ;;
  render)          DRY=1; up; mgmt_role ;;
  *)               usage ;;
esac

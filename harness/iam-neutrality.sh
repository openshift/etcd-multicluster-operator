#!/usr/bin/env bash
# IAM neutrality gate (#45, Task 0.5). Proves, offline and inside the
# devcontainer, that the template conversion changed no statement,
# action, resource or condition:
#
#   1. all SEVEN pre-#45 IAM documents (the five control-operator
#      templates plus the two plane-LBC templates) rendered by
#      scripts/aws/iam-render.sh with the dd3caa1 baseline inputs are
#      JSON-equivalent (jq -S canonical) to the fixture copies under
#      control-operator/config/aws/iam/testdata/ and aws/roles/testdata/
#      — both rendered from the pre-#45 heredocs (superproject dd3caa1)
#      with exactly those inputs;
#   2. no IAM document heredoc remains under scripts/aws/ — the
#      templates are the only source of policy JSON (grep gate).
#
# The baseline inputs are synthetic (the account id is the documentation
# placeholder, the provider id a hex constant); they exist so the
# comparison is deterministic, not to name a real account.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RENDER="$ROOT/scripts/aws/iam-render.sh"
CONTROL="$ROOT/control-operator/config/aws/iam"
ROLES="$ROOT/aws/roles"

findings=0

# check_pair <template> <fixture> [VAR=value...]
# Renders the template and requires jq -S canonical equality with the
# fixture; on drift the diff (git diff --no-index: the devcontainer
# ships no diffutils) names the document that changed.
check_pair() {
  local tpl="$1" fixture="$2"; shift 2
  local want got tmp
  want="$(jq -S . < "$fixture")"
  got="$("$RENDER" "$tpl" "$@" | jq -S .)"
  if [ "$want" != "$got" ]; then
    printf 'iam-neutrality: %s no longer matches %s\n' \
      "${tpl#"$ROOT"/}" "${fixture#"$ROOT"/}" >&2
    tmp="$(mktemp -d)"
    printf '%s\n' "$want" > "$tmp/fixture"
    printf '%s\n' "$got" > "$tmp/rendered"
    git -C "$ROOT" diff --no-index -- "$tmp/fixture" "$tmp/rendered" >&2 || true
    rm -rf "$tmp"
    findings=$((findings + 1))
  fi
}

# --- the dd3caa1 baseline inputs (iam-baseline/gen.sh) ----------------------
REGION=us-west-2
ACCOUNT=123456789012
PREFIX=eqofleet
PROVIDER="arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-west-2.amazonaws.com/id/ABCDEF0123456789"
ISSUER="oidc.eks.us-west-2.amazonaws.com/id/ABCDEF0123456789"
CONTROL_SUB="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
LBC_SUB="system:serviceaccount:kube-system:aws-load-balancer-controller"
CONTROL_ROLE="arn:aws:iam::123456789012:role/eqofleet-mgmt-control-operator"
DP_ADMIN_ROLE="arn:aws:iam::123456789012:role/eqofleet-dp-admin"
CLUSTER_ARNS='["arn:aws:eks:us-west-2:123456789012:cluster/eqofleet-dp1","arn:aws:eks:us-west-2:123456789012:cluster/eqofleet-dp2","arn:aws:eks:us-west-2:123456789012:cluster/eqofleet-dp3","arn:aws:eks:us-west-2:123456789012:cluster/eqofleet-dp4"]'

# --- the seven documents -----------------------------------------------------
check_pair "$CONTROL/control-operator.trust.json.tpl" \
           "$CONTROL/testdata/control-operator.trust.json" \
           "OIDC_PROVIDER_ARN=$PROVIDER" "OIDC_ISSUER=$ISSUER" \
           "CONTROL_SERVICE_ACCOUNT_SUBJECT=$CONTROL_SUB"

check_pair "$CONTROL/control-operator-nlb.policy.json.tpl" \
           "$CONTROL/testdata/control-operator-nlb.policy.json" \
           "AWS_REGION=$REGION" "ACCOUNT_ID=$ACCOUNT" \
           "RESOURCE_PREFIX=$PREFIX" "NLB_NAME=$PREFIX-vip"

check_pair "$CONTROL/control-operator-assume-dataplane.policy.json.tpl" \
           "$CONTROL/testdata/control-operator-assume-dataplane.policy.json" \
           "DATAPLANE_ADMIN_ROLE_ARN=$DP_ADMIN_ROLE"

check_pair "$CONTROL/dataplane-admin.trust.json.tpl" \
           "$CONTROL/testdata/dataplane-admin.trust.json" \
           "CONTROL_ROLE_ARN=$CONTROL_ROLE" "OIDC_PROVIDER_ARN=$PROVIDER" \
           "OIDC_ISSUER=$ISSUER" "CONTROL_SERVICE_ACCOUNT_SUBJECT=$CONTROL_SUB"

check_pair "$CONTROL/dataplane-admin.policy.json.tpl" \
           "$CONTROL/testdata/dataplane-admin.policy.json" \
           "DATAPLANE_CLUSTER_ARNS=$CLUSTER_ARNS"

check_pair "$ROLES/plane-lbc.trust.json.tpl" \
           "$ROLES/testdata/plane-lbc.trust.json" \
           "OIDC_PROVIDER_ARN=$PROVIDER" "OIDC_ISSUER=$ISSUER" \
           "LBC_SERVICE_ACCOUNT_SUBJECT=$LBC_SUB"

check_pair "$ROLES/plane-lbc.policy.json.tpl" \
           "$ROLES/testdata/plane-lbc.policy.json" \
           "AWS_REGION=$REGION" "ACCOUNT_ID=$ACCOUNT" "RESOURCE_PREFIX=$PREFIX"

# --- the templates with no dd3caa1 baseline must at least render ------------
# NEW in #45 (the harness-runner role), owned by the member-operator
# submodule (the EKS access entry), or NEW in #6 (the control operator's
# backup-lifecycle policy, ADR-0055): no neutrality fixture exists, so
# the gate proves the weaker invariant — every placeholder is in the
# closed set, every value slot fills, the result is valid JSON. The #6
# render also proves site-neutrality mechanically: the bucket and KMS
# key ARNs arrive as render inputs, never as template literals.
render_ok() { # render_ok <what> <template> [VAR=value...]
  local what="$1" tpl="$2"; shift 2
  if ! "$RENDER" "$tpl" "$@" >/dev/null; then
    printf 'iam-neutrality: %s does not render\n' "$what" >&2
    findings=$((findings + 1))
  fi
}
render_ok "harness-runner trust" "$ROLES/harness-runner.trust.json.tpl" \
  "ACCOUNT_ID=$ACCOUNT"
render_ok "harness-runner policy" "$ROLES/harness-runner.policy.json.tpl" \
  "AWS_REGION=$REGION" "ACCOUNT_ID=$ACCOUNT" "RESOURCE_PREFIX=$PREFIX" \
  "ECR_REPOSITORY_PREFIX=etcd-multicluster"
render_ok "member access entry" \
  "$ROOT/member-operator/config/aws/access-entry.json.tpl" \
  "CLUSTER_NAME=$PREFIX-dp1" "DATAPLANE_ADMIN_ROLE_ARN=$DP_ADMIN_ROLE"
render_ok "control-operator backup policy" \
  "$CONTROL/control-operator-backup.policy.json.tpl" \
  "BACKUP_BUCKET_ARN=arn:aws:s3:::$PREFIX-backups" \
  "BACKUP_KMS_KEY_ARN=arn:aws:kms:$REGION:$ACCOUNT:key/1234abcd-12ab-34cd-56ef-1234567890ab"

# --- no IAM heredoc left beside the templates --------------------------------
heredocs="$(grep -rn -F '<<JSON' "$ROOT/scripts/aws" 2>/dev/null || true)"
if [ -n "$heredocs" ]; then
  printf 'iam-neutrality: IAM JSON heredoc(s) remain under scripts/aws \
(the templates are the only source of policy JSON):\n%s\n' "$heredocs" >&2
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  printf 'iam-neutrality: %d finding(s)\n' "$findings" >&2
  exit 1
fi
echo "iam-neutrality: all 7 documents match the dd3caa1 baselines; no IAM heredocs under scripts/aws"

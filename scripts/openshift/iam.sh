#!/usr/bin/env bash
# OpenShift layer IAM (#9). Run on the HOST.
#
#   scripts/openshift/iam.sh up    the control role + the dp-admin trust append
#   scripts/openshift/iam.sh down  revert both (role deleted, trust statement
#                                  removed, the mgmt IRSA pin preserved)
#
# up creates the ROSA control operator's AWS role: web-identity trust on
# the CONTROL side's OIDC provider (already registered by ROSA with the
# sts.amazonaws.com audience) — the standing cluster's issuer in binding
# mode, the CONTROL RECORD's (cluster-mgmt.env) in hydrate mode, NEVER
# the active member record's (lib.sh's oidc_issuer_host_rosa fails
# closed rather than stamp a member plane's issuer: a member plane is
# IAM-free, the portability gate's own rule — a dp-role hydration skips
# this layer entirely) — one inline policy assuming the fleet's
# dp-admin role (the grant mgmt's IRSA role carries; the planes' access
# entries already map dp-admin to the control ClusterRole group) and one
# for the OpenShift-side NLB pool lifecycle, then APPENDS a trust
# statement for the role to dp-admin — the existing mgmt pin
# (sts.sh trust_pinned) is preserved verbatim, and down removes only the
# appended statement.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 up|down" >&2; exit 2; }
[ $# -eq 1 ] || usage
cmd="$1"

iam_up() {
  local provider sub trust_file
  # The trust's subject is the CONTROL side's provider and SA (lib.sh
  # resolves the issuer; the SA name is the same on every cluster).
  provider="$(oidc_provider_arn_rosa)"
  sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
  log "control role trusts the control side's OIDC issuer $(oidc_issuer_host_rosa)"

  trust_file="$ROSA_STATE/rosa-control-trust.json"
  cat > "$trust_file" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Federated": "$provider"},
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "$(oidc_issuer_host_rosa):sub": "$sub",
          "$(oidc_issuer_host_rosa):aud": "sts.amazonaws.com"
        }
      }
    }
  ]
}
EOF
  python3 -m json.tool "$trust_file" >/dev/null || fail "trust doc is invalid JSON"

  if awsx iam get-role --role-name "$ROSA_CONTROL_ROLE" >/dev/null 2>&1; then
    log "IAM role $ROSA_CONTROL_ROLE exists"
  else
    awsx iam create-role --role-name "$ROSA_CONTROL_ROLE" \
      --assume-role-policy-document "file://$trust_file" \
      --tags "Key=$OPENSHIFT_TAG_KEY,Value=$(rosa_plane)" "Key=eqo:fleet,Value=$FLEET" >/dev/null
    log "IAM role $ROSA_CONTROL_ROLE created (web identity via ROSA OIDC)"
  fi

  # Policy 1: assume the fleet dp-admin role (the grant mgmt's IRSA role
  # carries; the planes' access entries already map dp-admin to the control
  # ClusterRole group).
  cat > "$ROSA_STATE/rosa-sts-policy.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AssumeDataPlaneAdmin",
      "Effect": "Allow",
      "Action": "sts:AssumeRole",
      "Resource": "$(iam_role_arn "$(dp_admin_name)")"
    }
  ]
}
EOF
  python3 -m json.tool "$ROSA_STATE/rosa-sts-policy.json" >/dev/null
  awsx iam put-role-policy --role-name "$ROSA_CONTROL_ROLE" \
    --policy-name rosa-sts --policy-document "file://$ROSA_STATE/rosa-sts-policy.json" >/dev/null

  # Policy 2: NLB lifecycle for the OpenShift side's own NLB pool
  # ($ROSA_NLB_NAME-<n>, #36), the same scope lbc.sh grants the mgmt
  # control role for the fleet's pool.
  cat > "$ROSA_STATE/rosa-nlb-policy.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "FleetEndpointLifecycle",
      "Effect": "Allow",
      "Action": [
        "elasticloadbalancing:CreateLoadBalancer",
        "elasticloadbalancing:ModifyLoadBalancerAttributes",
        "elasticloadbalancing:DeleteLoadBalancer",
        "elasticloadbalancing:CreateListener",
        "elasticloadbalancing:ModifyListener",
        "elasticloadbalancing:DeleteListener",
        "elasticloadbalancing:CreateTargetGroup",
        "elasticloadbalancing:ModifyTargetGroup",
        "elasticloadbalancing:ModifyTargetGroupAttributes",
        "elasticloadbalancing:DeleteTargetGroup"
      ],
      "Resource": [
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:loadbalancer/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:listener/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/$FLEET-*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/*-tg/*"
      ]
    },
    {
      "Sid": "EndpointInspection",
      "Effect": "Allow",
      "Action": ["elasticloadbalancing:Describe*"],
      "Resource": "*"
    },
    {
      "Sid": "EndpointTags",
      "Effect": "Allow",
      "Action": ["elasticloadbalancing:AddTags", "elasticloadbalancing:RemoveTags"],
      "Resource": [
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:loadbalancer/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:listener/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/$FLEET-*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/*-tg/*"
      ]
    }
  ]
}
EOF
  python3 -m json.tool "$ROSA_STATE/rosa-nlb-policy.json" >/dev/null
  awsx iam put-role-policy --role-name "$ROSA_CONTROL_ROLE" \
    --policy-name rosa-nlb --policy-document "file://$ROSA_STATE/rosa-nlb-policy.json" >/dev/null
  log "$ROSA_CONTROL_ROLE: rosa-sts + rosa-nlb policies attached"

  # dp-admin trust: APPEND a statement for the control role; the existing
  # mgmt pin (sts.sh trust_pinned) is preserved verbatim. A mgmt-less
  # shape's MARKED PLACEHOLDER (sts.sh, Sid PlaceholderUntilControlIdentity)
  # is DROPPED here — the real control identity replaces it, so the final
  # trust holds real control identities only.
  local doc doc0
  doc0="$(awsx iam get-role --role-name "$(dp_admin_name)" \
    --query 'Role.AssumeRolePolicyDocument' --output json)"
  doc="$(echo "$doc0" | jq \
    '.Statement |= map(select(.Sid? != "PlaceholderUntilControlIdentity"))')"
  if echo "$doc" | jq -e --arg arn "$(rosa_role_arn)" \
      '.Statement[] | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))' >/dev/null; then
    log "dp-admin trust already grants $ROSA_CONTROL_ROLE"
  else
    doc="$(echo "$doc" | jq --arg arn "$(rosa_role_arn)" \
      '.Statement += [{"Effect":"Allow","Principal":{"AWS":$arn},"Action":"sts:AssumeRole"}]')"
    log "dp-admin trust now also grants $ROSA_CONTROL_ROLE"
  fi
  if [ "$doc" != "$doc0" ]; then
    echo "$doc" > "$ROSA_STATE/dp-admin-trust.json"
    python3 -m json.tool "$ROSA_STATE/dp-admin-trust.json" >/dev/null
    # IAM PROPAGATION: a role created seconds earlier in THIS verb can be
    # rejected as a trust principal — MalformedPolicyDocument / Invalid
    # principal — until it is visible to the policy validator (found live
    # 2026-11-28: rosa-control created above, the update rejected, dp-admin
    # left on its placeholder). Bounded retry, fail closed after it.
    local attempt
    for attempt in 1 2 3 4 5; do
      if awsx iam update-assume-role-policy --role-name "$(dp_admin_name)" \
          --policy-document "file://$ROSA_STATE/dp-admin-trust.json" >/dev/null 2>&1; then
        break
      fi
      [ "$attempt" = 5 ] && fail "dp-admin trust update rejected by IAM 5 times (~80s) — the rosa-control principal is not visible; inspect $(dp_admin_name)'s trust"
      log "dp-admin trust update rejected (attempt $attempt/5) — IAM propagation lag, retrying in 20s"
      sleep 20
    done
  fi
}

iam_down() {
  local doc
  doc="$(awsx iam get-role --role-name "$(dp_admin_name)" --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null || echo '{}')"
  if echo "$doc" | jq -e --arg arn "$(rosa_role_arn)" \
      '.Statement[]? | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))' >/dev/null 2>&1; then
    doc="$(echo "$doc" | jq --arg arn "$(rosa_role_arn)" --arg acct "$ACCOUNT_ID" \
      '[.Statement[] | select(((.Principal.AWS? // "") != $arn) and (((.Principal.AWS? // []) | index($arn)) == null))]
       | if length > 0 then {Version: "2012-10-17", Statement: .}
         else {Version: "2012-10-17", Statement: [{Sid: "PlaceholderUntilControlIdentity",
               Effect: "Allow", Principal: {AWS: ("arn:aws:iam::" + $acct + ":root")},
               Action: "sts:AssumeRole"}]} end')"
    # IAM rejects an empty Statement list, so on a mgmt-less shape (where
    # iam.sh up dropped sts.sh's marked placeholder) the revert writes that
    # placeholder back instead (#80). A failed update stops the teardown:
    # deleting the role anyway left a dangling principal in dp-admin's trust.
    echo "$doc" > "$ROSA_STATE/dp-admin-trust.json"
    python3 -m json.tool "$ROSA_STATE/dp-admin-trust.json" >/dev/null \
      || fail "dp-admin trust revert is invalid JSON"
    awsx iam update-assume-role-policy --role-name "$(dp_admin_name)" \
      --policy-document "file://$ROSA_STATE/dp-admin-trust.json" >/dev/null \
      || fail "dp-admin trust revert failed — the control role is kept so the trust never names a deleted principal"
    log "dp-admin trust: control-role statement removed"
  fi
  # Inline policies must be detached before the role can be deleted (a bare
  # delete-role on a role with policies fails, and the failure must not be
  # swallowed into "already gone").
  local pol
  for pol in $(awsx iam list-role-policies --role-name "$ROSA_CONTROL_ROLE" \
      --query PolicyNames --output text 2>/dev/null); do
    awsx iam delete-role-policy --role-name "$ROSA_CONTROL_ROLE" \
      --policy-name "$pol" >/dev/null 2>&1 || true
  done
  if awsx iam delete-role --role-name "$ROSA_CONTROL_ROLE" >/dev/null 2>&1; then
    log "IAM role $ROSA_CONTROL_ROLE deleted"
  elif ! awsx iam get-role --role-name "$ROSA_CONTROL_ROLE" >/dev/null 2>&1; then
    log "IAM role $ROSA_CONTROL_ROLE already gone"
  else
    log "WARN: IAM role $ROSA_CONTROL_ROLE could not be deleted — remove by hand"
  fi
}

case "$cmd" in
  up)   iam_up ;;
  down) iam_down ;;
  *)    usage ;;
esac

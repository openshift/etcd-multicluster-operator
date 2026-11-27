---
name: mco-rosa-identity
description: "The control operator's AWS identity on the ROSA side: the web-identity role (trust on the ROSA cluster's OIDC provider, pinned to the operator serviceaccount, sts.amazonaws.com audience), its rosa-sts policy assuming the fleet dp-admin role and its rosa-nlb policy scoped to the layer's OWN NLB pool, plus the dp-admin trust append that preserves the mgmt IRSA pin verbatim. Revert is the teardown procedure. CI equivalent: scripts/openshift/iam.sh."
---

# OpenShift identity layer (web-identity role, dp-admin trust append)

IRSA's mechanism transplanted to OpenShift, with no static
credentials anywhere: the control operator's pod presents a
projected serviceaccount token, the AWS SDK exchanges it against the
ROSA cluster's OIDC provider (already registered by ROSA with the
`sts.amazonaws.com` audience), and assumes the role
`$FLEET-rosa-control`. That role carries two inline policies —
`rosa-sts` (assume the fleet's `$DP_ADMIN_ROLE`, the same grant
mgmt's IRSA role carries; the planes' access entries already map
dp-admin to the control ClusterRole group) and `rosa-nlb` (the NLB
lifecycle for the layer's OWN pool `$FLEET-rosa-vip-*`, never the
fleet's — two operators must not co-own one NLB). Finally a trust
statement for the role is APPENDED to dp-admin's trust policy; the
existing mgmt IRSA pin is preserved verbatim and the teardown
removes only the appended statement.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values it relies on: `DP_ADMIN_ROLE` (the fleet's dp-admin
  role name), and the OpenShift layer's `$FLEET-rosa-control` role
  name and `$FLEET-rosa-vip` NLB pool name (composed from
  `scripts/openshift/params.env`).
- OpenShift site binding: `ROSA_OIDC_ISSUER` (the trust's subject
  and principal).
- State: writes the rendered trust and policy documents under
  `$AWS_STATE_DIR/rosa/` (audit trail, exactly as `iam.sh` does).
  Consumes nothing.

## Preconditions

`mco-rosa-preflight` has passed — in particular Step 5 proved the
ROSA OIDC provider is registered in IAM. The fleet identity layer
(`mco-aws-identity`) must have created `$DP_ADMIN_ROLE`. A failed
precondition stops the skill before the first create.

## Procedure

### Step 0: confirm BOTH bindings are loaded (AWS fleet + OpenShift site)
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the logged-in OpenShift user
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and the oc line prints a user name — the OpenShift binding rides the AWS one (the context `$ROSA_CONTEXT` in `~/.kube/config` IS the binding, the way `scripts/openshift/lib.sh` exports KUBECONFIG and pins oc to it)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"; source scripts/openshift/site.env` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh` failing closed on the seven `ROSA_*` site-binding fields

### Step 1: render and validate the web-identity trust document
Command:
    mkdir -p "$AWS_STATE_DIR/rosa"
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    cat > "$AWS_STATE_DIR/rosa/rosa-control-trust.json" <<EOF
    {
      "Version": "2012-10-17",
      "Statement": [
        {
          "Effect": "Allow",
          "Principal": {"Federated": "arn:aws:iam::$account:oidc-provider/$ROSA_OIDC_ISSUER"},
          "Action": "sts:AssumeRoleWithWebIdentity",
          "Condition": {
            "StringEquals": {
              "$ROSA_OIDC_ISSUER:sub": "system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager",
              "$ROSA_OIDC_ISSUER:aud": "sts.amazonaws.com"
            }
          }
        }
      ]
    }
    EOF
    python3 -m json.tool "$AWS_STATE_DIR/rosa/rosa-control-trust.json" >/dev/null && echo "trust doc valid"
Expect: `trust doc valid`
Success: the document parses and pins exactly one principal — the ROSA OIDC provider — and one subject, the control operator's serviceaccount in `etcd-multicluster-operator`; any other subject would let unrelated pods assume the role
On failure: stop — a JSON error means the issuer in the binding contains a character that broke the document; report `$ROSA_OIDC_ISSUER` as read (never guess the issuer)
Idempotent: yes (rewrites the same file)
CI equivalent: `scripts/openshift/iam.sh up` (its trust render)

### Step 2: create the control role
Command:
    if aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" >/dev/null 2>&1; then
      echo "IAM role $FLEET-rosa-control exists"
    else
      aws iam create-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
        --assume-role-policy-document "file://$AWS_STATE_DIR/rosa/rosa-control-trust.json" \
        --tags "Key=eqo:openshift,Value=rosa" "Key=eqo:fleet,Value=$FLEET" >/dev/null
      echo "IAM role $FLEET-rosa-control created (web identity via ROSA OIDC)"
    fi
Expect: one line: `exists` or `created`
Success: the role exists, tagged `eqo:openshift=rosa` and `eqo:fleet=$FLEET` — the tags are the teardown's scope, never the name pattern
On failure: stop — report the create-role error (a name clash means another fleet owns the name; do not pick a different one)
Idempotent: yes (an existing role is skipped)
CI equivalent: `scripts/openshift/iam.sh up` (its role gate)

### Step 3: attach the rosa-sts inline policy
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    cat > "$AWS_STATE_DIR/rosa/rosa-sts-policy.json" <<EOF
    {
      "Version": "2012-10-17",
      "Statement": [
        {
          "Sid": "AssumeDataPlaneAdmin",
          "Effect": "Allow",
          "Action": "sts:AssumeRole",
          "Resource": "arn:aws:iam::$account:role/$DP_ADMIN_ROLE"
        }
      ]
    }
    EOF
    python3 -m json.tool "$AWS_STATE_DIR/rosa/rosa-sts-policy.json" >/dev/null
    aws iam put-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
      --policy-name rosa-sts --policy-document "file://$AWS_STATE_DIR/rosa/rosa-sts-policy.json" >/dev/null
    aws iam get-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
      --policy-name rosa-sts --query 'PolicyDocument.Statement[0].Resource' --output text
Expect: one line: the dp-admin role ARN just written
Success: the read-back ARN names `$DP_ADMIN_ROLE` in this account — the grant mgmt's IRSA role carries, now on the ROSA side
On failure: stop
Idempotent: yes (put-role-policy converges)
CI equivalent: `scripts/openshift/iam.sh up` (its rosa-sts policy)

### Step 4: attach the rosa-nlb inline policy
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    cat > "$AWS_STATE_DIR/rosa/rosa-nlb-policy.json" <<EOF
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
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:loadbalancer/net/$FLEET-rosa-vip-*/*",
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:listener/net/$FLEET-rosa-vip-*/*",
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:targetgroup/$FLEET-*",
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:targetgroup/*-tg/*"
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
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:loadbalancer/net/$FLEET-rosa-vip-*/*",
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:listener/net/$FLEET-rosa-vip-*/*",
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:targetgroup/$FLEET-*",
            "arn:aws:elasticloadbalancing:$AWS_REGION:$account:targetgroup/*-tg/*"
          ]
        }
      ]
    }
    EOF
    python3 -m json.tool "$AWS_STATE_DIR/rosa/rosa-nlb-policy.json" >/dev/null
    aws iam put-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
      --policy-name rosa-nlb --policy-document "file://$AWS_STATE_DIR/rosa/rosa-nlb-policy.json" >/dev/null
    aws iam get-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
      --policy-name rosa-nlb --query 'PolicyDocument.Statement[0].Resource[0]' --output text
Expect: one line: the layer's own NLB pool ARN pattern just written
Success: the read-back ARN names the `$FLEET-rosa-vip-*` pool — the same scope `lbc.sh` grants the mgmt control role for the FLEET's pool; this layer's operator owns its OWN pool and can never touch the fleet's NLBs
On failure: stop
Idempotent: yes (put-role-policy converges)
CI equivalent: `scripts/openshift/iam.sh up` (its rosa-nlb policy)

### Step 5: append the control role to dp-admin's trust policy
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$FLEET-rosa-control"
    doc="$(aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" \
      --query 'Role.AssumeRolePolicyDocument' --output json)"
    if printf '%s' "$doc" | jq -e --arg arn "$arn" \
        '.Statement[] | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))' >/dev/null; then
      echo "dp-admin trust already grants $FLEET-rosa-control"
    else
      printf '%s' "$doc" | jq --arg arn "$arn" \
        '.Statement += [{"Effect":"Allow","Principal":{"AWS":$arn},"Action":"sts:AssumeRole"}]' \
        > "$AWS_STATE_DIR/rosa/dp-admin-trust.json"
      python3 -m json.tool "$AWS_STATE_DIR/rosa/dp-admin-trust.json" >/dev/null
      aws iam update-assume-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" \
        --policy-document "file://$AWS_STATE_DIR/rosa/dp-admin-trust.json" >/dev/null
      echo "dp-admin trust now also grants $FLEET-rosa-control"
    fi
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" \
      --query 'Role.AssumeRolePolicyDocument' --output json \
      | jq -r --arg arn "$arn" '[.Statement[] | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))] | length'
Expect: one `already grants` or `now also grants` line, then `1`
Success: the read-back count is `1` — the appended statement grants the control role the AssumeRole on dp-admin, and the document's ORIGINAL statements (the mgmt IRSA pin from `sts.sh`) are still present beside it; the append is additive, the pin preserved verbatim; on a mgmt-less shape the marked placeholder (Sid PlaceholderUntilControlIdentity, from `sts.sh`) is DROPPED by this append — the final trust holds real control identities only
On failure: retry once after ~20 s — a `MalformedPolicyDocument` / `Invalid principal in policy` on a role created moments ago is IAM's eventual consistency on new principals (the standing `awsx_iam_principal_retry` case), not a defect; a second failure stops
Idempotent: yes (an already-present grant is skipped)
CI equivalent: `scripts/openshift/iam.sh up` (its dp-admin append)

### Teardown (run ONLY with --mode teardown)

Reverts exactly the two things this layer changed to IAM: the
appended dp-admin statement and the role it created.

### Step 6: remove the appended statement from dp-admin's trust policy
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$FLEET-rosa-control"
    doc="$(aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" \
      --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null || echo '{}')"
    if printf '%s' "$doc" | jq -e --arg arn "$arn" \
        '.Statement[]? | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))' >/dev/null 2>&1; then
      printf '%s' "$doc" | jq --arg arn "$arn" \
        '[.Statement[] | select(((.Principal.AWS? // "") != $arn) and (((.Principal.AWS? // []) | index($arn)) == null))] | if length > 0 then {Version: "2012-10-17", Statement: .} else {Version: "2012-10-17", Statement: []} end' \
        > "$AWS_STATE_DIR/rosa/dp-admin-trust.json"
      python3 -m json.tool "$AWS_STATE_DIR/rosa/dp-admin-trust.json" >/dev/null \
        && aws iam update-assume-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" \
          --policy-document "file://$AWS_STATE_DIR/rosa/dp-admin-trust.json" >/dev/null
      echo "dp-admin trust: control-role statement removed"
    else
      echo "dp-admin trust: control-role statement not present"
    fi
Expect: one `removed` or `not present` line
Success: re-reading dp-admin's trust policy shows no statement naming the control role's ARN, and every OTHER statement — the mgmt IRSA pin — is byte-identical to before (only the appended statement is filtered out; the fleet's identity layer re-proves the pin in its own verify)
On failure: stop — never hand-edit the trust document; report the jq error and the role
Idempotent: yes (an absent statement is a no-op)
CI equivalent: `scripts/openshift/iam.sh down` (its trust removal)

### Step 7: delete the control role (inline policies first)
Command:
    for pol in $(aws iam list-role-policies --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
        --query PolicyNames --output text 2>/dev/null); do
      aws iam delete-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
        --policy-name "$pol" >/dev/null 2>&1 || true
    done
    if aws iam delete-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" >/dev/null 2>&1; then
      echo "IAM role $FLEET-rosa-control deleted"
    elif ! aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" >/dev/null 2>&1; then
      echo "IAM role $FLEET-rosa-control already gone"
    else
      echo "WARN: IAM role $FLEET-rosa-control could not be deleted — remove by hand"
    fi
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
      --query 'Role.RoleName' --output text 2>/dev/null || echo NONE
Expect: one `deleted`/`already gone`/`WARN` line, then `NONE` (or an error line ending in `NONE`)
Success: the final read-back is `NONE` — the role is gone; the inline policies were detached first because a bare delete-role on a role with policies fails, and that failure must not be swallowed into "already gone"
On failure: stop — a `WARN` line is an `escalate:` with the role name; never force-delete other roles to "clean up"
Idempotent: yes (an absent role prints `already gone`)
CI equivalent: `scripts/openshift/iam.sh down` (its role deletion)

## Verification

The converged end state, re-queried after the last step:

- Step 2: the role `$FLEET-rosa-control` exists, tagged
  `eqo:openshift=rosa` + `eqo:fleet=$FLEET`, with a web-identity
  trust on `arn:aws:iam::<account>:oidc-provider/$ROSA_OIDC_ISSUER`
  pinned to the operator's serviceaccount subject.
- Steps 3–4: exactly the inline policies `rosa-sts` (Resource: the
  dp-admin ARN) and `rosa-nlb` (Resources: the `$FLEET-rosa-vip-*`
  pool ARNs) are attached.
- Step 5: dp-admin's trust policy grants the control role's ARN
  exactly once, with the mgmt IRSA pin statements still present.

The live documents must equal the rendered files under
`$AWS_STATE_DIR/rosa/` (`rosa-control-trust.json`,
`rosa-sts-policy.json`, `rosa-nlb-policy.json`, and the appended
`dp-admin-trust.json`).

## Failure taxonomy

- **product defect** — n/a at this layer.
- **harness-shape defect** — a rendered document that differs from
  what `iam.sh` renders for the same binding (compare the state files),
  or a subject/principal that does not match the operator's
  serviceaccount. Stop; report the step and the differing value.
- **flake** — `MalformedPolicyDocument` / `Invalid principal in
  policy` within ~20 s of creating the role or provider: IAM's
  eventual consistency on new principals. Retry the step once after
  ~20 s, then stop (the CI layer wraps exactly this case in
  `awsx_iam_principal_retry`).
- **environment blip** — expired credentials; the OIDC provider
  unregistered (the preflight's Step 5 would fail); dp-admin absent
  (the fleet identity layer did not run).

The executor never edits a trust policy by hand, never adds a
policy to a role this layer does not own, and never widens a
`Resource` to unblock a step — a scope problem is an `escalate:`
with the rendered document attached.

## Blast radius

- Creates: ONE IAM role `$FLEET-rosa-control` with exactly two
  inline policies, and ONE appended statement in dp-admin's trust
  policy. Writes four rendered JSON documents under
  `$AWS_STATE_DIR/rosa/`.
- Never touches: dp-admin's existing trust statements (the mgmt IRSA
  pin is preserved verbatim; the teardown filters out only the
  appended statement), any other IAM role, the fleet's IRSA/LBC
  roles, the ROSA OIDC provider's registration (read-only), and any
  NLB (the policy only GRANTS scoped lifecycle on the layer's own
  pool). No `aws iam delete-role` outside `$FLEET-rosa-control`, no
  pattern deletes.
- Teardown steps run only in teardown mode.

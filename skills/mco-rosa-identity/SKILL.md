---
name: mco-rosa-identity
description: "The control operator's AWS identity on the ROSA side, driven by scripts/openshift/iam.sh up: the web-identity role $FLEET-rosa-control (trust on the control side's ROSA OIDC provider, pinned to the operator serviceaccount, sts.amazonaws.com audience), its rosa-sts policy assuming the fleet dp-admin role and its rosa-nlb policy scoped to the layer's OWN NLB pool, plus the dp-admin trust append that preserves the mgmt IRSA pin verbatim and drops a mgmt-less shape's placeholder — then live IAM read-backs of the trust, tags, policies and dp-admin trust. Revert is the teardown procedure: iam.sh down with read-backs proving the role and the appended statement are gone."
---

# OpenShift identity layer (web-identity role, dp-admin trust append)

IRSA's mechanism transplanted to OpenShift, with no static
credentials anywhere: the control operator's pod presents a
projected serviceaccount token, the AWS SDK exchanges it against the
CONTROL side's ROSA OIDC provider (already registered by ROSA with
the `sts.amazonaws.com` audience), and assumes `$FLEET-rosa-control`.
`scripts/openshift/iam.sh up` creates that role with two inline
policies — `rosa-sts` (assume the fleet's `$DP_ADMIN_ROLE`, the grant
mgmt's IRSA role carries; the planes' access entries already map
dp-admin to the control ClusterRole group) and `rosa-nlb` (NLB
lifecycle for the layer's OWN pool `$FLEET-rosa-vip-*`, never the
fleet's — two operators must not co-own one NLB) — then APPENDS a
trust statement for the role to dp-admin's trust policy, preserving
the mgmt IRSA pin verbatim. The control side is the standing cluster
(binding mode) or the CONTROL record `cluster-mgmt.env` (hydrate
mode) — never a member record: a member plane is IAM-free, so a
dp-role hydration skips this layer.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values: `DP_ADMIN_ROLE`; the layer's `$FLEET-rosa-control`
  role and `$FLEET-rosa-vip` NLB pool names
  (`scripts/openshift/params.env`).
- The control side's OIDC issuer: `ROSA_OIDC_ISSUER` from the
  OpenShift site binding (standing cluster) or from
  `$AWS_STATE_DIR/rosa/cluster-mgmt.env` (created control cluster).
- State: the verb writes the rendered trust and policy documents
  under `$AWS_STATE_DIR/rosa/` (audit trail). Consumes the control
  record when the binding names no cluster.

## Preconditions

`mco-rosa-preflight` has passed. Step 1 re-reads the two things the
verb needs: the control side's OIDC provider registered in IAM with
the `sts.amazonaws.com` client id, and `$DP_ADMIN_ROLE` (created by
`mco-aws-identity`). A failed precondition stops the skill before the
first create.

## Procedure

### Step 0: confirm BOTH bindings are loaded (AWS fleet + OpenShift site)
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the logged-in OpenShift user
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and the oc line prints a user name — the OpenShift binding rides the AWS one (the context `$ROSA_CONTEXT` in `~/.kube/config` IS the binding, the way `scripts/openshift/lib.sh` exports KUBECONFIG and pins oc to it)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"; source scripts/openshift/site.env` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: confirm the control side's OIDC provider and the dp-admin role
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then issuer="$ROSA_OIDC_ISSUER"; else issuer="$(sed -n 's/^ROSA_OIDC_ISSUER=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env" 2>/dev/null)"; fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    echo "control issuer: ${issuer:-NONE}"
    aws iam get-open-id-connect-provider --profile "$AWS_PROFILE" --region "$AWS_REGION" --open-id-connect-provider-arn "arn:aws:iam::$account:oidc-provider/$issuer" --query 'ClientIDList' --output text
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query 'Role.RoleName' --output text
Expect: `control issuer: <host/path>`, then `sts.amazonaws.com`, then the dp-admin role name
Success: the issuer is not `NONE`, its IAM provider lists the `sts.amazonaws.com` client id, and `$DP_ADMIN_ROLE` exists
On failure: stop — `NONE` means no control side stands (a dp-only hydration skips this layer; a created fleet needs `scripts/openshift/create.sh create mgmt` first); a `NoSuchEntity` on the provider or dp-admin means `mco-rosa-preflight` or `mco-aws-identity` did not run
Idempotent: yes (read-only)

### Step 2: create the control role, its two policies and the dp-admin trust append
Command:
    scripts/openshift/iam.sh up
Expect: on stderr `[iam.sh] control role trusts the control side's OIDC issuer <issuer>`, `[iam.sh] IAM role <fleet>-rosa-control created (web identity via ROSA OIDC)` (or `… exists`), `[iam.sh] <fleet>-rosa-control: rosa-sts + rosa-nlb policies attached`, then `[iam.sh] dp-admin trust now also grants <fleet>-rosa-control` (or `already grants`); up to four `dp-admin trust update rejected (attempt n/5) — IAM propagation lag, retrying in 20s` lines are normal on a fresh role
Success: the run ends with the dp-admin `grants` line and no `FAIL:` line; the live role, policies and dp-admin trust are proved by the independent IAM read-backs in Steps 3–5
On failure: retry once — `FAIL: dp-admin trust update rejected by IAM 5 times (~80s)` is IAM's eventual consistency outlasting the verb's own bounded retry; a second failure stops. `FAIL: no control-side OIDC issuer` is Step 1's `NONE` case — stop
Idempotent: yes (an existing role is kept, put-role-policy converges, an existing grant is skipped)

### Step 3: read back the role's web-identity trust and tags
Command:
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --query 'Role.AssumeRolePolicyDocument.[length(Statement), Statement[0].Principal.Federated, Statement[0].Action]' --output text
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --query 'Role.AssumeRolePolicyDocument.Statement[0].Condition.StringEquals' --output json
    aws iam list-role-tags --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --query "Tags[?Key=='eqo:fleet' || Key=='eqo:openshift'].[Key,Value]" --output text
Expect: `1 arn:aws:iam::<account>:oidc-provider/<issuer> sts:AssumeRoleWithWebIdentity`; a JSON object with exactly `<issuer>:sub` = `system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager` and `<issuer>:aud` = `sts.amazonaws.com`; then `eqo:fleet <fleet>` and `eqo:openshift dp0-rosa`
Success: exactly one statement, one principal — Step 1's provider — and one subject, the control operator's serviceaccount (any other subject would let unrelated pods assume the role); the tags are the layer's scope, never the name pattern
On failure: stop — a different issuer means the role predates a cluster change (the verb keeps an existing role's trust): escalate: `SOP-ESCALATE: $FLEET-rosa-control trusts <found issuer>, not the control side's <issuer>`
Idempotent: yes (read-only)

### Step 4: read back the two inline policies
Command:
    aws iam list-role-policies --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --query 'PolicyNames' --output text
    aws iam get-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --policy-name rosa-sts --query 'PolicyDocument.Statement[0].Resource' --output text
    aws iam get-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --policy-name rosa-nlb --query 'PolicyDocument.Statement[0].Resource[0]' --output text
Expect: `rosa-nlb rosa-sts`, then `arn:aws:iam::<account>:role/<dp-admin>`, then `arn:aws:elasticloadbalancing:<region>:<account>:loadbalancer/net/<fleet>-rosa-vip-*/*`
Success: exactly those two policies; `rosa-sts` grants AssumeRole on `$DP_ADMIN_ROLE` in this account; `rosa-nlb`'s lifecycle scope is the layer's own `$FLEET-rosa-vip-*` pool — the same scope `lbc.sh` grants the mgmt control role for the FLEET's pool, so this operator can never touch the fleet's NLBs
On failure: stop — a wider `Resource` is never accepted; escalate with the document
Idempotent: yes (read-only)

### Step 5: read back dp-admin's trust
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query "length(Role.AssumeRolePolicyDocument.Statement[?Principal.AWS=='arn:aws:iam::$account:role/$FLEET-rosa-control'])" --output text
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query "length(Role.AssumeRolePolicyDocument.Statement[?Sid=='PlaceholderUntilControlIdentity'])" --output text
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query 'Role.AssumeRolePolicyDocument.Statement[].Principal.Federated' --output text
Expect: `1`, then `0`, then the mgmt IRSA pin's provider ARN (`arn:aws:iam::<account>:oidc-provider/oidc.eks.<region>.amazonaws.com/id/<id>`) when the shape has an EKS control member — nothing on a mgmt-less shape
Success: dp-admin grants the control role exactly once, the mgmt-less placeholder (Sid PlaceholderUntilControlIdentity, from `sts.sh`) is gone, and the ORIGINAL mgmt IRSA pin still stands beside the append — additive, the pin preserved verbatim
On failure: stop — never hand-edit the trust document; report the three values
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

Reverts exactly the two things this layer changed in IAM: the
appended dp-admin statement and the role it created.

### Step 6: remove the dp-admin statement and delete the control role
Command:
    scripts/openshift/iam.sh down
Expect: on stderr `[iam.sh] dp-admin trust: control-role statement removed` (only when the statement was present), then `[iam.sh] IAM role <fleet>-rosa-control deleted` or `… already gone`
Success: the run ends with the role `deleted` or `already gone` line and no `WARN:` line; Step 7 proves both reverts by independent IAM read-backs (the verb's trust update can fail silently)
On failure: stop — `WARN: IAM role <fleet>-rosa-control could not be deleted — remove by hand` → escalate: `SOP-ESCALATE: $FLEET-rosa-control could not be deleted — inspect its attached policies`
Idempotent: yes (an absent statement or role is a no-op)

### Step 7: read back the role and dp-admin's trust
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --query 'Role.RoleName' --output text 2>/dev/null || echo NONE
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query "length(Role.AssumeRolePolicyDocument.Statement[?contains(to_string(Principal.AWS), 'arn:aws:iam::$account:role/$FLEET-rosa-control') || contains(to_string(Principal.AWS), 'AROA')])" --output text
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query 'Role.AssumeRolePolicyDocument.Statement[].Principal.Federated' --output text
Expect: `NONE`, then `0`, then the mgmt IRSA pin's provider ARN (shape with an EKS control member)
Success: the role is gone and dp-admin's trust names it neither by ARN nor as a dangling `AROA…` unique id (IAM rewrites a deleted role's principal to its id — a statement the revert failed to remove shows up that way); the mgmt IRSA pin is untouched
On failure: stop — a non-zero count after `iam.sh down` on a mgmt-less shape is the known revert gap (the filtered trust is an empty Statement list, which IAM rejects, and the verb does not surface the rejection): escalate: `SOP-ESCALATE: dp-admin trust still carries the rosa-control statement — iam.sh down cannot write an empty trust (mgmt-less shape); restore the sts.sh placeholder statement`
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step:

- Step 3: `$FLEET-rosa-control` exists, tagged `eqo:fleet=$FLEET` +
  `eqo:openshift=dp0-rosa`, with ONE web-identity statement on the
  control side's provider pinned to the operator serviceaccount and
  the `sts.amazonaws.com` audience.
- Step 4: exactly `rosa-sts` (Resource: the dp-admin ARN) and
  `rosa-nlb` (the `$FLEET-rosa-vip-*` pool) are attached.
- Step 5: dp-admin's trust grants the control role exactly once, the
  placeholder gone, the mgmt IRSA pin still present.
- After teardown (Step 7): the role reads `NONE` and dp-admin's
  trust holds no statement for it.

The live documents must equal the rendered files under
`$AWS_STATE_DIR/rosa/` (`rosa-control-trust.json`,
`rosa-sts-policy.json`, `rosa-nlb-policy.json`, `dp-admin-trust.json`).

## Failure taxonomy

- **product defect** — n/a at this layer.
- **harness-shape defect** — a live document that differs from the
  rendered state files, a subject/principal that is not the
  operator's serviceaccount, or an existing role trusting another
  issuer (Step 3). Stop; report the step and the differing value.
- **flake** — `MalformedPolicyDocument` / `Invalid principal in
  policy` on a role created seconds earlier: IAM's eventual
  consistency on new principals. The verb retries the dp-admin update
  five times over ~80 s; retry Step 2 once more, then stop.
- **environment blip** — expired credentials; the OIDC provider
  unregistered or dp-admin absent (Step 1).

The executor never edits a trust policy by hand, never adds a policy
to a role this layer does not own, and never widens a `Resource` to
unblock a step — a scope problem is an `escalate:` with the rendered
document attached.

## Blast radius

- Creates: ONE IAM role `$FLEET-rosa-control` with exactly two
  inline policies, and ONE appended statement in dp-admin's trust
  policy (dropping a mgmt-less shape's marked placeholder). Writes
  the rendered JSON documents under `$AWS_STATE_DIR/rosa/`.
- Never touches: dp-admin's other trust statements (the mgmt IRSA pin
  is preserved verbatim; the revert filters out only the appended
  statement), any other IAM role, the fleet's IRSA/LBC roles, the
  ROSA OIDC provider's registration (read-only), and any NLB (the
  policy only GRANTS scoped lifecycle on the layer's own pool). No
  role delete outside `$FLEET-rosa-control`, no pattern deletes.
- Teardown steps run only in teardown mode.

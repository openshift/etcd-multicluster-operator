---
name: mco-aws-identity
description: "Wire the fleet's AWS identities with scripts/aws/lbc.sh and scripts/aws/sts.sh: lbc.sh render + sts.sh render show every IAM document (iam-render.sh templates) before applying; lbc.sh mgmt-role (the control operator's mgmt IRSA role, OIDC-pinned trust, NLB-lifecycle policy, annotated ServiceAccount — when the shape has an EKS control member); sts.sh up (the fleet dp-admin role, one STANDARD access entry per data plane mapped to the control group, the member-operator control ClusterRole/binding per plane); sts.sh mgmt-policy (the assume grant); lbc.sh up (per-plane LBC IRSA roles + helm installs); then live read-backs: OIDC providers, Access Analyzer + live == rendered per document, access entries, RBAC, LBC releases. Optional sts.sh runner-up. A mgmt-optional shape skips the EKS control identity (mco-rosa-identity's) and dp-admin gets a MARKED PLACEHOLDER trust (Sid PlaceholderUntilControlIdentity) that layer replaces. Teardown: sts.sh down, lbc.sh down, lbc.sh mgmt-role-down, sts.sh runner-down."
---

# Fleet AWS identities (IRSA, dp-admin, access entries, plane LBCs)

Builds the identity chain the operators run on, through the repository
verbs `scripts/aws/lbc.sh render|mgmt-role|up` and
`scripts/aws/sts.sh render|up|mgmt-policy|runner-up` (teardown:
`sts.sh down`, `lbc.sh down|mgmt-role-down`, `sts.sh runner-down`).

The control operator's mgmt IRSA role (`$FLEET-mgmt-control-operator`,
trust pinned to the mgmt cluster's OIDC provider and the operator's
ServiceAccount subject) carries two inline policies: `nlb-lifecycle`
(the fleet's NLB pool lifecycle — register/deregister deliberately
absent; `lbc.sh mgmt-role`) and `sts-assume-role` (assume the fleet's
data-plane administration role; `sts.sh mgmt-policy`). That role
(`$DP_ADMIN_ROLE`, one for the whole fleet; `sts.sh up`) trusts exactly
the control operator, and its policy grants only `eks:DescribeCluster`
on the fleet's data-plane clusters plus `ec2:DescribeSubnets`. Each data
plane admits it through an EKS access entry (STANDARD, username and
group `$CONTROL_K8S_GROUP`) mapped to the member-operator repo's control
ClusterRole. Each data plane also runs an AWS Load Balancer Controller
under its own IRSA role (`$FLEET-<c>-lbc`, target-group membership
only), installed by helm (`lbc.sh up`). The order matters: the mgmt role
must exist before `sts.sh up` names it in the dp-admin trust, and before
`sts.sh mgmt-policy` attaches to it.

**MgMt-optional shape (D2a, ADR-0047):** when `AWS_CLUSTERS` carries
no member outside `DATA_PLANES`, the fleet has no EKS control member
and the control identity lives on the EXTERNAL control cluster (the
mixed shape's ROSA control cluster — web-identity trust on its OIDC
provider, `mco-rosa-identity`'s scope). `lbc.sh mgmt-role` and
`sts.sh mgmt-policy` (Steps 6 and 8) then log their skip line and do
nothing, and Step 11 and Step 14's SA row print theirs. `sts.sh up`
(Step 7) still creates the dp-admin role — the external control
operator assumes it through the planes' access entries; EKS access
entries cannot reference a not-yet-existing role — but gives it the
MARKED PLACEHOLDER trust (Sid PlaceholderUntilControlIdentity,
account-root principal: IAM rejects an empty Statement list,
MalformedPolicyDocument, found live #9), which `mco-rosa-identity`
DROPS when it appends the external control role. The per-plane work
(access entries, control RBAC, LBC roles and installs) is identical in
both shapes.

Every IAM document is a versioned template rendered by
`scripts/aws/iam-render.sh` — the ONE rendering path; nothing inlines
policy JSON. Steps 4–5 show the exact documents the verbs will apply
before anything changes; Steps 11–13 re-render them independently and
require zero Access Analyzer ERROR/SECURITY_WARNING findings and live
== rendered. The member operator and member pods get ZERO IAM from this
layer: no role, no annotation, no access entry names them.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `DP_ADMIN_ROLE`, `CONTROL_K8S_GROUP`, `LBC_CHART_VERSION`,
  `LBC_NAMESPACE`, `ECR_PREFIX`. Optional: `MCO_RUNNER=1` requests the
  harness-runner role (Steps 16–17).
- Repository artifacts the verbs render or apply (read-only):
  `control-operator/config/aws/iam/*.json.tpl`,
  `aws/roles/plane-lbc.*.json.tpl`,
  `aws/roles/harness-runner.*.json.tpl`,
  `member-operator/config/aws/access-entry.json.tpl`,
  `member-operator/config/rbac/control_role{,_binding}.yaml`.
- State: reads `$AWS_STATE_DIR/kubeconfig` (written by
  `mco-aws-eks-cluster`); the verbs write their rendered documents under
  `$AWS_STATE_DIR/lbc/` and `$AWS_STATE_DIR/sts/` for audit.

## Preconditions

The cluster layer (`mco-aws-eks-cluster`) must be complete: every
member `ACTIVE`, every context answering (a mass timeout means the
workstation egress fell off the endpoint allowlist), and the submodule
checkouts carrying the IAM/RBAC artifacts the verbs render. Steps 1–3
are those checks. The host needs `helm` and `eksctl` (both verbs fail
fast naming the missing binary).

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env) — `$DP_ADMIN_ROLE` and the role names below derive from `$FLEET`
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: prove every cluster is ACTIVE
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query '[cluster.name,cluster.status]' --output text
    done
Expect: one `<fleet>-<c>  ACTIVE` line per member
Success: every member of `AWS_CLUSTERS` reads `ACTIVE` — the OIDC providers and access entries this layer creates hang off live clusters
On failure: stop — run `mco-aws-eks-cluster` first
Idempotent: yes (read-only)

### Step 2: prove every context answers
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      echo "=== $c"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodes --no-headers 2>&1 | head -3
    done
Expect: per member an `===` header, then node lines or `No resources found` (a data plane at zero nodes is the intended shape)
Success: every context answers without a timeout or authentication error — the verbs' kubectl and helm work (SA, RBAC, LBC) needs it, and a mass timeout means the workstation egress fell off the endpoint allowlist
On failure: stop — report which contexts fail; if all of them do, it is the allowlist (see `mco-aws-eks-cluster`'s failure taxonomy)
Idempotent: yes (read-only)

### Step 3: prove the IAM artifacts are present
Command:
    for f in \
      control-operator/config/aws/iam/control-operator.trust.json.tpl \
      control-operator/config/aws/iam/control-operator-nlb.policy.json.tpl \
      control-operator/config/aws/iam/control-operator-assume-dataplane.policy.json.tpl \
      control-operator/config/aws/iam/dataplane-admin.trust.json.tpl \
      control-operator/config/aws/iam/dataplane-admin.policy.json.tpl \
      aws/roles/plane-lbc.trust.json.tpl \
      aws/roles/plane-lbc.policy.json.tpl \
      aws/roles/harness-runner.trust.json.tpl \
      aws/roles/harness-runner.policy.json.tpl \
      member-operator/config/aws/access-entry.json.tpl \
      member-operator/config/rbac/control_role.yaml \
      member-operator/config/rbac/control_role_binding.yaml; do
      if [ -f "$f" ]; then echo "ok $f"; else echo "MISSING $f"; fi
    done
Expect: twelve `ok` lines
Success: every template and RBAC artifact exists — they live in the submodules, so a missing file means the submodule pointers do not carry #45's IAM templates
On failure: stop — run `git submodule update --init` and check the submodule branches carry the `config/aws/` trees
Idempotent: yes (read-only)

### Step 4: show the control-operator and plane LBC documents
Command:
    scripts/aws/lbc.sh render
Expect: `[lbc.sh] AWS identity: <arn> (<region>)`, `+ helm repo add eks ...`, then per data plane `## <c>: IRSA trust policy (<fleet>-<c>-lbc)` and its JSON, `## <c>: target-group membership policy` and its JSON, `## <c>: commands` and the `+ eksctl ...`/`+ aws ... iam ...`/`+ helm upgrade --install ...` lines it would run; then `## mgmt: IRSA trust policy (<fleet>-mgmt-control-operator)`, `## mgmt: NLB lifecycle policy` and `## mgmt: commands` (on a mgmt-optional shape the line `[lbc.sh] no EKS control member in this shape — no control-operator IRSA role to build; ...` instead of the mgmt block). Nothing is applied: render prints commands with a leading `+`
Success: the printed mgmt trust pins the mgmt OIDC provider to the subject `system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager`; the printed NLB policy scopes the lifecycle to `$FLEET-vip-*` with NO RegisterTargets/DeregisterTargets (target membership belongs to the plane LBC roles); every plane's LBC trust names only that plane's OIDC provider with the subject `system:serviceaccount:$LBC_NAMESPACE:aws-load-balancer-controller`, and its policy is target-group membership only — Register/Deregister on the fleet's target-group names, the wildcarded read-only describes in their own statement (the LBC's admission webhook calls `DescribeTargetGroups`, which does not evaluate against target-group ARN resources), and the cross-VPC lookups; no load-balancer lifecycle actions; the `helm upgrade` line names `vpcId` the PLANE's own VPC and `--version $LBC_CHART_VERSION`
On failure: stop — a render error names the placeholder or the cluster whose OIDC issuer is missing
Idempotent: yes (renders only; writes the audit copies under `$AWS_STATE_DIR/lbc/`)

### Step 5: show the dp-admin and assume-role documents
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    provider=""
    if [ -n "$c" ]; then
      issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      provider="arn:aws:iam::$account:oidc-provider/${issuer#https://}"
    fi
    AWS_ACCOUNT_ID="$account" OIDC_PROVIDER_ARN="$provider" scripts/aws/sts.sh render
Expect: `[sts.sh] render: offline (ACCOUNT_ID=<account>; ...)`, `## dp-admin: trust policy (<dp-admin-role>)` and its JSON, `## dp-admin: DescribeCluster policy` and its JSON, `## dp-admin: commands`; `## mgmt: sts-assume-role inline policy on <fleet>-mgmt-control-operator` and its JSON (on a mgmt-optional shape `[sts.sh] no EKS control member in this shape — no mgmt assume policy to attach; ...` instead); then the print-only `## decommission:` block (this skill never runs that verb). Nothing is applied
Success: the printed dp-admin trust names exactly two identities — the control operator's IRSA role `arn:aws:iam::<account>:role/$FLEET-<control-member>-control-operator` and, as the stated pin behind it, the mgmt OIDC provider with the same ServiceAccount subject; on a mgmt-optional shape instead the single marked placeholder statement (Sid `PlaceholderUntilControlIdentity`, principal `arn:aws:iam::<account>:root`, dropped by `mco-rosa-identity`'s append); the printed policy grants `eks:DescribeCluster` on every data-plane cluster ARN `$FLEET-<dp>` plus `ec2:DescribeSubnets`, and nothing else — Kubernetes permission comes exclusively from the access entry → group → ClusterRole chain, never from this role; the `sts-assume-role` policy is one statement, `sts:AssumeRole` on the dp-admin role ARN; the commands create one STANDARD access entry per data plane with username and group `$CONTROL_K8S_GROUP`
On failure: stop — a render error names the placeholder that is wrong
Idempotent: yes (renders only, offline)

### Step 6: converge the mgmt control-operator role and ServiceAccount
Command:
    scripts/aws/lbc.sh mgmt-role
Expect: `[lbc.sh] mgmt: OIDC association + IAM role <fleet>-mgmt-control-operator for system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager`, eksctl's OIDC association output (already exists or created), then `[lbc.sh] IAM role <role> exists; converging trust + policy` or the create-role JSON, then `[lbc.sh] mgmt: control-operator SA etcd-multicluster-operator/etcd-multicluster-operator-controller-manager -> <role-arn>` and `[lbc.sh] mgmt: restart the operator after a first-time annotation so IRSA is injected`. On a mgmt-optional shape the single `[lbc.sh] no EKS control member in this shape — ...` line instead
Success: Step 10 reads the mgmt OIDC provider registered, Step 11 reads the role's trust and `nlb-lifecycle` policy live == rendered, and Step 14 reads the SA annotation — the ServiceAccount is created here when absent so the kustomize apply in `mco-launch-eks` adopts it with the annotation in place
On failure: stop — report the verb's `[lbc.sh] FAIL:` line or the IAM error with the role name
Idempotent: yes (an existing role's trust is updated, `put-role-policy` replaces the inline policy, the SA is get-or-create and the annotation overwritten)

### Step 7: converge the dp-admin role, the access entries and the control RBAC
Command:
    scripts/aws/sts.sh up
Expect: `[sts.sh] mgmt: OIDC association for the dp-admin trust` and eksctl's output (on a mgmt-optional shape `[sts.sh] no EKS control member in this shape — dp-admin trust carries no EKS-side identity; ...`), then `[sts.sh] IAM role <dp-admin-role> exists; converging trust + policy` or the create-role JSON, then per data plane `[sts.sh] <c>: access entry <dp-admin-arn> -> group <control-group>` (or `<c>: access entry for <arn> exists`) and `[sts.sh] <c>: control RBAC (<control-group>) applied`
Success: Step 12 reads the dp-admin trust and `etcd-dataplane-admin` policy live == rendered, and Step 14 reads every plane's access entry and control RBAC — a freshly created IAM role is not immediately visible to EKS access-entry validation, so the verb retries `InvalidParameterException` with a growing sleep, and IAM's "Invalid principal in policy" for a just-created mgmt role is retried too
On failure: stop — report the plane and the printed EKS/IAM error; a `member-operator control RBAC missing` FAIL is Step 3's failure
Idempotent: yes (converge + `put-role-policy`; an existing entry is skipped; kubectl apply converges)

### Step 8: grant the mgmt role sts:AssumeRole on the dp-admin role
Command:
    scripts/aws/sts.sh mgmt-policy
Expect: `[sts.sh] mgmt: <fleet>-mgmt-control-operator may now assume <dp-admin-arn>` (on a mgmt-optional shape `[sts.sh] no EKS control member in this shape — no mgmt assume policy to attach; ...`)
Success: Step 11 reads the mgmt role carrying BOTH its inline policies — `nlb-lifecycle` from Step 6 and `sts-assume-role` from this step, each live == rendered; this policy does not touch the NLB one
On failure: stop — `[sts.sh] FAIL: no IAM role ... — run scripts/aws/lbc.sh mgmt-role first` means Step 6 did not converge
Idempotent: yes (`put-role-policy` replaces)

### Step 9: converge the plane LBC roles and install the Load Balancer Controller
Command:
    scripts/aws/lbc.sh up
Expect: helm's repo-add line, then per data plane `[lbc.sh] <c>: OIDC association + IRSA role <fleet>-<c>-lbc for system:serviceaccount:<lbc-namespace>:aws-load-balancer-controller`, eksctl's association output, the role converge/create output, the helm release output (EKS Auto Mode already runs a deployment of the same name in kube-system; the install ADOPTS it) and `[lbc.sh] <c>: AWS Load Balancer Controller <chart-version> -> <lbc-namespace>`; a few minutes per plane (helm waits up to 5 minutes, and a zero-scale plane launches its first node for the LBC pods)
Success: Step 10 reads every plane's OIDC provider registered, Step 13 reads every plane role's trust and `targetgroup-membership` policy live == rendered, Step 14 reads every LBC deployment ready and Step 15 reads every release's values
On failure: retry once (helm upgrade --install and the role converge are re-runnable; a first node that launches slowly can outlast helm's 5-minute wait), then stop — report the plane and the helm error
Idempotent: yes (converge + `put-role-policy`; helm upgrade --install converges)

### Step 10: read back the OIDC providers
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    for c in "${AWS_CLUSTERS[@]}"; do
      issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      echo "$c: $(aws iam get-open-id-connect-provider --open-id-connect-provider-arn "arn:aws:iam::$account:oidc-provider/${issuer#https://}" \
        --query 'ClientIDList' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>&1)"
    done
Expect: one `<c>: sts.amazonaws.com` line per member
Success: every member's IAM OIDC provider is registered with the `sts.amazonaws.com` audience — the IRSA trust documents pin these provider ARNs; a `NoSuchEntity` line names a cluster whose association did not happen
On failure: retry once — re-run the verb that associates it (Step 6 or 7 for the control member, Step 9 for a data plane; eksctl's association is idempotent), then this step; then stop
Idempotent: yes (read-only)

### Step 11: validate the mgmt documents (analyzer + live == rendered)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) - the control identity is the external control cluster's (mco-rosa-identity); step skipped"
    else
      account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
      issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      key="${issuer#https://}"
      sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
      role="$FLEET-$c-control-operator"
      trust="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator.trust.json.tpl \
        "OIDC_PROVIDER_ARN=arn:aws:iam::$account:oidc-provider/$key" "OIDC_ISSUER=$key" "CONTROL_SERVICE_ACCOUNT_SUBJECT=$sub")"
      nlb="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator-nlb.policy.json.tpl \
        "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$account" "RESOURCE_PREFIX=$FLEET" "NLB_NAME=$FLEET-vip")"
      assume="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator-assume-dataplane.policy.json.tpl \
        "DATAPLANE_ADMIN_ROLE_ARN=arn:aws:iam::$account:role/$DP_ADMIN_ROLE")"
      for spec in "trust RESOURCE_POLICY" "nlb-lifecycle IDENTITY_POLICY" "sts-assume-role IDENTITY_POLICY"; do
        label="${spec%% *}"; ptype="${spec#* }"
        rtype=""; [ "$ptype" = RESOURCE_POLICY ] && rtype=AWS::IAM::AssumeRolePolicyDocument
        case "$label" in
          trust) doc="$trust" ;;
          nlb-lifecycle) doc="$nlb" ;;
          sts-assume-role) doc="$assume" ;;
        esac
        found="$(aws accessanalyzer validate-policy --policy-document "$doc" --policy-type "$ptype" \
          ${rtype:+--validate-policy-resource-type "$rtype"} \
          --query 'findings' --output json --profile "$AWS_PROFILE" --region "$AWS_REGION")"
        n="$(printf '%s' "$found" | jq '[.[]? | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")] | length')"
        if [ "$n" = 0 ]; then echo "ok analyzer $role $label"; else echo "ANALYZER-FINDINGS $role $label"; printf '%s' "$found" | jq -c '.[] | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")'; fi
      done
      live="$(aws iam get-role --role-name "$role" --query 'Role.AssumeRolePolicyDocument' --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$trust" | jq -S .)" ] \
        && echo "ok live==rendered $role trust" || echo "DRIFT $role trust"
      for spec in "nlb-lifecycle" "sts-assume-role"; do
        case "$spec" in
          nlb-lifecycle) rendered="$nlb" ;;
          sts-assume-role) rendered="$assume" ;;
        esac
        live="$(aws iam get-role-policy --role-name "$role" --policy-name "$spec" --query PolicyDocument --output json \
          --profile "$AWS_PROFILE" --region "$AWS_REGION")"
        [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$rendered" | jq -S .)" ] \
          && echo "ok live==rendered $role $spec" || echo "DRIFT $role $spec"
      done
    fi
Expect: three `ok analyzer` lines, then `ok live==rendered` lines for the trust and both inline policies (on a mgmt-optional shape the single skip line instead)
Success: no `ANALYZER-FINDINGS` and no `DRIFT` line — Access Analyzer returns zero ERROR/SECURITY_WARNING findings on every rendered mgmt document, and the live trust and both live inline policies equal the renders for THIS binding in canonical JSON
On failure: stop — a DRIFT line means the live role was changed outside the templates (or a policy is missing); report the role, the policy and the canonical diff
Idempotent: yes (read-only)

### Step 12: validate the dp-admin documents (analyzer + live == rendered)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
    role="$DP_ADMIN_ROLE"
    if [ -n "$c" ]; then
      issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      key="${issuer#https://}"
      trust="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/dataplane-admin.trust.json.tpl \
        "CONTROL_ROLE_ARN=arn:aws:iam::$account:role/$FLEET-$c-control-operator" \
        "OIDC_PROVIDER_ARN=arn:aws:iam::$account:oidc-provider/$key" "OIDC_ISSUER=$key" \
        "CONTROL_SERVICE_ACCOUNT_SUBJECT=$sub")"
    else
      trust="$(jq -n --arg acct "$account" '{Version: "2012-10-17", Statement: [{Sid: "PlaceholderUntilControlIdentity", Effect: "Allow", Principal: {AWS: ("arn:aws:iam::" + $acct + ":root")}, Action: "sts:AssumeRole"}]}')"
    fi
    arns="$(printf '%s\n' "${DATA_PLANES[@]}" | jq -R -s -r \
      --arg region "$AWS_REGION" --arg account "$account" --arg prefix "$FLEET" \
      'split("\n")[:-1]
       | map("arn:aws:eks:" + $region + ":" + $account + ":cluster/" + $prefix + "-" + .)
       | "[\n" + (map("        \"" + . + "\"") | join(",\n")) + "\n      ]"')"
    policy="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/dataplane-admin.policy.json.tpl \
      "DATAPLANE_CLUSTER_ARNS=$arns")"
    for spec in "trust RESOURCE_POLICY" "policy IDENTITY_POLICY"; do
      kind="${spec%% *}"; ptype="${spec#* }"
      rtype=""; [ "$ptype" = RESOURCE_POLICY ] && rtype=AWS::IAM::AssumeRolePolicyDocument
      case "$kind" in trust) doc="$trust" ;; policy) doc="$policy" ;; esac
      found="$(aws accessanalyzer validate-policy --policy-document "$doc" --policy-type "$ptype" \
        ${rtype:+--validate-policy-resource-type "$rtype"} \
        --query 'findings' --output json --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      n="$(printf '%s' "$found" | jq '[.[]? | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")] | length')"
      if [ "$n" = 0 ]; then echo "ok analyzer $role $kind"; else echo "ANALYZER-FINDINGS $role $kind"; printf '%s' "$found" | jq -c '.[] | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")'; fi
    done
    live="$(aws iam get-role --role-name "$role" --query 'Role.AssumeRolePolicyDocument' --output json \
      --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$trust" | jq -S .)" ] \
      && echo "ok live==rendered $role trust" || echo "DRIFT $role trust"
    live="$(aws iam get-role-policy --role-name "$role" --policy-name etcd-dataplane-admin --query PolicyDocument --output json \
      --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$policy" | jq -S .)" ] \
      && echo "ok live==rendered $role etcd-dataplane-admin" || echo "DRIFT $role etcd-dataplane-admin"
Expect: two `ok analyzer` lines and two `ok live==rendered` lines. On a mgmt-optional shape the expected trust is the marked placeholder `sts.sh up` writes; once `mco-rosa-identity` has appended the external control role (dropping the placeholder) the trust line reads `DRIFT` by design — re-run this step only before that layer, or compare against its own read-back
Success: no `ANALYZER-FINDINGS` and no `DRIFT` line
On failure: stop — as Step 11
Idempotent: yes (read-only)

### Step 13: validate the plane LBC documents (analyzer + live == rendered)
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    sub="system:serviceaccount:$LBC_NAMESPACE:aws-load-balancer-controller"
    for c in "${DATA_PLANES[@]}"; do
      issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      key="${issuer#https://}"
      role="$FLEET-$c-lbc"
      trust="$(scripts/aws/iam-render.sh aws/roles/plane-lbc.trust.json.tpl \
        "OIDC_PROVIDER_ARN=arn:aws:iam::$account:oidc-provider/$key" "OIDC_ISSUER=$key" \
        "LBC_SERVICE_ACCOUNT_SUBJECT=$sub")"
      policy="$(scripts/aws/iam-render.sh aws/roles/plane-lbc.policy.json.tpl \
        "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$account" "RESOURCE_PREFIX=$FLEET")"
      for spec in "trust RESOURCE_POLICY" "policy IDENTITY_POLICY"; do
        kind="${spec%% *}"; ptype="${spec#* }"
        rtype=""; [ "$ptype" = RESOURCE_POLICY ] && rtype=AWS::IAM::AssumeRolePolicyDocument
        case "$kind" in trust) doc="$trust" ;; policy) doc="$policy" ;; esac
        found="$(aws accessanalyzer validate-policy --policy-document "$doc" --policy-type "$ptype" \
          ${rtype:+--validate-policy-resource-type "$rtype"} \
          --query 'findings' --output json --profile "$AWS_PROFILE" --region "$AWS_REGION")"
        n="$(printf '%s' "$found" | jq '[.[]? | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")] | length')"
        if [ "$n" = 0 ]; then echo "ok analyzer $role $kind"; else echo "ANALYZER-FINDINGS $role $kind"; printf '%s' "$found" | jq -c '.[] | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")'; fi
      done
      live="$(aws iam get-role --role-name "$role" --query 'Role.AssumeRolePolicyDocument' --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$trust" | jq -S .)" ] \
        && echo "ok live==rendered $role trust" || echo "DRIFT $role trust"
      live="$(aws iam get-role-policy --role-name "$role" --policy-name targetgroup-membership --query PolicyDocument --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$policy" | jq -S .)" ] \
        && echo "ok live==rendered $role targetgroup-membership" || echo "DRIFT $role targetgroup-membership"
    done
Expect: per data plane, two `ok analyzer` and two `ok live==rendered` lines
Success: no `ANALYZER-FINDINGS` and no `DRIFT` line on any plane
On failure: stop — as Step 11
Idempotent: yes (read-only)

### Step 14: read back the Kubernetes side of the identity chain
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$DP_ADMIN_ROLE"
    for c in "${DATA_PLANES[@]}"; do
      echo "=== $c"
      aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --query '[accessEntry.type,accessEntry.username,accessEntry.kubernetesGroups]' --output text \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get clusterrole,clusterrolebinding \
        -o name | grep "etcd-multicluster-control" || echo "MISSING control RBAC on $c"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$LBC_NAMESPACE" \
        get deployment aws-load-balancer-controller \
        -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
    done
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -n "$c" ]; then
      echo "=== $c SA annotation"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-operator \
        get serviceaccount etcd-multicluster-operator-controller-manager \
        -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}{"\n"}'
    else
      echo "=== mgmt SA annotation: no EKS control member in the shape (the external control cluster's SA is mco-rosa-identity's)"
    fi
Expect: per data plane, an entry line `STANDARD  <control-group>  <control-group>`, two RBAC object names, and the LBC deployment's `ready/replicas`; then the control SA's role ARN (on a mgmt-optional shape: the no-EKS-control-member note line instead)
Success: every access entry is `STANDARD` with username and group `$CONTROL_K8S_GROUP`, both RBAC objects (`clusterrole/` and `clusterrolebinding/` `etcd-multicluster-control`) exist per plane with no `MISSING` line, every LBC deployment reports `ready == replicas` (at least `1/1`), and the control SA's annotation is `arn:aws:iam::<account>:role/$FLEET-<control-member>-control-operator`
On failure: stop — report the plane and which row is wrong
Idempotent: yes (read-only)

### Step 15: read back the plane LBC releases
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    for c in "${DATA_PLANES[@]}"; do
      echo "=== $c want: chart $LBC_CHART_VERSION, vpc $(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text), role arn:aws:iam::$account:role/$FLEET-$c-lbc"
      helm list --kubeconfig "$AWS_STATE_DIR/kubeconfig" --kube-context "$FLEET-$c" -n "$LBC_NAMESPACE" \
        --filter '^aws-load-balancer-controller$' -o json | jq -r '.[] | "release \(.name) \(.chart) \(.status)"'
      helm get values aws-load-balancer-controller --kubeconfig "$AWS_STATE_DIR/kubeconfig" --kube-context "$FLEET-$c" \
        -n "$LBC_NAMESPACE" -o json | jq -c '{clusterName, region, vpcId, roleArn: .serviceAccount.annotations["eks.amazonaws.com/role-arn"]}'
    done
Expect: per data plane an `=== <c> want: ...` line, one `release aws-load-balancer-controller aws-load-balancer-controller-<chart-version> deployed` line and one values line `{"clusterName":"<fleet>-<c>","region":"<region>","vpcId":"vpc-...","roleArn":"arn:aws:iam::<account>:role/<fleet>-<c>-lbc"}`
Success: every plane's release is `deployed` at chart `$LBC_CHART_VERSION` (the TargetGroupBindings need `multiClusterTargetGroup`), with `clusterName` `$FLEET-<c>`, `region` `$AWS_REGION`, `vpcId` the PLANE's own VPC from its `want` line (the chart's vpcId, not the NLB's), and the ServiceAccount annotated with the plane's LBC role ARN
On failure: stop — report the plane and the differing value
Idempotent: yes (read-only)

### Step 16 (OPTIONAL — run only when the operator names it): the harness-runner role
Command:
    if [ "${MCO_RUNNER:-0}" != 1 ]; then
      echo "runner role: not requested (MCO_RUNNER unset) — skipped; the final e2e chain (L4) creates it"
    else
      scripts/aws/sts.sh runner-up
    fi
Expect: either the single `not requested ... skipped` line, or the role converge/create output, per cluster `[sts.sh] <c>: runner access entry exists` or the create-access-entry output plus the associate-access-policy output, then `## runner: ~/.aws/config profile stanza ...`, a three-line `[profile <fleet>-harness-runner]` stanza and `[sts.sh] runner: <fleet>-harness-runner ready; add the stanza above to ~/.aws/config to use it`
Success: either the skipped line (the default build leaves the runner role alone — it exists so the final e2e chain can be proven to need nothing the fleet does not grant, and L4 creates it), or Step 17 reads the role, its policy and its per-cluster admin entries back — add the printed stanza to `~/.aws/config` before the chain; the per-cluster cluster-admin access entries are what let the runner authenticate at all (a kubeconfig minted under the build profile would silently stand in for it, #45 L4); the role is NOT part of this layer's verification
On failure: stop — report the render or IAM error
Idempotent: yes (converge + `put-role-policy`; existing entries are kept, the policy association is a put)

### Step 17 (OPTIONAL — with Step 16): read back the harness-runner role
Command:
    if [ "${MCO_RUNNER:-0}" != 1 ]; then
      echo "runner role: not requested (MCO_RUNNER unset) — skipped"
    else
      account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
      role="$FLEET-harness-runner"
      aws iam get-role-policy --role-name "$role" --policy-name harness-runner --query '[RoleName,PolicyName]' --output text \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
      for c in "${AWS_CLUSTERS[@]}"; do
        echo "$c: runner admin policy $(aws eks list-associated-access-policies --cluster-name "$FLEET-$c" --principal-arn "arn:aws:iam::$account:role/$role" \
          --query 'length(associatedAccessPolicies[?policyArn==`arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy`])' --output text \
          --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      done
    fi
Expect: either the skipped line, or `<fleet>-harness-runner  harness-runner` and one `<c>: runner admin policy 1` line per member
Success: either the skipped line, or the role carries its `harness-runner` inline policy and every fleet cluster maps it to exactly one `AmazonEKSClusterAdminPolicy` association
On failure: stop — report the missing row
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

These steps remove the identity layer. The OIDC providers are KEPT
when only the roles go (other IRSA roles may share them); they die
with the clusters in `mco-aws-teardown`'s park, which records their
exact ARNs first. Every verb below reports absences instead of failing,
and deletes an inline policy before its role (`delete-role` refuses
with a policy attached).

### Step 18: remove the access entries and the dp-admin role
Command:
    scripts/aws/sts.sh down
Expect: `[sts.sh] down: deleting access entries and the dp-admin role (render first to inspect)`, per data plane `[sts.sh] <c>: access entry removed` or `<c>: no access entry for <arn>`, then `[sts.sh] IAM role <dp-admin-role> removed` or `no IAM role <dp-admin-role>`, then `[sts.sh] mgmt sts-assume-role policy left in place (...)` (on a mgmt-optional shape the no-EKS-control-member note)
Success: Step 22 reads no dp-admin access entry on any plane and no `$DP_ADMIN_ROLE` role — the mgmt role's `sts-assume-role` policy stays until Step 20
On failure: stop
Idempotent: yes (absences are reported, not failed)

### Step 19: remove the plane LBCs and their roles
Command:
    scripts/aws/lbc.sh down
Expect: per data plane helm's uninstall output or `[lbc.sh] <c>: no aws-load-balancer-controller release in <lbc-namespace>`, `[lbc.sh] <c>: no IAM role <role>` when the role is already gone, and `[lbc.sh] <c>: LBC removed (OIDC provider kept — other IRSA roles may share it)`
Success: Step 22 reads no LBC release and no `$FLEET-<c>-lbc` role on any plane; the providers stay
On failure: stop
Idempotent: yes (absences are reported)

### Step 20: remove the mgmt control-operator role (both policies)
Command:
    scripts/aws/lbc.sh mgmt-role-down
Expect: `[lbc.sh] mgmt: no <policy> policy on <role>` for an inline policy already gone, then `[lbc.sh] IAM role <fleet>-mgmt-control-operator removed (with nlb-lifecycle and sts-assume-role)` or `[lbc.sh] no IAM role <role>` (always the latter on a mgmt-optional shape)
Success: Step 22 reads no control-operator role — the role and BOTH its inline policies are gone; the ServiceAccount annotation it wore dies with the mgmt cluster
On failure: stop
Idempotent: yes (absences are reported)

### Step 21: remove the harness-runner role (if it was created)
Command:
    scripts/aws/sts.sh runner-down
Expect: the per-cluster access-entry deletions (silent when absent), then `[sts.sh] IAM role <fleet>-harness-runner removed` or `[sts.sh] no IAM role <fleet>-harness-runner`
Success: Step 22 reads no runner role and no runner access entry on any cluster (an entry pointing at a deleted role is residue); the profile stanza in `~/.aws/config` is the operator's own to remove
On failure: stop
Idempotent: yes (absence is reported)

### Step 22: read back the removed identities
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    roles=("$DP_ADMIN_ROLE" "$FLEET-${c:-mgmt}-control-operator" "$FLEET-harness-runner")
    for p in "${DATA_PLANES[@]}"; do
      roles+=("$FLEET-$p-lbc")
      aws eks describe-access-entry --cluster-name "$FLEET-$p" --principal-arn "arn:aws:iam::$account:role/$DP_ADMIN_ROLE" \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1 \
        && echo "$p: dp-admin access entry PRESENT" || echo "$p: dp-admin access entry absent"
      helm status aws-load-balancer-controller --kubeconfig "$AWS_STATE_DIR/kubeconfig" --kube-context "$FLEET-$p" \
        -n "$LBC_NAMESPACE" >/dev/null 2>&1 \
        && echo "$p: LBC release PRESENT" || echo "$p: LBC release absent"
    done
    for p in "${AWS_CLUSTERS[@]}"; do
      aws eks describe-access-entry --cluster-name "$FLEET-$p" --principal-arn "arn:aws:iam::$account:role/$FLEET-harness-runner" \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1 \
        && echo "$p: runner access entry PRESENT" || echo "$p: runner access entry absent"
    done
    for r in "${roles[@]}"; do
      aws iam get-role --role-name "$r" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1 \
        && echo "role $r PRESENT" || echo "role $r absent"
    done
Expect: per data plane `dp-admin access entry absent` and `LBC release absent`, per member `runner access entry absent`, and one `role <name> absent` line per identity role
Success: no `PRESENT` line — every access entry, release and role this layer created is gone; the OIDC providers are intentionally kept
On failure: stop — report every `PRESENT` line; re-running the matching teardown step is safe (each verb reports absences)
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last build step (every
EKS-control-identity row below is a mgmt-optional skip line instead
when the shape has no EKS control member — the external control
cluster's identity is `mco-rosa-identity`'s, and the dp-admin trust it
appends to is this layer's Step 7 output):

- Step 10: every cluster's IAM OIDC provider is registered
  (audience `sts.amazonaws.com`).
- Step 11: the mgmt control-operator role exists, its trust and both
  inline policies equal the templates rendered for this binding, and
  Access Analyzer reports zero ERROR/SECURITY_WARNING findings.
- Step 12: same for the dp-admin role (trust + etcd-dataplane-admin).
- Step 13: same for every plane's LBC role (trust +
  targetgroup-membership).
- Step 14: every data plane has the STANDARD access entry mapping
  `$DP_ADMIN_ROLE` to username/group `$CONTROL_K8S_GROUP`, the
  control ClusterRole and group binding, and a ready
  `aws-load-balancer-controller` deployment; the mgmt control SA
  carries the mgmt role's ARN annotation.
- Step 15: every plane's LBC release is deployed at
  `$LBC_CHART_VERSION` with its own cluster name, region, VPC and role.
- The member operator and member pods hold ZERO IAM: this layer
  created no role, no annotation and no access entry naming them —
  the access entry's principal is the control-side dp-admin role.
  The live proof (no IRSA annotation on the member operator's SA, no
  IRSA credentials in any member pod) is `mco-verify-fleet` group 4c,
  which runs once the operators are deployed.

`scripts/aws/sts.sh status` and `scripts/aws/lbc.sh status` must agree
with every row above.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet;
  the templates are versioned artifacts with their own coverage
  tests in the submodules).
- **harness-shape defect** — a render that fails (a placeholder
  outside the closed set), a template the submodule checkouts do not
  carry (Step 3), or a live document that drifted from the rendered
  template (Steps 11–13 DRIFT). Stop; report the role and document.
- **flake** — IAM eventual consistency on a freshly created role
  (the verbs retry it: `sts.sh` the access-entry create, both verbs the
  "Invalid principal in policy" trust write), EKS/IAM throttling, a
  first LBC node outlasting helm's wait. Re-run the step once, then
  stop.
- **environment blip** — expired credentials (each verb starts with
  `AWS identity:` or fails `no valid AWS credentials`), a missing
  `helm`/`eksctl` binary, contexts timing out (Step 2: every context
  at once is the endpoint allowlist).

## Blast radius

- Creates: the IAM roles `$FLEET-mgmt-control-operator`,
  `$DP_ADMIN_ROLE` and `$FLEET-<c>-lbc` (tagged `fleet=$FLEET`) with
  exactly the inline policies named above, the OIDC provider
  associations (eksctl, idempotent), one access entry per data plane,
  the control ClusterRole/binding per plane (from the member-operator
  submodule), the mgmt control namespace/SA and its annotation, and the
  per-plane LBC helm releases. Optionally (Step 16, operator request)
  the `$FLEET-harness-runner` role and its cluster-admin access entry
  on every fleet cluster. On a mgmt-optional shape the
  `$FLEET-mgmt-control-operator` role and the mgmt SA are NOT created
  (their verbs skip) and `$DP_ADMIN_ROLE` is created with the marked
  placeholder trust instead of the EKS pin.
- Never touches: any IAM role, OIDC provider or access entry not
  named for `$FLEET` (the account holds ~50 OIDC providers belonging
  to other people — providers are never pattern-deleted and are kept
  even by this layer's teardown), the account's Auto Mode roles, and
  anything on the member side beyond applying the member-operator
  repo's own RBAC files.
- Teardown (Steps 18–22) runs only in teardown mode.

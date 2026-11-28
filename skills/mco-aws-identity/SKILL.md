---
name: mco-aws-identity
description: "Wire the fleet's AWS identities: the control operator's mgmt IRSA role (OIDC-pinned trust, NLB-lifecycle policy — when the shape has an EKS control member), the fleet dp-admin role it assumes, one EKS access entry per data plane from the member-operator template mapping it to the control group, the control ClusterRole/binding per plane, the per-plane LBC IRSA roles and helm installs — every document rendered by scripts/aws/iam-render.sh, shown before applying, and validated by Access Analyzer. A mgmt-optional shape skips the EKS control-identity steps (the external control cluster's identity is mco-rosa-identity's) and renders the dp-admin trust with a MARKED PLACEHOLDER statement (account-root principal, Sid PlaceholderUntilControlIdentity) for that layer to replace on append — IAM rejects an empty Statement list (MalformedPolicyDocument, found live #9) and EKS access entries cannot reference a not-yet-existing role. CI equivalent: scripts/aws/sts.sh + scripts/aws/lbc.sh."
---

# Fleet AWS identities (IRSA, dp-admin, access entries, plane LBCs)

Builds the identity chain the operators run on. The control operator's
mgmt IRSA role (`$FLEET-mgmt-control-operator`, trust pinned to the
mgmt cluster's OIDC provider and the operator's ServiceAccount
subject) carries two inline policies: `nlb-lifecycle` (the fleet's
NLB pool lifecycle — register/deregister deliberately absent) and
`sts-assume-role` (assume the fleet's data-plane administration
role). That role (`$DP_ADMIN_ROLE`, one for the whole fleet) trusts
exactly the control operator, and its policy grants only
`eks:DescribeCluster` on the fleet's clusters plus
`ec2:DescribeSubnets`. Each data plane admits it through an EKS
access entry (STANDARD, username and group `$CONTROL_K8S_GROUP`,
rendered from the member-operator's `access-entry.json.tpl`) mapped
to the member-operator repo's control ClusterRole. Each data plane
also runs an AWS Load Balancer Controller under its own IRSA role
(`$FLEET-<c>-lbc`, target-group membership only), installed by helm.

**MgMt-optional shape (D2a, ADR-0047):** when `AWS_CLUSTERS` carries
no member outside `DATA_PLANES`, the fleet has no EKS control member
and the control identity lives on the EXTERNAL control cluster (the
mixed shape's ROSA control cluster — web-identity trust on its OIDC
provider, `mco-rosa-identity`'s scope). The EKS-side control steps
(5, 6, 10, 13 and Step 16's mgmt row) then print their skip line and
do nothing; Step 7 still creates the dp-admin role — the external
control operator assumes it through the planes' access entries — but
renders its trust with the MARKED PLACEHOLDER (Sid PlaceholderUntilControlIdentity, account-root principal — IAM rejects an empty Statement list), which mco-rosa-identity DROPS on append,
which the OpenShift layer's iam.sh appends the control role to. The
per-plane steps (access entries, control RBAC, LBC roles and installs)
are identical in both shapes.

Every IAM document is a versioned template rendered by
`scripts/aws/iam-render.sh` — the ONE rendering path; nothing inlines
policy JSON. Each step renders its documents, SHOWS them, then
applies; Access Analyzer must return zero ERROR/SECURITY_WARNING
findings on every rendered document, and the live documents must
equal the renders. The member operator and member pods get ZERO IAM
from this layer: no role, no annotation, no access entry names them.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `DP_ADMIN_ROLE`, `CONTROL_K8S_GROUP`, `LBC_CHART_VERSION`,
  `LBC_NAMESPACE`, `ECR_PREFIX`.
- Repository artifacts it renders (by path, read-only until applied):
  `control-operator/config/aws/iam/*.json.tpl`,
  `aws/roles/plane-lbc.*.json.tpl`,
  `aws/roles/harness-runner.*.json.tpl`,
  `member-operator/config/aws/access-entry.json.tpl`,
  `member-operator/config/rbac/control_role{,_binding}.yaml`.
- State: reads `$AWS_STATE_DIR/kubeconfig` (written by
  `mco-aws-eks-cluster`). Writes no state files — every document is
  rendered in-step and passed to the AWS CLI as a string.

## Preconditions

The cluster layer (`mco-aws-eks-cluster`) must be complete: every
member `ACTIVE`, every context answering, and the submodule
checkouts carrying the IAM/RBAC artifacts this skill renders. Steps
1–3 are those checks.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env) — `$DP_ADMIN_ROLE` and the role names below derive from `$FLEET`
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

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
CI equivalent: `scripts/aws/clusters.sh status`

### Step 2: prove every context answers
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      echo "=== $c"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodes --no-headers 2>&1 | head -3
    done
Expect: per member an `===` header, then node lines or `No resources found` (a data plane at zero nodes is the intended shape)
Success: every context answers without a timeout or authentication error — the kubectl-side steps below (RBAC, SA, helm) need it, and a mass timeout means the workstation egress fell off the endpoint allowlist
On failure: stop — report which contexts fail; if all of them do, it is the allowlist (see `mco-aws-eks-cluster`'s failure taxonomy)
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/clusters.sh status`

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
CI equivalent: none (the harness assumes an initialized checkout)

### Step 4: associate the IAM OIDC providers
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      eksctl utils associate-iam-oidc-provider --cluster "$FLEET-$c" \
        --region "$AWS_REGION" --profile "$AWS_PROFILE" --approve
    done
Expect: per member, either a line stating the provider already exists or that it was created
Success: every member's OIDC provider is associated — the IRSA trust documents below pin these provider ARNs; eksctl's associate verb is idempotent, and either this step or any later one may run first on a given cluster
On failure: stop — report the cluster and the eksctl error
Idempotent: yes
CI equivalent: `scripts/aws/sts.sh` / `scripts/aws/lbc.sh` `ensure_oidc`

### Step 5: render and converge the mgmt control-operator role
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) - the control identity is the external control cluster's (mco-rosa-identity); step skipped"
      exit 0
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-mgmt" \
      --query 'cluster.identity.oidc.issuer' --output text)"
    key="${issuer#https://}"
    provider="arn:aws:iam::$account:oidc-provider/$key"
    sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
    role="$FLEET-mgmt-control-operator"
    trust="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator.trust.json.tpl \
      "OIDC_PROVIDER_ARN=$provider" "OIDC_ISSUER=$key" "CONTROL_SERVICE_ACCOUNT_SUBJECT=$sub")"
    policy="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator-nlb.policy.json.tpl \
      "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$account" "RESOURCE_PREFIX=$FLEET" "NLB_NAME=$FLEET-vip")"
    echo "=== $role trust (control-operator.trust)"
    printf '%s\n' "$trust"
    echo "=== $role nlb-lifecycle policy (control-operator-nlb.policy)"
    printf '%s\n' "$policy"
    if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
      echo "IAM role $role exists; converging trust + policy"
      aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust" \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
    else
      aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" \
        --tags Key=fleet,Value="$FLEET" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    fi
    aws iam put-role-policy --role-name "$role" --policy-name nlb-lifecycle \
      --policy-document "$policy" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    echo "=== $role converged (trust + nlb-lifecycle)"
Expect: the two rendered JSON documents (shown before anything is applied), then either the converge or create output, then the converged line On a mgmt-optional shape the step prints its single skip line instead.
Success: the printed trust pins the mgmt OIDC provider to the operator's ServiceAccount subject, the printed policy scopes the NLB lifecycle to `$FLEET-vip-*` with NO RegisterTargets/DeregisterTargets (target membership belongs to the plane LBC roles), and the role exists with that trust and that inline policy — `iam-render.sh` is the one rendering path, and it validates the document as JSON before printing
On failure: stop — a render error names the placeholder that is wrong; a create error is reported with the role name
Idempotent: yes (an existing role's trust is updated and `put-role-policy` replaces the inline policy)
CI equivalent: `scripts/aws/lbc.sh mgmt-role`

### Step 6: create and annotate the control operator's ServiceAccount
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) - the control identity is the external control cluster's (mco-rosa-identity); step skipped"
      exit 0
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$FLEET-mgmt-control-operator"
    ns="etcd-multicluster-operator"
    sa="etcd-multicluster-operator-controller-manager"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get namespace "$ns" >/dev/null 2>&1 \
      || kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" create namespace "$ns"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1 \
      || kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$ns" create serviceaccount "$sa"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$ns" annotate serviceaccount "$sa" \
      "eks.amazonaws.com/role-arn=$arn" --overwrite
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$ns" get serviceaccount "$sa" \
      -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}{"\n"}'
Expect: the annotation command's output, then one line: the role ARN just annotated On a mgmt-optional shape the step prints its single skip line instead.
Success: the printed ARN is `arn:aws:iam::<account>:role/$FLEET-mgmt-control-operator` — the ServiceAccount is created here when absent so the kustomize apply in `mco-launch-eks` adopts it with the annotation in place; the operator must be (re)started after a first-time annotation so IRSA is injected
On failure: stop
Idempotent: yes (`--overwrite` on the annotation; get-or-create on the objects)
CI equivalent: `scripts/aws/lbc.sh mgmt-role` (its ServiceAccount half)

### Step 7: render and converge the dp-admin role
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
      provider="arn:aws:iam::$account:oidc-provider/$key"
      trust="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/dataplane-admin.trust.json.tpl \
        "CONTROL_ROLE_ARN=arn:aws:iam::$account:role/$FLEET-$c-control-operator" \
        "OIDC_PROVIDER_ARN=$provider" "OIDC_ISSUER=$key" "CONTROL_SERVICE_ACCOUNT_SUBJECT=$sub")"
    else
      trust="$(jq -n '{Version: "2012-10-17", Statement: []}')"
      echo "no EKS control member in the shape - dp-admin trust carries the marked placeholder (Sid PlaceholderUntilControlIdentity); the external control cluster's role replaces it in mco-rosa-identity"
    fi
    arns="$(printf '%s\n' "${DATA_PLANES[@]}" | jq -R -s -r \
      --arg region "$AWS_REGION" --arg account "$account" --arg prefix "$FLEET" \
      'split("\n")[:-1]
       | map("arn:aws:eks:" + $region + ":" + $account + ":cluster/" + $prefix + "-" + .)
       | "[\n" + (map("        \"" + . + "\"") | join(",\n")) + "\n      ]"')"
    policy="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/dataplane-admin.policy.json.tpl \
      "DATAPLANE_CLUSTER_ARNS=$arns")"
    echo "=== $role trust (dataplane-admin.trust)"
    printf '%s\n' "$trust"
    echo "=== $role etcd-dataplane-admin policy (dataplane-admin.policy)"
    printf '%s\n' "$policy"
    if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
      echo "IAM role $role exists; converging trust + policy"
      aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust" \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
    else
      aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" \
        --tags Key=fleet,Value="$FLEET" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    fi
    aws iam put-role-policy --role-name "$role" --policy-name etcd-dataplane-admin \
      --policy-document "$policy" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    echo "=== $role converged (trust + etcd-dataplane-admin)"
Expect: the two rendered JSON documents (shown first), then the converge/create output and the converged line
Success: the printed trust names exactly two identities — the control operator's IRSA role and, as the stated pin behind it, the mgmt OIDC provider with the same ServiceAccount subject; on a mgmt-optional shape instead: the single placeholder note line, and the printed trust is the single marked placeholder statement (Sid PlaceholderUntilControlIdentity, account-root principal — dropped by mco-rosa-identity's append) the printed policy grants `eks:DescribeCluster` on every data-plane cluster ARN of `$FLEET-<dp>` plus `ec2:DescribeSubnets`, and nothing else — Kubernetes permission comes exclusively from the access entry → group → ClusterRole chain, never from this role
On failure: stop
Idempotent: yes (converge + `put-role-policy`)
CI equivalent: `scripts/aws/sts.sh up` (its role half)

### Step 8: create the data-plane access entries (from the member-operator template)
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$DP_ADMIN_ROLE"
    for c in "${DATA_PLANES[@]}"; do
      if aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
           --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        echo "$c: access entry for $arn exists"
        continue
      fi
      doc="$(scripts/aws/iam-render.sh member-operator/config/aws/access-entry.json.tpl \
        "CLUSTER_NAME=$FLEET-$c" "DATAPLANE_ADMIN_ROLE_ARN=$arn")"
      echo "=== $c access entry (member-operator access-entry.json.tpl)"
      printf '%s\n' "$doc"
      out=""
      for attempt in 1 2 3 4 5; do
        if out="$(aws eks create-access-entry --cli-input-json "$doc" \
                     --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>&1)"; then
          echo "$c: access entry created ($DP_ADMIN_ROLE -> $CONTROL_K8S_GROUP)"
          break
        fi
        case "$out" in
          *InvalidParameterException*) sleep $((attempt * 5)) ;;
          *) printf '%s\n' "$out"; break ;;
        esac
      done
    done
Expect: per data plane, either `access entry ... exists` or the rendered JSON document followed by `access entry created ...`
Success: every data plane has the entry: principal `arn:aws:iam::<account>:role/$DP_ADMIN_ROLE`, type `STANDARD`, username and kubernetesGroups `[$CONTROL_K8S_GROUP]` — a freshly created IAM role is not immediately visible to EKS access-entry validation (IAM eventual consistency), which is why the create retries `InvalidParameterException` with a growing sleep; any other error is printed and stops the step's loop
On failure: stop — report the plane and the printed EKS error
Idempotent: yes (an existing entry is skipped)
CI equivalent: `scripts/aws/sts.sh up` (its `ensure_access_entry`; the template is the member-operator repo's `--cli-input-json` document)

### Step 9: apply the control ClusterRole and group binding per plane
Command:
    for c in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" \
        apply -f member-operator/config/rbac/control_role.yaml \
              -f member-operator/config/rbac/control_role_binding.yaml
      echo "$c: control RBAC applied ($CONTROL_K8S_GROUP)"
    done
Expect: per data plane, kubectl's `clusterrole.rbac.authorization.k8s.io/etcd-multicluster-control unchanged|configured` (and the binding), then the applied line
Success: every plane holds the member-operator repo's ClusterRole `etcd-multicluster-control` and the group binding — this is the ENTIRE in-cluster surface the dp-admin role gets on a plane, and it is owned by the member-operator submodule (a missing file is Step 3's failure, not this one's)
On failure: stop — report the plane and the kubectl error
Idempotent: yes (kubectl apply converges)
CI equivalent: `scripts/aws/sts.sh up` (its `apply_control_rbac`)

### Step 10: grant the mgmt role sts:AssumeRole on the dp-admin role
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) - the control identity is the external control cluster's (mco-rosa-identity); step skipped"
      exit 0
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$DP_ADMIN_ROLE"
    policy="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator-assume-dataplane.policy.json.tpl \
      "DATAPLANE_ADMIN_ROLE_ARN=$arn")"
    echo "=== sts-assume-role policy for $FLEET-mgmt-control-operator"
    printf '%s\n' "$policy"
    aws iam put-role-policy --role-name "$FLEET-mgmt-control-operator" --policy-name sts-assume-role \
      --policy-document "$policy" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    echo "=== $FLEET-mgmt-control-operator may now assume $arn"
Expect: the rendered policy document (one statement: `sts:AssumeRole` on the dp-admin role ARN), then the grant line On a mgmt-optional shape the step prints its single skip line instead.
Success: the mgmt IRSA role now carries BOTH its inline policies — `nlb-lifecycle` from Step 5 and `sts-assume-role` from this step; this policy does not touch the NLB one
On failure: stop — the mgmt role must exist (Step 5) before this grant
Idempotent: yes (`put-role-policy` replaces)
CI equivalent: `scripts/aws/sts.sh mgmt-policy`

### Step 11: render and converge the plane LBC roles
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    sub="system:serviceaccount:$LBC_NAMESPACE:aws-load-balancer-controller"
    for c in "${DATA_PLANES[@]}"; do
      issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      key="${issuer#https://}"
      provider="arn:aws:iam::$account:oidc-provider/$key"
      role="$FLEET-$c-lbc"
      trust="$(scripts/aws/iam-render.sh aws/roles/plane-lbc.trust.json.tpl \
        "OIDC_PROVIDER_ARN=$provider" "OIDC_ISSUER=$key" "LBC_SERVICE_ACCOUNT_SUBJECT=$sub")"
      policy="$(scripts/aws/iam-render.sh aws/roles/plane-lbc.policy.json.tpl \
        "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$account" "RESOURCE_PREFIX=$FLEET")"
      echo "=== $role trust (plane-lbc.trust)"
      printf '%s\n' "$trust"
      echo "=== $role targetgroup-membership policy (plane-lbc.policy)"
      printf '%s\n' "$policy"
      if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        echo "IAM role $role exists; converging trust + policy"
        aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
      else
        aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" \
          --tags Key=fleet,Value="$FLEET" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      fi
      aws iam put-role-policy --role-name "$role" --policy-name targetgroup-membership \
        --policy-document "$policy" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "=== $role converged (trust + targetgroup-membership)"
    done
Expect: per data plane, the two rendered JSON documents, then the converge/create output and the converged line
Success: every plane's LBC role trusts only that plane's OIDC provider with the LBC ServiceAccount subject, and its policy is target-group membership only — Register/Deregister on the fleet's target-group names, the wildcarded read-only describes in their own statement (the LBC's admission webhook calls `DescribeTargetGroups`, which does not evaluate against target-group ARN resources), and the cross-VPC lookups; no load-balancer lifecycle actions
On failure: stop — report the plane
Idempotent: yes (converge + `put-role-policy`)
CI equivalent: `scripts/aws/lbc.sh up` (its role half)

### Step 12: install the AWS Load Balancer Controller per plane
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    helm repo add eks https://aws.github.io/eks-charts --force-update \
      --kubeconfig "$AWS_STATE_DIR/kubeconfig" --kube-context "$FLEET-mgmt"
    for c in "${DATA_PLANES[@]}"; do
      vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
      role_arn="arn:aws:iam::$account:role/$FLEET-$c-lbc"
      helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
        --version "$LBC_CHART_VERSION" \
        --namespace "$LBC_NAMESPACE" --create-namespace \
        --kubeconfig "$AWS_STATE_DIR/kubeconfig" --kube-context "$FLEET-$c" \
        --set "clusterName=$FLEET-$c" \
        --set "region=$AWS_REGION" \
        --set "vpcId=$vpc" \
        --set "serviceAccount.create=true" \
        --set "serviceAccount.name=aws-load-balancer-controller" \
        --set "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=$role_arn" \
        --wait --timeout 5m
      echo "$c: AWS Load Balancer Controller $LBC_CHART_VERSION -> $LBC_NAMESPACE"
    done
Expect: per data plane the helm release output (EKS Auto Mode already runs a deployment of the same name in kube-system; the helm install ADOPTS it) and the installed line — the repo add itself is silent on success
Success: every plane's LBC release is deployed with `clusterName` `$FLEET-<c>`, `vpcId` the PLANE's own VPC (the chart's vpcId, not the NLB's), the region, and the ServiceAccount annotated with the plane's LBC role ARN — the chart version is `$LBC_CHART_VERSION` because the TargetGroupBindings need `multiClusterTargetGroup`; the `--kubeconfig`/`--kube-context` on `helm repo add` carry no cluster meaning, they only keep every cluster-CLI invocation explicit
On failure: stop — report the plane and the helm error
Idempotent: yes (helm upgrade --install converges)
CI equivalent: `scripts/aws/lbc.sh up` (its `install_lbc`; optional `LBC_TGB_CONCURRENCY` is a perf-run knob the CI verb passes)

### Step 13: validate the mgmt documents (analyzer + live == rendered)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) - the control identity is the external control cluster's (mco-rosa-identity); step skipped"
      exit 0
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-mgmt" \
      --query 'cluster.identity.oidc.issuer' --output text)"
    key="${issuer#https://}"
    sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
    role="$FLEET-mgmt-control-operator"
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
Expect: three `ok analyzer` lines, then `ok live==rendered` lines for the trust and both inline policies On a mgmt-optional shape the step prints its single skip line instead.
Success: no `ANALYZER-FINDINGS` and no `DRIFT` line — Access Analyzer returns zero ERROR/SECURITY_WARNING findings on every rendered mgmt document, and the live trust and both live inline policies equal the renders for THIS binding in canonical JSON
On failure: stop — a DRIFT line means the live role was changed outside the templates; report the role, the policy and the canonical diff
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` check group 4b (its mgmt rows)

### Step 14: validate the dp-admin documents (analyzer + live == rendered)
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
      trust="$(jq -n '{Version: "2012-10-17", Statement: []}')"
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
Expect: two `ok analyzer` lines and two `ok live==rendered` lines On a mgmt-optional shape the trust is the empty statement list and still matches the live role (the OpenShift layer's appended statement makes them differ only after that layer runs).
Success: no `ANALYZER-FINDINGS` and no `DRIFT` line
On failure: stop — as Step 13
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` check group 4b (its dp-admin rows)

### Step 15: validate the plane LBC documents (analyzer + live == rendered)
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
On failure: stop — as Step 13
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` check group 4b (its per-plane rows)

### Step 16: read back the Kubernetes side of the identity chain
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
      echo "=== mgmt SA annotation"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n etcd-multicluster-operator \
        get serviceaccount etcd-multicluster-operator-controller-manager \
        -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}{"\n"}'
    else
      echo "=== mgmt SA annotation: no EKS control member in the shape (the external control cluster's SA is mco-rosa-identity's)"
    fi
Expect: per data plane, an entry line `STANDARD  <control-group>  <control-group>`, two RBAC object names, and the LBC deployment's `ready/replicas`; then the mgmt SA's role ARNthen the mgmt SA's role ARN (on a mgmt-optional shape: the no-EKS-control-member note line instead)
Success: every access entry is `STANDARD` with username and group `$CONTROL_K8S_GROUP`, both RBAC objects exist per plane, every LBC deployment reports `ready == replicas` (at least `1/1`), and the control SA's annotation names the mgmt control-operator role
On failure: stop — report the plane and which row is wrong
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/sts.sh status` + `scripts/aws/lbc.sh status`

### Step 17 (OPTIONAL — run only when the operator names it): the harness-runner role
Command:
    if [ "${MCO_RUNNER:-0}" != 1 ]; then
      echo "runner role: not requested (MCO_RUNNER unset) — skipped; the final e2e chain (L4) creates it"
    else
      account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
      role="$FLEET-harness-runner"
      trust="$(scripts/aws/iam-render.sh aws/roles/harness-runner.trust.json.tpl "ACCOUNT_ID=$account")"
      policy="$(scripts/aws/iam-render.sh aws/roles/harness-runner.policy.json.tpl \
        "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$account" "RESOURCE_PREFIX=$FLEET" "ECR_REPOSITORY_PREFIX=$ECR_PREFIX")"
      echo "=== $role trust (harness-runner.trust)"
      printf '%s\n' "$trust"
      echo "=== $role harness-runner policy (harness-runner.policy)"
      printf '%s\n' "$policy"
      if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        echo "IAM role $role exists; converging trust + policy"
        aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
      else
        aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" \
          --tags Key=fleet,Value="$FLEET" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      fi
      aws iam put-role-policy --role-name "$role" --policy-name harness-runner \
        --policy-document "$policy" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "=== ~/.aws/config profile stanza (the final e2e chain runs under it)"
      printf '[profile %s]\nrole_arn = arn:aws:iam::%s:role/%s\nsource_profile = %s\n' \
        "$role" "$account" "$role" "$AWS_PROFILE"
    fi
Expect: either the single `not requested ... skipped` line, or the two rendered documents, the converge/create output, and a three-line profile stanza
Success: either the skipped line (the default build leaves the runner role alone — it exists so the final e2e chain can be proven to need nothing the fleet does not grant, and L4 creates it), or the role converged with its least-privilege policy and the stanza printed — add the stanza to `~/.aws/config`, then run the CI verb `scripts/aws/sts.sh runner-up` before the chain: it adds the per-cluster cluster-admin ACCESS ENTRIES this step does not (without them the runner cannot authenticate to any cluster, and a kubeconfig minted under the build profile would silently stand in for it, #45 L4); the role is NOT part of this layer's verification
On failure: stop — report the render or IAM error
Idempotent: yes (converge + `put-role-policy`)
CI equivalent: `scripts/aws/sts.sh runner-up`

### Teardown (run ONLY with --mode teardown)

These steps remove the identity layer. The OIDC providers are KEPT
when only the roles go (other IRSA roles may share them); they die
with the clusters in `mco-aws-teardown`'s park, which records their
exact ARNs first.

### Step 18: remove the access entries and the dp-admin role
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$DP_ADMIN_ROLE"
    for c in "${DATA_PLANES[@]}"; do
      if aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
           --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        aws eks delete-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
        echo "$c: access entry removed"
      else
        echo "$c: no access entry for $arn"
      fi
    done
    if aws iam get-role --role-name "$DP_ADMIN_ROLE" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
      aws iam delete-role-policy --role-name "$DP_ADMIN_ROLE" --policy-name etcd-dataplane-admin \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
      aws iam delete-role --role-name "$DP_ADMIN_ROLE" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "IAM role $DP_ADMIN_ROLE removed"
    else
      echo "no IAM role $DP_ADMIN_ROLE"
    fi
    echo "mgmt sts-assume-role policy left in place (it names $arn; the mgmt role's teardown removes it)"
Expect: per data plane one `access entry removed`/`no access entry` line, then the role-removal lines
Success: no access entry for the dp-admin principal remains on any plane and the role is gone — the inline policy is deleted BEFORE the role (`delete-role` refuses with a policy attached)
On failure: stop
Idempotent: yes (absences are reported, not failed)
CI equivalent: `scripts/aws/sts.sh down`

### Step 19: remove the plane LBCs and their roles
Command:
    for c in "${DATA_PLANES[@]}"; do
      role="$FLEET-$c-lbc"
      if helm status aws-load-balancer-controller -n "$LBC_NAMESPACE" \
           --kubeconfig "$AWS_STATE_DIR/kubeconfig" --kube-context "$FLEET-$c" >/dev/null 2>&1; then
        helm uninstall aws-load-balancer-controller -n "$LBC_NAMESPACE" \
          --kubeconfig "$AWS_STATE_DIR/kubeconfig" --kube-context "$FLEET-$c" --wait
        echo "$c: LBC uninstalled"
      else
        echo "$c: no aws-load-balancer-controller release in $LBC_NAMESPACE"
      fi
      if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        aws iam delete-role-policy --role-name "$role" --policy-name targetgroup-membership \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
        aws iam delete-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION"
        echo "$c: IAM role $role removed"
      else
        echo "$c: no IAM role $role"
      fi
      echo "$c: OIDC provider kept (other IRSA roles may share it)"
    done
Expect: per data plane, uninstall/absence lines, role-removal lines, and the OIDC-kept note
Success: no LBC release and no plane LBC role remains; the providers stay
On failure: stop
Idempotent: yes (absences are reported)
CI equivalent: `scripts/aws/lbc.sh down`

### Step 20: remove the mgmt control-operator role (both policies)
Command:
    role="$FLEET-mgmt-control-operator"
    if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
      for policy in nlb-lifecycle sts-assume-role; do
        if aws iam get-role-policy --role-name "$role" --policy-name "$policy" \
             --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
          aws iam delete-role-policy --role-name "$role" --policy-name "$policy" \
            --profile "$AWS_PROFILE" --region "$AWS_REGION"
        else
          echo "mgmt: no $policy policy on $role"
        fi
      done
      aws iam delete-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "IAM role $role removed (with nlb-lifecycle and sts-assume-role)"
    else
      echo "no IAM role $role"
    fi
Expect: per policy a delete or absence line, then the role-removal line
Success: the role and BOTH its inline policies are gone — the ServiceAccount annotation it wore dies with the mgmt cluster
On failure: stop
Idempotent: yes (absences are reported)
CI equivalent: `scripts/aws/lbc.sh mgmt-role-down`

### Step 21: remove the harness-runner role (if it was created)
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    role="$FLEET-harness-runner"
    arn="arn:aws:iam::$account:role/$role"
    for c in "${AWS_CLUSTERS[@]}"; do
      if aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
           --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        aws eks delete-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
        echo "$c: runner access entry removed"
      fi
    done
    if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
      aws iam delete-role-policy --role-name "$role" --policy-name harness-runner \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
      aws iam delete-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "IAM role $role removed"
    else
      echo "no IAM role $role"
    fi
Expect: per cluster an access-entry removal line (or silence when absent), then the removal lines or `no IAM role ...`
Success: the runner role, if it existed, is gone together with its per-cluster access entries (the CI verb removes them the same way — an entry pointing at a deleted role is residue); the profile stanza in `~/.aws/config` is the operator's own to remove
On failure: stop
Idempotent: yes (absence is reported)
CI equivalent: `scripts/aws/sts.sh runner-down`

## Verification

The converged end state, re-queried after the last step (build mode;
every EKS-control-identity row below is a mgmt-optional skip line
instead when the shape has no EKS control member — the external
control cluster's identity is `mco-rosa-identity`'s, and the dp-admin
trust it appends to is this layer's Step 7 output):

- Step 13: the mgmt control-operator role exists, its trust and both
  inline policies equal the templates rendered for this binding, and
  Access Analyzer reports zero ERROR/SECURITY_WARNING findings.
- Step 14: same for the dp-admin role (trust + etcd-dataplane-admin).
- Step 15: same for every plane's LBC role (trust +
  targetgroup-membership).
- Step 16: every data plane has the STANDARD access entry mapping
  `$DP_ADMIN_ROLE` to username/group `$CONTROL_K8S_GROUP`, the
  control ClusterRole and group binding, and a ready
  `aws-load-balancer-controller` deployment; the mgmt control SA
  carries the mgmt role's ARN annotation.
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
  template (Steps 13–15 DRIFT). Stop; report the role and document.
- **flake** — IAM eventual consistency on a freshly created role
  (Step 8 retries it), EKS/IAM throttling. Retry the step once, then
  stop.
- **environment blip** — expired credentials, contexts timing out
  (Step 2: every context at once is the endpoint allowlist).

## Blast radius

- Creates: the IAM roles `$FLEET-mgmt-control-operator`,
  `$DP_ADMIN_ROLE` and `$FLEET-<c>-lbc` (tagged `fleet=$FLEET`) with
  exactly the inline policies named above, the OIDC provider
  associations (eksctl, idempotent), one access entry per data plane,
  the control ClusterRole/binding per plane (from the member-operator
  submodule), the mgmt control SA and its annotation, and the
  per-plane LBC helm releases. Optionally (Step 17, operator
  request) the `$FLEET-harness-runner` role. On a mgmt-optional shape
  the `$FLEET-mgmt-control-operator` role and the mgmt SA are NOT
  created (their steps skip) and `$DP_ADMIN_ROLE` is created with the
  empty trust instead of the EKS pin.
- Never touches: any IAM role, OIDC provider or access entry not
  named for `$FLEET` (the account holds ~50 OIDC providers belonging
  to other people — providers are never pattern-deleted and are kept
  even by this layer's teardown), the account's Auto Mode roles, and
  anything on the member side beyond applying the member-operator
  repo's own RBAC files.
- Teardown (Steps 18–21) runs only in teardown mode.

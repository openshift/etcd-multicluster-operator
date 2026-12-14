---
name: mco-aws-teardown
description: "Park or tear down the fleet. Build mode is read-only: fleet.sh status, the keep-set enumeration (the shared account's foreign resources park/down must never touch) and a printed plan of exactly what park and down would delete. The Teardown section carries two paths: the scripts (fleet.sh park keeps VPC/TGW/bastions and deletes clusters/IAM/OIDC; fleet.sh down adds the network, ECR and roles, ending at status --expect-empty) and the raw ordered chain for when the scripts can't be used — quorums with the operators live, LBC/STS/IAM inline-policy-first, clusters, the RECORDED OIDC providers only (never a pattern delete), the TGW after its attachments drain, the stacks, ECR, the runner role. Plus the ECR-public note and the borrowed-VPC return. CI equivalent: scripts/aws/fleet.sh."
---

# Park or tear down the fleet

The fleet's end-of-life, in two flavors: **park** (D7 — the default
after a green e2e: keep the VPCs, TGW and bastions, the slow-to-rebuild
~$10/day parts; delete the clusters, the IAM and the OIDC providers —
and re-up resumes at the clusters step) and **down** (a full destroy
ending at `fleet.sh status --expect-empty`). The account is SHARED —
other fleets, a ROSA cluster, ~50 OIDC providers that belong to other
people — so every delete is scoped to the fleet's names
(`$FLEET-*`), its tag (`eqo:fleet=$FLEET`) or its ECR prefix
(`$ECR_PREFIX-*`), plus OIDC providers whose exact ARNs were recorded
in state before the clusters went. Never a pattern delete.

Build mode is read-only: it shows the state, the keep-set and the
plan. Everything destructive runs in teardown mode, where this skill
offers two paths — the scripts (`scripts/aws/fleet.sh`, the CI
equivalent) and the raw ordered chain for when the scripts cannot be
used. The order is the point in both: the quorum CRs go while the
operators still run (their finalizers are the cleanup engine), the IAM
roles lose their inline policies before they are deleted, the clusters
go before the VPC stacks they hold ENIs in, the TGW goes after its
attachments drain.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `ECR_PREFIX`, `TGW_NAME` (`$FLEET-tgw`), `FLEET_VPCS` (derived).
- State: `$AWS_STATE_DIR/kubeconfig` (contexts, for the quorum step),
  `$AWS_STATE_DIR/oidc-providers` (the exact ARNs recorded by
  `fleet.sh park` before the clusters went — the raw path records them
  itself in Step 8 when the file is absent) and
  `$AWS_STATE_DIR/images.env` (context only).
- **Which flavor**: park (default — the fleet survives at ~$10/day and
  re-ups) or down (a full destroy; run it only on an explicit
  instruction naming the fleet). A fleet designated persistent stops
  at park, always.

## Preconditions

Build mode: the binding loads (Step 0) and the identity can read the
account (Step 1). Teardown mode additionally: for park/down via the
scripts, nothing else — every script step is idempotent and re-runnable
(a failed step stops the run; re-running the verb resumes at the
failure). For the raw chain, the operators must still be live for
Step 8 (the quorum finalizers do the cleaning); the chain records the
OIDC providers BEFORE deleting the clusters.

The operator's CURRENT egress IP must be in every live cluster's
`cluster.resourcesVpcConfig.publicAccessCidrs` before `park`/`down`
starts: the STS posture preflight inside `clear_harness_quorums`
issues kubectl calls with no timeout, so a cluster the host cannot
reach makes `=== STEP quorums-zero` sit silently for as long as the
TCP retries take (a live down was killed at nine minutes of no output
for exactly this). Check `curl -s https://checkip.amazonaws.com`
against each cluster's CIDR list; when it is missing, add it —
`aws eks update-cluster-config --name <cluster> --resources-vpc-config
"publicAccessCidrs=<the existing list plus the host address>"` — and
wait for the CIDR to appear in the describe before re-running, since
the clusters are about to be deleted and the change is moot afterwards.
The context endpoints in `$AWS_STATE_DIR/kubeconfig` are also stale
after any fleet rebuild: run `scripts/aws/clusters.sh kubeconfig`
first, or every kubectl call dials a deleted cluster.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env) — this skill deletes by these names, so the wrong binding here is the one unrecoverable mistake
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: read the fleet's state (read-only)
Command:
    scripts/aws/fleet.sh status
Expect: fifteen lines, one per resource class, in `down`'s teardown order: `nlbs (pool)`, `iam-roles`, `ec2-instances`, `ebs-volumes`, `enis`, `eks-clusters`, `cloudwatch-log-groups`, `oidc-providers`, `tgw + attachments`, `security-groups`, `target-groups`, `cfn-stacks`, `elastic-ips`, `kms-aliases`, `ecr-repositories`
Success: every line answers with a count (or `0`) — the fleet's whole AWS footprint in one table, each count scoped to the fleet's names or tags (the `oidc-providers` count is the union of the live clusters' issuers, the ARNs recorded in state and the providers eksctl tagged for the fleet); this is the before-picture the teardown's read-backs compare against
On failure: stop — credentials or egress (see the failure taxonomy); never debug by deleting
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/fleet.sh status`

### Step 2: enumerate the keep-set (read-only)
Command:
    aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --output json \
      | jq -r '[.Vpcs[] | select(.IsDefault != true)
                | select(((.Tags // []) | any(.Key == "eqo:fleet")) | not)] as $f
               | ($f | length), ($f.[].VpcId)' \
      | sed '1s/^/VPCs not tagged for any fleet: /' | sed '1!s/^/  /'
    aws cloudformation list-stacks \
      --stack-status-filter CREATE_IN_PROGRESS CREATE_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE ROLLBACK_IN_PROGRESS ROLLBACK_COMPLETE \
      --query 'StackSummaries[].StackName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep -vE "^($FLEET-|eksctl-$FLEET-)" | grep -c . \
      | sed 's/^/CFN stacks outside the fleet names: /'
    aws iam list-open-id-connect-providers --query 'OpenIDConnectProviderArns' --output text \
      --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep -c . \
      | sed 's/^/OIDC providers in the account (NONE may be pattern-deleted): /'
    aws iam list-roles --query 'Roles[].RoleName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep -cE '^(AmazonEKSAutoClusterRole|AmazonEKSAutoNodeRole)$' \
      | sed 's/^/account-standard Auto Mode roles (kept): /'
    aws ecr describe-repositories --query 'repositories[].repositoryName' --output text \
      --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep -cv "^$ECR_PREFIX-" \
      | sed 's/^/ECR repositories outside the fleet prefix: /'
Expect: a VPC count line followed by one foreign VPC id per line, then four more count lines: foreign stacks, the account's OIDC providers, the Auto Mode roles, foreign ECR repositories
Success: the keep-set is enumerated and non-zero in a shared account — every later delete is scoped to the fleet's names, its tag or its prefix, and NONE of these counts' members is ever touched; ROSA/OpenShift clusters never appear in `aws eks list-clusters` at all, which is why the keep-set is built from VPC/CFN/EC2 inventory, not the EKS API
On failure: stop — a query failure here means the read path is broken; fix that before anything deletes
Idempotent: yes (read-only)
CI equivalent: the memoir's keep-set rule (this skill is its SOP form)

### Step 3: print the plan (read-only)
Command:
    echo "== park would delete:"
    echo "  every EtcdCluster on mgmt (with the operators live, so their finalizers"
    echo "  retire the NLB listeners/target groups, the namespaces and the member PVCs):"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      get etcdclusters -A --no-headers 2>/dev/null | sed 's/^/    /' || echo "    (none)"
    echo "  the per-plane LBCs and the STS dp-admin/access entries ($FLEET-dp-admin,"
    echo "  $FLEET-<dp>-lbc), the clusters, and exactly the RECORDED OIDC providers"
    echo "== down would additionally delete:"
    echo "  the TGW ($TGW_NAME, after its attachments drain), every VPC stack"
    echo "  ($FLEET-<c>-vpc and -bastion, the VIP VPC), the ECR repositories"
    echo "  ($ECR_PREFIX-*), the harness-runner role and the mgmt control role"
    echo "== both keep: everything Step 2 enumerated"
    aws eks list-clusters --query 'clusters' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep "^$FLEET-" | sed 's/^/  cluster: /'
    aws iam list-roles --query 'Roles[].RoleName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep "^$FLEET-" | sed 's/^/  IAM role: /'
    [ -f "$AWS_STATE_DIR/oidc-providers" ] && sed 's/^/  recorded OIDC: /' "$AWS_STATE_DIR/oidc-providers" \
      || echo "  recorded OIDC: (none yet — the raw path records them in its Step 8)"
Expect: the plan text with the live cluster and IAM-role tables inline
Success: the plan names every object the chosen flavor would delete — this is the confirm gate: the operator reads this output before anything below runs (the scripted form gates the same print behind the plan being obvious from `status`)
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/fleet.sh`'s own step logging (the scripted form of this gate)

### Teardown (run ONLY with --mode teardown): path 1 — the scripts

`fleet.sh` wraps this skill's whole raw chain with idempotent,
re-runnable steps and the same scoping; prefer it whenever it can run.
Each step logs an `=== STEP`/`=== STEP EXIT` pair to
`$AWS_STATE_DIR/fleet.log` and a failure stops the run — re-running
the verb resumes at the failure.

### Step 4: park the fleet (keep VPC/TGW/bastions)
Command:
    scripts/aws/fleet.sh park
Expect: the step markers (`quorums-zero`, `lbc-down`, `sts-down`, `oidc-record`, `clusters-destroy`, `oidc-delete`, `park-asserts`) each with `=== STEP EXIT ... rc=0`, ending `park: complete — network intact, clusters gone`
Success: re-running `scripts/aws/fleet.sh status` shows `eks-clusters 0`, `oidc-providers 0` and `nlbs (pool) 0`, while `tgw + attachments`, the VPC stacks and their resources remain; `iam-roles` counts what park KEEPS — the five bastion `BastionRole`s and the control-operator IRSA role, plus the harness-runner role if the fleet ran one (a live park read 6 with no runner, 7 with one; the LBC roles, dp-admin and the access entries park removes are gone). Never expect `iam-roles 0` here: that is the full-destroy shape, not the parked shape — the parked shape (~$10/day; re-up is `fleet.sh up`, which resumes at the clusters step)
On failure: stop — the log names the failing step; fix and re-run the verb (every step is idempotent); a quorum that will not delete has a stuck finalizer (report it, never strip it yourself)
Idempotent: yes (each step is re-runnable)
CI equivalent: this IS the CI form

### Step 5: full destroy (down)
Command:
    scripts/aws/fleet.sh down
Expect: park's steps, then `tgw-down`, `network-destroy`, `registry-down`, `runner-down`, `mgmt-role-down`, `status-expect-empty`, ending `down: complete — $FLEET is gone from $AWS_REGION`
Success: `scripts/aws/fleet.sh status --expect-empty` exits 0 — every resource class at zero (the next section's Step 14 is the raw form of this read-back); the repeated create/teardown verification this down feeds (down, then two `up --sanity`/`down` cycles) is `mco-aws-fleet-cycle`'s procedure
On failure: stop — as Step 4; a VPC stack that fails to delete is usually an ENI not yet drained (cluster or TGW attachment ENIs): wait and re-run
Idempotent: yes
CI equivalent: this IS the CI form

### Teardown (run ONLY with --mode teardown): path 2 — the raw ordered chain

For when the scripts cannot be used. The ORDER is the procedure: each
step's precondition is the step above it. Run park's steps 6–11 for the
parked shape; run through 13 for the full destroy.

### Step 6: delete every EtcdCluster with the operators live
Command:
    while IFS=$'\t' read -r ns quorum; do
      [ -n "$quorum" ] || continue
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
        -n "$ns" delete etcdcluster "$quorum" --wait=false
    done < <(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      get etcdclusters -A -o json 2>/dev/null | jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv')
    for i in $(seq 1 450); do
      left="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
        get etcdclusters -A -o name 2>/dev/null | grep -c . || true)"
      [ "${left:-0}" = 0 ] && break
      sleep 2
    done
    echo "EtcdClusters left: ${left:-0}"
Expect: the per-quorum delete lines (or none), then `EtcdClusters left: 0` (bounded: the finalizers' cleanup can take minutes)
Success: zero EtcdClusters remain — the operators' finalizers retired the NLB listeners/target groups, the per-quorum namespaces and the member PVCs while they still ran; this is why the quorums go FIRST, never after the operators or the clusters
On failure: stop — a quorum that never disappears has a stuck finalizer; report it, never strip it yourself
Idempotent: yes (an empty list deletes nothing)
CI equivalent: `scripts/aws/fleet.sh park` (its `quorums-zero` step, via the shared e2e helper)

### Step 7: retire the LBCs, the access entries and the IAM roles (inline policies FIRST)
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    for dp in "${DATA_PLANES[@]}"; do
      if aws eks describe-access-entry --cluster-name "$FLEET-$dp" \
          --principal-arn "arn:aws:iam::$account:role/$DP_ADMIN_ROLE" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        aws eks delete-access-entry --cluster-name "$FLEET-$dp" \
          --principal-arn "arn:aws:iam::$account:role/$DP_ADMIN_ROLE" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
      fi
    done
    for role in $(aws iam list-roles --query 'Roles[].RoleName' --output text \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep "^$FLEET-"); do
      for pol in $(aws iam list-role-policies --role-name "$role" --query PolicyNames --output text \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n'); do
        aws iam delete-role-policy --role-name "$role" --policy-name "$pol" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
      done
      aws iam delete-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    done
    echo "fleet IAM roles remaining: $(aws iam list-roles --query 'Roles[].RoleName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep -c "^$FLEET-" || true)"
Expect: per plane an access-entry delete line (or silence when absent), then per fleet role its inline-policy deletes followed by the role delete, ending `fleet IAM roles remaining: 0`
Success: every `$FLEET-*` role is gone — `delete-role` REFUSES with DeleteConflict while an inline policy remains, so the policies go first (the scripted form's `lbc.sh down`, `sts.sh down` and `sts.sh runner-down` carry the same order); the account-standard Auto Mode roles are never in the `$FLEET-*` set and stay
On failure: stop — report the role and the policy name; an entity-in-use error means something still assumes the role (an operator still deployed: Step 6 first)
Idempotent: yes (existence-checked or `not found`-tolerant)
CI equivalent: `scripts/aws/lbc.sh down` + `scripts/aws/sts.sh down` + `runner-down`

### Step 8: destroy the clusters, recording their OIDC providers FIRST
Command:
    : > "$AWS_STATE_DIR/oidc-providers"
    for c in "${AWS_CLUSTERS[@]}"; do
      issuer="$(aws eks describe-cluster --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
      if [ -n "$issuer" ] && [ "$issuer" != None ]; then
        account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
        printf 'arn:aws:iam::%s:oidc-provider/%s\n' "$account" "${issuer#https://}" >> "$AWS_STATE_DIR/oidc-providers"
      fi
    done
    echo "recorded $(grep -c . "$AWS_STATE_DIR/oidc-providers" || true) OIDC provider ARN(s) to $AWS_STATE_DIR/oidc-providers"
    for c in "${AWS_CLUSTERS[@]}"; do
      eksctl delete cluster --name "$FLEET-$c" --region "$AWS_REGION" --profile "$AWS_PROFILE" --wait
    done
Expect: the recorded-count line (5 on this shape), then per cluster the eksctl deletion output (the nodepool, then the cluster CloudFormation stack)
Success: `aws eks list-clusters --query 'clusters' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep -c "^$FLEET-"` answers 0 — the exact issuer ARNs were saved to state BEFORE the clusters went, because the issuers are unreadable after
On failure: stop — an eksctl failure usually names a dependency (a load balancer in a VPC: the pool NLB must be gone — Step 6's finalizers delete it with the last listener; re-run Step 6's wait if a quorum was skipped)
Idempotent: no (a cluster delete; re-running continues the drain)
CI equivalent: `scripts/aws/clusters.sh destroy` (its scripted form)

### Step 9: delete exactly the RECORDED OIDC providers
Command:
    while read -r arn; do
      [ -n "$arn" ] || continue
      if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "$arn" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
        echo "OIDC provider $arn deleted (recorded for this fleet)"
      else
        echo "OIDC provider $arn already gone"
      fi
    done < "$AWS_STATE_DIR/oidc-providers"
Expect: one line per recorded ARN: deleted or already gone
Success: exactly the recorded ARNs are touched — the account holds ~50 providers that belong to other people (and this region holds at least one foreign provider), so OIDC providers are NEVER pattern-deleted: a `list | grep | delete` loop here is the one trap this step exists to prevent
On failure: stop — report the ARN
Idempotent: yes (existence-checked)
CI equivalent: `scripts/aws/fleet.sh park` (its `oidc-record`/`oidc-delete` steps)

### Step 10: drain the TGW attachments, then delete the TGW
Command:
    tgw="$(aws ec2 describe-transit-gateways --filters "Name=tag:Name,Values=$TGW_NAME" \
      "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
    if [ -z "$tgw" ] || [ "$tgw" = None ]; then
      echo "no TGW $TGW_NAME"
    else
      for att in $(aws ec2 describe-transit-gateway-vpc-attachments \
          --filters "Name=transit-gateway-id,Values=$tgw" \
          --query 'TransitGatewayVpcAttachments[].TransitGatewayAttachmentId' --output text \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n'); do
        aws ec2 delete-transit-gateway-vpc-attachment --transit-gateway-attachment-id "$att" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
      done
      for i in $(seq 1 120); do
        n="$(aws ec2 describe-transit-gateway-vpc-attachments \
          --filters "Name=transit-gateway-id,Values=$tgw" \
            "Name=state,Values=pendingAcceptance,pending,available,modifying,deleting,rollingBack,failing" \
          --query 'length(TransitGatewayVpcAttachments)' --output text \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || echo 1)"
        [ "${n:-1}" = 0 ] && break
        sleep 10
      done
      aws ec2 delete-transit-gateway --transit-gateway-id "$tgw" \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
    fi
Expect: per attachment a delete line, a bounded drain (an attachment sits `deleting` for minutes while AWS reaps one ENI per AZ — those ENIs are usually the last interfaces holding the subnets open), then the TGW delete
Success: the TGW is gone and the attachment count reached zero first — deleting a TGW with live attachments fails, and deleting VPC stacks before the attachment ENIs drain fails on non-empty subnets
On failure: stop — re-run (the drain is idempotent); a stuck attachment names its VPC
Idempotent: yes (absence is a no-op)
CI equivalent: `scripts/aws/tgw.sh down` + `fleet.sh`'s `wait_attachments_gone`

### Step 11: delete the VPC and bastion stacks (waited)
Command:
    for stack in $(aws cloudformation list-stacks \
        --stack-status-filter CREATE_IN_PROGRESS CREATE_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE ROLLBACK_IN_PROGRESS ROLLBACK_COMPLETE \
        --query 'StackSummaries[].StackName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        | tr '\t' '\n' | grep -E "^($FLEET-|eksctl-$FLEET-)"); do
      aws cloudformation delete-stack --stack-name "$stack" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "deleting $stack"
    done
    for stack in $(aws cloudformation list-stacks \
        --stack-status-filter DELETE_IN_PROGRESS \
        --query 'StackSummaries[].StackName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        | tr '\t' '\n' | grep -E "^($FLEET-|eksctl-$FLEET-)"); do
      aws cloudformation wait stack-delete-complete --stack-name "$stack" \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" && echo "$stack gone" || echo "STUCK: $stack"
    done
Expect: one deleting line per fleet stack (VPC, bastion, VIP VPC, any eksctl leftovers), then per stack a `gone` (or `STUCK`) line
Success: every fleet stack is gone — the VIP VPC's stack goes last among the VPCs in practice (the pool NLB must be gone first, which Step 6's finalizers ensured); a `STUCK` stack names a resource still in it (an ENI: re-run after the drain)
On failure: stop — re-run once after a few minutes (ENI drains are asynchronous), then report the stack's remaining resources
Idempotent: yes (absent stacks produce no lines)
CI equivalent: `scripts/aws/network.sh destroy fleet`

### Step 12: delete the fleet's ECR repositories
Command:
    for repo in $(aws ecr describe-repositories --query 'repositories[].repositoryName' --output text \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep "^$ECR_PREFIX-"); do
      aws ecr delete-repository --repository-name "$repo" --force \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "deleted $repo"
    done
Expect: one deleted line per fleet repository (the operators, the VIP, the operand mirror and its respin)
Success: only `$ECR_PREFIX-*` repositories are touched — the account's other repositories (other fleets, unrelated projects) never match the prefix; **ECR Public is a different registry**: repositories mirrored to `public.ecr.aws` never appear in `describe-repositories` (the `ecr-public` API serves exactly one fixed region, no matter where the fleet lives) — ask the owner before touching a public repo, its URI is referenced by manifests outside the fleet
On failure: stop — report the repository
Idempotent: yes (absent repositories produce no lines)
CI equivalent: `scripts/aws/registry.sh down`

### Step 13: delete the harness-runner role (if the fleet ran one)
Command:
    role="$FLEET-harness-runner"
    if aws iam get-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
      for pol in $(aws iam list-role-policies --role-name "$role" --query PolicyNames --output text \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n'); do
        aws iam delete-role-policy --role-name "$role" --policy-name "$pol" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION"
      done
      aws iam delete-role --role-name "$role" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "IAM role $role removed"
    else
      echo "no IAM role $role"
    fi
Expect: the policy deletes, the role delete, and `IAM role <fleet>-harness-runner removed` (or `no IAM role` on a fleet that never ran the final e2e under it)
Success: the runner role and its inline policy are gone — nothing else depends on it; the `~/.aws/config` profile stanza and the binding's `AWS_PROFILE` entry are the operator's own to remove (out of this skill's blast radius)
On failure: stop — report the role
Idempotent: yes (existence-checked)
CI equivalent: `scripts/aws/sts.sh runner-down`

### Step 14: the final read-back (expect empty)
Command:
    scripts/aws/fleet.sh status --expect-empty
Expect: the fifteen resource-class lines, every count 0
Success: `status --expect-empty` exits 0 — the fleet is gone from the region; a non-zero count names exactly the class (and the raw query above it, the object) that survived: fix that class's step and re-run it, not the whole chain
On failure: stop — report the non-empty class; never widen a delete to "clean up everything with the prefix" (that is the trap this whole skill exists to avoid — the keep-set is one grep away from being inside any pattern)
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/fleet.sh status --expect-empty`

### Returning a borrowed VPC (before Step 10, when one was attached)

A VPC the fleet did not create but attached to its TGW must be returned
as found before the TGW goes: remove the summary route
(`FLEET_SUMMARY_CIDR -> tgw`) from every one of its route tables,
delete its attachment by ID, and confirm no fleet-CIDR ingress rules
remain in its security groups. A route left pointing at a deleted TGW
blackholes that destination silently. `scripts/aws/tgw.sh detach
<vpc-id>` is the scripted form (routes first, then the attachment).

## Verification

The converged end state, re-queried after the last step:

- Park (Step 4 or the raw steps 6–11): `scripts/aws/fleet.sh status`
  reports `eks-clusters 0`, `oidc-providers 0`, `nlbs (pool) 0`,
  `ebs-volumes 0`, and `iam-roles` at the parked-shape count (the five
  bastion `BastionRole`s + the control-operator IRSA role, plus the
  harness-runner if the fleet ran one — 6 or 7, never 0) — and the TGW,
  the VPC stacks and the Elastic IPs intact (the parked shape).
- Down (Step 5 or the raw steps 6–13): `scripts/aws/fleet.sh status
  --expect-empty` exits 0 — every class at zero.
- The keep-set is untouched: Step 2's counts re-read the same.

## Failure taxonomy

- **environment blip** — credentials, egress IP off the clusters'
  publicAccessCidrs (Step 6's kubectl timing out while the AWS calls
  answer). Report with the evidence query; resume at the failing step
  after the owner re-auths (every step is idempotent).
- **harness-shape defect** — a script step or a raw query disagreeing
  with the fleet's shape (a stack name pattern that misses a stack, a
  state file absent when the raw path needs it — Step 8 records it).
  Stop; fix the step; re-run the verb.
- **product defect** — a quorum finalizer that never releases (Step 6).
  Report the object; never strip a finalizer whose dependents may be
  live — that is the residue path, not a shortcut past it.
- **flake** — an ENI or attachment drain outlasting a wait, a delete
  racing a consistency window. Re-run the step once (bounded), then
  stop and report.

## Blast radius

- Deletes (teardown mode only): every EtcdCluster on the fleet's mgmt;
  the fleet's access entries, IAM roles (`$FLEET-*`) and their inline
  policies; the clusters (`$FLEET-<c>`); exactly the OIDC providers
  recorded in `$AWS_STATE_DIR/oidc-providers`; the fleet TGW and its
  attachments; the fleet's CloudFormation stacks; the `$ECR_PREFIX-*`
  ECR repositories; the harness-runner role. Park stops before the
  TGW, the stacks, ECR and the runner role.
- Never touches: anything Step 2 enumerated — other fleets' and
  projects' VPCs, stacks, roles, repositories and OIDC providers; the
  ROSA/OpenShift clusters (invisible to the EKS API and outside these
  names); the account-standard Auto Mode roles; the default VPC; ECR
  Public. No delete by pattern or prefix-matched listing beyond the
  fleet's own `$FLEET-`/`$ECR_PREFIX-` names and `eqo:fleet` tag.
- Build mode deletes and creates nothing at all.

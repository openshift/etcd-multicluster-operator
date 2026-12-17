---
name: mco-aws-vpc
description: "Build the fleet's network layer: one VPC + one bastion/NAT instance per cluster member plus the cluster-less VIP VPC, from the vendored CloudFormation templates, with preflight, SSM and NAT read-backs. CI equivalent: scripts/aws/network.sh create|status."
---

# Fleet network layer (VPCs, bastions, NAT)

Creates the fleet's base network: for every cluster member
(`AWS_CLUSTERS`) a VPC stack (`aws/cfn/vpc.yaml`, NAT gateways off,
S3 gateway endpoint on) plus a bastion stack (`aws/cfn/bastion.yaml`
in NAT-instance mode, SSM-only access, Elastic IP), and the
cluster-less VIP VPC (`$VIP_VPC_NAME`, VPC stack only — it hosts the
fleet NLB and never gets a bastion or a cluster). Every stack is
tagged `eqo:fleet=$FLEET` and `eqo:cluster=<member>`.

This is the first fleet layer: nothing below it. The preflight step
group (Steps 1–10) is the precondition gate — run it before the first
create and do not skip it.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `VPC_CIDR` (one /16 per
  member, all inside `FLEET_SUMMARY_CIDR`), `VIP_VPC_NAME`,
  `VPC_AZ_COUNT`, `VPC_SUBNET_BITS`, `VPC_ENABLE_SSM_ENDPOINTS`,
  `VPC_ENABLE_ECR_ENDPOINTS`, `BASTION_INSTANCE_TYPE`,
  `MEMBER_INSTANCE_TYPE`, `MEMBER_INSTANCE_TYPES` (optional per-plane
  list; unset = the single type on every plane), `EKS_VERSION`, `EKS_CLUSTER_ROLE`,
  `EKS_NODE_ROLE`, `EKS_ADMIN_CIDRS`.
- State: none (this layer creates no binding state files).

## Preconditions

Stated as the preflight step group inside Procedure (Steps 1–10):
identity, tool chain, region shape, quota arithmetic, fleet-name
collisions, egress allowlist. Run from the repository root. A failed
precondition stops the skill before the first create; only the quota
steps may continue, via the escalate-only increase step.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: prove the AWS identity
Command:
    aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query '[Account,Arn]' --output text
Expect: one line: `<account-id> arn:aws:sts::<account-id>:assumed-role/...` or `<account-id> arn:aws:iam::<account-id>:user/...`
Success: the line has two fields and the second starts with `arn:aws:sts::` or `arn:aws:iam::`
On failure: stop — no valid credentials for profile `$AWS_PROFILE` (run the account's login and re-run this step)
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` identity check

### Step 2: prove the tool chain
Command:
    for tool in "aws --version" "eksctl version" "helm version --short" "kubectl version --client=true" "skopeo --version" "jq --version" "envsubst --version" "podman --version"; do
      printf '%-10s ' "${tool%% *}"; $tool 2>&1 | head -1
    done
Expect: eight lines, each a tool name and its version
Success: every line prints a version; none says `command not found`
On failure: stop — install the missing tool and re-run this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` tool checks

### Step 3: count the region's availability zones
Command:
    aws ec2 describe-availability-zones --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'length(AvailabilityZones)' --output text
Expect: a number (`3`–`6` in typical regions)
Success: the number is greater than or equal to `$VPC_AZ_COUNT`
On failure: stop — the VPC template needs `$VPC_AZ_COUNT` zones
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` region check

### Step 4: prove every member instance type is offered in the first AZs
Command:
    first_azs="$(aws ec2 describe-availability-zones --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'AvailabilityZones[].ZoneName' --output json | jq -r "sort | .[0:$VPC_AZ_COUNT] | join(\" \")")"
    echo "first AZs: $first_azs"
    for itype in $(printf '%s\n' ${MEMBER_INSTANCE_TYPES[*]:-$MEMBER_INSTANCE_TYPE} | sort -u); do
      offerings="$(aws ec2 describe-instance-type-offerings --profile "$AWS_PROFILE" --region "$AWS_REGION" --location-type availability-zone --filters "Name=instance-type,Values=$itype" --query 'InstanceTypeOfferings[].Location' --output text | tr '\t' '\n' | sort -u | paste -sd' ' -)"
      echo "$itype offerings: $offerings"
      for az in $first_azs; do
        case " $offerings " in *" $az "*) echo "ok $itype $az" ;; *) echo "MISSING $itype $az" ;; esac
      done
    done
Expect: the first-AZs header, then per distinct member instance type an offerings line and one `ok <type> <az>` (or `MISSING <type> <az>`) line per AZ
Success: one `ok` line per AZ of the first `$VPC_AZ_COUNT` for every distinct type — the single `$MEMBER_INSTANCE_TYPE` when `MEMBER_INSTANCE_TYPES` is unset, each entry of the per-plane list otherwise — and no `MISSING` line; the VPC template picks its subnets by `Fn::GetAZs` order, so the member nodes must be offered exactly there
On failure: stop — the type on the `MISSING` line is not offered where the fleet's subnets will be
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` region check (one check per distinct member instance type)

### Step 5: prove the EKS version is in standard support
Command:
    aws eks describe-cluster-versions --profile "$AWS_PROFILE" --region "$AWS_REGION" --cluster-versions "$EKS_VERSION" --query 'clusterVersions[0].status' --output text
Expect: `STANDARD_SUPPORT`
Success: the output is exactly `STANDARD_SUPPORT`
On failure: stop — an EXTENDED status bills a higher control-plane rate; raise it with the owner
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` eks check

### Step 6: prove the Auto Mode roles exist
Command:
    for role in "$EKS_CLUSTER_ROLE" "$EKS_NODE_ROLE"; do
      aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$role" --query 'Role.RoleName' --output text
    done
Expect: two lines, each the role name just queried
Success: both role names print with no `NoSuchEntity` error — the cluster layer reuses these account-standard roles
On failure: stop — the cluster layer cannot create clusters without them
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` iam checks

### Step 7: quota arithmetic — VPCs
Command:
    echo "VPCs used=$(aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'length(Vpcs)' --output text) need=$((${#AWS_CLUSTERS[@]} + 1)) quota=$(aws service-quotas get-service-quota --profile "$AWS_PROFILE" --region "$AWS_REGION" --service-code vpc --quota-code L-F678F1CE --query 'Quota.Value' --output text)"
Expect: one line `VPCs used=<n> need=<n> quota=<n>`
Success: used + need is less than or equal to quota (the need counts every cluster VPC plus the VIP VPC; the region's default VPC is already inside `used`) — first-run arithmetic: on a re-run or resume `used` already contains the fleet's own VPCs, so judge `used` alone against `quota` (the fleet's own are `eqo:fleet`-tagged)
On failure: escalate: `SOP-ESCALATE: quota VPCs used+need>quota — owner approval needed for the Step 8 increase`
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` quota check

### Step 8: quota arithmetic — internet gateways
Command:
    echo "IGWs used=$(aws ec2 describe-internet-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'length(InternetGateways)' --output text) need=$((${#AWS_CLUSTERS[@]} + 1)) quota=$(aws service-quotas get-service-quota --profile "$AWS_PROFILE" --region "$AWS_REGION" --service-code vpc --quota-code L-A4707A72 --query 'Quota.Value' --output text)"
Expect: one line `IGWs used=<n> need=<n> quota=<n>`
Success: used + need is less than or equal to quota (the VPC template's internet gateway is unconditional, so the VIP VPC spends one too) — first-run arithmetic: on a re-run or resume `used` already contains the fleet's own gateways, so judge `used` alone against `quota`
On failure: escalate: `SOP-ESCALATE: quota IGWs used+need>quota — owner approval needed for the Step 8 increase`
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` quota check

### Step 9: quota arithmetic — elastic IPs
Command:
    echo "EIPs used=$(aws ec2 describe-addresses --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'length(Addresses)' --output text) need=${#AWS_CLUSTERS[@]} quota=$(aws service-quotas get-service-quota --profile "$AWS_PROFILE" --region "$AWS_REGION" --service-code ec2 --quota-code L-0263D0A3 --query 'Quota.Value' --output text)"
Expect: one line `EIPs used=<n> need=<n> quota=<n>`
Success: used + need is less than or equal to quota (one EIP per bastion; the VIP VPC has none) — first-run arithmetic: on a re-run or resume `used` already contains the fleet's own EIPs, so judge `used` alone against `quota`
On failure: escalate: `SOP-ESCALATE: quota EIPs used+need>quota — owner approval needed for the Step 8 increase`
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` quota check

### Step 10: quota increase (ESCALATE-ONLY — skipped unless the owner set MCO_QUOTA_CODE)
Command:
    if [ -z "${MCO_QUOTA_CODE:-}" ]; then
      echo "quota increase: not requested (Steps 7–9 within quota; MCO_QUOTA_CODE unset) — skipped"
      exit 0
    fi
    aws service-quotas request-service-quota-increase --profile "$AWS_PROFILE" --region "$AWS_REGION" --service-code "$MCO_QUOTA_SERVICE" --quota-code "$MCO_QUOTA_CODE" --desired-value "$MCO_QUOTA_VALUE"
Expect: either the single `not requested ... skipped` line (normal build when Steps 7–9 held) or a JSON object with `RequestId` and `Status`: `PENDING`
Success: the `not requested ... skipped` line printed (Steps 7–9 were within quota), or a `RequestId` is printed with status `PENDING`
On failure: escalate: `SOP-ESCALATE: quota increase request failed`
Idempotent: yes when skipped; no when invoked (each call files a new request)
CI equivalent: none — the owner files increases at kickoff; run this step ONLY when a Step 7–9 arithmetic check failed AND the owner approved the increase in writing, and treat the layer as blocked until the request reads `APPROVED` (`aws service-quotas get-service-quota ... --quota-code <code> --query 'Quota.Value'`)

### Step 11: prove the fleet name is not taken
Command:
    for role in $(aws iam list-roles --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'Roles[].RoleName' --output text | tr '\t' '\n' | grep "^$FLEET-" || true); do
      if aws iam list-role-tags --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$role" --output json \
         | jq -e --arg f "$FLEET" '[.Tags[]? | select((.Key == "eqo:fleet" or .Key == "fleet") and .Value == $f)] | length > 0' >/dev/null; then
        echo "ok iam-role $role"
      else
        echo "CLASH iam-role $role"
      fi
    done
    for stack in $(aws cloudformation list-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-status-filter CREATE_IN_PROGRESS CREATE_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE --query 'StackSummaries[].StackName' --output text | tr '\t' '\n' | grep -E "^($FLEET-|eksctl-$FLEET-)" || true); do
      if aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$stack" --query 'Stacks[0].Tags' --output json \
         | jq -e --arg f "$FLEET" '[.[] | select(.Key == "eqo:fleet" and .Value == $f)] | length > 0' >/dev/null; then
        echo "ok cfn-stack $stack"
      else
        echo "CLASH cfn-stack $stack"
      fi
    done
Expect: no output on a fresh build; on a re-run, one `ok` line per fleet-named role and stack
Success: no `CLASH` line — a fleet-named resource that is not tagged for THIS fleet means another fleet owns the name (IAM names are account-global)
On failure: stop — the name is taken; report the CLASH lines and let the owner pick a new fleet name in the binding
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` name-collision check

### Step 12: prove the host's egress is on the admin allowlist (WARN)
Command:
    echo "egress=$(curl -s -m 10 https://checkip.amazonaws.com) admin_cidrs=$EKS_ADMIN_CIDRS"
Expect: one line with the host's current egress IP and the binding's admin CIDR list
Success: the egress IP falls inside one of the `EKS_ADMIN_CIDRS` CIDRs
On failure: proceed — this is a WARN, not a failure: the build works, but kubectl from this host will not reach the clusters' public API endpoints until the binding adds the IP
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` egress WARN

### Step 13: prove every fleet CIDR is free
Command:
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      own="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text 2>/dev/null || true)"
      clash="$(aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=cidr,Values=${VPC_CIDR[$c]}" --query "Vpcs[?VpcId!='${own:-none}'].VpcId" --output text)"
      if [ -n "$clash" ] && [ "$clash" != None ]; then echo "CLASH $c ${VPC_CIDR[$c]} used by $clash"; else echo "ok $c ${VPC_CIDR[$c]}"; fi
    done
Expect: one `ok <member> <cidr>` line per fleet VPC
Success: one `ok` line for every member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME`, and no `CLASH` line (TGW routing needs disjoint /16s; the skill refuses to build on a taken CIDR)
On failure: stop — another VPC owns the CIDR; the owner must re-plan the address space in the shape
Idempotent: yes (read-only; a member's own existing stack output is excluded)
CI equivalent: `scripts/aws/network.sh` `check_cidr_free`

### Step 14: deploy the cluster VPC stacks
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      echo "=== $c: deploying $FLEET-$c-vpc (${VPC_CIDR[$c]})"
      aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --no-fail-on-empty-changeset \
        --template-file aws/cfn/vpc.yaml --stack-name "$FLEET-$c-vpc" \
        --tags "eqo:fleet=$FLEET" "eqo:cluster=$c" \
        --parameter-overrides \
          "VpcCidr=${VPC_CIDR[$c]}" \
          "AvailabilityZoneCount=$VPC_AZ_COUNT" \
          "SubnetBits=$VPC_SUBNET_BITS" \
          EnableNatGateways=false EnableS3Endpoint=true \
          "EnableSsmEndpoints=$VPC_ENABLE_SSM_ENDPOINTS" \
          "EnableEcrEndpoints=$VPC_ENABLE_ECR_ENDPOINTS"
    done
Expect: one `===` line per member, then per stack either `Successfully created/updated stack` (first run, a few minutes each) or `No changes to deploy` (re-run)
Success: every member prints a success line and the loop finishes — then confirm with Step 15
On failure: stop — a failed deploy leaves the stack in `ROLLBACK_*`; report the member and the stack events (`aws cloudformation describe-stack-events --stack-name "$FLEET-$c-vpc" ...`); do NOT delete or retry the stack yourself
Idempotent: yes (`--no-fail-on-empty-changeset` makes a re-run a no-op)
CI equivalent: `scripts/aws/network.sh create` (the fleet form runs the members in parallel)

### Step 15: read back the cluster VPC stacks
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0]]" --output text
    done
Expect: one line per member: `CREATE_COMPLETE vpc-0xxxxxxxxx` (or `UPDATE_COMPLETE vpc-0xxxxxxxxx` on a re-run)
Success: one line for every member of `AWS_CLUSTERS`, each `CREATE_COMPLETE` or `UPDATE_COMPLETE`, each with a `vpc-` id
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/network.sh status`

### Step 16: deploy the bastion stacks (NAT-instance mode)
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      vpc_id="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
      pub_subnet="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" --query "Stacks[0].Outputs[?OutputKey=='PublicSubnetIds'].OutputValue" --output text | cut -d, -f1)"
      rtbs="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" --query "Stacks[0].Outputs[?OutputKey=='PrivateRouteTableIds'].OutputValue" --output text | tr ',' '\n' | sed 's/^.*=//' | paste -sd, -)"
      echo "=== $c: deploying $FLEET-$c-bastion (NAT for $rtbs)"
      aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --no-fail-on-empty-changeset \
        --template-file aws/cfn/bastion.yaml --stack-name "$FLEET-$c-bastion" \
        --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND \
        --tags "eqo:fleet=$FLEET" "eqo:cluster=$c" \
        --parameter-overrides \
          "Name=$FLEET-$c-bastion" \
          "InstanceType=$BASTION_INSTANCE_TYPE" \
          "VpcId=$vpc_id" "PublicSubnet=$pub_subnet" \
          EnableNat=true "VpcCidr=${VPC_CIDR[$c]}" \
          "PrivateRouteTableIds=$rtbs"
    done
Expect: one `===` line per member, then per stack `Successfully created/updated stack` (or `No changes to deploy`)
Success: every member prints a success line — the VPC stack's `PrivateRouteTableIds` output is `az=rtb-...,az=rtb-...`, and the labels are stripped before the parameter (the bastion template wants bare IDs)
On failure: stop — report the member and its stack events; do NOT delete or retry the stack yourself
Idempotent: yes (`--no-fail-on-empty-changeset`)
CI equivalent: `scripts/aws/network.sh create` (bastion half of `create_one`)

### Step 17: read back the bastions and their SSM registration
Command:
    ids=""
    for c in "${AWS_CLUSTERS[@]}"; do
      inst="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-bastion" --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='BastionInstanceId'].OutputValue | [0]]" --output text)"
      echo "$inst"
      ids+="${ids:+,}$(echo "$inst" | awk '{print $NF}')"
    done
    echo "--- instances (state, name)"
    aws ec2 describe-instances --profile "$AWS_PROFILE" --region "$AWS_REGION" --instance-ids $(echo "$ids" | tr ',' ' ') \
      --query 'Reservations[].Instances[].[State.Name,InstanceId]' --output text
    echo "--- ssm (ping status)"
    online=0
    for i in $(seq 1 30); do
      online="$(aws ssm describe-instance-information --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Key=InstanceIds,Values=$ids" --query 'InstanceInformationList[?PingStatus==`Online`].InstanceId' --output text | wc -w)"
      [ "$online" -ge "${#AWS_CLUSTERS[@]}" ] && break
      sleep 20
    done
    echo "online=$online of ${#AWS_CLUSTERS[@]} (bounded: 30 tries x 20s)"
    aws ssm describe-instance-information --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Key=InstanceIds,Values=$ids" \
      --query 'InstanceInformationList[].[InstanceId,PingStatus]' --output text
Expect: one `CREATE_COMPLETE i-0xxxxxxxxx` line per member, then instance states `running`, then `online=<n> of <n>`, then one `i-0xxxxxxxxx Online` line per member (SSM registration lags first boot by up to a few minutes)
Success: every bastion stack is `CREATE_COMPLETE` (or `UPDATE_COMPLETE`), every instance `running`, and every SSM `PingStatus` is `Online`
On failure: retry once (SSM registration can lag first boot by a couple of minutes), then stop
Idempotent: yes (read-only; the `until` poll is bounded by the operator — abort it if it runs past ten minutes)
CI equivalent: `scripts/aws/network.sh status` (stack and instance state) plus the memoir's SSM Online check

### Step 18: prove NAT forwarding through SSM Run Command
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      id="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-bastion" --query "Stacks[0].Outputs[?OutputKey=='BastionInstanceId'].OutputValue" --output text)"
      cid="$(aws ssm send-command --profile "$AWS_PROFILE" --region "$AWS_REGION" --instance-ids "$id" --document-name AWS-RunShellScript \
        --parameters 'commands=["systemctl is-active nat-instance.service","sysctl net.ipv4.ip_forward","curl -s -m 10 -o /dev/null -w \"%{http_code}\\n\" https://quay.io/v2/"]' \
        --query 'Command.CommandId' --output text)"
      aws ssm wait command-executed --profile "$AWS_PROFILE" --region "$AWS_REGION" --command-id "$cid" --instance-id "$id"
      echo "=== $c"
      aws ssm get-command-invocation --profile "$AWS_PROFILE" --region "$AWS_REGION" --command-id "$cid" --instance-id "$id" --query '[Status,StandardOutputContent]' --output text
    done
Expect: per member, one `===` line, then a line `Success` (the invocation status) followed by the three command outputs: `active`, `net.ipv4.ip_forward = 1`, and an HTTP status code (`401` is normal: an anonymous request to the registry API root is refused, which proves the HTTPS round trip completed)
Success: for every member the invocation status is `Success`, `nat-instance.service` is `active`, `net.ipv4.ip_forward = 1`, and the HTTPS curl returned a status code — private nodes egress through this instance, so forwarding must be proven, not assumed
On failure: retry once, then stop — a bastion that cannot forward blackholes every private node's egress
Idempotent: yes (read-only probes)
CI equivalent: none in `network.sh` — this is the memoir's NAT proof; `scripts/aws/verify.sh` re-proves node egress later

### Step 19: read back the NAT routes
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      inst="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-bastion" --query "Stacks[0].Outputs[?OutputKey=='BastionInstanceId'].OutputValue" --output text)"
      raw="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" --query "Stacks[0].Outputs[?OutputKey=='PrivateRouteTableIds'].OutputValue" --output text)"
      for rtb in $(echo "$raw" | tr ',' '\n' | sed 's/^.*=//'); do
        target="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'].InstanceId" --output text)"
        if [ "$target" = "$inst" ]; then echo "ok $c $rtb"; else echo "MISSING $c $rtb -> ${target:-none} (want $inst)"; fi
      done
    done
Expect: one `ok <member> <rtb>` line per private route table — `$VPC_AZ_COUNT` lines per member
Success: every private route table of every member routes `0.0.0.0/0` to that member's bastion instance, and no `MISSING` line prints
On failure: stop — a private route table without the NAT route blackholes its subnet's egress
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/network.sh status` (`NAT ok` column)

### Step 20: deploy the VIP VPC stack (VPC only, no bastion)
Command:
    c="$VIP_VPC_NAME"
    echo "=== $c: deploying $FLEET-$c-vpc (${VPC_CIDR[$c]})"
    aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --no-fail-on-empty-changeset \
      --template-file aws/cfn/vpc.yaml --stack-name "$FLEET-$c-vpc" \
      --tags "eqo:fleet=$FLEET" "eqo:cluster=$c" \
      --parameter-overrides \
        "VpcCidr=${VPC_CIDR[$c]}" \
        "AvailabilityZoneCount=$VPC_AZ_COUNT" \
        "SubnetBits=$VPC_SUBNET_BITS" \
        EnableNatGateways=false EnableS3Endpoint=true \
        "EnableSsmEndpoints=$VPC_ENABLE_SSM_ENDPOINTS" \
        "EnableEcrEndpoints=$VPC_ENABLE_ECR_ENDPOINTS"
Expect: `Successfully created/updated stack` (or `No changes to deploy`)
Success: the stack deploys and Step 21 reads it back — the VIP VPC is deliberately cluster-less: private subnets for the NLB's ENIs and nothing else, so NO bastion stack is ever deployed for it
On failure: stop — report the stack events; do NOT delete or retry the stack yourself
Idempotent: yes (`--no-fail-on-empty-changeset`)
CI equivalent: `scripts/aws/network.sh create vip`

### Step 21: read back the VIP VPC stack
Command:
    aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$VIP_VPC_NAME-vpc" \
      --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0]]" --output text
Expect: `CREATE_COMPLETE vpc-0xxxxxxxxx`
Success: the status is `CREATE_COMPLETE` (or `UPDATE_COMPLETE`) with a `vpc-` id — the VIP VPC deliberately deploys no bastion stack (its only tenant is the fleet NLB), which is why no bastion read-back exists for it
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/network.sh status`

### Step 22: prove idempotency (re-run a deploy)
Command:
    c="${AWS_CLUSTERS[0]}"
    aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --no-fail-on-empty-changeset \
      --template-file aws/cfn/vpc.yaml --stack-name "$FLEET-$c-vpc" \
      --tags "eqo:fleet=$FLEET" "eqo:cluster=$c" \
      --parameter-overrides \
        "VpcCidr=${VPC_CIDR[$c]}" \
        "AvailabilityZoneCount=$VPC_AZ_COUNT" \
        "SubnetBits=$VPC_SUBNET_BITS" \
        EnableNatGateways=false EnableS3Endpoint=true \
        "EnableSsmEndpoints=$VPC_ENABLE_SSM_ENDPOINTS" \
        "EnableEcrEndpoints=$VPC_ENABLE_ECR_ENDPOINTS"
Expect: `No changes to deploy. ...` within about ten seconds (a no-op changeset)
Success: the re-deploy changes nothing — the layer is safely re-runnable, which is how the supervisor resumes a failed run
On failure: stop — a re-run that wants to change an existing stack means the shape drifted from what built it
Idempotent: yes (this step IS the idempotency proof)
CI equivalent: `scripts/aws/network.sh create` re-run

## Verification

The converged end state, as read-back counts (re-run the cited steps'
queries; every line must hold):

- Step 15 + Step 21: `$VPC_AZ_COUNT`-AZ VPC stacks exist for every
  member of `AWS_CLUSTERS` **and** `$VIP_VPC_NAME` —
  `${#AWS_CLUSTERS[@]} + 1` stacks named `$FLEET-*-vpc`, all
  `CREATE_COMPLETE`/`UPDATE_COMPLETE`, each with a `VpcId` output.
- Step 17: every member's bastion stack is complete, its instance
  `running`, and its SSM `PingStatus` `Online` —
  `${#AWS_CLUSTERS[@]} bastions Online`; the VIP VPC has none.
- Step 18: on every bastion, `nat-instance.service` active,
  `net.ipv4.ip_forward = 1`, HTTPS egress working.
- Step 19: every private route table's default route points at its
  member's bastion (`NAT ok` everywhere).
- Step 22: a re-deploy is a no-op.

`scripts/aws/network.sh status` must agree with every row above.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a stack parameter the skill passes is
  rejected, or an output the skill derives is missing: the skill and
  `network.sh`/the templates disagree. Stop; report the step and the
  exact parameter or output.
- **flake** — a CFN transient (`Throttling`, brief `INTERNAL_FAILURE`)
  or SSM registration lag. Retry the read-back step once, then stop.
- **environment blip** — expired credentials (Step 1), quota ceiling
  (Steps 7–9, escalate via Step 10), fleet-name collision (Step 11),
  egress IP off the allowlist (Step 12, WARN only).

The executor never deletes or force-retries a stack: a
`ROLLBACK_COMPLETE` stack is an `escalate:` with the stack events
attached, and the owner decides.

## Blast radius

- Creates: `$FLEET-<c>-vpc` and `$FLEET-<c>-bastion` stacks per
  cluster member and `$FLEET-$VIP_VPC_NAME-vpc`, with everything the
  templates own (VPC, subnets, IGW, S3 endpoint, bastion instance,
  EIP, the bastion's IAM role and instance profile) — all tagged
  `eqo:fleet=$FLEET`.
- Never touches: any VPC, stack, instance or role NOT named for
  `$FLEET`. The CIDR check (Step 13) refuses a used /16 instead of
  overlapping it; the name check (Step 11) refuses a taken fleet name.
- No delete verbs run in this skill — teardown lives in
  `mco-aws-teardown` (teardown mode) / `scripts/aws/network.sh
  destroy`.

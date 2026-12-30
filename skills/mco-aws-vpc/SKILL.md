---
name: mco-aws-vpc
description: "Build the fleet's network layer: one VPC + one bastion/NAT instance per cluster member plus the cluster-less VIP VPC. Drives scripts/aws/preflight.sh (identity, tools, region, quota, name collisions, egress), scripts/aws/network.sh create fleet (every cluster VPC + bastion stack in parallel) and network.sh create <vip>, then reads back the stacks, the bastions' SSM registration, NAT forwarding (SSM Run Command probe) and the private NAT routes, and proves a re-run is a no-op."
---

# Fleet network layer (VPCs, bastions, NAT)

Creates the fleet's base network: for every cluster member
(`AWS_CLUSTERS`) a VPC stack (`aws/cfn/vpc.yaml`, NAT gateways off,
S3 gateway endpoint on) plus a bastion stack (`aws/cfn/bastion.yaml`
in NAT-instance mode, SSM-only access, Elastic IP), and the
cluster-less VIP VPC (`$VIP_VPC_NAME`, VPC stack only — it hosts the
fleet NLB and never gets a bastion or a cluster). Every stack is
tagged `eqo:fleet=$FLEET` and `eqo:cluster=<member>`.

The verbs: `scripts/aws/preflight.sh` (read-only gate),
`scripts/aws/network.sh create fleet` and `network.sh create
"$VIP_VPC_NAME"` (ADR-0058: the script owns the stack parameters,
ordering and idempotency; this skill holds the judgment and the
independent read-backs). This is the first fleet layer: nothing below
it.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `VPC_CIDR` (one /16 per
  member, all inside `FLEET_SUMMARY_CIDR`), `VIP_VPC_NAME`,
  `VPC_AZ_COUNT`, `MEMBER_INSTANCE_TYPE`/`MEMBER_INSTANCE_TYPES`,
  `EKS_VERSION`, `EKS_CLUSTER_ROLE`, `EKS_NODE_ROLE`,
  `EKS_ADMIN_CIDRS` (the preflight reads them; network.sh reads the
  stack parameters).
- State: none (this layer creates no binding state files).

## Preconditions

Steps 1–2, run from the repository root before the first create:
the preflight (identity, tool chain, region shape, quota arithmetic
against what the fleet does NOT already hold, fleet-name collisions,
egress allowlist WARN) and the CIDR-freedom check. A failed
precondition stops the skill before the first verb runs. A quota
FAIL is an owner action: the owner files the increase, and the layer
stays blocked until it reads `APPROVED` — no step here requests one.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: run the fleet preflight (read-only)
Command:
    scripts/aws/preflight.sh
Expect: `[preflight.sh] AWS identity: <arn> (<region>)`, then one `PASS|WARN|FAIL  <check>` line per check: `identity`, eight `tool:` lines (aws, eksctl, helm, kubectl, skopeo, jq, envsubst, podman), `region: <n> availability zones >= VPC_AZ_COUNT`, one `region: <type> offered in the first <n> AZs` per distinct member instance type, `eks: version <v> in STANDARD_SUPPORT`, two `iam: Auto Mode role <role> exists`, `quota: VPCs|IGWs|EIPs used <n> + fleet <n> <= <quota>`, `name: no untagged <fleet>-* IAM role or CFN stack`, `egress: ...`; last line `preflight: all checks passed`
Success: no `FAIL` line and the last line is `preflight: all checks passed`. The quota lines count `used` WITHOUT what the fleet already holds (tag `eqo:fleet=$FLEET`), so a resume over a half-built fleet judges correctly; the fleet needs one VPC and one IGW per member plus the VIP VPC (its IGW is unconditional) and one EIP per bastion. A `WARN  egress:` line is allowed: the build works, but kubectl from this host will not reach the clusters' public endpoints until the binding adds the IP
On failure: a `FAIL  quota:` line → escalate: `SOP-ESCALATE: quota <label> used+fleet>quota — owner approval needed for an increase (service-code and quota code on the FAIL line); the layer is blocked until it reads APPROVED`. A `FAIL  name:` line → stop — another fleet owns a `$FLEET-*` name (IAM names are account-global); report the line and let the owner pick a new fleet name. Any other `FAIL` → stop — install the tool, re-login, or raise the EKS-version/role gap with the owner
Idempotent: yes (read-only)

### Step 2: prove every fleet CIDR is free
Command:
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      own="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text 2>/dev/null || true)"
      clash="$(aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=cidr,Values=${VPC_CIDR[$c]}" --query "Vpcs[?VpcId!='${own:-none}'].VpcId" --output text)"
      if [ -n "$clash" ] && [ "$clash" != None ]; then echo "CLASH $c ${VPC_CIDR[$c]} used by $clash"; else echo "ok $c ${VPC_CIDR[$c]}"; fi
    done
Expect: one `ok <member> <cidr>` line per fleet VPC
Success: one `ok` line for every member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME`, and no `CLASH` line (TGW routing needs disjoint /16s). network.sh re-checks per VPC, but in the parallel create a clash fails only its own member while the others deploy — check all of them first
On failure: stop — another VPC owns the CIDR; the owner must re-plan the address space in the shape
Idempotent: yes (read-only; a member's own existing stack output is excluded)

### Step 3: create every cluster VPC and its bastion (parallel)
Command:
    scripts/aws/network.sh create fleet
Expect: `[network.sh] AWS identity: ...`, then per member (interleaved — the members run in parallel) `[network.sh] <c>: deploying <fleet>-<c>-vpc (<cidr>)`, `[network.sh] <c>: deploying <fleet>-<c>-bastion (NAT instance for rtb-...,rtb-...)` and `[network.sh] <c>: ready — vpc-..., bastion i-...`; last line `[network.sh] every cluster VPC created (parallel)`. A first run takes a few minutes per stack, the members side by side; a re-run is a no-op changeset per stack
Success: Steps 5–8 read the stacks, the bastions, NAT forwarding and the NAT routes back from the live APIs
On failure: stop — a `[network.sh] FAIL: <c>: CIDR ... already used by ...` line is Step 2's clash; any other failure names its member: report it with the stack events (`aws cloudformation describe-stack-events --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-<c>-vpc"`, or `-bastion`); a `ROLLBACK_COMPLETE` stack is escalate: `SOP-ESCALATE: stack <name> is ROLLBACK_COMPLETE — the owner decides; the executor never deletes or force-retries a stack`
Idempotent: yes (`cloudformation deploy --no-fail-on-empty-changeset` inside the verb; a re-run resumes)

### Step 4: create the VIP VPC (VPC only, no bastion)
Command:
    scripts/aws/network.sh create "$VIP_VPC_NAME"
Expect: `[network.sh] <vip>: deploying <fleet>-<vip>-vpc (<cidr>)`, then `[network.sh] <vip>: ready — vpc-..., VPC only (no bastion, no cluster; hosts the fleet NLB)`
Success: Step 5 reads the VIP VPC stack back — the VIP VPC is deliberately cluster-less: private subnets for the NLB's ENIs and nothing else, so no bastion stack is ever deployed for it
On failure: stop — report the stack events; do NOT delete or retry the stack yourself
Idempotent: yes (a re-run is a no-op changeset)

### Step 5: read back every fleet VPC stack
Command:
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].[StackName,StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0]]" --output text
    done
Expect: one line per fleet VPC: `<fleet>-<c>-vpc  CREATE_COMPLETE  vpc-0xxxxxxxxx` (or `UPDATE_COMPLETE` on a re-run)
Success: one line for every member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME` — `${#AWS_CLUSTERS[@]} + 1` stacks — each `CREATE_COMPLETE` or `UPDATE_COMPLETE`, each with a `vpc-` id
On failure: stop
Idempotent: yes (read-only)

### Step 6: read back the bastions and their SSM registration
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
Success: every bastion stack is `CREATE_COMPLETE` (or `UPDATE_COMPLETE`), every instance `running`, and every SSM `PingStatus` is `Online` — `${#AWS_CLUSTERS[@]}` bastions Online; the VIP VPC has none
On failure: retry once (SSM registration can lag first boot by a couple of minutes), then stop
Idempotent: yes (read-only; the poll is bounded at ten minutes)

### Step 7: prove NAT forwarding through SSM Run Command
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
Expect: per member, one `===` line, then `Success` (the invocation status) followed by the three probe outputs: `active`, `net.ipv4.ip_forward = 1`, and an HTTP status code (`401` is normal: an anonymous request to the registry API root is refused, which proves the HTTPS round trip completed)
Success: for every member the invocation status is `Success`, `nat-instance.service` is `active`, `net.ipv4.ip_forward = 1`, and the HTTPS curl returned a status code — private nodes egress through this instance, so forwarding must be proven, not assumed
On failure: retry once, then stop — a bastion that cannot forward blackholes every private node's egress
Idempotent: yes (read-only probes)

### Step 8: read back the NAT routes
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

### Step 9: prove idempotency (re-run the verb for one member)
Command:
    scripts/aws/network.sh create "${AWS_CLUSTERS[0]}"
Expect: `[network.sh] <c>: deploying <fleet>-<c>-vpc ...`, `[network.sh] <c>: deploying <fleet>-<c>-bastion ...`, `[network.sh] <c>: ready — vpc-..., bastion i-...` within about a minute (two no-op changesets)
Success: Step 10 reads the two stacks' newest events back: the re-run wrote none — the layer is safely re-runnable, which is how the supervisor resumes a failed run
On failure: stop — a re-run that wants to change an existing stack means the shape drifted from what built it
Idempotent: yes (this step IS the idempotency proof)

### Step 10: read back that the re-run changed nothing
Command:
    date -u +%Y-%m-%dT%H:%M:%SZ
    for s in vpc bastion; do
      aws cloudformation describe-stack-events --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-${AWS_CLUSTERS[0]}-$s" \
        --query 'StackEvents[0].[StackName,LogicalResourceId,ResourceStatus,Timestamp]' --output text
    done
Expect: the current UTC time, then one line per stack: `<fleet>-<c>-<vpc|bastion>  <fleet>-<c>-<vpc|bastion>  CREATE_COMPLETE  <timestamp>`
Success: each stack's newest event predates Step 9 (a no-op changeset writes no stack event) — an `UPDATE_*` event timestamped during Step 9 means the re-run changed the stack
On failure: stop — report the event; the shape drifted from what built the stack
Idempotent: yes (read-only)

## Verification

The converged end state, as read-back counts (re-run the cited steps'
queries; every line must hold):

- Step 5: `${#AWS_CLUSTERS[@]} + 1` stacks named `$FLEET-*-vpc` (every
  member of `AWS_CLUSTERS` and `$VIP_VPC_NAME`), all
  `CREATE_COMPLETE`/`UPDATE_COMPLETE`, each with a `VpcId` output.
- Step 6: every member's bastion stack is complete, its instance
  `running`, and its SSM `PingStatus` `Online` —
  `${#AWS_CLUSTERS[@]}` bastions Online; the VIP VPC has none.
- Step 7: on every bastion, `nat-instance.service` active,
  `net.ipv4.ip_forward = 1`, HTTPS egress working.
- Step 8: every private route table's default route points at its
  member's bastion.
- Step 10: a re-run of the verb is a no-op.

`scripts/aws/network.sh status` (read-only) must agree with every row
above: one line per fleet VPC with its stack status, the bastion
instance `running` and `NAT ok`.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a stack parameter network.sh passes is
  rejected, or an output a read-back derives is missing: the verb, the
  templates and this skill disagree. Stop; report the step and the
  exact parameter or output.
- **flake** — a CFN transient (`Throttling`, brief `INTERNAL_FAILURE`)
  or SSM registration lag. Retry the read-back step once, then stop.
- **environment blip** — expired credentials, a quota ceiling (Step 1
  — the owner files the increase), a fleet-name collision (Step 1),
  the egress IP off the allowlist (Step 1, WARN only), a taken CIDR
  (Step 2).

The executor never deletes or force-retries a stack: a
`ROLLBACK_COMPLETE` stack is an `escalate:` with the stack events
attached, and the owner decides.

## Blast radius

- Creates (through network.sh): `$FLEET-<c>-vpc` and
  `$FLEET-<c>-bastion` stacks per cluster member and
  `$FLEET-$VIP_VPC_NAME-vpc`, with everything the templates own (VPC,
  subnets, IGW, S3 endpoint, bastion instance, EIP, the bastion's IAM
  role and instance profile) — all tagged `eqo:fleet=$FLEET`.
- Never touches: any VPC, stack, instance or role NOT named for
  `$FLEET`. The CIDR check (Step 2) refuses a used /16 instead of
  overlapping it; the name check (Step 1) refuses a taken fleet name.
- No delete verbs run in this skill — teardown lives in
  `mco-aws-teardown` (teardown mode; `fleet.sh down` runs
  `network.sh destroy fleet`).

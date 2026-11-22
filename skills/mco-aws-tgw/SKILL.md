---
name: mco-aws-tgw
description: "Build the fleet Transit Gateway: create it, attach every fleet VPC (one private subnet per AZ), route the fleet summary CIDR in every route table, prove cross-VPC reachability with a temporary ICMP rule revoked by rule id. Teardown (detach + delete) is a separate teardown-mode procedure. CI equivalent: scripts/aws/tgw.sh."
---

# Fleet Transit Gateway

One Transit Gateway named `$TGW_NAME` (from the shape: `$FLEET-tgw`)
with one route table (the TGW default): every fleet VPC's attachment
is associated with it and propagates its CIDR, so the TGW holds no
static routes. In each attached VPC, EVERY route table gets
`$FLEET_SUMMARY_CIDR -> TGW`; the VPC's own /16 is more specific and
stays local. The attachment uses one subnet per AZ, preferring
subnets with no internet-gateway route. The TGW is built with raw CLI
calls, not CloudFormation — it is a single account-level object with
cross-stack lifecycle.

Build procedure (default) and teardown procedure (`--mode teardown`
only — the control guard blocks the detach/delete verbs otherwise)
live in the same file because they share one object's state.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `VPC_CIDR`,
  `VIP_VPC_NAME`, `TGW_NAME`, `FLEET_SUMMARY_CIDR`, `VPC_AZ_COUNT`.
- State: none (the TGW is found by its Name tag, not a state file).

## Preconditions

The VPC layer (`mco-aws-vpc`) must be complete — every fleet VPC
stack exists with a `VpcId`. Step 1 is that check; run it first. The
probing step uses the first two members of `AWS_CLUSTERS` (by
creation order: the management member probes, the next member is the
peer) — any two distinct members work.

## Procedure

### Build (default mode)

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env) — `$TGW_NAME` (used throughout) derives from `$FLEET` in the shape
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: prove the VPC layer is complete
Command:
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].[StackName,StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0]]" --output text
    done
Expect: one line per fleet VPC: `<fleet>-<c>-vpc  CREATE_COMPLETE  vpc-0xxxxxxxxx`
Success: one line for every member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME`, each status `CREATE_COMPLETE` or `UPDATE_COMPLETE`, each with a `vpc-` id
On failure: stop — run `mco-aws-vpc` first; the TGW layer attaches these VPCs
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/network.sh status`

### Step 2: create the Transit Gateway (idempotent by Name tag)
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    if [ -z "$tgw" ] || [ "$tgw" = None ]; then
      tgw="$(aws ec2 create-transit-gateway --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --description "$FLEET test fleet" \
        --options DefaultRouteTableAssociation=enable,DefaultRouteTablePropagation=enable,DnsSupport=enable,VpnEcmpSupport=enable,AutoAcceptSharedAttachments=disable \
        --tag-specifications "ResourceType=transit-gateway,Tags=[{Key=Name,Value=$TGW_NAME},{Key=eqo:fleet,Value=$FLEET}]" \
        --query 'TransitGateway.TransitGatewayId' --output text)"
      echo "created $tgw"
    else
      echo "exists $tgw"
    fi
Expect: `created tgw-0xxxxxxxxx` or `exists tgw-0xxxxxxxxx` (deleted TGWs linger in describe output, so the lookup filters to live states)
Success: a `tgw-` id prints — the tags carry `Name=$TGW_NAME` and `eqo:fleet=$FLEET`
On failure: stop
Idempotent: yes (the Name-tag existence check makes a re-run a no-op)
CI equivalent: `scripts/aws/tgw.sh up`

### Step 3: wait for the TGW to become available
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    state=""
    for i in $(seq 1 90); do
      state="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --transit-gateway-ids "$tgw" --query 'TransitGateways[0].State' --output text)"
      [ "$state" = available ] && break
      sleep 10
    done
    echo "$tgw $state"
Expect: `tgw-0xxxxxxxxx available` within about two minutes (bounded: 90 tries x 10s)
Success: the state is exactly `available`
On failure: stop — report the last state
Idempotent: yes (read-only poll)
CI equivalent: `scripts/aws/tgw.sh up` (its wait)

### Step 4: attach every fleet VPC (one subnet per AZ, private preferred)
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
      att="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
        --query 'TransitGatewayVpcAttachments[0].TransitGatewayAttachmentId' --output text)"
      if [ -z "$att" ] || [ "$att" = None ]; then
        main="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --filters "Name=vpc-id,Values=$vpc" "Name=association.main,Values=true" \
          --query 'RouteTables[0].RouteTableId' --output text)"
        declare -A pick=() kind=()
        while read -r sub az; do
          [ -n "$sub" ] || continue
          rtb="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
            --filters "Name=association.subnet-id,Values=$sub" --query 'RouteTables[0].RouteTableId' --output text)"
          if [ "$rtb" = None ]; then rtb="$main"; fi
          igw="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
            --route-table-ids "$rtb" \
            --query "RouteTables[0].Routes[?starts_with(GatewayId || '', 'igw-')] | length(@)" --output text)"
          if [ "$igw" = 0 ]; then
            if [ "${kind[$az]:-}" != private ]; then pick[$az]="$sub"; kind[$az]=private; fi
          elif [ -z "${pick[$az]:-}" ]; then
            pick[$az]="$sub"; kind[$az]=public
          fi
        done < <(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                   --filters "Name=vpc-id,Values=$vpc" --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text)
        att="$(aws ec2 create-transit-gateway-vpc-attachment --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --transit-gateway-id "$tgw" --vpc-id "$vpc" --subnet-ids "${pick[@]}" \
          --options DnsSupport=enable \
          --tag-specifications "ResourceType=transit-gateway-attachment,Tags=[{Key=Name,Value=$FLEET-$vpc},{Key=eqo:fleet,Value=$FLEET}]" \
          --query 'TransitGatewayVpcAttachment.TransitGatewayAttachmentId' --output text)"
        echo "$c: created attachment $att (${pick[*]})"
      else
        echo "$c: attachment $att exists"
      fi
      state=""
      for i in $(seq 1 60); do
        state="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --transit-gateway-attachment-ids "$att" --query 'TransitGatewayVpcAttachments[0].State' --output text)"
        [ "$state" = available ] && break
        sleep 10
      done
      echo "$c: $att $state"
    done
Expect: per fleet VPC, one `<c>: created attachment tgw-attach-0xxxxxxxxx (subnet-0xxx subnet-0xxx subnet-0xxx)` (or `<c>: attachment ... exists`), then one `<c>: tgw-attach-0xxxxxxxxx available` line (about a minute each; bounded: 60 tries x 10s)
Success: every fleet VPC — each member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME` — ends with its attachment in state `available`, and the created attachments used one subnet per AZ (private subnets preferred; a subnet is public when its route table — explicit association, else the VPC main table — has an igw- route)
On failure: retry once (attachment creation is occasionally throttled), then stop
Idempotent: yes (an existing live attachment is reused, not duplicated)
CI equivalent: `scripts/aws/tgw.sh attach fleet` (its `attach_one` + `attach_subnets`)

### Step 5: route the fleet summary CIDR in every route table (refuse occupied routes)
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
      for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                     --filters "Name=vpc-id,Values=$vpc" --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'); do
        cur="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].[TransitGatewayId || GatewayId || InstanceId || NatGatewayId || VpcPeeringConnectionId || NetworkInterfaceId]" --output text)"
        if [ "$cur" = "$tgw" ]; then
          echo "ok $c $rtb (already)"
        elif [ -n "$cur" ] && [ "$cur" != None ]; then
          echo "REFUSING $c $rtb: $FLEET_SUMMARY_CIDR already routes to $cur"
        else
          aws ec2 create-route --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-id "$rtb" \
            --destination-cidr-block "$FLEET_SUMMARY_CIDR" --transit-gateway-id "$tgw" >/dev/null
          echo "routed $c $rtb $FLEET_SUMMARY_CIDR -> $tgw"
        fi
      done
    done
Expect: one line per route table of every fleet VPC — `ok ... (already)` or `routed ...` — including the PUBLIC route tables (bastions reach peers too)
Success: no `REFUSING` line: every route table of every fleet VPC routes `$FLEET_SUMMARY_CIDR` to the fleet TGW, and a table whose summary route already pointed elsewhere was refused, not replaced
On failure: stop — a `REFUSING` line means someone else's routing owns that table; report it and let the owner decide
Idempotent: yes (an equal route is skipped)
CI equivalent: `scripts/aws/tgw.sh attach` (route half of `attach_one`)

### Step 6: read back the TGW's propagated routes
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    rt="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --transit-gateway-ids "$tgw" --query 'TransitGateways[0].Options.AssociationDefaultRouteTableId' --output text)"
    echo "route table $rt"
    aws ec2 search-transit-gateway-routes --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --transit-gateway-route-table-id "$rt" --filters Name=state,Values=active \
      --query 'Routes[].[DestinationCidrBlock,TransitGatewayAttachments[0].ResourceId,Type]' --output text | sort
Expect: one header line, then one line per attached VPC's CIDR: `<cidr>  vpc-0xxxxxxxxx  propagated`
Success: one active route per fleet VPC CIDR — the `${#AWS_CLUSTERS[@]} + 1` fleet CIDRs from `VPC_CIDR` all appear, each `propagated` (a borrowed VPC attached by id adds its own CIDR legitimately)
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/tgw.sh status` (its propagated-routes tail)

### Step 7: read back per-VPC route coverage
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for vpc in $(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                   --filters "Name=transit-gateway-id,Values=$tgw" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
                   --query 'TransitGatewayVpcAttachments[].VpcId' --output text | tr '\t' '\n'); do
      total=0; ok=0
      for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                     --filters "Name=vpc-id,Values=$vpc" --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'); do
        total=$((total + 1))
        cur="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].[TransitGatewayId || GatewayId || InstanceId || NatGatewayId || VpcPeeringConnectionId || NetworkInterfaceId]" --output text)"
        [ "$cur" = "$tgw" ] && ok=$((ok + 1))
      done
      echo "$vpc routes $ok/$total"
    done
Expect: one line per attached VPC: `vpc-0xxxxxxxxx routes <n>/<n>`
Success: every attached VPC reports `routes <total>/<total>` — every route table, public ones included, sends the summary CIDR to the fleet TGW
On failure: stop — a partial count means Step 5 missed a table (or someone changed one since)
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/tgw.sh status` (its ROUTES column)

### Step 8: prove cross-VPC reachability — temporary ICMP rule
Command:
    prober="${AWS_CLUSTERS[0]}"
    peer="${AWS_CLUSTERS[1]}"
    sg="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$peer-bastion" \
      --query "Stacks[0].Outputs[?OutputKey=='BastionSecurityGroupId'].OutputValue" --output text)"
    rule="$(aws ec2 authorize-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --group-id "$sg" --protocol icmp --port -1 --cidr "${VPC_CIDR[$prober]}" \
      --query 'SecurityGroupRules[0].SecurityGroupRuleId' --output text)"
    echo "icmp rule $rule on $sg (bastion of $peer) from ${VPC_CIDR[$prober]} (VPC of $prober)"
Expect: one line naming the `sgr-` rule id
Success: a `sgr-` rule id prints — the peer bastion's security group now admits ICMP from the probing VPC's CIDR (its NAT-mode SG otherwise admits only its own VPC's CIDR; the rule is temporary and MUST be revoked in Step 10)
On failure: stop
Idempotent: yes (re-authorizing an identical rule returns the existing rule id)
CI equivalent: none in `tgw.sh` — this is the memoir's temporary-ICMP proof

### Step 9: ping the peer bastion over the TGW (SSM Run Command)
Command:
    prober="${AWS_CLUSTERS[0]}"
    peer="${AWS_CLUSTERS[1]}"
    prober_id="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$prober-bastion" \
      --query "Stacks[0].Outputs[?OutputKey=='BastionInstanceId'].OutputValue" --output text)"
    peer_ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$peer-bastion" \
      --query "Stacks[0].Outputs[?OutputKey=='BastionPrivateIp'].OutputValue" --output text)"
    cid="$(aws ssm send-command --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --instance-ids "$prober_id" --document-name AWS-RunShellScript \
      --parameters "commands=[\"ping -c 3 -W 2 $peer_ip\"]" \
      --query 'Command.CommandId' --output text)"
    aws ssm wait command-executed --profile "$AWS_PROFILE" --region "$AWS_REGION" --command-id "$cid" --instance-id "$prober_id"
    aws ssm get-command-invocation --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --command-id "$cid" --instance-id "$prober_id" --query '[Status,StandardOutputContent]' --output text
Expect: a line `Success` (the invocation status) followed by ping output: `3 packets transmitted, 3 received, 0% packet loss` and `rtt min/avg/max/... = ...` times around half a millisecond to a few milliseconds
Success: the invocation status is `Success` and packet loss is `0%` — routes can be perfect while security groups drop everything, so traffic itself is proven; record the RTT line (same-region cross-VPC over a TGW is roughly 0.5–2 ms), it is not asserted
On failure: stop — routes green plus ping dead means a security-group gap; report both VPCs' SG ingress rules
Idempotent: yes (read-only probe)
CI equivalent: none in `tgw.sh` — the memoir's traffic proof

### Step 10: revoke the temporary ICMP rule (by rule id)
Command:
    prober="${AWS_CLUSTERS[0]}"
    peer="${AWS_CLUSTERS[1]}"
    sg="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$peer-bastion" \
      --query "Stacks[0].Outputs[?OutputKey=='BastionSecurityGroupId'].OutputValue" --output text)"
    rules="$(aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=group-id,Values=$sg" \
      --query "SecurityGroupRules[?IpProtocol=='icmp' && CidrIpv4=='${VPC_CIDR[$prober]}'].SecurityGroupRuleId" --output text)"
    for rule in $rules; do
      aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --group-id "$sg" --security-group-rule-ids "$rule"
      echo "revoked $rule"
    done
    left="$(aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=group-id,Values=$sg" \
      --query "length(SecurityGroupRules[?IpProtocol=='icmp' && CidrIpv4=='${VPC_CIDR[$prober]}'])" --output text)"
    echo "icmp rules from ${VPC_CIDR[$prober]} left on $sg: $left"
Expect: one `revoked sgr-...` line, then `icmp rules from <cidr> left on <sg>: 0`
Success: the count reads `0` — the proof left no rule behind, and the revocation named the exact rule id (never a broad protocol/CIDR revoke)
On failure: stop — report the leftover rule id; do NOT revoke anything broader
Idempotent: yes (no matching rules → no revoke calls, count still `0`)
CI equivalent: none in `tgw.sh` — the memoir's revoke-by-rule-id-in-a-finally, restated as its own read-backed step

### Teardown (run ONLY with --mode teardown)

These steps detach and delete. The control guard blocks
`delete-route`, `delete-transit-gateway-vpc-attachment` and
`delete-transit-gateway` outside teardown mode; a human operator
treats this section as the explicit teardown instruction. Detachment
returns a borrowed VPC (one attached by id, outside the fleet) as
found: its summary route is removed, nothing else.

### Step 11: detach every attached VPC (routes first, then the attachment)
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for vpc in $(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                   --filters "Name=transit-gateway-id,Values=$tgw" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
                   --query 'TransitGatewayVpcAttachments[].VpcId' --output text | tr '\t' '\n'); do
      for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                     --filters "Name=vpc-id,Values=$vpc" --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'); do
        cur="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].[TransitGatewayId || GatewayId || InstanceId || NatGatewayId || VpcPeeringConnectionId || NetworkInterfaceId]" --output text)"
        if [ "$cur" = "$tgw" ]; then
          aws ec2 delete-route --profile "$AWS_PROFILE" --region "$AWS_REGION" \
            --route-table-id "$rtb" --destination-cidr-block "$FLEET_SUMMARY_CIDR"
          echo "$vpc $rtb route removed"
        fi
      done
      att="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
        --query 'TransitGatewayVpcAttachments[0].TransitGatewayAttachmentId' --output text)"
      if [ -n "$att" ] && [ "$att" != None ]; then
        aws ec2 delete-transit-gateway-vpc-attachment --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --transit-gateway-attachment-id "$att" >/dev/null
        echo "$vpc: deleting attachment $att"
      fi
    done
Expect: per attached VPC, one `route removed` line per route table that held the summary route, then one `deleting attachment tgw-attach-0xxxxxxxxx` line
Success: every attached VPC's summary route is deleted before its attachment deletion was issued — a route left pointing at a deleted TGW blackholes the destination silently
On failure: stop
Idempotent: yes (absent routes and attachments are skipped)
CI equivalent: `scripts/aws/tgw.sh detach` / the detach half of `tgw.sh down`

### Step 12: wait until the TGW has zero attachments
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    n=1
    for i in $(seq 1 60); do
      n="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=transit-gateway-id,Values=$tgw" \
          "Name=state,Values=pendingAcceptance,pending,available,modifying,deleting,rollingBack,failing" \
        --query 'length(TransitGatewayVpcAttachments)' --output text)"
      [ "$n" = 0 ] && break
      sleep 10
    done
    echo "attachments on $tgw: $n"
Expect: `attachments on tgw-0xxxxxxxxx: 0` — deleted attachments sit in `deleting` for many minutes while AWS reaps one ENI per AZ (three per three-AZ VPC), so this wait counts every state EXCEPT `deleted` (AWS keeps fully deleted attachments listed for a while; counting those never reaches 0 — the first live `fleet.sh down` failed exactly that way) (bounded: 60 tries x 10s)
Success: the count is `0` — those attachment ENIs are usually the last interfaces holding the VPC subnets open, and the VPC stacks cannot delete before this step reads zero
On failure: stop — report the count; do not delete the TGW or any VPC stack while attachments remain
Idempotent: yes (read-only poll)
CI equivalent: `scripts/aws/fleet.sh` `wait_attachments_gone`

### Step 13: delete the Transit Gateway
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    aws ec2 delete-transit-gateway --profile "$AWS_PROFILE" --region "$AWS_REGION" --transit-gateway-id "$tgw" >/dev/null
    echo "TGW $tgw deleting"
Expect: `TGW tgw-0xxxxxxxxx deleting`
Success: the delete call returned and Step 14 reads the TGW as absent
On failure: stop — a TGW with remaining attachments refuses deletion; re-run Step 12
Idempotent: no (but Step 14 tolerates an already-deleted TGW)
CI equivalent: `scripts/aws/tgw.sh down`

### Step 14: read back the TGW's absence
Command:
    aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text
Expect: `None`
Success: the output is `None` — no live TGW named `$TGW_NAME` remains (deleted TGWs can linger in unfiltered describe output; the live-state filter is what makes `None` meaningful)
On failure: retry once (deletion propagates slowly), then stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/tgw.sh status` (`TGW <name>: absent`)

## Verification

The converged end state, re-queried after the last step (build mode):

- Step 4: every fleet VPC (all of `AWS_CLUSTERS` plus
  `$VIP_VPC_NAME`) has exactly one attachment on the fleet TGW, state
  `available` — `${#AWS_CLUSTERS[@]} + 1` attachments.
- Step 5 + Step 7: every route table of every attached VPC routes
  `$FLEET_SUMMARY_CIDR` to the TGW — `routes <n>/<n>` per VPC.
- Step 6: the TGW default route table holds one active `propagated`
  route per attached VPC's CIDR.
- Step 9 + Step 10: cross-VPC ping succeeded with `0%` loss and the
  temporary ICMP rule is gone (count `0`).

In teardown mode, Step 12 and Step 14 are the verification:
zero attachments, no live TGW named `$TGW_NAME`.

`scripts/aws/tgw.sh status` must agree with every row above.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a derivation this skill makes (subnet
  privacy, summary-route target, stack output) disagrees with what
  `tgw.sh` computes. Stop; report the step and the differing values.
- **flake** — TGW/attachment state transitions exceeding the bound,
  API throttling. Retry the step once, then stop.
- **environment blip** — credentials, the VPC layer incomplete
  (Step 1), a summary route owned by another route target (Step 5's
  REFUSING — escalate, never replace).

The executor never broadens a revoke (Step 10), never replaces an
occupied summary route (Step 5), and never deletes the TGW while an
attachment remains (Step 12 gates Step 13).

## Blast radius

- Creates: one TGW `$TGW_NAME` (tags `Name`, `eqo:fleet`), one
  attachment per fleet VPC (tags `Name`, `eqo:fleet`), one summary
  route per route table of each attached VPC, one temporary ICMP
  security-group rule (revoked in the same run).
- Never touches: a VPC's own routes beyond the
  `$FLEET_SUMMARY_CIDR` route; a route table whose summary route
  points elsewhere (refused, Step 5); any resource not named or
  tagged for this fleet. A borrowed VPC attached by id gets the same
  attachment and summary route and is returned as found at teardown.
- Teardown (Steps 11–14) runs only in teardown mode.

---
name: mco-aws-tgw
description: "Build the fleet Transit Gateway: scripts/aws/tgw.sh up (create, wait available) and tgw.sh attach fleet (attach every fleet VPC on one subnet per AZ, private preferred, and route the fleet summary CIDR in every route table, refusing occupied routes), then read back the TGW state and tags, the attachments, the propagated routes and per-VPC route coverage. Teardown (tgw.sh down: routes first, each attachment drained, then the TGW) is a separate teardown-mode procedure with zero-attachment and absence read-backs. Cross-VPC traffic over the TGW is proven later by scripts/aws/verify.sh."
---

# Fleet Transit Gateway

One Transit Gateway named `$TGW_NAME` (from the shape: `$FLEET-tgw`)
with one route table (the TGW default): every fleet VPC's attachment
is associated with it and propagates its CIDR, so the TGW holds no
static routes. In each attached VPC, EVERY route table — public ones
included, bastions reach peers too — gets `$FLEET_SUMMARY_CIDR -> TGW`;
the VPC's own /16 is more specific and stays local. The attachment
uses one subnet per AZ, preferring subnets with no internet-gateway
route. The TGW is not CloudFormation: it is a single account-level
object with cross-stack lifecycle.

The verbs: `scripts/aws/tgw.sh up`, `tgw.sh attach fleet` and, in
teardown mode, `tgw.sh down` (ADR-0058: the script owns the
create/attach/route/drain procedure; this skill holds the judgment and
the independent read-backs). Build and teardown live in the same file
because they share one object's state; teardown runs only under
`--mode teardown` (the control guard blocks `tgw.sh down` otherwise).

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
stack exists with a `VpcId` (Step 1; `tgw.sh attach fleet` attaches
only the VPCs whose stack exists, so a missing one would be skipped
silently). For teardown, the clusters must already be gone
(`mco-aws-teardown` orders it): `tgw.sh down` removes the routes the
planes reach each other over.

## Procedure

### Build (default mode)

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env) — `$TGW_NAME` (used throughout) derives from `$FLEET` in the shape
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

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

### Step 2: create the Transit Gateway
Command:
    scripts/aws/tgw.sh up
Expect: `[tgw.sh] AWS identity: ...`, then `[tgw.sh] TGW tgw-0xxxxxxxxx created; waiting for available` and `[tgw.sh] TGW tgw-0xxxxxxxxx available` (about two minutes; the verb waits up to 900 s), or `[tgw.sh] TGW tgw-0xxxxxxxxx already exists` on a re-run
Success: Step 3 reads the TGW back `available` with its tags
On failure: retry once (a create throttled), then stop — report the verb's last line
Idempotent: yes (the verb looks the TGW up by Name tag among live states; an existing one is reused)

### Step 3: read back the TGW (state and tags)
Command:
    state=""
    for i in $(seq 1 90); do
      state="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
        --query 'TransitGateways[0].State' --output text)"
      [ "$state" = available ] && break
      sleep 10
    done
    aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query "TransitGateways[].[TransitGatewayId,State,Tags[?Key=='eqo:fleet'].Value | [0],Options.DefaultRouteTableAssociation,Options.DefaultRouteTablePropagation]" --output text
Expect: one line: `tgw-0xxxxxxxxx  available  <fleet>  enable  enable` (bounded: 90 tries x 10s — a re-run that found the TGW still `pending` returned without waiting, so this poll is the wait)
Success: exactly one live TGW named `$TGW_NAME`, state `available`, tagged `eqo:fleet=$FLEET`, with default route-table association and propagation enabled (deleted TGWs linger in unfiltered describe output; the live-state filter is what makes one line meaningful)
On failure: stop — report the last state
Idempotent: yes (read-only poll)

### Step 4: attach every fleet VPC and route the summary CIDR
Command:
    scripts/aws/tgw.sh attach fleet
Expect: per fleet VPC (members, then the VIP VPC) `[tgw.sh] vpc-... (<name>): attachment tgw-attach-... (subnet-... subnet-... subnet-...); waiting` (or `... attachment tgw-attach-... exists`), then one `[tgw.sh] vpc-... (<name>): rtb-... <summary-cidr> -> tgw-...` line per route table it routed (none on a re-run). About a minute per attachment; the verb waits each `available` (up to 600 s)
Success: Steps 5–7 read the attachments, the propagated routes and every route table's summary route back from the live APIs
On failure: a `[tgw.sh] FAIL: rtb-... already routes <cidr> to <target> — refusing to replace it` line → escalate: `SOP-ESCALATE: route table <rtb> already routes the fleet summary CIDR to <target> — someone else's routing owns it; the owner decides`. A `did not reach 'available'` line → retry once (attachment creation is occasionally throttled), then stop
Idempotent: yes (a live attachment is reused; an equal route is skipped)

### Step 5: read back the attachments (one per fleet VPC, one subnet per AZ, private)
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
      att="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
        --query 'TransitGatewayVpcAttachments[0].[TransitGatewayAttachmentId,State]' --output text)"
      subs="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
        --query 'TransitGatewayVpcAttachments[0].SubnetIds' --output text)"
      azs="$(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" --subnet-ids $subs \
        --query 'Subnets[].AvailabilityZone' --output text | tr '\t' '\n' | sort -u | grep -c .)"
      main="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=vpc-id,Values=$vpc" "Name=association.main,Values=true" --query 'RouteTables[0].RouteTableId' --output text)"
      pub=0
      for s in $subs; do
        rtb="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --filters "Name=association.subnet-id,Values=$s" --query 'RouteTables[0].RouteTableId' --output text)"
        [ "$rtb" = None ] && rtb="$main"
        igw="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
          --query "RouteTables[0].Routes[?starts_with(GatewayId || '', 'igw-')] | length(@)" --output text)"
        [ "$igw" = 0 ] || pub=$((pub + 1))
      done
      echo "$c $att subnets=$(echo $subs | wc -w) azs=$azs public=$pub"
    done
Expect: one line per fleet VPC: `<c> tgw-attach-0xxxxxxxxx available subnets=<n> azs=<n> public=0`
Success: every member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME` — `${#AWS_CLUSTERS[@]} + 1` attachments — is `available` with `subnets` = `azs` = `$VPC_AZ_COUNT` and `public=0` (a subnet is public when its route table — explicit association, else the VPC main table — has an `igw-` route; every fleet VPC has a private subnet in each AZ, so none falls back to a public one)
On failure: stop — report the VPC line
Idempotent: yes (read-only)

### Step 6: read back the TGW's propagated routes
Command:
    rt="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].Options.AssociationDefaultRouteTableId' --output text)"
    echo "route table $rt"
    aws ec2 search-transit-gateway-routes --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --transit-gateway-route-table-id "$rt" --filters Name=state,Values=active \
      --query 'Routes[].[DestinationCidrBlock,TransitGatewayAttachments[0].ResourceId,Type]' --output text | sort
Expect: one header line, then one line per attached VPC's CIDR: `<cidr>  vpc-0xxxxxxxxx  propagated`
Success: one active route per fleet VPC CIDR — the `${#AWS_CLUSTERS[@]} + 1` fleet CIDRs from `VPC_CIDR` all appear, each `propagated` (a borrowed VPC attached by id adds its own CIDR legitimately)
On failure: stop
Idempotent: yes (read-only)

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
On failure: stop — a partial count means the verb missed a table or someone changed one since; re-run Step 4 once (it routes only the missing tables and refuses an occupied one), then stop
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

`tgw.sh down` removes, per attached VPC, the summary route from every
route table that points it at the TGW FIRST (a route left pointing at
a deleted TGW blackholes the destination silently), then deletes that
attachment and waits for it to read `deleted` (a `deleting`
attachment sits for minutes while AWS reaps one ENI per AZ; those ENIs
are usually the last interfaces holding the VPC subnets open, and the
TGW delete refuses until every attachment is `deleted`), then deletes
the TGW. A borrowed VPC (attached by id, outside the fleet) is returned
as found: its summary route and attachment go, nothing else.

### Step 8: detach every VPC and delete the TGW
Command:
    scripts/aws/tgw.sh down
Expect: per attached VPC, one `[tgw.sh] vpc-... (<name>): rtb-... route removed` line per route table that held the summary route, then `[tgw.sh] vpc-... (<name>): deleting attachment tgw-attach-...` (each waited to `deleted`, up to 600 s; the attachments drain one after the other, so the step can run well past ten minutes — give it the 60-minute budget), then `[tgw.sh] TGW tgw-0xxxxxxxxx deleting`; on a re-run with nothing left, `[tgw.sh] no TGW '<name>'`
Success: Steps 9–10 read back zero attachments and no live TGW
On failure: re-run the verb (removed routes and deleted attachments are skipped; it resumes). An `IncorrectState` from the TGW delete means an attachment is still `deleting` from an interrupted run: wait a few minutes and re-run; never delete a VPC stack while an attachment remains
Idempotent: yes (absent routes, attachments and TGW are skipped)

### Step 9: read back zero fleet attachments
Command:
    aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:eqo:fleet,Values=$FLEET" \
        "Name=state,Values=pendingAcceptance,pending,available,modifying,deleting,rollingBack,failing" \
      --query 'length(TransitGatewayVpcAttachments)' --output text
Expect: `0`
Success: the count is `0` — every attachment the fleet created (tagged `eqo:fleet`) is `deleted`; this counts every state EXCEPT `deleted` (AWS keeps fully deleted attachments listed for a while, and counting those never reaches 0 — the first live `fleet.sh down` failed exactly that way)
On failure: retry once after a few minutes (an attachment still `deleting`), then stop — report the count; do not delete any VPC stack while attachments remain
Idempotent: yes (read-only)

### Step 10: read back the TGW's absence
Command:
    aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text
Expect: `None`
Success: the output is `None` — no live TGW named `$TGW_NAME` remains (deleted TGWs can linger in unfiltered describe output; the live-state filter is what makes `None` meaningful)
On failure: retry once (deletion propagates slowly), then stop
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step (build mode):

- Step 3: one live TGW `$TGW_NAME`, `available`, tagged
  `eqo:fleet=$FLEET`.
- Step 5: every fleet VPC (all of `AWS_CLUSTERS` plus
  `$VIP_VPC_NAME`) has exactly one attachment on the fleet TGW, state
  `available`, one private subnet per AZ — `${#AWS_CLUSTERS[@]} + 1`
  attachments.
- Step 7: every route table of every attached VPC routes
  `$FLEET_SUMMARY_CIDR` to the TGW — `routes <n>/<n>` per VPC.
- Step 6: the TGW default route table holds one active `propagated`
  route per attached VPC's CIDR.

Routes can be perfect while security groups drop everything: traffic
over the TGW is proven once clusters exist, by `scripts/aws/verify.sh`
(the control plane to every data-plane API by private IP over the
TGW; member node-to-node NodePorts across VPCs) and by `fleet.sh
sanity`'s node ring.

In teardown mode, Steps 9 and 10 are the verification: zero
attachments, no live TGW named `$TGW_NAME`.

`scripts/aws/tgw.sh status` (read-only) must agree with every row
above.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a read-back disagrees with what `tgw.sh`
  did (a public attachment subnet in a fleet VPC, a route table the
  verb skipped, a missing stack output). Stop; report the step and the
  differing values.
- **flake** — TGW/attachment state transitions exceeding the verb's
  bound, API throttling. Retry the step once, then stop.
- **environment blip** — credentials, the VPC layer incomplete
  (Step 1), a summary route owned by another route target (Step 4's
  refusal — escalate, never replace).

The executor never replaces an occupied summary route (Step 4), and
never deletes a VPC stack while an attachment remains (Step 9).

## Blast radius

- Creates (through tgw.sh): one TGW `$TGW_NAME` (tags `Name`,
  `eqo:fleet`), one attachment per fleet VPC (tags `Name`,
  `eqo:fleet`), one summary route per route table of each attached
  VPC.
- Never touches: a VPC's own routes beyond the `$FLEET_SUMMARY_CIDR`
  route; a route table whose summary route points elsewhere (refused,
  Step 4); any resource not named or tagged for this fleet. A borrowed
  VPC attached by id gets the same attachment and summary route and is
  returned as found at teardown.
- Teardown (Steps 8–10) runs only in teardown mode.

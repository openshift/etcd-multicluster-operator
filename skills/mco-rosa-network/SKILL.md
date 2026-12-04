---
name: mco-rosa-network
description: "Attach the standing ROSA cluster to the fleet network: the ROSA VPC on the fleet Transit Gateway (one subnet per AZ, private preferred, summary-CIDR routes, occupied routes refused), the additive node-SG ingress for the member NodePorts and the VIP (mgmt VPC CIDR only), and the EKS publicAccessCidrs append of the ROSA bastion EIP on every data plane. Detach/revert are the teardown procedure. CI equivalent: scripts/openshift/network.sh."
---

# OpenShift network layer (TGW attach, node-SG ingress, API allowlist)

Wires the standing ROSA cluster into the fleet's network. Three
openings, all additive, all reverted by the teardown steps:

1. **TGW attach** — the ROSA VPC (`$ROSA_VPC`, from the OpenShift
   site binding) attaches to the fleet TGW the same way every fleet
   VPC does (`mco-aws-tgw`'s mechanics, delegated to
   `scripts/aws/tgw.sh` in the CI verb — one path, any VPC id
   attaches the same way): one subnet per AZ, private preferred, and
   the fleet summary CIDR routed to the TGW in every ROSA route
   table, refusing to replace a route that is already occupied.
2. **Node-SG ingress** — the ROSA nodes' Red Hat-managed security
   group (`$ROSA_NODE_SG`) admits tcp/2379 (the VIP port: the pilot's
   single external quorum is the first on the VIP host, so it takes
   the range's first port) and the fleet NodePort range, from the
   **mgmt VPC CIDR only** (`VPC_CIDR[mgmt]`, derived from the fleet
   shape — narrower than the fleet's own summary-CIDR convention:
   only mgmt's control operator and consumer pods need in).
3. **publicAccessCidrs append** — the ROSA control operator reaches
   the EKS data planes' public API endpoints through the ROSA VPC's
   NAT instance, so its EIP (`$ROSA_BASTION_EIP`) is APPENDED to
   every data plane's allowlist; every existing entry belongs to
   another network and is preserved.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values it relies on: `TGW_NAME`, `FLEET_SUMMARY_CIDR`,
  `DATA_PLANES`, `NODEPORT_RANGE_START`, `NODEPORT_RANGE_END`,
  `VPC_CIDR` (the mgmt member's /16 — the node-SG opening's scope).
- OpenShift site binding: `ROSA_VPC`, `ROSA_NODE_SG`,
  `ROSA_BASTION_EIP`.
- State: none (this layer writes no state files).

## Preconditions

The fleet network must stand: the TGW `$TGW_NAME` exists and is
available (Step 1 reads it back), and `mco-rosa-preflight` has passed
(in particular Step 4 found no `OCCUPIED` summary route in the ROSA
VPC — this layer refuses to replace one). A failed precondition
stops the skill before the first create.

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

### Step 1: resolve the fleet TGW
Command:
    aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query '[TransitGateways[0].TransitGatewayId,TransitGateways[0].State]' --output text
Expect: one line: `tgw-0xxxxxxxxx available` (or `pending` on a build in flight)
Success: a `tgw-` id prints with state `available` — the ROSA VPC attaches to THIS TGW; `None` means the fleet network layer is absent
On failure: stop — run `mco-aws-tgw` first
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/tgw.sh` `require_tgw`

### Step 2: attach the ROSA VPC (one subnet per AZ, private preferred)
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    att="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$ROSA_VPC" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
      --query 'TransitGatewayVpcAttachments[0].TransitGatewayAttachmentId' --output text)"
    if [ -z "$att" ] || [ "$att" = None ]; then
      main="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=vpc-id,Values=$ROSA_VPC" "Name=association.main,Values=true" \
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
                 --filters "Name=vpc-id,Values=$ROSA_VPC" --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text)
      att="$(aws ec2 create-transit-gateway-vpc-attachment --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --transit-gateway-id "$tgw" --vpc-id "$ROSA_VPC" --subnet-ids "${pick[@]}" \
        --options DnsSupport=enable \
        --tag-specifications "ResourceType=transit-gateway-attachment,Tags=[{Key=Name,Value=$FLEET-$ROSA_VPC},{Key=eqo:fleet,Value=$FLEET}]" \
        --query 'TransitGatewayVpcAttachment.TransitGatewayAttachmentId' --output text)"
      echo "created attachment $att (${pick[*]})"
    else
      echo "attachment $att exists"
    fi
    state=""
    for i in $(seq 1 60); do
      state="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --transit-gateway-attachment-ids "$att" --query 'TransitGatewayVpcAttachments[0].State' --output text)"
      [ "$state" = available ] && break
      sleep 10
    done
    echo "$att $state"
Expect: `created attachment tgw-attach-0xxxxxxxxx (subnet-0xxx ...)` (or `attachment ... exists`), then `tgw-attach-0xxxxxxxxx available` (about a minute; bounded: 60 tries x 10s)
Success: the ROSA VPC's attachment reads `available`, and a created attachment used one subnet per AZ — private subnets preferred (a subnet is public when its route table — explicit association, else the VPC main table — has an igw- route); the ROSA VPC is a foreign VPC attached by id, and the attachment is tagged `eqo:fleet=$FLEET` the way every fleet attachment is
On failure: retry once (attachment creation is occasionally throttled), then stop
Idempotent: yes (an existing live attachment is reused, not duplicated)
CI equivalent: `scripts/openshift/network.sh attach` (delegating to `scripts/aws/tgw.sh attach`)

### Step 3: route the fleet summary CIDR in every ROSA route table (refuse occupied routes)
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                   --filters "Name=vpc-id,Values=$ROSA_VPC" --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'); do
      cur="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
        --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].[TransitGatewayId || GatewayId || InstanceId || NatGatewayId || VpcPeeringConnectionId || NetworkInterfaceId]" --output text)"
      if [ "$cur" = "$tgw" ]; then
        echo "ok $rtb (already)"
      elif [ -n "$cur" ] && [ "$cur" != None ]; then
        echo "REFUSING $rtb: $FLEET_SUMMARY_CIDR already routes to $cur"
      else
        aws ec2 create-route --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-id "$rtb" \
          --destination-cidr-block "$FLEET_SUMMARY_CIDR" --transit-gateway-id "$tgw" >/dev/null
        echo "routed $rtb $FLEET_SUMMARY_CIDR -> $tgw"
      fi
    done
Expect: one line per route table of the ROSA VPC: `ok (already)`, `routed`, or `REFUSING`
Success: every route table of `$ROSA_VPC` routes `$FLEET_SUMMARY_CIDR` to the fleet TGW and no `REFUSING` line prints — the ROSA VPC's own routes to its local subnets are never touched, only the summary CIDR is added
On failure: stop — a `REFUSING` line means another network owns the summary route in that table; report the table and the target (the preflight's `OCCUPIED` check should have caught this)
Idempotent: yes (an equal route is skipped)
CI equivalent: `scripts/openshift/network.sh attach` (its route half)

### Step 4: open the ROSA node SG for the member NodePorts and the VIP
Command:
    cidr="${VPC_CIDR[mgmt]}"
    for spec in 2379 "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
      have="$(aws ec2 describe-security-groups --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --group-ids "$ROSA_NODE_SG" --output json \
        | jq -r --arg p "$spec" --arg c "$cidr" \
          '[.SecurityGroups[0].IpPermissions[] | select(.FromPort==($p|split("-")[0]|tonumber) and .ToPort==($p|split("-")[-1]|tonumber)) | .IpRanges[] | select(.CidrIp==$c)] | length')"
      if [ "$have" = 0 ]; then
        aws ec2 authorize-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --group-id "$ROSA_NODE_SG" --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null
        echo "SG $ROSA_NODE_SG: added tcp/$spec from $cidr"
      else
        echo "SG $ROSA_NODE_SG: tcp/$spec from $cidr (already)"
      fi
    done
Expect: two lines, one per port spec (`2379` and the NodePort range), each `(added)` or `(already)`
Success: the Red Hat-managed node SG admits tcp/2379 and tcp/$NODEPORT_RANGE_START-$NODEPORT_RANGE_END from the mgmt VPC's /16 only — the mgmt control operator's and consumer pods' path to the member NodePorts and the VIP over the TGW; the SG's Red Hat-owned rules are never read or touched, only these two additive rules exist because of this layer
On failure: stop — report the spec and the authorize error
Idempotent: yes (an equal rule is skipped)
CI equivalent: `scripts/openshift/network.sh up` (its SG half)

### Step 5: append the ROSA bastion EIP to the data planes' API allowlists
Command:
    for dp in "${DATA_PLANES[@]}"; do
      cur="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
        --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
      if [[ ",$cur," == *",$ROSA_BASTION_EIP/32,"* ]]; then
        echo "$dp: $ROSA_BASTION_EIP/32 already in publicAccessCidrs"
        continue
      fi
      aws eks update-cluster-config --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
        --resources-vpc-config "publicAccessCidrs=[$cur,$ROSA_BASTION_EIP/32]" >/dev/null
      now=""
      for i in $(seq 1 30); do
        now="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
          --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
        [[ ",$now," == *",$ROSA_BASTION_EIP/32,"* ]] && break
        sleep 10
      done
      echo "$dp: $now"
    done
Expect: per data plane, either `already in publicAccessCidrs` or the converged comma-joined CIDR list (the update takes a minute or two; bounded: 30 tries x 10s)
Success: every data plane's `publicAccessCidrs` still contains every entry it had before (APPEND ONLY — each belongs to another network) plus `$ROSA_BASTION_EIP/32` — the ROSA control operator's path to the planes' public API endpoints through the ROSA VPC's NAT instance
On failure: retry once (the update can briefly read stale), then stop — never re-issue the update with a hand-typed list; re-derive `cur` and re-run
Idempotent: yes (an already-present EIP is skipped)
CI equivalent: `scripts/openshift/network.sh up` (its publicAccessCidrs half)

### Teardown (run ONLY with --mode teardown)

Reverts the three openings. The TGW detachment returns a borrowed
VPC (one attached by id, outside the fleet's stacks) as found: its
summary route is removed, nothing else in the ROSA VPC is touched.

### Step 6: revoke the node-SG ingress rules
Command:
    cidr="${VPC_CIDR[mgmt]}"
    for spec in 2379 "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
      aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --group-id "$ROSA_NODE_SG" --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null 2>&1 || true
    done
    aws ec2 describe-security-groups --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --group-ids "$ROSA_NODE_SG" --output json \
      | jq -r --arg c "$cidr" '[.SecurityGroups[0].IpPermissions[] | .IpRanges[]? | select(.CidrIp==$c)] | length'
Expect: a number (the count of remaining ingress CIDR entries from the mgmt VPC in the node SG)
Success: the count is `0` — exactly the two rules this layer added are gone; the Red Hat-owned rules are untouched (the revoke names the exact protocol/port/CIDR triple, never a rule id it did not read first)
On failure: stop — report the remaining count and the spec
Idempotent: yes (an absent rule is a no-op)
CI equivalent: `scripts/openshift/network.sh down` (its SG half)

### Step 7: remove the ROSA bastion EIP from the data planes' API allowlists
Command:
    for dp in "${DATA_PLANES[@]}"; do
      cur="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
        --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
      if [[ ",$cur," == *",$ROSA_BASTION_EIP/32,"* ]]; then
        cur="${cur/,$ROSA_BASTION_EIP\/32/}"
        cur="${cur/$ROSA_BASTION_EIP\/32,/}"
        aws eks update-cluster-config --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
          --resources-vpc-config "publicAccessCidrs=[$cur]" >/dev/null
        for i in $(seq 1 30); do
          now="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
            --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
          [[ ",$now," != *",$ROSA_BASTION_EIP/32,"* ]] && break
          sleep 10
        done
        echo "$dp: removed $ROSA_BASTION_EIP/32"
      else
        echo "$dp: $ROSA_BASTION_EIP/32 not present"
      fi
    done
Expect: per data plane, one `removed` or `not present` line
Success: re-querying every data plane's `publicAccessCidrs` no longer contains `$ROSA_BASTION_EIP/32` and still contains every foreign entry — only the appended `/32` is removed, by exact string, never by rebuilding the list from scratch
On failure: stop — report the plane and the list read back
Idempotent: yes (an absent EIP is a no-op)
CI equivalent: `scripts/openshift/network.sh down` (its publicAccessCidrs half)

### Step 8: remove the summary routes and detach the ROSA VPC from the TGW
Command:
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                   --filters "Name=vpc-id,Values=$ROSA_VPC" --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'); do
      cur="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
        --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].TransitGatewayId" --output text)"
      if [ "$cur" = "$tgw" ]; then
        aws ec2 delete-route --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --route-table-id "$rtb" --destination-cidr-block "$FLEET_SUMMARY_CIDR" >/dev/null
        echo "$rtb: summary route removed"
      fi
    done
    att="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$ROSA_VPC" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
      --query 'TransitGatewayVpcAttachments[0].TransitGatewayAttachmentId' --output text)"
    if [ -z "$att" ] || [ "$att" = None ]; then
      echo "not attached"
    else
      aws ec2 delete-transit-gateway-vpc-attachment --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --transit-gateway-attachment-id "$att" >/dev/null
      state=""
      for i in $(seq 1 60); do
        state="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --transit-gateway-attachment-ids "$att" --query 'TransitGatewayVpcAttachments[0].State' --output text 2>/dev/null || true)"
        case "$state" in deleted|None|"") break ;; esac
        sleep 10
      done
      echo "attachment $att: $state"
    fi
Expect: one `summary route removed` line per route table that held it, then `not attached` or `attachment tgw-attach-0xxxxxxxxx: deleted` (bounded: 60 tries x 10s)
Success: the ROSA VPC's summary routes are gone before the attachment deletion was issued, and the attachment reads `deleted` — a route left pointing at a detached TGW blackholes the destination silently, and a later TGW delete refuses (`IncorrectState: non-deleted VPC Attachments`) until every attachment is fully `deleted`
On failure: stop — report the attachment id and its last state
Idempotent: yes (absent routes and attachments are skipped)
CI equivalent: `scripts/openshift/network.sh detach` (delegating to `scripts/aws/tgw.sh detach`)

## Verification

The converged end state, re-queried after the last step (re-run the
cited steps' queries; every line must hold):

- Step 2: an `available` TGW attachment for `$ROSA_VPC` on the fleet
  TGW, one subnet per AZ.
- Step 3: every route table of `$ROSA_VPC` routes
  `$FLEET_SUMMARY_CIDR` to the fleet TGW; no `REFUSING` line.
- Step 4: the node SG `$ROSA_NODE_SG` admits tcp/2379 and the whole
  NodePort range from `${VPC_CIDR[mgmt]}` (two additive rules, the
  Red Hat-owned rules untouched beside them).
- Step 5: every data plane's `publicAccessCidrs` contains
  `$ROSA_BASTION_EIP/32` plus every pre-existing entry.

`scripts/openshift/network.sh up` re-run must print `already` for
every opening (the layer is converged).

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test).
- **harness-shape defect** — the skill and `network.sh` disagree
  (e.g. a port spec or CIDR derivation that does not match the
  layer's). Stop; report the step and the differing value. A
  `REFUSING`/`OCCUPIED` summary route in the ROSA VPC is ALSO a
  stop-and-report: it means the ROSA VPC routes the fleet's summary
  CIDR to something of its own — never replace it.
- **flake** — EC2/EKS throttling or a status read-back that lags the
  update (Step 5's converge loop exists for exactly that). Retry the
  read-back step once, then stop.
- **environment blip** — expired credentials; the fleet TGW absent
  (Step 1 — the fleet network layer is down); the ROSA VPC or node
  SG id in the binding no longer matching the live cluster (report
  with the Step 1/4 evidence).

The executor never deletes a security-group rule, route or
attachment this skill did not create, and never edits an allowlist
entry that is not `$ROSA_BASTION_EIP/32`.

## Blast radius

- Creates: ONE TGW attachment for `$ROSA_VPC` (tagged
  `eqo:fleet=$FLEET`, named `$FLEET-$ROSA_VPC`), one summary route
  per ROSA route table, TWO additive ingress rules on the Red
  Hat-managed node SG (`$ROSA_NODE_SG`: tcp/2379 and the NodePort
  range, from the mgmt VPC CIDR only), one appended `/32` per data
  plane's `publicAccessCidrs`.
- Never touches: the ROSA cluster itself, the ROSA VPC's own subnets
  and its Red Hat-owned route-table entries and node-SG rules (the
  revoke in Step 6 names the exact protocol/port/CIDR triple this
  layer added), the managed NLB, the `rosa-vpc`/`bastion` CFN stacks,
  the fleet's own VPCs/stacks, and every foreign
  `publicAccessCidrs` entry (append-only, remove-only-ours). No
  `--all`, no pattern deletes: every revoke, route and attachment
  operation names an exact id or triple.
- Teardown steps run only in teardown mode.

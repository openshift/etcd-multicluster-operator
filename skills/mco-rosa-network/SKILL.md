---
name: mco-rosa-network
description: "Attach the ROSA cluster to the fleet network with scripts/openshift/network.sh: attach (delegating to scripts/aws/tgw.sh — the ROSA VPC on the fleet Transit Gateway, one subnet per AZ, private preferred, the summary CIDR routed in every route table, an occupied route refused) and up (the additive node-SG ingress for the member NodePorts and the VIP from the control VPC's CIDR only, and the append of the ROSA bastion EIP to every EKS data plane's publicAccessCidrs) — each followed by live read-backs of the attachment, routes, rules and allowlists. Teardown runs network.sh down (revert both openings) and detach (routes, then the attachment), with read-backs proving each is gone."
---

# OpenShift network layer (TGW attach, node-SG ingress, API allowlist)

Wires the ROSA cluster into the fleet's network with three additive
openings, all reverted by the teardown steps:

1. **TGW attach** (`network.sh attach`, which runs `scripts/aws/tgw.sh
   attach <vpc-id>` — one path, any VPC id attaches the way every fleet
   VPC does): one subnet per AZ, private preferred, and the fleet
   summary CIDR routed to the TGW in every ROSA route table; a route
   already occupied by another target is refused, never replaced.
2. **Node-SG ingress** (`network.sh up`): the ROSA nodes' Red
   Hat-managed security group admits tcp/2379 (the VIP port: the
   pilot's single external quorum is the first on the VIP host) and the
   fleet NodePort range, from the **control VPC's CIDR only** — the EKS
   control member's `VPC_CIDR[mgmt]`, or `ROSA_MGMT_CIDR` on a
   mgmt-less shape with a created control cluster (lib.sh's
   `MGMT_CIDR`).
3. **publicAccessCidrs append** (`network.sh up`): the ROSA control
   operator reaches the EKS data planes' public API endpoints through
   the ROSA VPC's NAT instance, so its EIP is APPENDED to every data
   plane's allowlist; every existing entry belongs to another network.

The verbs act on the ACTIVE cluster: the standing cluster named by the
OpenShift site binding, or the created cluster `cluster.env` points at
when the binding's `ROSA_CLUSTER_ID` is empty. The read-backs derive
the same fields the same way.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values: `TGW_NAME`, `FLEET_SUMMARY_CIDR`, `DATA_PLANES`,
  `NODEPORT_RANGE_START`, `NODEPORT_RANGE_END`, `VPC_CIDR`, and
  `ROSA_MGMT_CIDR` (`scripts/openshift/params.env`).
- The active cluster's `ROSA_VPC`, `ROSA_NODE_SG`, `ROSA_BASTION_EIP`:
  the OpenShift site binding, or `$AWS_STATE_DIR/rosa/cluster.env`.
- **Mixed fleet (#9 C3c): this layer runs ONCE PER RECORD.** The skill
  acts on the ACTIVE record only — the seam pointer
  (`cp cluster-<role>.env cluster.env`) selects the cluster. `mco-rosa-launch`
  part B's Dataplane waits (the control cluster reaching every EKS
  plane's public endpoint, the publicAccessCidrs append) require this
  layer for the CONTROL record too.
- State: none written.

## Preconditions

The fleet network must stand: the TGW `$TGW_NAME` exists and is
available (Step 1), and `mco-rosa-preflight` has passed (no `OCCUPIED`
summary route in the ROSA VPC — the attach refuses to replace one).
`network.sh up` reads every data plane's live allowlist, so the EKS
data planes must be ACTIVE. A failed precondition stops the skill
before the first change.

## Procedure

### Step 0: confirm BOTH bindings are loaded (AWS fleet + OpenShift site)
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the logged-in OpenShift user
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and the oc line prints a user name — the OpenShift binding rides the AWS one (the context `$ROSA_CONTEXT` in `~/.kube/config` IS the binding, the way `scripts/openshift/lib.sh` exports KUBECONFIG and pins oc to it)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"; source scripts/openshift/site.env` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: resolve the fleet TGW
Command:
    aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query '[TransitGateways[0].TransitGatewayId,TransitGateways[0].State]' --output text
Expect: one line: `tgw-0xxxxxxxxx available` (or `pending` on a build in flight)
Success: a `tgw-` id prints with state `available` — the ROSA VPC attaches to THIS TGW; `None` means the fleet network layer is absent
On failure: stop — run `mco-aws-tgw` first
Idempotent: yes (read-only)

### Step 2: attach the ROSA VPC and route the summary CIDR
Command:
    scripts/openshift/network.sh attach
Expect: on stderr `[tgw.sh] AWS identity: <arn> (<region>)`, then `[tgw.sh] <vpc-id> (<name>): attachment tgw-attach-… (subnet-… …); waiting` (or `… attachment tgw-attach-… exists`), then one `[tgw.sh] <vpc-id> (<name>): rtb-… <summary-cidr> -> tgw-…` line per route table that lacked the route (none on a re-run); about a minute, the verb waits up to 600 s for `available`
Success: the run ends without a `FAIL:` line; Steps 3–4 prove the attachment and routes by independent read-backs
On failure: retry once (attachment creation is occasionally throttled), then stop — `FAIL: rtb-… already routes <cidr> to <target> — refusing to replace it` means another network owns the summary route in that table: escalate: `SOP-ESCALATE: ROSA route table <rtb> routes the fleet summary CIDR to <target> — never replaced`
Idempotent: yes (a live attachment is reused, an equal route skipped)

### Step 3: read back the attachment (state, one subnet per AZ, tag)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then vpc="$ROSA_VPC"; else vpc="$(sed -n 's/^ROSA_VPC=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" --query 'TransitGateways[0].TransitGatewayId' --output text)"
    aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
      --query "TransitGatewayVpcAttachments[0].[TransitGatewayAttachmentId,State,Tags[?Key=='eqo:fleet'].Value | [0]]" --output text
    subs="$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=transit-gateway-id,Values=$tgw" "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying" --query 'TransitGatewayVpcAttachments[0].SubnetIds' --output text)"
    aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" --subnet-ids $subs --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text
Expect: `tgw-attach-0xxxxxxxxx available <fleet>`, then one `subnet-… <az>` line per attached subnet
Success: the ROSA VPC's attachment is `available` on the fleet TGW, tagged `eqo:fleet=$FLEET` like every fleet attachment, and its subnets sit in distinct AZs (one per AZ)
On failure: stop — report the attachment id and state
Idempotent: yes (read-only)

### Step 4: read back the summary route in every ROSA route table
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then vpc="$ROSA_VPC"; else vpc="$(sed -n 's/^ROSA_VPC=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=vpc-id,Values=$vpc" --query 'RouteTables[].RouteTableId' --output text); do
      printf '%s %s\n' "$rtb" "$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].TransitGatewayId" --output text)"
    done
Expect: one `rtb-… tgw-…` line per route table of the ROSA VPC
Success: every route table routes `$FLEET_SUMMARY_CIDR` to the Step 1 TGW — the ROSA VPC's routes to its own subnets are more specific and untouched
On failure: stop — a `None` names a table the verb did not route; report it
Idempotent: yes (read-only)

### Step 5: open the node SG and append the bastion EIP to the data planes' allowlists
Command:
    scripts/openshift/network.sh up
Expect: on stderr two node-SG lines — `[network.sh] SG <sg>: allowed tcp/<spec> from <control-cidr>` or `[network.sh] SG <sg> already allows <spec> from <control-cidr>`, for `2379` and the NodePort range — then per data plane `[network.sh] <dp>: appending <eip>/32 to publicAccessCidrs` (or `… already in publicAccessCidrs`), then per data plane `[network.sh] ready: <dp> publicAccessCidrs includes <eip>/32` (EKS applies each update in a minute or two; the planes update in parallel)
Success: the run ends with one `ready:` line per data plane and no `FAIL:` line; Steps 6–7 prove the rules and allowlists by independent read-backs
On failure: retry once (an EKS update can briefly read stale), then stop — never re-issue an allowlist update by hand
Idempotent: yes (an equal rule and a present EIP are skipped)

### Step 6: read back the node-SG ingress rules
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "$c" ]; then cidr="${VPC_CIDR[mgmt]}"; else cidr="$(sed -n 's/^ROSA_MGMT_CIDR=//p' scripts/openshift/params.env)"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then sg="$ROSA_NODE_SG"; else sg="$(sed -n 's/^ROSA_NODE_SG=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    echo "control CIDR: $cidr"
    aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=group-id,Values=$sg" \
      --query "SecurityGroupRules[?to_string(IsEgress)=='false' && CidrIpv4=='$cidr'].[IpProtocol,FromPort,ToPort,SecurityGroupRuleId]" --output text
Expect: `control CIDR: <cidr>`, then `tcp 2379 2379 sgr-…` and `tcp <nodeport-start> <nodeport-end> sgr-…`
Success: the node SG admits tcp/2379 and the whole NodePort range from the control VPC's CIDR — the control operator's and consumer pods' path to the member NodePorts and the VIP over the TGW; on a created control cluster's own node SG (whose VPC IS the control CIDR) further Red Hat-owned lines from that CIDR may appear and are left alone
On failure: stop — report the missing triple
Idempotent: yes (read-only)

### Step 7: read back every data plane's allowlist
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then eip="$ROSA_BASTION_EIP"; else eip="$(sed -n 's/^ROSA_BASTION_EIP=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    echo "bastion EIP: $eip/32"
    for dp in "${DATA_PLANES[@]}"; do
      printf '%s: %s\n' "$dp" "$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text)"
    done
Expect: `bastion EIP: <eip>/32`, then one `<dp>: <cidr> <cidr> …` line per data plane
Success: every data plane's `publicAccessCidrs` contains `<eip>/32` beside its other entries — the ROSA control operator's path to the planes' public API endpoints (the verb appends to the live list it just read, so no entry is dropped)
On failure: retry once (the read can lag the update), then stop — report the plane and its list
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

Reverts the three openings, the openings first and the TGW last: a
route left pointing at a detached TGW blackholes the destination
silently, and the verb removes the routes before it deletes the
attachment. A borrowed VPC (attached by id, outside the fleet's
stacks) is returned as found — only the summary routes and the
attachment go. The operator's egress IP must stay in every data
plane's API allowlist throughout (the revert reads and rewrites each
plane's list).

### Step 8: revoke the node-SG rules and remove the EIP from the allowlists
Command:
    scripts/openshift/network.sh down
Expect: on stderr per data plane that carried it `[network.sh] <dp>: removing <eip>/32 from publicAccessCidrs`, then per data plane `[network.sh] ready: <dp> publicAccessCidrs lacks <eip>/32` (the two node-SG revokes print nothing)
Success: the run ends with one `ready: … lacks …` line per data plane; Steps 9–10 prove both reverts by independent read-backs (the revokes are silent)
On failure: stop — report the plane; never rebuild an allowlist from scratch
Idempotent: yes (absent rules and EIPs are no-ops)

### Step 9: read back the node SG (the two triples gone)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "$c" ]; then cidr="${VPC_CIDR[mgmt]}"; else cidr="$(sed -n 's/^ROSA_MGMT_CIDR=//p' scripts/openshift/params.env)"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then sg="$ROSA_NODE_SG"; else sg="$(sed -n 's/^ROSA_NODE_SG=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=group-id,Values=$sg" \
      --query "SecurityGroupRules[?to_string(IsEgress)=='false' && CidrIpv4=='$cidr'].[IpProtocol,FromPort,ToPort,SecurityGroupRuleId]" --output text
Expect: no output on a standing cluster (on a created control cluster's own SG, only Red Hat-owned lines)
Success: neither `tcp 2379 2379` nor `tcp <nodeport-start> <nodeport-end>` from the control CIDR remains — the revoke named the exact protocol/port/CIDR triples, the Red Hat-owned rules are untouched
On failure: stop — report the remaining triple
Idempotent: yes (read-only)

### Step 10: read back every data plane's allowlist (the EIP gone)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then eip="$ROSA_BASTION_EIP"; else eip="$(sed -n 's/^ROSA_BASTION_EIP=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    echo "bastion EIP: $eip/32"
    for dp in "${DATA_PLANES[@]}"; do
      printf '%s: %s\n' "$dp" "$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text)"
    done
Expect: `bastion EIP: <eip>/32`, then one `<dp>: <cidr> …` line per data plane
Success: no data plane's list contains `<eip>/32`, and each still carries its foreign entries — only the appended `/32` was removed, by exact string
On failure: stop — report the plane and its list
Idempotent: yes (read-only)

### Step 11: remove the summary routes and detach the ROSA VPC from the TGW
Command:
    scripts/openshift/network.sh detach
Expect: on stderr `[tgw.sh] AWS identity: <arn> (<region>)`, one `[tgw.sh] <vpc-id> (<name>): rtb-… route removed` line per route table that held the summary route, then `[tgw.sh] <vpc-id> (<name>): deleting attachment tgw-attach-…` (or `… not attached`); the verb waits up to 600 s for the attachment to read `deleted`
Success: the run ends without a `FAIL:` line; Step 12 proves the routes and the attachment are gone
On failure: retry once (the attachment delete lags), then stop — report the attachment id and its last state
Idempotent: yes (absent routes and attachments are skipped)

### Step 12: read back the detach (no summary route, no live attachment)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then vpc="$ROSA_VPC"; else vpc="$(sed -n 's/^ROSA_VPC=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=vpc-id,Values=$vpc" "Name=route.destination-cidr-block,Values=$FLEET_SUMMARY_CIDR" --query 'RouteTables[].RouteTableId' --output text
    aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying,deleting" --query 'TransitGatewayVpcAttachments[].[TransitGatewayAttachmentId,State]' --output text
Expect: no output from either query
Success: no ROSA route table still routes the fleet summary CIDR and no attachment of the ROSA VPC is live or still deleting — a later TGW delete refuses (`IncorrectState: non-deleted VPC Attachments`) until every attachment reads `deleted`
On failure: retry once, then stop — report the remaining table or attachment
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last build step:

- Step 3: an `available`, `eqo:fleet`-tagged TGW attachment for the
  ROSA VPC on the fleet TGW, one subnet per AZ.
- Step 4: every ROSA route table routes `$FLEET_SUMMARY_CIDR` to the
  fleet TGW.
- Step 6: the node SG admits tcp/2379 and the NodePort range from the
  control VPC's CIDR (two additive rules, the Red Hat-owned rules
  untouched beside them).
- Step 7: every data plane's `publicAccessCidrs` contains the bastion
  EIP `/32` plus every pre-existing entry.

A re-run of Steps 2 and 5 logs `exists`/`already` for every opening
(the layer is converged). After teardown, Steps 9, 10 and 12 read
every opening gone.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test).
- **harness-shape defect** — a read-back that disagrees with what the
  verb logged, or a CIDR/port derivation that differs from
  `scripts/openshift/lib.sh` (`MGMT_CIDR`). Stop; report the step and
  the value. An occupied summary route in the ROSA VPC (Step 2's
  refusal) is also stop-and-report: the ROSA VPC routes the fleet's
  summary CIDR to something of its own — never replace it.
- **flake** — EC2/EKS throttling or a status read that lags an update.
  Retry once, then stop.
- **environment blip** — expired credentials; the fleet TGW absent
  (Step 1); the ROSA VPC, node SG or EIP in the binding or record no
  longer matching the live cluster (the revokes become silent no-ops
  — the read-backs are the evidence, report them); the operator's
  egress IP missing from a data plane's allowlist (the EKS reads fail).

The executor never deletes a security-group rule, route or attachment
this skill did not create, and never edits an allowlist entry that is
not the bastion EIP `/32`.

## Blast radius

- Creates: ONE TGW attachment for the ROSA VPC (tagged
  `eqo:fleet=$FLEET`, named `$FLEET-<vpc-id>`), one summary route per
  ROSA route table, TWO additive ingress rules on the Red Hat-managed
  node SG (tcp/2379 and the NodePort range, from the control VPC's
  CIDR only), one appended `/32` per data plane's `publicAccessCidrs`.
- Never touches: the ROSA cluster itself, the ROSA VPC's own subnets
  and its Red Hat-owned route-table entries and node-SG rules (the
  revoke names the exact protocol/port/CIDR triples this layer
  added), the managed NLB, the `rosa-vpc`/`bastion` CFN stacks, the
  fleet's own VPCs/stacks, and every foreign `publicAccessCidrs` entry
  (append-only, remove-only-ours). No `--all`, no pattern deletes.
- Teardown steps run only in teardown mode.

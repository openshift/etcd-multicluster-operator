---
name: mco-aws-eks-cluster
description: "Build the fleet's EKS Auto Mode clusters: the control member (mgmt, when the shape has one) first, then every data plane in parallel, each in its own VPC on its three private subnets — render the eksctl config, create, kubeconfig, public-endpoint allowlist sync, cluster SG rules, the data planes' node access entry and dynamic member NodePool, with ACTIVE/nodepool/allowlist read-backs. A mgmt-optional shape (no control member) skips the control-member steps. Rebuild-one-plane runbook: references/selective-rebuild.md. CI equivalent: scripts/aws/clusters.sh."
---

# Fleet EKS clusters (control member + data planes)

Creates one EKS Auto Mode cluster per fleet member, named `$FLEET-<c>`,
in that member's VPC (built by `mco-aws-vpc`) on its three private
subnets, private + allowlisted-public API endpoint, access entries only
(no aws-auth). The **control member** — the member of `AWS_CLUSTERS`
not listed in `DATA_PLANES` — is created first and keeps Auto Mode's
built-in `general-purpose` and `system` node pools. Every **data
plane** runs no built-in pools: it gets the `eqo-member` NodeClass (all
three private subnets, the cluster security group) and ONE dynamic,
uninned `eqo-member` NodePool (`$MEMBER_DYNAMIC_POOL`), so the plane
scales from zero — a pending member pod is what makes Karpenter launch
a node. Kubeconfig contexts `$FLEET-<c>` go to the binding's state dir
(`$AWS_STATE_DIR/kubeconfig`), separate from the kind harness.

**MgMt-optional shape (D2a, ADR-0047):** when `AWS_CLUSTERS` carries
no member outside `DATA_PLANES`, the fleet has NO EKS control member —
its control plane is an external cluster (the mixed shape's ROSA
control cluster). The control-member steps (4–10) then each print
their skip line and do nothing; the data-plane steps are the whole
layer. The standing shape (a `mgmt` member present) runs every
step exactly as before.

A role parameter covers the two shapes: the control steps run once for
the control member; the data-plane steps loop `DATA_PLANES` and may
create the planes in parallel (one background `eksctl create` per
plane, all waited) because every later step verifies EVERY plane by
read-back — a partially created layer cannot pass.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `VPC_CIDR`, `VIP_VPC_NAME`, `EKS_VERSION`, `EKS_CLUSTER_ROLE`,
  `EKS_NODE_ROLE`, `EKS_ADMIN_CIDRS`, `FLEET_SUMMARY_CIDR`,
  `CLUSTER_SG_API_PORT`, `NODEPORT_RANGE_START`, `NODEPORT_RANGE_END`,
  `MEMBER_DYNAMIC_POOL`, `MEMBER_DYNAMIC_MAX_NODES`,
  `MEMBER_INSTANCE_TYPE`, `MEMBER_INSTANCE_TYPES`, `MEMBER_EXPIRE_AFTER`.
  Per-plane member type (#71): `MEMBER_INSTANCE_TYPES` is an optional
  list aligned with `DATA_PLANES` (one type per data plane, same order);
  unset, every plane takes the single `MEMBER_INSTANCE_TYPE`. The mixed
  amd64 + Graviton witness (`harness/aws/e2e/mixed-arch.sh`) needs the
  split — e.g. dp1–dp3 `i4i.large`, dp4 `i8g.large`, all local NVMe — set
  in the binding or `params.env`; a sequential leg that flips every plane
  to one type composes with it. Only data-plane member NodePools read it:
  the bastions stay `BASTION_INSTANCE_TYPE`, the control member runs
  Auto Mode's built-in pools.
- State: writes `$AWS_STATE_DIR/eksctl-<c>.yaml` (the rendered config,
  audit trail) and `$AWS_STATE_DIR/kubeconfig` (the fleet contexts;
  also read by every later kubectl step). Consumes the VPC/bastion
  stack outputs by read-only query.

## Preconditions

The network (`mco-aws-vpc`) and Transit Gateway (`mco-aws-tgw`) layers
must be complete: every fleet VPC stack exists with its outputs, and
every route table routes the fleet summary CIDR to the TGW (the
clusters' cross-VPC API paths ride it). Steps 1–2 are those checks; a
failed precondition stops the skill before the first create.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: prove the network layer is complete
Command:
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0]]" --output text
    done
Expect: one line per fleet VPC: `<fleet>-<c>-vpc  CREATE_COMPLETE  vpc-0xxxxxxxxx`
Success: one line for every member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME`, each `CREATE_COMPLETE` or `UPDATE_COMPLETE`, each with a `vpc-` id — the cluster config consumes these stacks' `VpcId` and `PrivateSubnetIds` outputs
On failure: stop — run `mco-aws-vpc` first
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/network.sh status`

### Step 2: prove the TGW layer is complete (summary routes)
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
      total=0; ok=0
      for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                     --filters "Name=vpc-id,Values=$vpc" --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'); do
        total=$((total + 1))
        cur="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
          --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].TransitGatewayId" --output text)"
        [ "$cur" != None ] && [ -n "$cur" ] && ok=$((ok + 1))
      done
      echo "$c: summary route in $ok/$total route tables"
    done
Expect: one line per cluster member: `<c>: summary route in <n>/<n> route tables`
Success: every member reports `<n>/<n>` — mgmt reaches the data-plane API endpoints and the operators' cross-VPC paths ride these routes
On failure: stop — run `mco-aws-tgw` first
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/tgw.sh status` (its ROUTES column)

### Step 3: prove the Auto Mode roles exist
Command:
    for role in "$EKS_CLUSTER_ROLE" "$EKS_NODE_ROLE"; do
      aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$role" --query 'Role.RoleName' --output text
    done
Expect: two lines, each the role name just queried
Success: both role names print with no `NoSuchEntity` error — the control cluster's config references the cluster role via `iam.serviceRoleARN`, and the NodeClass gives data-plane nodes the node role
On failure: stop — eksctl would create duplicate account-level roles; the account's standard Auto Mode roles must exist first
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/preflight.sh` iam checks

### Step 4: render the control member's eksctl config
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
      exit 0
    fi
    echo "control member: $c"
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    vs="$FLEET-$c-vpc"
    vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
      --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
    want="$EKS_ADMIN_CIDRS"
    for m in "${AWS_CLUSTERS[@]}"; do
      ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$m-bastion" \
        --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text 2>/dev/null || true)"
      [ -n "$ip" ] && [ "$ip" != None ] && want+=" $ip/32"
    done
    want="$(printf '%s\n' $want | tr ',' ' ' | tr -s '[:space:]' '\n' | sort -u | paste -sd, -)"
    cidr=""
    for i in $(echo "$want" | tr ',' ' '); do cidr+="    - $i"$'\n'; done
    subnets=""
    while read -r sub az; do
      subnets+="      $az: {id: $sub}"$'\n'
    done < <(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --subnet-ids $(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
        --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text | tr ',' ' ') \
      --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text | sort -k2)
    mkdir -p "$AWS_STATE_DIR"
    cat > "$AWS_STATE_DIR/eksctl-$c.yaml" <<EOF
    apiVersion: eksctl.io/v1alpha5
    kind: ClusterConfig
    metadata:
      name: $FLEET-$c
      region: $AWS_REGION
      version: "$EKS_VERSION"
      tags:
        "eqo:fleet": "$FLEET"
        "eqo:cluster": "$c"
    iam:
      serviceRoleARN: arn:aws:iam::$account:role/$EKS_CLUSTER_ROLE
    accessConfig:
      authenticationMode: API
      bootstrapClusterCreatorAdminPermissions: true
    autoModeConfig:
      enabled: true
      nodePools: [general-purpose, system]
      nodeRoleARN: arn:aws:iam::$account:role/$EKS_NODE_ROLE
    vpc:
      id: $vpc
      clusterEndpoints:
        publicAccess: true
        privateAccess: true
      publicAccessCIDRs:
    $cidr  subnets:
        private:
    $subnets
    EOF
    cat "$AWS_STATE_DIR/eksctl-$c.yaml"
Expect: a `control member: <c>` line, then one ClusterConfig YAML document: (or, on a mgmt-optional shape, the single skip line and nothing else) `metadata.name` `$FLEET-<c>`, `autoModeConfig` with the two built-in pools and a `nodeRoleARN`, `vpc.id` the member's VPC, one `publicAccessCIDRs` entry per admin CIDR and bastion EIP, three private subnets keyed by AZ
Success: the printed config names the control member, carries the built-in node pools (the control member keeps them), lists `$VPC_AZ_COUNT` private subnets of that member's VPC, and its `publicAccessCIDRs` include every `EKS_ADMIN_CIDRS` entry plus one `/32` per fleet bastion EIP — the config file is written to `$AWS_STATE_DIR/eksctl-<c>.yaml` for the dry-run and audit
On failure: stop — a missing stack output or empty CIDR list means the network layer or binding is incomplete; report which value is empty
Idempotent: yes (re-derives and rewrites the same file)
CI equivalent: `scripts/aws/clusters.sh render <c>`

### Step 5: dry-run the control member's config
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
      exit 0
    fi
    AWS_PROFILE="$AWS_PROFILE" eksctl create cluster -f "$AWS_STATE_DIR/eksctl-$c.yaml" --dry-run
Expect: eksctl prints the fully rendered CloudFormation cluster template and exits 0 (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the dry run completes with no validation error — the config the operator just inspected is accepted field for field (`--profile` and `--dry-run` are mutually exclusive in eksctl, so the profile travels as an environment variable here; the region comes from the config's `metadata.region` — eksctl refuses `--region` together with `-f`)
On failure: stop — a field the config spells wrong fails here, before any billable resource exists; report the eksctl error
Idempotent: yes (renders only, creates nothing)
CI equivalent: none — `clusters.sh` skips the dry run; the memoir's pre-create validation

### Step 6: create the control member's cluster
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
      exit 0
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    vs="$FLEET-$c-vpc"
    vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
      --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
    want="$EKS_ADMIN_CIDRS"
    for m in "${AWS_CLUSTERS[@]}"; do
      ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$m-bastion" \
        --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text 2>/dev/null || true)"
      [ -n "$ip" ] && [ "$ip" != None ] && want+=" $ip/32"
    done
    want="$(printf '%s\n' $want | tr ',' ' ' | tr -s '[:space:]' '\n' | sort -u | paste -sd, -)"
    cidr=""
    for i in $(echo "$want" | tr ',' ' '); do cidr+="    - $i"$'\n'; done
    subnets=""
    while read -r sub az; do
      subnets+="      $az: {id: $sub}"$'\n'
    done < <(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --subnet-ids $(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
        --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text | tr ',' ' ') \
      --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text | sort -k2)
    mkdir -p "$AWS_STATE_DIR"
    cat > "$AWS_STATE_DIR/eksctl-$c.yaml" <<EOF
    apiVersion: eksctl.io/v1alpha5
    kind: ClusterConfig
    metadata:
      name: $FLEET-$c
      region: $AWS_REGION
      version: "$EKS_VERSION"
      tags:
        "eqo:fleet": "$FLEET"
        "eqo:cluster": "$c"
    iam:
      serviceRoleARN: arn:aws:iam::$account:role/$EKS_CLUSTER_ROLE
    accessConfig:
      authenticationMode: API
      bootstrapClusterCreatorAdminPermissions: true
    autoModeConfig:
      enabled: true
      nodePools: [general-purpose, system]
      nodeRoleARN: arn:aws:iam::$account:role/$EKS_NODE_ROLE
    vpc:
      id: $vpc
      clusterEndpoints:
        publicAccess: true
        privateAccess: true
      publicAccessCIDRs:
    $cidr  subnets:
        private:
    $subnets
    EOF
    st="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
      --query 'cluster.status' --output text 2>/dev/null || echo NONE)"
    if [ "$st" = NONE ]; then
      eksctl create cluster -f "$AWS_STATE_DIR/eksctl-$c.yaml" --profile "$AWS_PROFILE" --write-kubeconfig=false
    else
      echo "$c: cluster $FLEET-$c exists ($st)"
      aws eks wait cluster-active --name "$FLEET-$c" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    fi
Expect: either the eksctl create output (a few CloudFormation stacks created; about 10–15 minutes, dominated by the control-plane wait) or `exists ACTIVE` on a re-run (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the command finishes and Step 7 reads the cluster back as `ACTIVE`
On failure: stop — report the eksctl/CloudFormation error; do NOT delete or retry the half-built stack yourself
Idempotent: yes (an existing cluster is waited on, not recreated)
CI equivalent: `scripts/aws/clusters.sh create <control-member>`

### Step 7: read back the control member's cluster
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
      exit 0
    fi
    aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
      --query '[cluster.name,cluster.status,cluster.version]' --output text
Expect: one line: `<fleet>-<c>  ACTIVE  <version>` (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the status is exactly `ACTIVE` and the version equals `$EKS_VERSION`
On failure: retry once (a just-finished create can briefly read `UPDATING`), then stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/clusters.sh status`

### Step 8: write the control member's kubeconfig context
Command:
    mkdir -p "$AWS_STATE_DIR"
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
      exit 0
    fi
    aws eks update-kubeconfig --name "$FLEET-$c" --alias "$FLEET-$c" \
      --kubeconfig "$AWS_STATE_DIR/kubeconfig" --profile "$AWS_PROFILE" --region "$AWS_REGION"
    # update-kubeconfig pins AWS_PROFILE into the user's exec env; drop it
    # so the caller's AWS_PROFILE (the binding) decides the identity
    user="arn:aws:eks:$AWS_REGION:$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text):cluster/$FLEET-$c"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" config set-credentials "$user" --exec-env=AWS_PROFILE-
    chmod 600 "$AWS_STATE_DIR/kubeconfig"
Expect: one line `Updated context <fleet>-<c> in ...kubeconfig`, then `User "<cluster arn>" set.` (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the context line names `$FLEET-<c>` and the file `$AWS_STATE_DIR/kubeconfig` — every later kubectl step in the fleet skills uses this file and these context names
On failure: stop — the cluster is not addressable yet; re-run Step 7 first
Idempotent: yes (update-kubeconfig overwrites the same context)
CI equivalent: `scripts/aws/clusters.sh` `write_kubeconfig`

### Step 9: sync the control member's public-endpoint allowlist
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
      exit 0
    fi
    name="$FLEET-$c"
    want="$EKS_ADMIN_CIDRS"
    for m in "${AWS_CLUSTERS[@]}"; do
      ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$m-bastion" \
        --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text 2>/dev/null || true)"
      [ -n "$ip" ] && [ "$ip" != None ] && want+=" $ip/32"
    done
    want="$(printf '%s\n' $want | tr ',' ' ' | tr -s '[:space:]' '\n' | sort -u | paste -sd, -)"
    have="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$name" \
      --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' '\n' | sort -u | paste -sd, -)"
    if [ "$want" = "$have" ]; then
      echo "$c: public endpoint allowlist already $want"
    else
      echo "$c: public endpoint allowlist $have -> $want"
      aws eks update-cluster-config --name "$name" \
        --resources-vpc-config "endpointPublicAccess=true,endpointPrivateAccess=true,publicAccessCidrs=$want" \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
      aws eks wait cluster-active --name "$name" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      echo "$c: allowlist updated and cluster active again"
    fi
Expect: either `already <cidr-list>` or the `-> <cidr-list>` update lines followed by `cluster active again` (an update takes a minute or two) (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the wanted list is the admin CIDRs plus every fleet bastion EIP as `/32` — the config set it at create, and this step converges it if a bastion EIP changed since; an EKS endpoint name resolves to its private addresses only inside its own VPC, so every other fleet member (and the reverse path) reaches the PUBLIC endpoint through its NAT instance, which is why the bastion EIPs must be on the allowlist
On failure: stop — report the update-cluster-config error
Idempotent: yes (an equal allowlist is skipped)
CI equivalent: `scripts/aws/clusters.sh` `sync_public_access`

### Step 10: open the control member's cluster security group
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
      exit 0
    fi
    sg="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
      --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"
    for spec in "$CLUSTER_SG_API_PORT:$CLUSTER_SG_API_PORT:eqo fleet API" "$NODEPORT_RANGE_START:$NODEPORT_RANGE_END:eqo fleet NodePorts" "2379:2379:eqo fleet pod client port (aws-nlb pod-IP targets)"; do
      from="${spec%%:*}"; rest="${spec#*:}"; to="${rest%%:*}"; desc="${rest#*:}"
      have="$(aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=group-id,Values=$sg" \
        --query "length(SecurityGroupRules[?!IsEgress && IpProtocol=='tcp' && FromPort==\`$from\` && ToPort==\`$to\` && CidrIpv4=='$FLEET_SUMMARY_CIDR'])" --output text)"
      if [ "$have" = 0 ]; then
        aws ec2 authorize-security-group-ingress --group-id "$sg" \
          --ip-permissions "IpProtocol=tcp,FromPort=$from,ToPort=$to,IpRanges=[{CidrIp=$FLEET_SUMMARY_CIDR,Description=$desc}]" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
        echo "$c: $sg tcp/$from-$to from $FLEET_SUMMARY_CIDR (added)"
      else
        echo "$c: $sg tcp/$from-$to from $FLEET_SUMMARY_CIDR (already)"
      fi
    done
Expect: three lines, each `<c>: <sg> tcp/<range> from <summary-cidr>` with `(added)` or `(already)` (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the cluster SG admits the private API port (the control operator's path from mgmt), the whole NodePort range (members advertise allocator-assigned per-member NodePorts), and tcp/2379 (the aws-nlb pod-IP target path: NLB health checks and consumer traffic reach podIP:2379 directly from the VIP VPC) — all from `$FLEET_SUMMARY_CIDR` only
On failure: stop
Idempotent: yes (an equal rule is skipped)
CI equivalent: `scripts/aws/clusters.sh` `open_cluster_sg`

### Step 11: render the data-plane eksctl configs
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    want="$EKS_ADMIN_CIDRS"
    for m in "${AWS_CLUSTERS[@]}"; do
      ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$m-bastion" \
        --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text 2>/dev/null || true)"
      [ -n "$ip" ] && [ "$ip" != None ] && want+=" $ip/32"
    done
    want="$(printf '%s\n' $want | tr ',' ' ' | tr -s '[:space:]' '\n' | sort -u | paste -sd, -)"
    cidr=""
    for i in $(echo "$want" | tr ',' ' '); do cidr+="    - $i"$'\n'; done
    mkdir -p "$AWS_STATE_DIR"
    for c in "${DATA_PLANES[@]}"; do
      vs="$FLEET-$c-vpc"
      vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
        --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
      subnets=""
      while read -r sub az; do
        subnets+="      $az: {id: $sub}"$'\n'
      done < <(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --subnet-ids $(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
          --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text | tr ',' ' ') \
        --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text | sort -k2)
      cat > "$AWS_STATE_DIR/eksctl-$c.yaml" <<EOF
    apiVersion: eksctl.io/v1alpha5
    kind: ClusterConfig
    metadata:
      name: $FLEET-$c
      region: $AWS_REGION
      version: "$EKS_VERSION"
      tags:
        "eqo:fleet": "$FLEET"
        "eqo:cluster": "$c"
    iam:
      serviceRoleARN: arn:aws:iam::$account:role/$EKS_CLUSTER_ROLE
    accessConfig:
      authenticationMode: API
      bootstrapClusterCreatorAdminPermissions: true
    autoModeConfig:
      enabled: true
      nodePools: []
    vpc:
      id: $vpc
      clusterEndpoints:
        publicAccess: true
        privateAccess: true
      publicAccessCIDRs:
    $cidr  subnets:
        private:
    $subnets
    EOF
      echo "=== $c: $AWS_STATE_DIR/eksctl-$c.yaml"
      cat "$AWS_STATE_DIR/eksctl-$c.yaml"
    done
Expect: one `===` header and one ClusterConfig per data plane
Success: every data plane's config carries `nodePools: []` and NO `nodeRoleARN` (eksctl rejects a node role with no built-in pools; the `eqo-member` NodeClass carries the role instead), its own VPC and three private subnets, and the same admin+bastion CIDR list
On failure: stop — report which plane's derivation is empty
Idempotent: yes (re-derives and rewrites the same files)
CI equivalent: `scripts/aws/clusters.sh render <c>` (the data-plane branch of `render_eksctl`)

### Step 12: dry-run the data-plane configs
Command:
    for c in "${DATA_PLANES[@]}"; do
      echo "=== $c"
      AWS_PROFILE="$AWS_PROFILE" eksctl create cluster -f "$AWS_STATE_DIR/eksctl-$c.yaml" --dry-run >/dev/null \
        && echo "$c: dry-run ok" || echo "$c: DRY-RUN FAILED"
    done
Expect: one `===` header and one `dry-run ok` line per data plane
Success: every plane prints `dry-run ok` — in particular the empty `nodePools` + absent `nodeRoleARN` shape is accepted
On failure: stop — report the failing plane and the eksctl error
Idempotent: yes (renders only)
CI equivalent: none — the memoir's pre-create validation

### Step 13: create the data-plane clusters (parallel, all waited)
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    want="$EKS_ADMIN_CIDRS"
    for m in "${AWS_CLUSTERS[@]}"; do
      ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$m-bastion" \
        --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text 2>/dev/null || true)"
      [ -n "$ip" ] && [ "$ip" != None ] && want+=" $ip/32"
    done
    want="$(printf '%s\n' $want | tr ',' ' ' | tr -s '[:space:]' '\n' | sort -u | paste -sd, -)"
    cidr=""
    for i in $(echo "$want" | tr ',' ' '); do cidr+="    - $i"$'\n'; done
    mkdir -p "$AWS_STATE_DIR"
    for c in "${DATA_PLANES[@]}"; do
      (
        vs="$FLEET-$c-vpc"
        vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
          --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
        subnets=""
        while read -r sub az; do
          subnets+="      $az: {id: $sub}"$'\n'
        done < <(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --subnet-ids $(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$vs" \
            --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text | tr ',' ' ') \
          --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text | sort -k2)
        cat > "$AWS_STATE_DIR/eksctl-$c.yaml" <<EOF
    apiVersion: eksctl.io/v1alpha5
    kind: ClusterConfig
    metadata:
      name: $FLEET-$c
      region: $AWS_REGION
      version: "$EKS_VERSION"
      tags:
        "eqo:fleet": "$FLEET"
        "eqo:cluster": "$c"
    iam:
      serviceRoleARN: arn:aws:iam::$account:role/$EKS_CLUSTER_ROLE
    accessConfig:
      authenticationMode: API
      bootstrapClusterCreatorAdminPermissions: true
    autoModeConfig:
      enabled: true
      nodePools: []
    vpc:
      id: $vpc
      clusterEndpoints:
        publicAccess: true
        privateAccess: true
      publicAccessCIDRs:
    $cidr  subnets:
        private:
    $subnets
    EOF
        st="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
          --query 'cluster.status' --output text 2>/dev/null || echo NONE)"
        if [ "$st" = NONE ]; then
          eksctl create cluster -f "$AWS_STATE_DIR/eksctl-$c.yaml" --profile "$AWS_PROFILE" --write-kubeconfig=false
        else
          echo "$c: cluster $FLEET-$c exists ($st)"
          aws eks wait cluster-active --name "$FLEET-$c" --profile "$AWS_PROFILE" --region "$AWS_REGION"
        fi
      ) >> "$AWS_STATE_DIR/eksctl-$c.log" 2>&1 &
      echo "$c: create launched (log: $AWS_STATE_DIR/eksctl-$c.log)"
      sleep 20
    done
    wait
    for c in "${DATA_PLANES[@]}"; do
      aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query '[cluster.name,cluster.status]' --output text
    done
Expect: one `create launched` line per plane, roughly 20 s apart, then (after roughly 10–20 minutes with the planes in parallel) one `<fleet>-<c>  ACTIVE` line per plane
Success: every data plane reads `ACTIVE` — the planes are independent (each in its own VPC), so they create in parallel; the ~20 s stagger between launches is load-bearing: several eksctl processes refreshing one `aws login` session at once draw an HTTP 429 from Signin `CreateOAuth2Token`, the eksctl client dies mid-wait (`unexpected status CREATE_IN_PROGRESS`) while its CloudFormation stack goes on to CREATE_COMPLETE (#45 L6, first live cycle); the wait inside the command plus the per-plane status loop is what verifies each one, and a failed plane is visible in its log file
On failure: stop — report the failing plane(s) and the tail of their `$AWS_STATE_DIR/eksctl-<c>.log`; do NOT delete or retry a half-built cluster yourself, EXCEPT a plane whose log shows exactly that 429 login-session contention: re-run this step once (an existing cluster is waited on, not recreated), which is what `fleet.sh`'s serial retry does
Idempotent: yes (an existing plane is waited on, not recreated)
CI equivalent: `scripts/aws/clusters.sh create <c>` (fleet.sh runs the planes in parallel the same way)

### Step 14: write the data-plane kubeconfig contexts
Command:
    mkdir -p "$AWS_STATE_DIR"
    for c in "${DATA_PLANES[@]}"; do
      aws eks update-kubeconfig --name "$FLEET-$c" --alias "$FLEET-$c" \
        --kubeconfig "$AWS_STATE_DIR/kubeconfig" --profile "$AWS_PROFILE" --region "$AWS_REGION"
      user="arn:aws:eks:$AWS_REGION:$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text):cluster/$FLEET-$c"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" config set-credentials "$user" --exec-env=AWS_PROFILE-
    done
    chmod 600 "$AWS_STATE_DIR/kubeconfig"
Expect: per data plane one `Updated context <fleet>-<c> in ...kubeconfig` line and one `User "<cluster arn>" set.` line
Success: one context line per data plane, in the same file as the control member's context
On failure: stop
Idempotent: yes (update-kubeconfig overwrites the same contexts)
CI equivalent: `scripts/aws/clusters.sh` `write_kubeconfig`

### Step 15: prove every fleet context answers
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      echo "=== $c"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodes --no-headers 2>&1 | head -5
    done
Expect: per member an `===` header, then either node lines (the control member: Auto Mode's built-in pools launch nodes) or `No resources found` (a data plane keeps no nodes yet — its dynamic pool launches nothing until a pod is pending)
Success: every context answers the API without a timeout or authentication error — this is the first proof the public endpoint allowlist admits this workstation; the data planes' empty node list is the intended zero-scale shape
On failure: stop — if EVERY context times out, the workstation's egress IP fell off the endpoint allowlist (compare `curl -s https://checkip.amazonaws.com` with the allowlist read-backs in Steps 9 and 16); report which
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/clusters.sh status` (its NODES column)

### Step 16: sync the data-plane public-endpoint allowlists
Command:
    for c in "${DATA_PLANES[@]}"; do
      name="$FLEET-$c"
      want="$EKS_ADMIN_CIDRS"
      for m in "${AWS_CLUSTERS[@]}"; do
        ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$m-bastion" \
          --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text 2>/dev/null || true)"
        [ -n "$ip" ] && [ "$ip" != None ] && want+=" $ip/32"
      done
      want="$(printf '%s\n' $want | tr ',' ' ' | tr -s '[:space:]' '\n' | sort -u | paste -sd, -)"
      have="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$name" \
        --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' '\n' | sort -u | paste -sd, -)"
      if [ "$want" = "$have" ]; then
        echo "$c: public endpoint allowlist already $want"
      else
        echo "$c: public endpoint allowlist $have -> $want"
        aws eks update-cluster-config --name "$name" \
          --resources-vpc-config "endpointPublicAccess=true,endpointPrivateAccess=true,publicAccessCidrs=$want" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
        aws eks wait cluster-active --name "$name" --profile "$AWS_PROFILE" --region "$AWS_REGION"
        echo "$c: allowlist updated and cluster active again"
      fi
    done
Expect: per data plane, either `already <cidr-list>` or the update lines
Success: every data plane's allowlist equals the admin CIDRs plus every bastion EIP — the control operator on mgmt reaches each plane's public API through mgmt's NAT instance
On failure: stop
Idempotent: yes (an equal allowlist is skipped)
CI equivalent: `scripts/aws/clusters.sh` `sync_public_access`

### Step 17: open the data-plane cluster security groups
Command:
    for c in "${DATA_PLANES[@]}"; do
      sg="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"
      for spec in "$CLUSTER_SG_API_PORT:$CLUSTER_SG_API_PORT:eqo fleet API" "$NODEPORT_RANGE_START:$NODEPORT_RANGE_END:eqo fleet NodePorts" "2379:2379:eqo fleet pod client port (aws-nlb pod-IP targets)"; do
        from="${spec%%:*}"; rest="${spec#*:}"; to="${rest%%:*}"; desc="${rest#*:}"
        have="$(aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --filters "Name=group-id,Values=$sg" \
          --query "length(SecurityGroupRules[?!IsEgress && IpProtocol=='tcp' && FromPort==\`$from\` && ToPort==\`$to\` && CidrIpv4=='$FLEET_SUMMARY_CIDR'])" --output text)"
        if [ "$have" = 0 ]; then
          aws ec2 authorize-security-group-ingress --group-id "$sg" \
            --ip-permissions "IpProtocol=tcp,FromPort=$from,ToPort=$to,IpRanges=[{CidrIp=$FLEET_SUMMARY_CIDR,Description=$desc}]" \
            --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
          echo "$c: $sg tcp/$from-$to from $FLEET_SUMMARY_CIDR (added)"
        else
          echo "$c: $sg tcp/$from-$to from $FLEET_SUMMARY_CIDR (already)"
        fi
      done
    done
Expect: three lines per data plane, each `(added)` or `(already)`
Success: every data plane's cluster SG admits the API port, the whole NodePort range, and tcp/2379 from `$FLEET_SUMMARY_CIDR` — the 2379 rule is what lets the VIP VPC's NLB health-check and serve member pod IPs (a target that registers but sits in `FailedHealthChecks` is this rule missing, not an LBC problem)
On failure: stop
Idempotent: yes (an equal rule is skipped)
CI equivalent: `scripts/aws/clusters.sh` `open_cluster_sg`

### Step 18: create the data-plane node access entries
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$EKS_NODE_ROLE"
    for c in "${DATA_PLANES[@]}"; do
      if aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
           --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        echo "$c: node access entry exists"
      else
        aws eks create-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" --type EC2 \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
        echo "$c: node access entry created for $EKS_NODE_ROLE"
      fi
      # The policy association is ensured OUTSIDE the existence gate (it
      # is a put, idempotent): a run that died between the create and
      # the associate must converge here, not skip both.
      aws eks associate-access-policy --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSAutoNodePolicy \
        --access-scope type=cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
      echo "$c: entry type $(aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --query 'accessEntry.type' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION"), policy $(aws eks list-associated-access-policies --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --query 'length(associatedAccessPolicies[?policyArn==`arn:aws:eks::aws:cluster-access-policy/AmazonEKSAutoNodePolicy`])' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    done
Expect: one `exists`/`created` line per data plane, then its `entry type EC2, policy 1` read-back line
Success: every data plane reads back an EC2-type access entry for `$EKS_NODE_ROLE` with exactly one associated `AmazonEKSAutoNodePolicy` — data planes run no built-in pools, so EKS does not create the Auto Mode node entry itself, and without it the NodeClass's nodes cannot join
On failure: stop
Idempotent: yes (an existing entry is skipped)
CI equivalent: `scripts/aws/clusters.sh` `node_access_entry`

### Step 19: apply the member NodeClass and dynamic NodePool
Command:
    types=(${MEMBER_INSTANCE_TYPES[*]:-})
    for i in "${!DATA_PLANES[@]}"; do
      c="${DATA_PLANES[$i]}"
      itype="${types[$i]:-$MEMBER_INSTANCE_TYPE}"
      if [ "${#types[@]}" -ne 0 ] && [ "${#types[@]}" -ne "${#DATA_PLANES[@]}" ]; then echo "$c: STOP: MEMBER_INSTANCE_TYPES has ${#types[@]} entries, DATA_PLANES has ${#DATA_PLANES[@]}"; continue; fi
      sg="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"
      subnet_terms=""
      for sub in $(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                     --stack-name "$FLEET-$c-vpc" \
                     --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text | tr ',' ' '); do
        subnet_terms+="    - id: $sub"$'\n'
      done
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" apply -f - <<EOF
    apiVersion: eks.amazonaws.com/v1
    kind: NodeClass
    metadata:
      name: eqo-member
    spec:
      role: $EKS_NODE_ROLE
      subnetSelectorTerms:
    $subnet_terms  securityGroupSelectorTerms:
        - id: $sg
    ---
    apiVersion: karpenter.sh/v1
    kind: NodePool
    metadata:
      name: $MEMBER_DYNAMIC_POOL
    spec:
      limits:
        nodes: $MEMBER_DYNAMIC_MAX_NODES
      disruption:
        consolidationPolicy: WhenEmpty
        consolidateAfter: 5m
      template:
        spec:
          nodeClassRef:
            group: eks.amazonaws.com
            kind: NodeClass
            name: eqo-member
          expireAfter: $MEMBER_EXPIRE_AFTER
          requirements:
            - key: node.kubernetes.io/instance-type
              operator: In
              values: ["$itype"]
            - key: karpenter.sh/capacity-type
              operator: In
              values: ["on-demand"]
    EOF
      echo "$c: NodeClass eqo-member + $MEMBER_DYNAMIC_POOL ($itype) applied"
    done
Expect: kubectl's `nodeclass.eks.amazonaws.com/eqo-member created|configured` and `nodepool.karpenter.sh/eqo-member created|configured` per plane, then the applied line (naming the plane's instance type)
Success: every plane holds the NodeClass (role `$EKS_NODE_ROLE`, all three private subnets, the cluster SG) and ONE dynamic NodePool — no `spec.replicas`, no zone requirement, limit `$MEMBER_DYNAMIC_MAX_NODES`, the plane's own member instance type on-demand (its `MEMBER_INSTANCE_TYPES` entry, else `$MEMBER_INSTANCE_TYPE`; no `STOP` line, which means the list length disagrees with `DATA_PLANES`) — nothing launches yet (no pending pod), which is the intended zero-scale shape; the pool also hosts the plane's operator and Load Balancer Controller pods later. A plane carrying STATIC pools from an earlier fleet shape needs the reshape verb `scripts/aws/clusters.sh member-pools` (it deletes the superseded pools first — a delete this build path never needs)
On failure: stop — report the plane and the kubectl error
Idempotent: yes (kubectl apply converges)
CI equivalent: `scripts/aws/clusters.sh` `apply_member_pool` (the NodePool text is `lib.sh` `render_member_nodepool`)

### Step 20: read back the converged cluster layer
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query '[cluster.name,cluster.status,cluster.version]' --output text
    done
    echo "--- nodepools per data plane"
    for c in "${DATA_PLANES[@]}"; do
      pools="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodepools -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
      echo "$c: nodepools=[${pools:-none}]"
    done
Expect: one `<fleet>-<c>  ACTIVE  <version>` line per member, then one `nodepools=[eqo-member]` line per data plane
Success: every member of `AWS_CLUSTERS` is `ACTIVE` at `$EKS_VERSION`, and every data plane runs exactly one NodePool, `$MEMBER_DYNAMIC_POOL`
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/clusters.sh status`

### Teardown (run ONLY with --mode teardown)

These steps destroy a cluster. The full ordered teardown of the
fleet is `mco-aws-teardown`; the rebuild-one-plane runbook (retire the
Dataplane object, destroy, re-create, re-wire) is
`references/selective-rebuild.md`.

### Step 21: destroy one member's cluster
Command:
    c="<member-to-destroy>"
    st="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
      --query 'cluster.status' --output text 2>/dev/null || echo NONE)"
    if [ "$st" = NONE ]; then
      echo "$c: no cluster"
    else
      if printf '%s\n' "${DATA_PLANES[@]}" | grep -qx "$c"; then
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" delete nodepools --all --wait=true --timeout=10m
      fi
      eksctl delete cluster --name "$FLEET-$c" --region "$AWS_REGION" --profile "$AWS_PROFILE" --wait
      aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.status' --output text 2>/dev/null || echo NONE
    fi
Expect: the nodepools delete first (so Auto Mode terminates the instances before the cluster goes), then the eksctl deletion output, ending with the final `NONE` status line; about 3–4 minutes
Success: the final status line reads `NONE` — the cluster is gone, and a cluster-less VPC, bastion and TGW attachment survive (the rebuild runbook reuses them)
On failure: stop — never force-delete the eksctl CloudFormation stacks by hand; a 409 "cluster currently has an update in progress" (including service-side updates nobody started) or a DELETE_FAILED stack with the cluster still ACTIVE is the settle case, not a stuck delete: wait until the cluster is ACTIVE with no InProgress update (`aws eks list-updates`, bounded ~20 min), then re-issue the same delete — a re-issued eksctl delete resumes a DELETE_FAILED stack (#45 L6, second live down; this is `clusters.sh destroy`'s three-attempt settle loop)
Idempotent: yes (an absent cluster prints `no cluster`)
CI equivalent: `scripts/aws/clusters.sh destroy <c>`

## Verification

The converged end state, re-queried after the last step (re-run the
cited steps' queries; every line must hold):

- Step 20: every member of `AWS_CLUSTERS` is an EKS cluster named
  `$FLEET-<c>`, status `ACTIVE`, version `$EKS_VERSION`; the control
  member keeps the built-in pools, every data plane exactly one
  dynamic NodePool `$MEMBER_DYNAMIC_POOL`.
- Step 15: every context `$FLEET-<c>` in `$AWS_STATE_DIR/kubeconfig`
  answers `kubectl get nodes` (the control member lists nodes; the
  data planes may list none — zero-scale is intended).
- Step 9 + Step 16: every cluster's `publicAccessCidrs` equals
  `EKS_ADMIN_CIDRS` + every fleet bastion EIP `/32` (allowlist
  equality).
- Step 10 + Step 17: every cluster SG admits tcp/443, the whole
  NodePort range and tcp/2379 from `$FLEET_SUMMARY_CIDR`.
- Step 18: every data plane has the node access entry for
  `$EKS_NODE_ROLE` (type EC2, `AmazonEKSAutoNodePolicy`).

`scripts/aws/clusters.sh status` must agree with every row above.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a config field eksctl rejects, a stack
  output this skill derives is missing, or the rendered config
  disagrees with `clusters.sh render` output. Stop; report the step
  and the differing value.
- **flake** — EKS/CloudFormation throttling or a status readback that
  lags the create. Retry the read-back step once, then stop.
- **environment blip** — expired credentials; a workstation egress IP
  that fell off the endpoint allowlist (Step 15: every context timing
  out at once is the allowlist, not the clusters — compare
  `curl -s https://checkip.amazonaws.com` with the allowlist read-back
  and let the owner update `EKS_ADMIN_CIDRS` in the binding).

The executor never deletes or force-retries a half-built cluster
stack: that is an `escalate:` with the eksctl log attached.

## Blast radius

- Creates: one EKS cluster `$FLEET-<c>` per member (with the eksctl
  CloudFormation stacks and the cluster security group it owns), one
  kubeconfig context per member in `$AWS_STATE_DIR/kubeconfig`, the
  data planes' node access entries and `eqo-member`
  NodeClass/NodePool, three cluster-SG rules per member — all tagged
  `eqo:fleet=$FLEET` (clusters) or named for the fleet.
- Never touches: the VPC/bastion stacks, the TGW and its attachments,
  any cluster or role NOT named for `$FLEET`, and the account's Auto
  Mode roles (reused, never modified). No delete verb runs in the
  build procedure — Step 21 (teardown mode) destroys exactly one named
  member's cluster.

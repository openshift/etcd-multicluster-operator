---
name: mco-aws-eks-cluster
description: "Build the fleet's EKS Auto Mode clusters with scripts/aws/clusters.sh: clusters.sh render + an eksctl --dry-run of each config, then clusters.sh create — the control member (mgmt, when the shape has one) first, then every data plane in parallel (one create per plane, staggered, all waited). The create verb owns the cluster, its kubeconfig context, the public-endpoint allowlist sync, the cluster-SG rules and, on data planes, the node access entry and the dynamic eqo-member NodeClass/NodePool; the skill reads each back live (ACTIVE/version, contexts, allowlist equality, SG rules, access entry, NodePool). A mgmt-optional shape (no control member) skips the control-member steps. Teardown: clusters.sh destroy <member>. Rebuild-one-plane runbook: references/selective-rebuild.md."
---

# Fleet EKS clusters (control member + data planes)

Creates one EKS Auto Mode cluster per fleet member, named `$FLEET-<c>`,
in that member's VPC (built by `mco-aws-vpc`) on its three private
subnets, private + allowlisted-public API endpoint, access entries only
(no aws-auth). The verbs are `scripts/aws/clusters.sh render|create`
(and `destroy` in teardown); the skill keeps the preconditions, the
dry run and the live read-backs.

The **control member** — the member of `AWS_CLUSTERS` not listed in
`DATA_PLANES` — is created first and keeps Auto Mode's built-in
`general-purpose` and `system` node pools. Every **data plane** runs no
built-in pools: `clusters.sh create` gives it the `eqo-member`
NodeClass (all three private subnets, the cluster security group) and
ONE dynamic, unpinned `eqo-member` NodePool (`$MEMBER_DYNAMIC_POOL`),
so the plane scales from zero — a pending member pod is what makes
Karpenter launch a node. Kubeconfig contexts `$FLEET-<c>` go to the
binding's state dir (`$AWS_STATE_DIR/kubeconfig`), separate from the
kind harness.

Per member, `clusters.sh create <c>` runs, in order: the eksctl create
(or, for an existing cluster, a wait for ACTIVE), the kubeconfig
context (with the minted `AWS_PROFILE` dropped from its exec env so the
caller's binding decides the identity), the public-endpoint allowlist
sync, the three cluster-SG rules and, on a data plane, the node access
entry and the NodeClass/NodePool. It is idempotent: re-running it on an
existing cluster converges everything after the create.

**MgMt-optional shape (D2a, ADR-0047):** when `AWS_CLUSTERS` carries
no member outside `DATA_PLANES`, the fleet has NO EKS control member —
its control plane is an external cluster (the mixed shape's ROSA
control cluster). The control-member steps (4–7) then each print
their skip line and do nothing; the data-plane steps are the whole
layer, and every fleet-wide read-back simply covers the planes.

The data planes are independent (each in its own VPC), so Step 10
launches one `clusters.sh create` per plane in the background, ~20 s
apart, and waits for all of them (`fleet.sh`'s `clusters_step` does the
same); every later step verifies EVERY plane by read-back, so a
partially created layer cannot pass.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `VIP_VPC_NAME`, `VPC_AZ_COUNT`, `EKS_VERSION`, `EKS_CLUSTER_ROLE`, `EKS_NODE_ROLE`,
  `EKS_ADMIN_CIDRS`, `FLEET_SUMMARY_CIDR`, `CLUSTER_SG_API_PORT`,
  `NODEPORT_RANGE_START`, `NODEPORT_RANGE_END`, `MEMBER_DYNAMIC_POOL`,
  `MEMBER_DYNAMIC_MAX_NODES`, `MEMBER_INSTANCE_TYPE`,
  `MEMBER_INSTANCE_TYPES`, `MEMBER_EXPIRE_AFTER`.
  Per-plane member type (#71): `MEMBER_INSTANCE_TYPES` is an optional
  list aligned with `DATA_PLANES` (one type per data plane, same order);
  unset, every plane takes the single `MEMBER_INSTANCE_TYPE`. The mixed
  amd64 + Graviton witness (`harness/aws/e2e/mixed-arch.sh`) needs the
  split — e.g. dp1–dp3 `i4i.large`, dp4 `i8g.large`, all local NVMe — set
  in the binding or `params.env`; a sequential leg that flips every plane
  to one type composes with it. Only data-plane member NodePools read it:
  the bastions stay `BASTION_INSTANCE_TYPE`, the control member runs
  Auto Mode's built-in pools. A list whose length differs from
  `DATA_PLANES` fails the create verb before anything is applied.
- State: writes `$AWS_STATE_DIR/eksctl-<c>.yaml` (the rendered config,
  dry-run input and audit trail), `$AWS_STATE_DIR/eksctl-<c>.log` (each
  data plane's create output) and `$AWS_STATE_DIR/kubeconfig` (the fleet
  contexts; also read by every later kubectl step). Consumes the
  VPC/bastion stack outputs by read-only query.

## Preconditions

The network (`mco-aws-vpc`) and Transit Gateway (`mco-aws-tgw`) layers
must be complete: every fleet VPC stack exists with its outputs, and
every route table routes the fleet summary CIDR to the TGW (the
clusters' cross-VPC API paths ride it). The account's standard Auto
Mode roles must exist, or eksctl would create duplicate account-level
roles. Steps 1–3 are those checks; a failed precondition stops the
skill before the first create.

The workstation's egress IP must be in `EKS_ADMIN_CIDRS`: the create
verb writes every cluster's public-endpoint allowlist from it plus every
fleet bastion EIP, and every kubectl call (the verb's own included)
reaches the public endpoint from that address.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: prove the network layer is complete
Command:
    for c in "${AWS_CLUSTERS[@]}" "$VIP_VPC_NAME"; do
      aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0]]" --output text
    done
Expect: one line per fleet VPC: `CREATE_COMPLETE  vpc-0xxxxxxxxx`
Success: one line for every member of `AWS_CLUSTERS` plus `$VIP_VPC_NAME`, each `CREATE_COMPLETE` or `UPDATE_COMPLETE`, each with a `vpc-` id — the cluster config consumes these stacks' `VpcId` and `PrivateSubnetIds` outputs
On failure: stop — run `mco-aws-vpc` first
Idempotent: yes (read-only)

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

### Step 3: prove the Auto Mode roles exist
Command:
    for role in "$EKS_CLUSTER_ROLE" "$EKS_NODE_ROLE"; do
      aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$role" --query 'Role.RoleName' --output text
    done
Expect: two lines, each the role name just queried
Success: both role names print with no `NoSuchEntity` error — every cluster's config references the cluster role via `iam.serviceRoleARN`, the control member's `autoModeConfig.nodeRoleARN` and the data planes' NodeClass name the node role
On failure: stop — eksctl would create duplicate account-level roles; the account's standard Auto Mode roles must exist first
Idempotent: yes (read-only)

### Step 4: render the control member's eksctl config
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
    else
      echo "control member: $c"
      scripts/aws/clusters.sh render "$c" > "$AWS_STATE_DIR/eksctl-$c.yaml" && cat "$AWS_STATE_DIR/eksctl-$c.yaml"
    fi
Expect: `[clusters.sh] AWS identity: <arn> (<region>)` on stderr, a `control member: <c>` line, then one ClusterConfig YAML document ending in a `---` separator line (or, on a mgmt-optional shape, the single skip line and nothing else): `metadata.name` `$FLEET-<c>`, `eqo:fleet`/`eqo:cluster` tags, `autoModeConfig` with the two built-in pools and a `nodeRoleARN`, `vpc.id` the member's VPC, one `publicAccessCIDRs` entry per admin CIDR and bastion EIP, three private subnets keyed by AZ
Success: the printed config names the control member, carries the built-in node pools (the control member keeps them), lists `$VPC_AZ_COUNT` private subnets of that member's VPC, and its `publicAccessCIDRs` include every `EKS_ADMIN_CIDRS` entry plus one `/32` per fleet bastion EIP — the same text `clusters.sh create` renders, now in `$AWS_STATE_DIR/eksctl-<c>.yaml` for the dry run and audit
On failure: stop — a `[clusters.sh] FAIL: <c>: no VPC stack` line or an empty value means the network layer or binding is incomplete; report which value is empty
Idempotent: yes (re-renders and rewrites the same file; nothing in the account changes)

### Step 5: dry-run the control member's config
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
    else
      AWS_PROFILE="$AWS_PROFILE" eksctl create cluster -f "$AWS_STATE_DIR/eksctl-$c.yaml" --dry-run
    fi
Expect: eksctl prints the fully rendered cluster config and exits 0 (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the dry run completes with no validation error — the config the operator just inspected is accepted field for field (`--profile` and `--dry-run` are mutually exclusive in eksctl, so the profile travels as an environment variable here; the region comes from the config's `metadata.region` — eksctl refuses `--region` together with `-f`)
On failure: stop — a field the config spells wrong fails here, before any billable resource exists; report the eksctl error
Idempotent: yes (validates only, creates nothing)

### Step 6: create the control member's cluster
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
    else
      scripts/aws/clusters.sh create "$c"
    fi
Expect: on stderr `[clusters.sh] <c>: eksctl create cluster (<state-dir>/eksctl-<c>.yaml)` followed by eksctl's create output (about 10–15 minutes, dominated by the control-plane wait), or `[clusters.sh] <c>: cluster <fleet>-<c> exists (ACTIVE)` on a re-run; then, only when they change something, `[clusters.sh] <c>: public endpoint allowlist <have> -> <want>` and one `[clusters.sh] <c>: <sg> tcp/<port-or-range> from <summary-cidr>` line per added rule; last `[clusters.sh] <c>: ready (context <fleet>-<c>)` (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: Step 7 reads the cluster back `ACTIVE` at `$EKS_VERSION`, and Steps 12–14 read back its context, allowlist and SG rules
On failure: retry once — the verb resumes (an existing cluster is waited ACTIVE, then its context/allowlist/SG steps converge); then stop and report the eksctl/CloudFormation error and the verb's last `[clusters.sh]` line; never delete or force-retry a half-built eksctl stack by hand
Idempotent: yes (an existing cluster is waited on, not recreated)

### Step 7: read back the control member's cluster
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -z "$c" ]; then
      echo "no EKS control member in the shape (mgmt-optional, ADR-0047 D2a) — the fleet's control plane is external; step skipped"
    else
      aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query '[cluster.name,cluster.status,cluster.version]' --output text
    fi
Expect: one line: `<fleet>-<c>  ACTIVE  <version>` (or, on a mgmt-optional shape, the single skip line and nothing else)
Success: the status is exactly `ACTIVE` and the version equals `$EKS_VERSION` — the control member is up before any data plane is created
On failure: retry once (a just-finished create can briefly read `UPDATING`), then stop
Idempotent: yes (read-only)

### Step 8: render the data-plane eksctl configs
Command:
    for c in "${DATA_PLANES[@]}"; do
      echo "=== $c: $AWS_STATE_DIR/eksctl-$c.yaml"
      scripts/aws/clusters.sh render "$c" > "$AWS_STATE_DIR/eksctl-$c.yaml" && cat "$AWS_STATE_DIR/eksctl-$c.yaml"
    done
Expect: one `===` header and one ClusterConfig (ending in a `---` line) per data plane
Success: every data plane's config carries `nodePools: []` and NO `nodeRoleARN` (eksctl rejects a node role with no built-in pools; the `eqo-member` NodeClass carries the role instead), its own VPC and three private subnets, and the same admin+bastion CIDR list
On failure: stop — report which plane's render failed or which value is empty
Idempotent: yes (re-renders and rewrites the same files)

### Step 9: dry-run the data-plane configs
Command:
    for c in "${DATA_PLANES[@]}"; do
      echo "=== $c"
      AWS_PROFILE="$AWS_PROFILE" eksctl create cluster -f "$AWS_STATE_DIR/eksctl-$c.yaml" --dry-run >/dev/null \
        && echo "$c: dry-run ok" || echo "$c: DRY-RUN FAILED"
    done
Expect: one `===` header and one `dry-run ok` line per data plane
Success: every plane prints `dry-run ok` — in particular the empty `nodePools` + absent `nodeRoleARN` shape is accepted
On failure: stop — report the failing plane and the eksctl error
Idempotent: yes (validates only)

### Step 10: create the data-plane clusters (parallel, all waited)
Command:
    for c in "${DATA_PLANES[@]}"; do
      scripts/aws/clusters.sh create "$c" >> "$AWS_STATE_DIR/eksctl-$c.log" 2>&1 &
      echo "$c: create launched (log: $AWS_STATE_DIR/eksctl-$c.log)"
      sleep 20
    done
    wait
    for c in "${DATA_PLANES[@]}"; do
      tail -n 1 "$AWS_STATE_DIR/eksctl-$c.log"
    done
Expect: one `create launched` line per plane, roughly 20 s apart, then (after roughly 10–20 minutes with the planes in parallel) each plane's last log line, `[clusters.sh] <c>: ready (context <fleet>-<c>)`; a plane's log also carries its `node access entry for <node-role>` and `NodeClass eqo-member + <pool> (one dynamic pool, <type> on-demand, <=<max> nodes, unpinned, no static pools)` lines
Success: Step 11 reads every data plane `ACTIVE` at `$EKS_VERSION`, and Steps 12–16 read back each plane's context, allowlist, SG rules, node access entry and NodePool — the ~20 s stagger between launches is load-bearing: several eksctl processes refreshing one `aws login` session at once draw an HTTP 429 from Signin `CreateOAuth2Token`, and the eksctl client dies mid-wait (`unexpected status CREATE_IN_PROGRESS`) while its CloudFormation stack goes on to CREATE_COMPLETE (#45 L6, first live cycle)
On failure: retry once — re-run this step (an existing plane is waited ACTIVE and then converged, which is what `fleet.sh`'s serial retry does; the 429 login-session contention above is exactly this case); then stop and report the failing plane(s) and the tail of their `$AWS_STATE_DIR/eksctl-<c>.log`; never delete or force-retry a half-built cluster by hand
Idempotent: yes (an existing plane is waited on, not recreated)

### Step 11: read back every cluster
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query '[cluster.name,cluster.status,cluster.version]' --output text
    done
Expect: one `<fleet>-<c>  ACTIVE  <version>` line per member
Success: every member of `AWS_CLUSTERS` (the control member, when the shape has one, and every data plane) is exactly `ACTIVE` at `$EKS_VERSION`
On failure: retry once (a just-finished create or allowlist update can briefly read `UPDATING`), then stop
Idempotent: yes (read-only)

### Step 12: prove every fleet context answers
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      echo "=== $c"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodes --no-headers 2>&1 | head -5
    done
Expect: per member an `===` header, then either node lines (the control member: Auto Mode's built-in pools launch nodes) or `No resources found` (a data plane keeps no nodes yet — its dynamic pool launches nothing until a pod is pending)
Success: every context `$FLEET-<c>` exists in `$AWS_STATE_DIR/kubeconfig` and answers the API without a timeout or authentication error — the first independent proof the public endpoint allowlist admits this workstation; the data planes' empty node list is the intended zero-scale shape
On failure: stop — a `context ... not found` line means the verb never reached its kubeconfig step for that member (`scripts/aws/clusters.sh kubeconfig` rewrites every ACTIVE cluster's context; re-run this step after it); if EVERY context times out, the workstation's egress IP fell off the endpoint allowlist (compare `curl -s https://checkip.amazonaws.com` with Step 13's read-back); report which
Idempotent: yes (read-only)

### Step 13: read back the public-endpoint allowlists
Command:
    want="$EKS_ADMIN_CIDRS"
    for m in "${AWS_CLUSTERS[@]}"; do
      ip="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$m-bastion" \
        --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text 2>/dev/null || true)"
      [ -n "$ip" ] && [ "$ip" != None ] && want+=" $ip/32"
    done
    want="$(printf '%s\n' $want | tr ',' ' ' | tr -s '[:space:]' '\n' | sort -u | paste -sd, -)"
    for c in "${AWS_CLUSTERS[@]}"; do
      have="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' '\n' | sort -u | paste -sd, -)"
      if [ "$want" = "$have" ]; then echo "$c: allowlist equal ($have)"; else echo "$c: allowlist DIFFERS have=$have want=$want"; fi
    done
Expect: one `<c>: allowlist equal (<cidr-list>)` line per member
Success: no `DIFFERS` line — every cluster's allowlist equals the admin CIDRs plus every fleet bastion EIP as `/32`. An EKS endpoint name resolves to its private addresses only inside its own VPC, so every other fleet member (the control operator on mgmt included, and the reverse path) reaches the PUBLIC endpoint through its NAT instance, which is why the bastion EIPs must be on the allowlist
On failure: retry once — re-run the create step that covers the member (Step 6 or Step 10; its allowlist sync converges a changed bastion EIP), then this step; then stop and report the differing member and both lists
Idempotent: yes (read-only)

### Step 14: read back the cluster security group rules
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      sg="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"
      for r in "$CLUSTER_SG_API_PORT:$CLUSTER_SG_API_PORT" "$NODEPORT_RANGE_START:$NODEPORT_RANGE_END" "2379:2379"; do
        from="${r%%:*}"; to="${r#*:}"
        n="$(aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --filters "Name=group-id,Values=$sg" \
          --query "length(SecurityGroupRules[?!IsEgress && IpProtocol=='tcp' && FromPort==\`$from\` && ToPort==\`$to\` && CidrIpv4=='$FLEET_SUMMARY_CIDR'])" --output text)"
        echo "$c: $sg tcp/$from-$to from $FLEET_SUMMARY_CIDR: $n rule(s)"
      done
    done
Expect: three lines per member, each `<c>: <sg> tcp/<from>-<to> from <summary-cidr>: 1 rule(s)`
Success: every member's cluster SG admits, from `$FLEET_SUMMARY_CIDR` only, the private API port (the control operator's path from mgmt), the whole NodePort range (members advertise allocator-assigned per-member NodePorts), and tcp/2379 (the aws-nlb pod-IP target path: NLB health checks and consumer traffic reach podIP:2379 directly from the VIP VPC — a target that registers but sits in `FailedHealthChecks` is this rule missing, not an LBC problem); every count is at least 1
On failure: retry once — re-run the create step that covers the member (Step 6 or Step 10; its SG step adds a missing rule), then this step; then stop and report the member and the missing range
Idempotent: yes (read-only)

### Step 15: read back the data-plane node access entries
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$EKS_NODE_ROLE"
    for c in "${DATA_PLANES[@]}"; do
      echo "$c: entry type $(aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --query 'accessEntry.type' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION"), policy $(aws eks list-associated-access-policies --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --query 'length(associatedAccessPolicies[?policyArn==`arn:aws:eks::aws:cluster-access-policy/AmazonEKSAutoNodePolicy`])' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    done
Expect: one `<c>: entry type EC2, policy 1` line per data plane
Success: every data plane reads back an EC2-type access entry for `$EKS_NODE_ROLE` with exactly one associated `AmazonEKSAutoNodePolicy` — data planes run no built-in pools, so EKS does not create the Auto Mode node entry itself, and without it the NodeClass's nodes cannot join
On failure: escalate: `<c>: node access entry for $EKS_NODE_ROLE reads type <type>, policy <n> — clusters.sh create associates AmazonEKSAutoNodePolicy only when it creates the entry, so an entry left without the policy is not repaired by a re-run`
Idempotent: yes (read-only)

### Step 16: read back the member NodeClass and dynamic NodePool
Command:
    types=(${MEMBER_INSTANCE_TYPES[*]:-})
    for i in "${!DATA_PLANES[@]}"; do
      c="${DATA_PLANES[$i]}"
      echo "=== $c want: type ${types[$i]:-$MEMBER_INSTANCE_TYPE}, sg $(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text), subnets $(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text)"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodeclasses.eks.amazonaws.com eqo-member \
        -o jsonpath='nodeclass role={.spec.role} subnets={.spec.subnetSelectorTerms[*].id} sg={.spec.securityGroupSelectorTerms[*].id}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodepools \
        -o jsonpath='{range .items[*]}nodepool {.metadata.name} replicas={.spec.replicas} limit={.spec.limits.nodes} expireAfter={.spec.template.spec.expireAfter} requirements={.spec.template.spec.requirements}{"\n"}{end}'
    done
Expect: per data plane an `=== <c> want: ...` line, one `nodeclass role=<node-role> subnets=<3 ids> sg=<sg>` line, and exactly one `nodepool <pool> replicas= limit=<max> expireAfter=<expire> requirements=[...]` line
Success: every plane's NodeClass names role `$EKS_NODE_ROLE`, the three private subnets and the cluster SG printed on its `want` line; every plane runs exactly ONE NodePool, `$MEMBER_DYNAMIC_POOL`, with an empty `replicas=` (dynamic, not static), `limit=$MEMBER_DYNAMIC_MAX_NODES`, `expireAfter=$MEMBER_EXPIRE_AFTER`, and requirements of exactly the plane's own instance type (the `want` type: its `MEMBER_INSTANCE_TYPES` entry, else `$MEMBER_INSTANCE_TYPE`) and capacity type `on-demand`, with no zone requirement — nothing launches yet (no pending pod), the intended zero-scale shape; the pool also hosts the plane's operator and Load Balancer Controller pods later
On failure: stop — report the plane and the differing field; a plane still carrying a static pool from an earlier fleet shape is reshaped in place by `scripts/aws/clusters.sh member-pools <plane>` (it retires the superseded pools first), which needs the owner's go-ahead
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

These steps destroy a cluster. The full ordered teardown of the
fleet is `mco-aws-teardown`; the rebuild-one-plane runbook (retire the
Dataplane object, destroy, re-create, re-wire) is
`references/selective-rebuild.md`. `clusters.sh destroy` with NO
argument destroys EVERY fleet cluster: always pass exactly one member.

### Step 17: destroy one member's cluster
Command:
    c="<member-to-destroy>"
    scripts/aws/clusters.sh destroy "$c"
Expect: on a data plane the NodePool deletions first (so Auto Mode terminates the instances before the cluster goes), then eksctl's deletion output; about 3–4 minutes. When EKS reports an update in progress the verb logs `[clusters.sh] <c>: waiting for the cluster to settle (status <st>, update in progress: 1)` (bounded at 20 minutes) and, after a failed attempt, `[clusters.sh] <c>: delete attempt <n> failed with the cluster still present — settling, then retrying` (three attempts). An absent cluster prints `[clusters.sh] <c>: no cluster`
Success: Step 18 reads the cluster back as `NONE`
On failure: retry once — the verb resumes (a re-issued eksctl delete resumes a DELETE_FAILED stack; a 409 "cluster currently has an update in progress", including service-side updates nobody started, is the settle case, #45 L6); then stop and report the verb's `[clusters.sh] FAIL:` line; never force-delete the eksctl CloudFormation stacks by hand
Idempotent: yes (an absent cluster prints `no cluster`)

### Step 18: read back the destroyed cluster
Command:
    c="<member-to-destroy>"
    aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
      --query 'cluster.status' --output text 2>/dev/null || echo NONE
Expect: one line: `NONE`
Success: the status reads `NONE` — the cluster is gone, and its cluster-less VPC, bastion and TGW attachment survive (the rebuild runbook reuses them)
On failure: retry once (EKS lists a cluster as `DELETING` until the stack completes), then stop
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last build step (re-run
the cited steps' queries; every line must hold):

- Step 11: every member of `AWS_CLUSTERS` is an EKS cluster named
  `$FLEET-<c>`, status `ACTIVE`, version `$EKS_VERSION`.
- Step 12: every context `$FLEET-<c>` in `$AWS_STATE_DIR/kubeconfig`
  answers `kubectl get nodes` (the control member lists nodes; the
  data planes may list none — zero-scale is intended).
- Step 13: every cluster's `publicAccessCidrs` equals
  `EKS_ADMIN_CIDRS` + every fleet bastion EIP `/32` (allowlist
  equality).
- Step 14: every cluster SG admits the API port, the whole NodePort
  range and tcp/2379 from `$FLEET_SUMMARY_CIDR`.
- Step 15: every data plane has the node access entry for
  `$EKS_NODE_ROLE` (type EC2, `AmazonEKSAutoNodePolicy`).
- Step 16: every data plane runs the `eqo-member` NodeClass and
  exactly one dynamic NodePool `$MEMBER_DYNAMIC_POOL` with its own
  member instance type, on-demand.

`scripts/aws/clusters.sh status` must agree with every row above.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a config field eksctl rejects (Steps 5,
  9), a stack output the render needs is missing, a
  `MEMBER_INSTANCE_TYPES` list whose length differs from `DATA_PLANES`
  (the create verb fails `shape: MEMBER_INSTANCE_TYPES has ...`), or a
  read-back that disagrees with the shape after the verb reported
  `ready`. Stop; report the step and the differing value.
- **flake** — EKS/CloudFormation throttling, a status read-back that
  lags the create, or the Signin 429 of parallel creates (Step 10).
  Re-run the verb or the read-back once, then stop.
- **environment blip** — expired credentials (every verb starts with
  `[clusters.sh] AWS identity:` or fails `no valid AWS credentials`); a
  workstation egress IP that fell off the endpoint allowlist (Step 12:
  every context timing out at once is the allowlist, not the clusters —
  compare `curl -s https://checkip.amazonaws.com` with Step 13 and let
  the owner update `EKS_ADMIN_CIDRS` in the binding).

The executor never deletes or force-retries a half-built cluster
stack: that is an `escalate:` with the verb's log attached.

## Blast radius

- Creates (through `clusters.sh create`): one EKS cluster `$FLEET-<c>`
  per member (with the eksctl CloudFormation stacks and the cluster
  security group it owns), one kubeconfig context per member in
  `$AWS_STATE_DIR/kubeconfig`, three cluster-SG rules per member, and
  on every data plane the node access entry and the `eqo-member`
  NodeClass/NodePool — all tagged `eqo:fleet=$FLEET` (clusters) or
  named for the fleet. On a plane that still carries static pools from
  an earlier fleet shape (`$MEMBER_DYNAMIC_POOL` with `spec.replicas`,
  `eqo-member-anchor*`) the create verb retires them before applying
  the dynamic pool; a fresh build has none.
- Never touches: the VPC/bastion stacks, the TGW and its attachments,
  any cluster or role NOT named for `$FLEET`, and the account's Auto
  Mode roles (reused, never modified). No delete runs in the build
  procedure — Step 17 (teardown mode) destroys exactly one named
  member's cluster.

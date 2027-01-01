#!/usr/bin/env bash
# AWS test fleet EKS clusters (#7), EKS Auto Mode. Run on the HOST.
#
#   scripts/aws/clusters.sh create  [cluster...]   default: all of AWS_CLUSTERS
#   scripts/aws/clusters.sh destroy [cluster...]
#   scripts/aws/clusters.sh render  [cluster...]   print eksctl configs
#   scripts/aws/clusters.sh kubeconfig             (re)write all contexts
#   scripts/aws/clusters.sh status
#   scripts/aws/clusters.sh member-pools [plane...]  converge the member
#                                    NodeClass + the dynamic NodePool in place,
#                                    retiring any static anchor pools (#8)
#
# Each cluster is <fleet>-<cluster> in that member's VPC (network.sh), on
# its three private subnets, private + allowlisted public API endpoint,
# access entries only (no aws-auth). The control-plane member (mgmt —
# when the shape has one; the shape is mgmt-optional, D2a/ADR-0047)
# gets Auto Mode's built-in node
# pools; each data plane gets the eqo-member NodeClass (all three private
# subnets) and ONE dynamic, unpinned eqo-member NodePool (#8, ADR-0036),
# on-demand member instance type — the plane's own entry of
# MEMBER_INSTANCE_TYPES (params.env; the mixed-arch shape gives one plane
# Graviton), else the single MEMBER_INSTANCE_TYPE; lib.sh's
# render_member_nodepool renders it. There are no static pools and no node is
# kept warm: a pending member pod makes Karpenter launch a node in the
# pod's zone. The pool carries no taints or member labels: members, the
# plane's operator and its Load Balancer Controller run on ordinary
# workers. Kubeconfig contexts (<fleet>-<cluster>) go to
# the binding's state dir kubeconfig, separate from the kind harness.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 create|destroy|render|member-pools [cluster...] | kubeconfig | status" >&2; exit 2; }
[ $# -ge 1 ] || usage
cmd="$1"; shift

targets=("$@")
if [ ${#targets[@]} -eq 0 ]; then targets=("${AWS_CLUSTERS[@]}"); fi
for c in "${targets[@]}"; do
  known_cluster "$c" || fail "unknown cluster '$c' (known: ${AWS_CLUSTERS[*]})"
done

EKS_KUBECONFIG="$AWS_STATE_DIR/kubeconfig"
ACCOUNT_ID=""

cluster_name() { echo "$FLEET-$1"; }
kctx()         { echo "$FLEET-$1"; }
is_dp()        { is_data_plane "$1"; }

eks_status() {
  awsx eks describe-cluster --name "$(cluster_name "$1")" \
    --query 'cluster.status' --output text 2>/dev/null || echo NONE
}

# kc <cluster> <kubectl args...>
kc() { local c="$1"; shift; kubectl --kubeconfig "$EKS_KUBECONFIG" --context "$(kctx "$c")" "$@"; }

# render_eksctl <cluster> — eksctl ClusterConfig on stdout
render_eksctl() {
  local c="$1" vs subnets az sub pools cidr private
  vs="$(vpc_stack "$c")"
  [ "$(stack_status "$vs")" != NONE ] || fail "$c: no VPC stack — run network.sh create $c"
  IFS=, read -r -a private <<< "$(stack_output "$vs" PrivateSubnetIds)"
  subnets=""
  while read -r sub az; do
    subnets+="      $az: {id: $sub}"$'\n'
  done < <(awsx ec2 describe-subnets --subnet-ids "${private[@]}" \
             --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text | sort -k2)
  # eksctl rejects nodeRoleARN with no built-in pools; data-plane nodes
  # get their role from the eqo-member NodeClass instead.
  if is_dp "$c"; then
    pools="nodePools: []"
  else
    pools="nodePools: [general-purpose, system]"$'\n'"  nodeRoleARN: arn:aws:iam::$ACCOUNT_ID:role/$EKS_NODE_ROLE"
  fi
  cidr=""
  for cidr_i in $(public_access_cidrs | tr ',' ' '); do cidr+="    - $cidr_i"$'\n'; done
  cat <<EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: $(cluster_name "$c")
  region: $AWS_REGION
  version: "$EKS_VERSION"
  tags:
    "eqo:fleet": "$FLEET"
    "eqo:cluster": "$c"
iam:
  serviceRoleARN: arn:aws:iam::$ACCOUNT_ID:role/$EKS_CLUSTER_ROLE
accessConfig:
  authenticationMode: API
  bootstrapClusterCreatorAdminPermissions: true
autoModeConfig:
  enabled: true
  $pools
vpc:
  id: $(stack_output "$vs" VpcId)
  clusterEndpoints:
    publicAccess: true
    privateAccess: true
  publicAccessCIDRs:
$cidr  subnets:
    private:
$subnets
EOF
}

# public_access_cidrs — EKS_ADMIN_CIDRS plus every fleet bastion's Elastic
# IP. An EKS endpoint name resolves to its private addresses only inside
# the cluster's own VPC; from another fleet VPC it resolves to the public
# endpoint, reached through that VPC's NAT instance. Allowlisting the NAT
# addresses lets the control plane (an EKS mgmt member, or any cluster
# attached to the fleet TGW — a ROSA control cluster included) reach
# every data-plane API (and the reverse) without
# a Route 53 Resolver per VPC.
public_access_cidrs() {
  local c bs ip cidrs="$EKS_ADMIN_CIDRS"
  for c in "${AWS_CLUSTERS[@]}"; do
    bs="$(bastion_stack "$c")"
    if [ "$(stack_status "$bs")" = NONE ]; then continue; fi
    ip="$(stack_output "$bs" BastionPublicIp)"
    if [ -n "$ip" ]; then cidrs+=" $ip/32"; fi
  done
  echo "$cidrs" | tr ' ' '\n' | sort -u | paste -sd, -
}

# sync_public_access <cluster> — reconcile the public endpoint allowlist
sync_public_access() {
  local c="$1" name want have
  name="$(cluster_name "$c")"
  want="$(public_access_cidrs)"
  have="$(awsx eks describe-cluster --name "$name" \
    --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' '\n' | sort -u | paste -sd, -)"
  if [ "$want" = "$have" ]; then return 0; fi
  log "$c: public endpoint allowlist $have -> $want"
  awsx eks update-cluster-config --name "$name" \
    --resources-vpc-config "endpointPublicAccess=true,endpointPrivateAccess=true,publicAccessCidrs=$want" >/dev/null
  awsx eks wait cluster-active --name "$name"
}

cluster_sg() {
  awsx eks describe-cluster --name "$(cluster_name "$1")" \
    --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text
}

# ensure_sg_rule <cluster> <sg> <from> <to> <description> — one inbound
# tcp rule from FLEET_SUMMARY_CIDR, idempotent on the exact port range.
ensure_sg_rule() {
  local c="$1" sg="$2" from="$3" to="$4" desc="$5" have
  have="$(awsx ec2 describe-security-group-rules \
    --filters "Name=group-id,Values=$sg" \
    --query "length(SecurityGroupRules[?!IsEgress && IpProtocol=='tcp' && FromPort==\`$from\` && ToPort==\`$to\` && CidrIpv4=='$FLEET_SUMMARY_CIDR'])" \
    --output text)"
  if [ "$have" != 0 ]; then return 0; fi
  awsx ec2 authorize-security-group-ingress --group-id "$sg" \
    --ip-permissions "IpProtocol=tcp,FromPort=$from,ToPort=$to,IpRanges=[{CidrIp=$FLEET_SUMMARY_CIDR,Description=$desc}]" >/dev/null
  if [ "$from" = "$to" ]; then
    log "$c: $sg tcp/$from from $FLEET_SUMMARY_CIDR"
  else
    log "$c: $sg tcp/$from-$to from $FLEET_SUMMARY_CIDR"
  fi
}

# open_cluster_sg <cluster> — fleet-wide ingress the operators and members
# need: the private API port, the whole NodePort range for the
# dynamically assigned per-member client/peer NodePorts (ADR-0030), and
# the member client port 2379 for the aws-nlb pod-IP target path — the
# NLB health checks and consumer traffic now reach podIP:2379 directly
# from the VIP VPC instead of nodeIP:NodePort (ADR-0031 D1-D3;
# gate-found at the #35 cue point: targets registered but
# Target.FailedHealthChecks because only 30000-32767 was open). The
# pre-#5 per-port client/peer rules are harmless leftovers until the
# next fleet rebuild.
open_cluster_sg() {
  local c="$1" sg
  sg="$(cluster_sg "$c")"
  ensure_sg_rule "$c" "$sg" "$CLUSTER_SG_API_PORT" "$CLUSTER_SG_API_PORT" "eqo fleet API"
  ensure_sg_rule "$c" "$sg" "$NODEPORT_RANGE_START" "$NODEPORT_RANGE_END" "eqo fleet NodePorts"
  ensure_sg_rule "$c" "$sg" 2379 2379 "eqo fleet pod client port (aws-nlb pod-IP targets)"
}

# node_access_entry <cluster> — data planes have no built-in pools, so
# EKS does not create the Auto Mode node access entry (create-node-class
# docs): EC2 type + AmazonEKSAutoNodePolicy.
node_access_entry() {
  local c="$1" name arn policy
  name="$(cluster_name "$c")"; arn="arn:aws:iam::$ACCOUNT_ID:role/$EKS_NODE_ROLE"
  policy=arn:aws:eks::aws:cluster-access-policy/AmazonEKSAutoNodePolicy
  if ! awsx eks describe-access-entry --cluster-name "$name" --principal-arn "$arn" >/dev/null 2>&1; then
    awsx eks create-access-entry --cluster-name "$name" --principal-arn "$arn" --type EC2 >/dev/null
  fi
  # The policy association is converged on its own, not only on create: a
  # run that died between the two calls left an entry with no policy, and
  # a re-run that returned on "entry exists" never attached it (#80).
  if ! awsx eks list-associated-access-policies --cluster-name "$name" --principal-arn "$arn" \
      --query 'associatedAccessPolicies[].policyArn' --output text 2>/dev/null | tr '\t' '\n' | grep -qxF "$policy"; then
    awsx eks associate-access-policy --cluster-name "$name" --principal-arn "$arn" \
      --policy-arn "$policy" --access-scope type=cluster >/dev/null
  fi
  log "$c: node access entry for $EKS_NODE_ROLE"
}

# apply_member_pool <cluster> — the eqo-member NodeClass and the one
# dynamic member NodePool (#8, ADR-0036).
#
# The pool is unpinned: no zone requirement, so Karpenter launches in any of
# the plane's three subnets. Zone placement is the control operator's job
# under EtcdCluster.spec.failureDomain=clusterZone — it assigns each member a
# zone and the member pod is constrained to it, so the pending pod is what
# makes Karpenter launch a node in that zone (and a bound EBS claim keeps the
# pod's replacements there). Nothing is kept warm: the control operator never
# selects a node (the member's address is adopted from wherever the pod
# lands), so there is no anchor to keep. The pool also hosts the plane's
# operator and Load Balancer Controller pods.
#
# Earlier fleet shapes left STATIC pools (spec.replicas), which launch no
# demand nodes and cannot drop replicas in place: the zone-pinned static
# eqo-member, then eqo-member-anchor and eqo-member-anchor-<zone>. They are
# all retired here before the dynamic pool is applied — this is the reshape
# verb for a live plane. Their nodes drain; member pods with bound zonal
# volumes reschedule in their volume's zone, re-advertising on the new node's
# IP (Karpenter folds bound-PV topology into launches).
apply_member_pool() {
  local c="$1" sg subnet_terms sub replicas p pool
  # Render the plane's pool FIRST: a bad per-plane shape (list length,
  # entry) must stop before anything is retired or applied.
  pool="$(render_member_nodepool "$c")"
  sg="$(cluster_sg "$c")"
  subnet_terms=""
  for sub in $(stack_output "$(vpc_stack "$c")" PrivateSubnetIds | tr ',' ' '); do
    subnet_terms+="    - id: $sub"$'\n'
  done
  replicas="$(kc "$c" get nodepool "$MEMBER_DYNAMIC_POOL" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
  if [ -n "$replicas" ]; then
    log "$c: retiring static NodePool $MEMBER_DYNAMIC_POOL (replicas=$replicas) for the dynamic shape"
    kc "$c" delete nodepool "$MEMBER_DYNAMIC_POOL" --wait=true --timeout=10m >/dev/null
  fi
  # Retire every static anchor pool from earlier shapes (eqo-member-anchor,
  # eqo-member-anchor-a|b|c).
  for p in $(kc "$c" get nodepools -o jsonpath='{.items[*].metadata.name}'); do
    case "$p" in
      eqo-member-anchor*)
        log "$c: retiring superseded static NodePool $p"
        kc "$c" delete nodepool "$p" --wait=true --timeout=10m >/dev/null ;;
    esac
  done
  kc "$c" apply -f - >/dev/null <<EOF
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
$pool
EOF
  log "$c: NodeClass eqo-member + $MEMBER_DYNAMIC_POOL (one dynamic pool, $(member_instance_type "$c") on-demand, <=$MEMBER_DYNAMIC_MAX_NODES nodes, unpinned, no static pools)"
}

# write_kubeconfig <c> — the context, then drop the AWS_PROFILE that
# update-kubeconfig pins into the user's exec env: the caller's own
# AWS_PROFILE (the binding, exported by lib.sh) must decide the identity,
# or a kubeconfig minted under the build profile silently stands in for
# the L4 runner (#45).
write_kubeconfig() {
  local c="$1" user
  awsx eks update-kubeconfig --name "$(cluster_name "$c")" --alias "$(kctx "$c")" \
    --kubeconfig "$EKS_KUBECONFIG" >/dev/null
  user="$(kubectl --kubeconfig "$EKS_KUBECONFIG" config view \
    -o jsonpath="{.contexts[?(@.name==\"$(kctx "$c")\")].context.user}")"
  kubectl --kubeconfig "$EKS_KUBECONFIG" config set-credentials "$user" --exec-env=AWS_PROFILE- >/dev/null
  chmod 600 "$EKS_KUBECONFIG"
}

create_one() {
  local c="$1" cfg st
  st="$(eks_status "$c")"
  if [ "$st" = NONE ]; then
    cfg="$AWS_STATE_DIR/eksctl-$c.yaml"
    render_eksctl "$c" > "$cfg"
    log "$c: eksctl create cluster ($cfg)"
    eksctl create cluster -f "$cfg" --profile "$AWS_PROFILE" --write-kubeconfig=false
  else
    log "$c: cluster $(cluster_name "$c") exists ($st)"
    awsx eks wait cluster-active --name "$(cluster_name "$c")"
  fi
  write_kubeconfig "$c"
  sync_public_access "$c"
  open_cluster_sg "$c"
  if is_dp "$c"; then
    node_access_entry "$c"
    apply_member_pool "$c"
  fi
  log "$c: ready (context $(kctx "$c"))"
}

destroy_one() {
  local c="$1"
  if [ "$(eks_status "$c")" = NONE ]; then log "$c: no cluster"; return 0; fi
  # Delete the pools first so Auto Mode terminates instances before the
  # cluster goes.
  if is_dp "$c"; then
    kc "$c" delete nodepools --all --wait=true --timeout=10m || true
  fi
  # EKS refuses a delete while the cluster has ANY update in progress (409
  # "currently has an update in progress") — including service-side ones the
  # harness never started; the stack then lands DELETE_FAILED with the
  # cluster still ACTIVE (#45 L6, second live down, mgmt). Wait for the
  # cluster to settle and retry: a re-issued delete resumes a DELETE_FAILED
  # stack.
  local try
  for try in 1 2 3; do
    wait_cluster_settled "$c"
    if eksctl delete cluster --name "$(cluster_name "$c")" --region "$AWS_REGION" \
         --profile "$AWS_PROFILE" --wait; then
      return 0
    fi
    [ "$(eks_status "$c")" = NONE ] && return 0
    log "$c: delete attempt $try failed with the cluster still present — settling, then retrying"
    sleep 60
  done
  fail "$c: cluster delete failed 3 times (see the eksctl output above)"
}

# wait_cluster_settled <c> — ACTIVE (or gone) with no InProgress update,
# bounded at 20 min.
wait_cluster_settled() {
  local c="$1" deadline st inprog id
  deadline=$(( $(date +%s) + 1200 ))
  while :; do
    st="$(eks_status "$c")"
    [ "$st" = NONE ] && return 0
    inprog=0
    if [ "$st" = ACTIVE ]; then
      for id in $(awsx eks list-updates --name "$(cluster_name "$c")" --query 'updateIds' --output text); do
        [ "$(awsx eks describe-update --name "$(cluster_name "$c")" --update-id "$id" \
              --query 'update.status' --output text)" = InProgress ] && inprog=1
      done
      [ "$inprog" = 0 ] && return 0
    fi
    [ "$(date +%s)" -lt "$deadline" ] || fail "$c: not settled after 20 min (status $st, update in progress: $inprog)"
    log "$c: waiting for the cluster to settle (status $st, update in progress: $inprog)"
    sleep 30
  done
}

status() {
  local c st nodes
  printf '%-5s %-10s %-9s %s\n' CLUSTER STATUS VERSION NODES
  for c in "${AWS_CLUSTERS[@]}"; do
    st="$(eks_status "$c")"
    nodes="-"
    if [ "$st" = ACTIVE ] && [ -f "$EKS_KUBECONFIG" ]; then
      nodes="$(kc "$c" get nodes --no-headers \
        -L node.kubernetes.io/instance-type,topology.kubernetes.io/zone,karpenter.sh/capacity-type \
        2>/dev/null | awk '{printf "%s(%s,%s,%s,%s) ", $1, $2, $6, $7, $8}' || true)"
      if [ -z "$nodes" ]; then nodes="none"; fi
    fi
    printf '%-5s %-10s %-9s %s\n' "$c" "$st" \
      "$(awsx eks describe-cluster --name "$(cluster_name "$c")" --query cluster.version --output text 2>/dev/null || echo -)" \
      "$nodes"
  done
}

require_identity
ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
case "$cmd" in
  create)     for c in "${targets[@]}"; do create_one "$c"; done ;;
  destroy)    for c in "${targets[@]}"; do destroy_one "$c"; done ;;
  kubeconfig) for c in "${AWS_CLUSTERS[@]}"; do
                if [ "$(eks_status "$c")" = ACTIVE ]; then write_kubeconfig "$c"; fi
              done
              log "contexts written to $EKS_KUBECONFIG" ;;
  status)     status ;;
  render)     for c in "${targets[@]}"; do render_eksctl "$c"; echo ---; done ;;
  member-pools)
              for c in "${targets[@]}"; do
                if is_dp "$c"; then apply_member_pool "$c"; fi
              done ;;
  *) usage ;;
esac

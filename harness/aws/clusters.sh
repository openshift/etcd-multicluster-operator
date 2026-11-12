#!/usr/bin/env bash
# AWS test fleet EKS clusters (#7), EKS Auto Mode. Run on the HOST.
#
#   harness/aws/clusters.sh create  [cluster...]   default: all of AWS_CLUSTERS
#   harness/aws/clusters.sh destroy [cluster...]
#   harness/aws/clusters.sh render  [cluster...]   print eksctl configs
#   harness/aws/clusters.sh kubeconfig             (re)write all contexts
#   harness/aws/clusters.sh status
#   harness/aws/clusters.sh member-pools [plane...]  converge the member
#                                    NodeClass + NodePools in place (#8)
#
# Each cluster is <fleet>-<cluster> in that member's VPC (network.sh), on
# its three private subnets, private + allowlisted public API endpoint,
# access entries only (no aws-auth). mgmt gets Auto Mode's built-in node
# pools; each data plane gets the eqo-member NodeClass (all three private
# subnets), one static zone-pinned anchor NodePool per zone (replicas: 1)
# and an unpinned dynamic member NodePool (#8, ADR-0036), all
# MEMBER_INSTANCE_TYPE on-demand. The pools carry no taints or member
# labels: members run on ordinary workers. Kubeconfig contexts
# (<fleet>-<cluster>) go to
# harness/state/aws/kubeconfig, separate from the kind harness.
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
# addresses lets mgmt reach every data-plane API (and the reverse) without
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
  local c="$1" name arn
  name="$(cluster_name "$c")"; arn="arn:aws:iam::$ACCOUNT_ID:role/$EKS_NODE_ROLE"
  if awsx eks describe-access-entry --cluster-name "$name" --principal-arn "$arn" >/dev/null 2>&1; then
    return 0
  fi
  awsx eks create-access-entry --cluster-name "$name" --principal-arn "$arn" --type EC2 >/dev/null
  awsx eks associate-access-policy --cluster-name "$name" --principal-arn "$arn" \
    --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSAutoNodePolicy \
    --access-scope type=cluster >/dev/null
  log "$c: node access entry for $EKS_NODE_ROLE"
}

# plane_zones <cluster> — the AZ names of the cluster's private subnets
plane_zones() {
  local subs
  subs="$(stack_output "$(vpc_stack "$1")" PrivateSubnetIds | tr ',' ' ')"
  # shellcheck disable=SC2086
  awsx ec2 describe-subnets --subnet-ids $subs \
    --query 'Subnets[].AvailabilityZone' --output text | tr '\t' '\n' | sort -u
}

# anchor_pool_name <zone> — eqo-member-anchor-a for us-east-2a
anchor_pool_name() { printf '%s-%s\n' "$MEMBER_ANCHOR_POOL_PREFIX" "${1: -1}"; }

# apply_member_pool <cluster> — the eqo-member NodeClass, one static
# anchor NodePool per zone, and the dynamic member NodePool (#8, ADR-0036).
#
# Zone placement is the control operator's job under
# EtcdCluster.spec.failureDomain=clusterZone. It picks a member's zone
# where the plane has a Ready node, advertises that node's IP, and
# constrains the pod to the same zone, because the advertised anchor and
# the pod must share a zone or the member dies with the anchor's zone. So
# every plane keeps a Ready anchor in EACH zone: one static pool per zone,
# replicas 1, pinned with topology.kubernetes.io/zone. Static pools keep a
# fixed count regardless of pod demand. The dynamic pool, unpinned, adds
# surge nodes for pods that do not fit an anchor.
#
# spec.replicas cannot be removed from a static NodePool, and earlier
# fleet shapes left static pools under other names (the zone-pinned static
# eqo-member, the single unpinned eqo-member-anchor). Those are deleted
# before the new set is applied. Their nodes drain, and member pods with
# bound zonal volumes reschedule in their volume's zone (Karpenter folds
# bound-PV topology into launches).
apply_member_pool() {
  local c="$1" sg subnet_terms sub replicas zone pool docs="" keep="" p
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
  for zone in $(plane_zones "$c"); do
    pool="$(anchor_pool_name "$zone")"
    keep+=" $pool"
    docs+="---
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: $pool
spec:
  replicas: 1
  limits:
    nodes: 2
  template:
    metadata:
      labels:
        $MEMBER_ANCHOR_LABEL: \"true\"
    spec:
      nodeClassRef:
        group: eks.amazonaws.com
        kind: NodeClass
        name: eqo-member
      expireAfter: $MEMBER_EXPIRE_AFTER
      requirements:
        - key: topology.kubernetes.io/zone
          operator: In
          values: [\"$zone\"]
        - key: node.kubernetes.io/instance-type
          operator: In
          values: [\"$MEMBER_INSTANCE_TYPE\"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: [\"on-demand\"]
"
  done
  # Retire any other static member pool (earlier shapes).
  for p in $(kc "$c" get nodepools -o jsonpath='{.items[*].metadata.name}'); do
    case "$p" in
      "$MEMBER_ANCHOR_POOL_PREFIX"*)
        if [[ " $keep " != *" $p "* ]]; then
          log "$c: retiring superseded static NodePool $p"
          kc "$c" delete nodepool "$p" --wait=true --timeout=10m >/dev/null
        fi ;;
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
${docs}---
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
          values: ["$MEMBER_INSTANCE_TYPE"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
EOF
  log "$c: NodeClass eqo-member + anchor pools [${keep# }] (static, 1 each, zone-pinned) + $MEMBER_DYNAMIC_POOL (dynamic, <=$MEMBER_DYNAMIC_MAX_NODES, unpinned)"
}

# anchor_ready <cluster> <zone> — some anchor node in <zone> is Ready
anchor_ready() {
  local n
  for n in $(kc "$1" get nodes -l "$MEMBER_ANCHOR_LABEL=true,topology.kubernetes.io/zone=$2" \
      -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    [ "$(kc "$1" get node "$n" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] && return 0
  done
  return 1
}

# wait_anchor <cluster> — every zone has a Ready anchor node (15m budget)
wait_anchor() {
  local c="$1" zone ok _ want
  want="$(plane_zones "$c" | tr '\n' ' ')"
  for _ in $(seq 1 90); do
    ok=1
    for zone in $want; do anchor_ready "$c" "$zone" || { ok=0; break; }; done
    if [ $ok = 1 ]; then log "$c: Ready anchor in every zone ($want)"; return 0; fi
    sleep 10
  done
  fail "$c: not every zone has a Ready anchor node after 15m"
}

write_kubeconfig() {
  local c="$1"
  awsx eks update-kubeconfig --name "$(cluster_name "$c")" --alias "$(kctx "$c")" \
    --kubeconfig "$EKS_KUBECONFIG" >/dev/null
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
  # Static NodePools keep their node; delete pools first so Auto Mode
  # terminates instances before the cluster goes.
  if is_dp "$c"; then
    kc "$c" delete nodepools --all --wait=true --timeout=10m || true
  fi
  eksctl delete cluster --name "$(cluster_name "$c")" --region "$AWS_REGION" \
    --profile "$AWS_PROFILE" --wait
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
                if is_dp "$c"; then apply_member_pool "$c"; wait_anchor "$c"; fi
              done ;;
  *) usage ;;
esac

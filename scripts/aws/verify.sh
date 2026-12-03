#!/usr/bin/env bash
# Fleet connectivity check (#7, ADR-0030). Run on the HOST after
# clusters.sh create (and, for the member-path checks, after a quorum is
# launched).
#
#   scripts/aws/verify.sh
#
# Proves the paths the operators and members need:
#   0. every cluster security group admits the whole NodePort range
#      (30000-32767) and the private API port from FLEET_SUMMARY_CIDR —
#      members advertise per-member NodePorts now, not fixed ports.
#   1. mgmt -> every data-plane API server — the control operator's path
#      (ADR-0014): by name (public endpoint via mgmt's NAT instance, on the
#      allowlist), and by private endpoint IP over the TGW.
#   2. every live member's actual advertised ports, read from the
#      EtcdCluster status: each member's Service publishes exactly the
#      NodePorts in status.endpoints, kube-proxy has a ready endpoint for
#      it (the Service has an EndpointSlice), and every other member node
#      reaches this member's node on BOTH its client and peer NodePorts
#      over the TGW. Every member Service must be externalTrafficPolicy
#      Local and no member pod may carry the peer SAN-verification skip
#      (ADR-0036: the check is ON); every member advertises its pod's own
#      node IP (Member.spec.advertisement.address == the pod's status.hostIP ==
#      Member.status.nodeIP, spec.advertisement.nodeName == the pod's node).
#      With no live
#      quorum these checks are reported as
#      skipped (nothing to dial), never guessed. Checks are scoped to
#      harness-owned quorums (label harness-quorum=true); foreign
#      quorums on the shared fleet are reported and ignored.
#   2b. the operator-owned endpoint tier (ADR-0031, ADR-0043): every live
#      aws-nlb quorum's status.endpoint is the pool NLB and port of the
#      listener AWS holds tagged with the quorum (the operator picks the
#      port from --endpoint-port-range; nothing declares it), no two
#      quorums share an (NLB, port), no pool NLB exceeds 50 listeners,
#      and its target group holds exactly the member pod IPs on :2379 —
#      the set the planes' Load Balancer Controllers reconcile through
#      TargetGroupBindings. Only read-only nlb.sh verbs are used. With no
#      EtcdCluster on the fleet at all, no pool NLB and no available
#      member EBS volume may remain (zero quorums = zero NLBs).
#   2c. every live member's storage backing (#13, ADR-0032): the data
#      claim <member>-data exists, is Bound, carries the fleet's gp3
#      StorageClass and Filesystem volume mode, and the member pod mounts
#      it at /var/lib/etcd-member. This asserts the post-#13 target state:
#      a member created before the rollout keeps its hostPath until it is
#      replaced, and fails these rows until then (storage is immutable for
#      a member's life).
#   3. member node egress to the internet through its NAT instance (image
#      pulls without ECR endpoints).
#   4. STS data-plane access (#18, ADR-0035): every plane's EKS access
#      entry maps the fleet dp-admin role to group
#      etcd-multicluster-control; the role's trust pins the control
#      operator's SA through the mgmt OIDC provider; the control
#      ClusterRole/binding exist on every plane; no static identity
#      remains (no quorum-control SA, no <dp>-kubeconfig Secret, every
#      Dataplane on spec.sts, the operator carrying --aws-sts-role-arn,
#      the mgmt role carrying sts-assume-role).
#   4b. IAM policy smoke (#38): for every harness/product role (mgmt
#      control-operator, dp-admin, every plane LBC) the live trust and
#      inline policies equal the versioned templates rendered for this
#      binding (canonical JSON, diff printed naming role and policy),
#      Access Analyzer returns zero ERROR/SECURITY_WARNING findings on
#      each rendered document, and the policy simulator answers the
#      exact #35 ARN shapes (quorum target groups allowed, foreign
#      denied; the pool NLB allowed, a foreign NLB denied).
#   4c. members are IAM-free (#45, note 25321100): the member
#      operator's ServiceAccount carries no IRSA annotation and no pod
#      in a quorum namespace carries IRSA credentials.
#   5. failure-domain policy plumbing (#8, ADR-0036): the dp-admin role
#      allows ec2:DescribeSubnets; every Dataplane carries the three
#      hydrated zones of its VPC (derived from its private subnets,
#      region-agnostic); every plane runs exactly
#      one member NodePool, dynamic (no replicas) with no zone requirement,
#      and no static or anchor pool or anchor-labelled node remains; the
#      control operator no longer carries the retired
#      --max-members-per-node flag; every live harness quorum reports
#      PlacementVerified=True. No node count is asserted anywhere: planes
#      scale from zero.
#   6. control-owned placement (#42, ADR-0039): every live harness quorum's
#      status.placement.current counts spec.members, and its target equals
#      current set-wise (a settled quorum — nothing in flight).
# Prints PASS/FAIL per check and exits nonzero on any FAIL. Probe pods are
# deleted on exit.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/probe-lib.sh"  # run_pod, tcp_from, api_private_any + PROBE_IMAGE (#45 C5: shared with fleet.sh's sanity)

KCFG="$AWS_STATE_DIR/kubeconfig"
NS=eqo-verify
MGMT=mgmt
DPS=()
for c in "${AWS_CLUSTERS[@]}"; do
  if is_data_plane "$c"; then DPS+=("$c"); fi
done
TMP="$(mktemp -d)"

kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

failures=0
check() { # check <label> <command...> — up to 3 tries; retries are reported
  local label="$1" try; shift
  for try in 1 2 3; do
    if "$@" >/dev/null 2>&1; then
      if [ "$try" -gt 1 ]; then printf 'PASS  %s (try %d)\n' "$label" "$try"
      else printf 'PASS  %s\n' "$label"; fi
      return 0
    fi
    sleep 5
  done
  printf 'FAIL  %s\n' "$label"; failures=$((failures + 1))
}

cleanup() {
  local c
  rm -rf "$TMP"
  for c in "$MGMT" "${DPS[@]}"; do
    kc "$c" delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

# member_node <dp> — a node hosting a member pod on the plane ("" when the
# plane hosts none): the probe source for the member-path checks, so the
# source address is a member node's, as a member pod's would be.
member_node() {
  kc "$1" get pods -A -l app.kubernetes.io/name=etcd-member \
    -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true
}

cluster_sg() {
  awsx eks describe-cluster --name "$FLEET-$1" \
    --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text
}

# sg_has_rule <sg> <from> <to> — an inbound tcp rule for the exact range
# from FLEET_SUMMARY_CIDR exists
sg_has_rule() {
  local sg="$1" from="$2" to="$3"
  [ "$(awsx ec2 describe-security-group-rules \
    --filters "Name=group-id,Values=$sg" \
    --query "length(SecurityGroupRules[?!IsEgress && IpProtocol=='tcp' && FromPort==\`$from\` && ToPort==\`$to\` && CidrIpv4=='$FLEET_SUMMARY_CIDR'])" \
    --output text)" != 0 ]
}

# url_host <https://host:port> / url_port <https://host:port>
url_host() { printf '%s' "$1" | sed -nE 's#^https://([^:]+):([0-9]+).*#\1#p'; }
url_port() { printf '%s' "$1" | sed -nE 's#^https://([^:]+):([0-9]+).*#\2#p'; }

# member_service_ok <dp> <namespace> <member> <client-port> <peer-port>
# <policy> — the member's Service publishes exactly the advertised
# NodePorts and uses the given policy (Local for every member, ADR-0036)
member_service_ok() {
  local dp="$1" ns="$2" m="$3" cport="$4" pport="$5" want="$6"
  local got_c got_p policy
  got_c="$(kc "$dp" -n "$ns" get service "$m" -o jsonpath='{.spec.ports[?(@.name=="client")].nodePort}')"
  got_p="$(kc "$dp" -n "$ns" get service "$m" -o jsonpath='{.spec.ports[?(@.name=="peer")].nodePort}')"
  policy="$(kc "$dp" -n "$ns" get service "$m" -o jsonpath='{.spec.externalTrafficPolicy}')"
  [ "$got_c" = "$cport" ] && [ "$got_p" = "$pport" ] && [ "$policy" = "$want" ]
}

# member_address_ok <dp> <namespace> <member> — the member advertises the IP
# of the node its pod runs on (ADR-0036 I3): spec address, status node IP and
# the pod's own hostIP agree, and spec.advertisement.nodeName is the pod's node.
member_address_ok() {
  local dp="$1" ns="$2" m="$3" addr node stip podip podnode
  addr="$(kc "$dp" -n "$ns" get member "$m" -o jsonpath='{.spec.advertisement.address}')"
  node="$(kc "$dp" -n "$ns" get member "$m" -o jsonpath='{.spec.advertisement.nodeName}')"
  stip="$(kc "$dp" -n "$ns" get member "$m" -o jsonpath='{.status.nodeIP}')"
  podip="$(kc "$dp" -n "$ns" get pod "$m" -o jsonpath='{.status.hostIP}')"
  podnode="$(kc "$dp" -n "$ns" get pod "$m" -o jsonpath='{.spec.nodeName}')"
  [ -n "$addr" ] && [ "$addr" = "$podip" ] && [ "$addr" = "$stip" ] && [ -n "$node" ] && [ "$node" = "$podnode" ]
}

# member_san_check_on <dp> <namespace> <member> — no container of the member
# pod carries a peer SAN-verification skip flag (ADR-0036 I5)
member_san_check_on() {
  kc "$1" -n "$2" get pod "$3" -o json | jq -e \
    '[.spec.containers[]? | ((.args // []) + (.command // []))[] | select(contains("skip-client-san"))] | length == 0' >/dev/null
}

# member_pvc_ok <dp> <namespace> <member> — the member's data claim
# exists, is Bound, uses the fleet's gp3 class and Filesystem mode (#13,
# ADR-0032). volumeMode unset means the API default, Filesystem.
member_pvc_ok() {
  local dp="$1" ns="$2" m="$3" phase class mode
  phase="$(kc "$dp" -n "$ns" get pvc "$m-data" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  class="$(kc "$dp" -n "$ns" get pvc "$m-data" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
  mode="$(kc "$dp" -n "$ns" get pvc "$m-data" -o jsonpath='{.spec.volumeMode}' 2>/dev/null || true)"
  [ "$phase" = Bound ] && [ "$class" = "$MEMBER_STORAGE_CLASS" ] \
    && { [ -z "$mode" ] || [ "$mode" = Filesystem ]; }
}

# member_pvc_mount_ok <dp> <namespace> <member> — the member pod's etcd
# container mounts the member's data claim at the member data path
member_pvc_mount_ok() {
  local dp="$1" ns="$2" m="$3" ok
  ok="$(kc "$dp" -n "$ns" get pod "$m" -o json 2>/dev/null | jq -r \
    --arg path /var/lib/etcd-member --arg claim "$m-data" '
      .spec as $s
      | [ $s.containers[]? | select(.name == "etcd") | .volumeMounts[]?
          | select(.mountPath == $path) | .name ] as $mounted
      | [ $s.volumes[]? | select(.persistentVolumeClaim.claimName == $claim) | .name ] as $claims
      | any($mounted[]; . as $n | any($claims[]; . == $n))' 2>/dev/null || true)"
  [ "$ok" = true ]
}

# member_endpoints_ok <dp> <namespace> <member> — kube-proxy has a ready
# endpoint for the member Service (the EndpointSlice carries an address)
member_endpoints_ok() {
  local dp="$1" ns="$2" m="$3" ips
  ips="$(kc "$dp" -n "$ns" get endpointslice -l "kubernetes.io/service-name=$m" \
    -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true)"
  [ -n "$ips" ]
}

# --- endpoint tier (ADR-0031): the operator-owned fleet NLB --------------
NLB="$AWS_DIR/nlb.sh"

# tg_targets <mgmt-ns> <quorum> — the target table nlb.sh reads, "ip:port" sorted
tg_targets() {
  { QUORUM_NAMESPACE="$1" "$NLB" status "$2" 2>/dev/null || true; } | awk 'NF >= 2 {print $1 ":" $2}' | sort -u
}

# member_pod_targets <quorum> — every member EndpointSlice address on the
# etcd container port (2379): what the planes' LBCs register (D3). A
# Service is named after its member, and a member's name is not its plane
# (#42, ND11: <quorum>-<plane>-a/-b from status.placement.current), so the
# quorum's Services on each plane are enumerated, not composed.
member_pod_targets() {
  local mgmt_ns="$1" q="$2" c svc ips
  # The quorum's Services live in its fleet namespace (#54, ADR-0049), read
  # off the CR by (management namespace, name) — two same-named quorums in
  # two management namespaces are the point of the fleet identity, so the
  # name alone cannot resolve it.
  local ns
  ns="$(kc "$MGMT" -n "$mgmt_ns" get etcdcluster "$q" \
    -o jsonpath='{.status.fleet.id}' 2>/dev/null || true)"
  [ -n "$ns" ] || return 1
  for c in "${DPS[@]}"; do
    for svc in $(kc "$c" -n "$ns" get services -o name 2>/dev/null \
        | sed -n "s|^service/$q-||p" || true); do
      [ -n "$svc" ] || continue
      ips="$(kc "$c" -n "$ns" get endpointslice -l "kubernetes.io/service-name=$q-$svc" \
        -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true)"
      for ip in $ips; do printf '%s:2379\n' "$ip"; done
    done
  done | sort -u
}

# tg_tracks_pods <mgmt-ns> <quorum> — AWS target membership equals the member pod IPs
tg_tracks_pods() {
  local want have
  want="$(member_pod_targets "$1" "$2")"
  have="$(tg_targets "$1" "$2")"
  [ -n "$have" ] && [ "$have" = "$want" ]
}

# endpoint_is_pool_slot <mgmt-ns> <quorum> <url> — status.endpoint is exactly the
# pool NLB DNS name and port of the listener AWS holds tagged with the
# quorum (nlb.sh slot): the published URL agrees with the store, and the
# port lies inside the operator's --endpoint-port-range.
ENDPOINT_PORT_RANGE="${ENDPOINT_PORT_RANGE:-2379-2428}"
endpoint_is_pool_slot() {
  local slot dns port
  slot="$(QUORUM_NAMESPACE="$1" "$NLB" slot "$2" 2>/dev/null || true)"
  [ "$(printf '%s\n' "$slot" | grep -c .)" = 1 ] || return 1
  read -r _ dns port <<< "$slot"
  [ "$3" = "https://$dns:$port" ] \
    && [ "$port" -ge "${ENDPOINT_PORT_RANGE%-*}" ] && [ "$port" -le "${ENDPOINT_PORT_RANGE#*-}" ]
}

# endpoints_unique <urls...> — no two published endpoints are the same
# (NLB, port): the allocator's core invariant
endpoints_unique() {
  [ "$(printf '%s\n' "$@" | sort | uniq -d | grep -c .)" = 0 ]
}

# pool_within_quota — no pool NLB holds more than 50 listeners (G1: the
# non-adjustable quota; the operator's --endpoint-port-range must fit it)
pool_within_quota() {
  local name n
  while read -r name _ n; do
    [ -n "$name" ] || continue
    [ "$n" -le 50 ] || return 1
  done < <("$NLB" pool)
}

# no_pool_nlbs — zero quorums = zero NLBs, pool-wide
no_pool_nlbs() { [ "$("$NLB" pool | grep -c .)" = 0 ]; }

# no_available_member_volumes — the CSI driver left no unattached member
# EBS volume behind
no_available_member_volumes() {
  [ "$(awsx ec2 describe-volumes \
    --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
    --query "length(Volumes[?State=='available'])" --output text)" = 0 ]
}

require_identity

# --- 0. cluster SGs admit the NodePort range and the API port ------------
for c in "${AWS_CLUSTERS[@]}"; do
  sg="$(cluster_sg "$c")"
  check "$c: cluster SG admits tcp/$NODEPORT_RANGE_START-$NODEPORT_RANGE_END from $FLEET_SUMMARY_CIDR" \
    sg_has_rule "$sg" "$NODEPORT_RANGE_START" "$NODEPORT_RANGE_END"
  check "$c: cluster SG admits tcp/$CLUSTER_SG_API_PORT from $FLEET_SUMMARY_CIDR" \
    sg_has_rule "$sg" "$CLUSTER_SG_API_PORT" "$CLUSTER_SG_API_PORT"
done

# --- 1. mgmt -> data-plane API endpoints -----------------------------------
run_pod "$MGMT" client false "" 'exec sleep infinity'

for c in "${DPS[@]}"; do
  ep="$(awsx eks describe-cluster --name "$FLEET-$c" --query cluster.endpoint --output text)"
  host="${ep#https://}"
  check "mgmt -> $c API by name (public endpoint via NAT)" \
    kc "$MGMT" -n "$NS" exec client -- curl -sk -m 10 -o /dev/null "$ep/version"
  # EKS rotates its control-plane ENIs (old and new coexist; a fresh one may
  # not answer yet): pass when any in-use ENI answers over the TGW (#45 L2).
  read -r -a pips <<<"$(awsx ec2 describe-network-interfaces \
    --filters "Name=description,Values=Amazon EKS $FLEET-$c" "Name=status,Values=in-use" \
    --query 'NetworkInterfaces[].PrivateIpAddress' --output text | tr '\t\n' '  ')"
  check "mgmt -> $c API private endpoint over TGW (one of: ${pips[*]})" \
    api_private_any "$ep" "$host" "${pips[@]}"
done

# --- 2. member paths from the live status.endpoints -----------------------
# Source probe pods: hostNetwork on each member node, so the source address
# is the node's (the path a member pod takes).
for c in "${DPS[@]}"; do
  # A node hosting a member pod when the plane has one; otherwise the probe
  # pod is unpinned and the plane launches a node for it.
  run_pod "$c" client true "$(member_node "$c")" 'exec sleep infinity'
done

# Member rows: management namespace, quorum, FLEET NAMESPACE, plane, client
# URL, peer URL — straight from the operator's status, never a fixed port.
# The plane namespace is status.fleet.id (#54, ADR-0049): the quorum's bare
# name is not what its members live in. The fleet is shared
# (#18 steer): only harness-created quorums (label harness-quorum=true)
# are this harness's to check. Foreign quorums are reported and ignored,
# never failed on.
kc "$MGMT" get etcdclusters -A -o json > "$TMP/etcdclusters-all.json"
jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' \
  "$TMP/etcdclusters-all.json" > "$TMP/etcdclusters.json"
foreign_quorums="$(jq '[.items[] | select(.metadata.labels["harness-quorum"] != "true")] | length' \
  "$TMP/etcdclusters-all.json")"
if [ "${foreign_quorums:-0}" -gt 0 ]; then
  log "$foreign_quorums EtcdCluster(s) not harness-owned, ignored (harness-quorum != true)"
fi
jq -r '.items[]
       | .metadata.namespace as $ns
       | .metadata.name as $q
       | .status.fleet.id as $fid
       | .status.memberStatuses[]?
       | [$ns, $q, $fid, .dataPlane, .name, .clientEndpoint, .peerEndpoint] | @tsv' \
  "$TMP/etcdclusters.json" > "$TMP/members.tsv" 2>/dev/null || true

row_count="$(grep -c . "$TMP/members.tsv" || true)"
if [ "${row_count:-0}" -eq 0 ]; then
  log "no live member endpoints published; member-path checks skipped (run after launch)"
else
  while IFS=$'\t' read -r ns quorum fid dp member client_url peer_url; do
    [ -n "$dp" ] || continue
    [ -n "$fid" ] || { check "$dp/$quorum: quorum publishes its fleet identity (status.fleet.id)" false; continue; }
    cport="$(url_port "$client_url")"; pport="$(url_port "$peer_url")"
    # $fid is the quorum's fleet namespace on every data plane (#54,
    # ADR-0049); $ns is the management-side namespace of the EtcdCluster and
    # does not exist on the member clusters.
    # Uniform peer posture (ADR-0036 D12): every member Service is Local,
    # whatever the backing, and the peer SAN check is on.
    policy="Local"
    check "$dp/$quorum: Service $member publishes NodePorts $cport/$pport ($policy)" \
      member_service_ok "$dp" "$fid" "$member" "$cport" "$pport" "$policy"
    check "$dp/$quorum: member $member advertises its pod's node IP ($(url_host "$client_url"))" \
      member_address_ok "$dp" "$fid" "$member"
    check "$dp/$quorum: no pod flag skips the peer SAN check on $member" \
      member_san_check_on "$dp" "$fid" "$member"
    check "$dp/$quorum: kube-proxy has a ready endpoint for $member" \
      member_endpoints_ok "$dp" "$fid" "$member"
    check "$dp/$quorum: PVC $member-data Bound on $MEMBER_STORAGE_CLASS (Filesystem)" \
      member_pvc_ok "$dp" "$fid" "$member"
    check "$dp/$quorum: member pod $member mounts PVC $member-data at /var/lib/etcd-member" \
      member_pvc_mount_ok "$dp" "$fid" "$member"
  done < "$TMP/members.tsv"

  # Endpoint tier: for each live aws-nlb quorum, the consumer URL in
  # status.endpoint and the target group the LBCs maintain.
  jq -r '.items[]
         | select((.spec.endpoint.provider // "external") == "aws-nlb")
         | [.metadata.namespace, .metadata.name, (.status.endpoint // "")]
         | @tsv' "$TMP/etcdclusters.json" > "$TMP/awsnlb-quorums.tsv" 2>/dev/null || true
  if [ ! -s "$TMP/awsnlb-quorums.tsv" ]; then
    log "no live aws-nlb quorums; endpoint-tier checks skipped (run after launch)"
  else
    urls=()
    while IFS=$'\t' read -r ns quorum url; do
      [ -n "$quorum" ] || continue
      urls+=("$url")
      check "$ns/$quorum: status.endpoint is the pool slot AWS holds for it, port in $ENDPOINT_PORT_RANGE" \
        endpoint_is_pool_slot "$ns" "$quorum" "$url"
      check "$ns/$quorum: TG targets equal the member pod IPs on :2379" \
        tg_tracks_pods "$ns" "$quorum"
    done < "$TMP/awsnlb-quorums.tsv"
    check "no two live aws-nlb quorums publish the same (NLB, port)" endpoints_unique "${urls[@]}"
    check "no pool NLB exceeds the 50-listener quota" pool_within_quota
  fi

  # Node <-> node over the two NodePorts of ONE member: the raft peer path
  # across VPCs over the TGW, admitted by the NodePort-range SG rule.
  # members.tsv rows are ns, quorum, fid, plane, member, client URL, peer URL —
  # seven columns (#54 added status.fleet.id); both fid and member must be read
  # off or every later field shifts.
  IFS=$'\t' read -r ns quorum _fid dstdp _member client_url peer_url < "$TMP/members.tsv"
  dst_ip="$(url_host "$client_url")"
  cport="$(url_port "$client_url")"; pport="$(url_port "$peer_url")"
  for src in "${DPS[@]}"; do
    [ "$src" != "$dstdp" ] || continue
    check "$src -> $dstdp ${dst_ip}:$cport (client NodePort over TGW)" \
      tcp_from "$src" "$dst_ip" "$cport"
    check "$src -> $dstdp ${dst_ip}:$pport (peer NodePort over TGW)" \
      tcp_from "$src" "$dst_ip" "$pport"
  done
fi

# --- 3. member node egress via NAT -----------------------------------------
for c in "${DPS[@]}"; do
  check "$c member node -> internet (NAT)" \
    kc "$c" -n "$NS" exec client -- curl -s -m 10 -o /dev/null https://quay.io/v2/
done

# --- 4. STS data-plane access (#18, ADR-0035) ------------------------------
# The control operator reaches each plane as the fleet dp-admin role,
# mapped by an EKS access entry to the control Kubernetes group; the
# member-operator repo owns the ClusterRole. Nothing static may exist in
# AWS for the control path.
CONTROL_NS=etcd-multicluster-operator
CONTROL_SA=etcd-multicluster-operator-controller-manager
MGMT_ROLE="$FLEET-mgmt-control-operator"
DP_ADMIN_ARN="arn:aws:iam::$(awsx sts get-caller-identity --query Account --output text):role/$DP_ADMIN_ROLE"

# access_entry_ok <dp> — a STANDARD entry maps the dp-admin role to the
# control group and username
access_entry_ok() {
  local c="$1" groups user type
  groups="$(awsx eks describe-access-entry --cluster-name "$FLEET-$c" \
    --principal-arn "$DP_ADMIN_ARN" --query 'accessEntry.kubernetesGroups' \
    --output text 2>/dev/null | tr '\t' ' ' || true)"
  user="$(awsx eks describe-access-entry --cluster-name "$FLEET-$c" \
    --principal-arn "$DP_ADMIN_ARN" --query 'accessEntry.username' \
    --output text 2>/dev/null || true)"
  type="$(awsx eks describe-access-entry --cluster-name "$FLEET-$c" \
    --principal-arn "$DP_ADMIN_ARN" --query 'accessEntry.type' \
    --output text 2>/dev/null || true)"
  [ "$type" = STANDARD ] && [ "$user" = "$CONTROL_K8S_GROUP" ] \
    && [[ " $groups " == *" $CONTROL_K8S_GROUP "* ]]
}

# dp_admin_trust_ok — the dp-admin role trusts the control operator SA
# through the mgmt OIDC provider (D1's pin), not merely by role name
dp_admin_trust_ok() {
  local raw doc
  raw="$(awsx iam get-role --role-name "$DP_ADMIN_ROLE" \
    --query 'Role.AssumeRolePolicyDocument' --output text 2>/dev/null || true)"
  [ -n "$raw" ] || return 1
  doc="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]))' \
    "$raw" 2>/dev/null || true)"
  [[ "$doc" == *"system:serviceaccount:$CONTROL_NS:$CONTROL_SA"* \
     && "$doc" == *"oidc-provider"* ]]
}

# control_rbac_ok <dp> — the member-operator-owned ClusterRole and its
# group binding are present on the plane
control_rbac_ok() {
  kc "$1" get clusterrole "$CONTROL_K8S_GROUP" >/dev/null 2>&1 \
    && kc "$1" get clusterrolebinding "$CONTROL_K8S_GROUP" >/dev/null 2>&1
}

# no_static_sa <dp> — the retired static control identity is absent
no_static_sa() {
  ! kc "$1" -n "$QUORUM_NAMESPACE" get serviceaccount quorum-control >/dev/null 2>&1
}

# no_kubeconfig_secret <dp> — mgmt holds no kubeconfig Secret for it
no_kubeconfig_secret() {
  ! kc mgmt -n "$QUORUM_NAMESPACE" get secret "$1-kubeconfig" >/dev/null 2>&1
}

# dataplane_sts_profile <dp> — the Dataplane uses spec.sts and carries no
# kubeconfigSecret
dataplane_sts_profile() {
  local dp="$1"
  [ "$(kc mgmt get dataplane "$dp" -o jsonpath='{.spec.sts.clusterName}' 2>/dev/null || true)" \
      = "$FLEET-$dp" ] \
    && [ -z "$(kc mgmt get dataplane "$dp" -o jsonpath='{.spec.kubeconfigSecret.name}' 2>/dev/null || true)" ]
}

# mgmt_assume_policy_ok — the mgmt IRSA role may assume the dp-admin role
mgmt_assume_policy_ok() {
  awsx iam get-role-policy --role-name "$MGMT_ROLE" \
    --policy-name sts-assume-role >/dev/null 2>&1
}

# control_sts_flag_ok — the control operator Deployment carries the ARN
control_sts_flag_ok() {
  kc mgmt -n "$CONTROL_NS" get deployment \
    etcd-multicluster-operator-controller-manager \
    -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' \
    2>/dev/null | grep -Fqx -- "--aws-sts-role-arn=$DP_ADMIN_ARN"
}

for c in "${DPS[@]}"; do
  check "$c: access entry maps $DP_ADMIN_ROLE to $CONTROL_K8S_GROUP (STANDARD)" \
    access_entry_ok "$c"
  check "$c: control ClusterRole + group binding present" control_rbac_ok "$c"
  check "$c: no static quorum-control ServiceAccount" no_static_sa "$c"
  check "$c: Dataplane on spec.sts with no kubeconfigSecret" dataplane_sts_profile "$c"
  check "mgmt: no $c-kubeconfig Secret" no_kubeconfig_secret "$c"
done
check "mgmt: $DP_ADMIN_ROLE trust pins the control operator SA via OIDC" \
  dp_admin_trust_ok
check "mgmt: $MGMT_ROLE carries the sts-assume-role policy" mgmt_assume_policy_ok
check "mgmt: control operator Deployment carries --aws-sts-role-arn" \
  control_sts_flag_ok

# The NLB pool (#36, ADR-0043): the mgmt role's NLB lifecycle policy is
# scoped to the pool's names (<fleet>-vip-*), not one named NLB; the
# operator carries the allocator's port range and the throughput flags; and
# the Deployment runs with raised requests and no limits (R2 of
# #36/#37/#43 — the density run reads real consumption).
mgmt_nlb_policy_pool_ok() {
  awsx iam get-role-policy --role-name "$MGMT_ROLE" --policy-name nlb-lifecycle \
      --query PolicyDocument --output json \
    | jq -e --arg f "$FLEET-vip" '
        [.Statement[].Resource | if type == "array" then .[] else . end] as $r
        | ($r | any(.[]; endswith("loadbalancer/net/" + $f + "-*/*")))
          and ($r | any(.[]; endswith("listener/net/" + $f + "-*/*")))
          and (($r | any(.[]; endswith("net/" + $f + "/*"))) | not)'
}
control_flag_ok() { # control_flag_ok <flag-prefix> — the manager args carry it
  kc mgmt -n "$CONTROL_NS" get deployment etcd-multicluster-operator-controller-manager \
    -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' \
    2>/dev/null | grep -Fq -- "$1"
}
control_resources_ok() {
  kc mgmt -n "$CONTROL_NS" get deployment etcd-multicluster-operator-controller-manager \
      -o json \
    | jq -e '.spec.template.spec.containers[0].resources
             | .requests.cpu == "250m" and .requests.memory == "256Mi" and (.limits == null)'
}
check "mgmt: $MGMT_ROLE NLB policy is scoped to the pool $FLEET-vip-*" mgmt_nlb_policy_pool_ok
check "mgmt: control operator carries --endpoint-port-range=" control_flag_ok "--endpoint-port-range="
check "mgmt: control operator carries --max-concurrent-reconciles=" control_flag_ok "--max-concurrent-reconciles="
check "mgmt: control operator requests 250m/256Mi with no limits" control_resources_ok

# --- 4b. IAM policy smoke (#38): live == rendered, analyzer, simulator ------
# The versioned templates are the truth (#45, R3). For every harness or
# product role (mgmt control-operator, dp-admin, every plane LBC): the
# live documents must equal the render for THIS binding (canonical JSON;
# the diff is printed naming the role and policy), Access Analyzer must
# return zero ERROR/SECURITY_WARNING findings on each rendered doc, and
# the policy simulator must answer the exact calls that bit #35 — real
# ARN shapes, not just action names. These checks also run under the
# harness-runner role (L4), whose policy grants exactly the analysis
# actions on the fleet's roles.
IAM_RENDER="$AWS_DIR/iam-render.sh"
TPL_CONTROL="$ROOT/control-operator/config/aws/iam"
TPL_ROLES="$ROOT/aws/roles"
NLB_NAME="$FLEET-vip"
IAM_ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
iam_arn() { printf 'arn:aws:iam::%s:role/%s' "$IAM_ACCOUNT_ID" "$1"; }

# iam_oidc <cluster> — "<provider-arn> <issuer-key>" of the cluster's OIDC
# provider (the trust docs pin both)
iam_oidc() {
  local issuer id
  issuer="$(awsx eks describe-cluster --name "$FLEET-$1" \
    --query 'cluster.identity.oidc.issuer' --output text)"
  [ -n "$issuer" ] && [ "$issuer" != None ] || return 1
  id="${issuer#https://}"
  printf 'arn:aws:iam::%s:oidc-provider/%s %s' "$IAM_ACCOUNT_ID" "$id" "$id"
}

# render_to <dest> <template> [VAR=value...] — render to a file; a failed
# render writes an empty doc so the equality/analyzer checks FAIL loudly
# instead of killing the run
render_to() {
  local dest="$1" tpl="$2"; shift 2
  if ! "$IAM_RENDER" "$tpl" "$@" > "$dest" 2>/dev/null; then
    : > "$dest"
  fi
}

# iam_trust_live <role> / iam_policy_live <role> <policy> — live documents
iam_trust_live() {
  awsx iam get-role --role-name "$1" \
    --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null || true
}
iam_policy_live() {
  awsx iam get-role-policy --role-name "$1" --policy-name "$2" \
    --query PolicyDocument --output json 2>/dev/null || true
}

# iam_doc_ok <label> <role> <policy|trust> <live-json> <rendered-json> —
# canonical equality; the diff names the role and the policy
iam_doc_ok() {
  if [ -n "$4" ] && [ -n "$5" ] \
     && [ "$(printf '%s' "$4" | jq -S .)" = "$(printf '%s' "$5" | jq -S .)" ]; then
    printf 'PASS  %s\n' "$1"
  else
    printf 'FAIL  %s\n' "$1"
    printf '      live %s on %s != the rendered template (canonical diff, live vs rendered):\n' "$3" "$2"
    diff <(printf '%s' "$4" | jq -S .) <(printf '%s' "$5" | jq -S .) | sed 's/^/      /' || true
    failures=$((failures + 1))
  fi
}

# analyzer_clean <rendered-doc-file> <policy-type> — zero ERROR or
# SECURITY_WARNING findings from Access Analyzer
analyzer_clean() {
  local found rtype=()
  # A role trust policy is a RESOURCE_POLICY on the role itself: without
  # --validate-policy-resource-type the analyzer treats it as a generic
  # resource policy and reports ERROR MISSING_RESOURCE on every trust doc
  # (found live by #45 L2 on the first fleet whose trust docs it checked).
  [ "$2" = RESOURCE_POLICY ] \
    && rtype=(--validate-policy-resource-type AWS::IAM::AssumeRolePolicyDocument)
  found="$(awsx accessanalyzer validate-policy \
    --policy-document "file://$1" --policy-type "$2" "${rtype[@]}" \
    --query 'findings' --output json 2>/dev/null || true)"
  [ "$(printf '%s' "$found" | jq '[.[]? | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")] | length')" = 0 ]
}

# simulate_ok <role-arn> <action> <resource> <expected-decision>
simulate_ok() {
  local got
  got="$(awsx iam simulate-principal-policy --policy-source-arn "$1" \
    --action-names "$2" --resource-arns "$3" \
    --query 'EvaluationResults[0].EvalDecision' --output text 2>/dev/null || true)"
  [ "$got" = "$4" ]
}

CONTROL_SUB="system:serviceaccount:$CONTROL_NS:$CONTROL_SA"
LBC_SA_SUB="system:serviceaccount:kube-system:aws-load-balancer-controller"
mkdir -p "$TMP/iam"

# -- mgmt control-operator: trust + nlb-lifecycle + sts-assume-role
read -r MGMT_PROVIDER MGMT_ISSUER <<< "$(iam_oidc mgmt)"
render_to "$TMP/iam/mgmt-trust.json" "$TPL_CONTROL/control-operator.trust.json.tpl" \
  "OIDC_PROVIDER_ARN=$MGMT_PROVIDER" "OIDC_ISSUER=$MGMT_ISSUER" \
  "CONTROL_SERVICE_ACCOUNT_SUBJECT=$CONTROL_SUB"
render_to "$TMP/iam/mgmt-nlb.json" "$TPL_CONTROL/control-operator-nlb.policy.json.tpl" \
  "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$IAM_ACCOUNT_ID" \
  "RESOURCE_PREFIX=$FLEET" "NLB_NAME=$NLB_NAME"
render_to "$TMP/iam/mgmt-assume.json" "$TPL_CONTROL/control-operator-assume-dataplane.policy.json.tpl" \
  "DATAPLANE_ADMIN_ROLE_ARN=$(iam_arn "$DP_ADMIN_ROLE")"
iam_doc_ok "mgmt: $MGMT_ROLE trust == rendered (control-operator.trust)" \
  "$MGMT_ROLE" trust "$(iam_trust_live "$MGMT_ROLE")" "$(cat "$TMP/iam/mgmt-trust.json")"
iam_doc_ok "mgmt: $MGMT_ROLE nlb-lifecycle == rendered (control-operator-nlb.policy)" \
  "$MGMT_ROLE" nlb-lifecycle "$(iam_policy_live "$MGMT_ROLE" nlb-lifecycle)" "$(cat "$TMP/iam/mgmt-nlb.json")"
iam_doc_ok "mgmt: $MGMT_ROLE sts-assume-role == rendered (control-operator-assume-dataplane.policy)" \
  "$MGMT_ROLE" sts-assume-role "$(iam_policy_live "$MGMT_ROLE" sts-assume-role)" "$(cat "$TMP/iam/mgmt-assume.json")"
check "mgmt: $MGMT_ROLE trust passes Access Analyzer (zero ERROR/SECURITY_WARNING)" \
  analyzer_clean "$TMP/iam/mgmt-trust.json" RESOURCE_POLICY
check "mgmt: $MGMT_ROLE nlb-lifecycle passes Access Analyzer" \
  analyzer_clean "$TMP/iam/mgmt-nlb.json" IDENTITY_POLICY
check "mgmt: $MGMT_ROLE sts-assume-role passes Access Analyzer" \
  analyzer_clean "$TMP/iam/mgmt-assume.json" IDENTITY_POLICY
check "mgmt: $MGMT_ROLE CreateLoadBalancer on a $NLB_NAME-0 NLB ARN (Sid FleetEndpointLifecycle) = allowed" \
  simulate_ok "$(iam_arn "$MGMT_ROLE")" elasticloadbalancing:CreateLoadBalancer \
  "arn:aws:elasticloadbalancing:$AWS_REGION:$IAM_ACCOUNT_ID:loadbalancer/net/$NLB_NAME-0/0123456789abcdef" allowed
check "mgmt: $MGMT_ROLE CreateLoadBalancer on a foreign NLB ARN = implicitDeny" \
  simulate_ok "$(iam_arn "$MGMT_ROLE")" elasticloadbalancing:CreateLoadBalancer \
  "arn:aws:elasticloadbalancing:$AWS_REGION:$IAM_ACCOUNT_ID:loadbalancer/net/other/0123456789abcdef" implicitDeny

# -- dp-admin: trust + etcd-dataplane-admin
DP_CLUSTER_ARNS="$(for c in "${DPS[@]}"; do
  printf 'arn:aws:eks:%s:%s:cluster/%s-%s\n' "$AWS_REGION" "$IAM_ACCOUNT_ID" "$FLEET" "$c"
done | jq -R -s 'split("\n")[:-1]')"
render_to "$TMP/iam/dp-admin-trust.json" "$TPL_CONTROL/dataplane-admin.trust.json.tpl" \
  "CONTROL_ROLE_ARN=$(iam_arn "$MGMT_ROLE")" "OIDC_PROVIDER_ARN=$MGMT_PROVIDER" \
  "OIDC_ISSUER=$MGMT_ISSUER" "CONTROL_SERVICE_ACCOUNT_SUBJECT=$CONTROL_SUB"
render_to "$TMP/iam/dp-admin-policy.json" "$TPL_CONTROL/dataplane-admin.policy.json.tpl" \
  "DATAPLANE_CLUSTER_ARNS=$DP_CLUSTER_ARNS"
iam_doc_ok "mgmt: $DP_ADMIN_ROLE trust == rendered (dataplane-admin.trust)" \
  "$DP_ADMIN_ROLE" trust "$(iam_trust_live "$DP_ADMIN_ROLE")" "$(cat "$TMP/iam/dp-admin-trust.json")"
iam_doc_ok "mgmt: $DP_ADMIN_ROLE etcd-dataplane-admin == rendered (dataplane-admin.policy)" \
  "$DP_ADMIN_ROLE" etcd-dataplane-admin "$(iam_policy_live "$DP_ADMIN_ROLE" etcd-dataplane-admin)" "$(cat "$TMP/iam/dp-admin-policy.json")"
check "mgmt: $DP_ADMIN_ROLE trust passes Access Analyzer" \
  analyzer_clean "$TMP/iam/dp-admin-trust.json" RESOURCE_POLICY
check "mgmt: $DP_ADMIN_ROLE etcd-dataplane-admin passes Access Analyzer" \
  analyzer_clean "$TMP/iam/dp-admin-policy.json" IDENTITY_POLICY

# -- every plane LBC: trust + targetgroup-membership, simulator per plane
for c in "${DPS[@]}"; do
  read -r PLANE_PROVIDER PLANE_ISSUER <<< "$(iam_oidc "$c")"
  render_to "$TMP/iam/$c-lbc-trust.json" "$TPL_ROLES/plane-lbc.trust.json.tpl" \
    "OIDC_PROVIDER_ARN=$PLANE_PROVIDER" "OIDC_ISSUER=$PLANE_ISSUER" \
    "LBC_SERVICE_ACCOUNT_SUBJECT=$LBC_SA_SUB"
  render_to "$TMP/iam/$c-lbc-policy.json" "$TPL_ROLES/plane-lbc.policy.json.tpl" \
    "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$IAM_ACCOUNT_ID" "RESOURCE_PREFIX=$FLEET"
  iam_doc_ok "$c: LBC role trust == rendered (plane-lbc.trust)" \
    "$FLEET-$c-lbc" trust "$(iam_trust_live "$FLEET-$c-lbc")" "$(cat "$TMP/iam/$c-lbc-trust.json")"
  iam_doc_ok "$c: LBC role targetgroup-membership == rendered (plane-lbc.policy)" \
    "$FLEET-$c-lbc" targetgroup-membership "$(iam_policy_live "$FLEET-$c-lbc" targetgroup-membership)" "$(cat "$TMP/iam/$c-lbc-policy.json")"
  check "$c: LBC role trust passes Access Analyzer" \
    analyzer_clean "$TMP/iam/$c-lbc-trust.json" RESOURCE_POLICY
  check "$c: LBC role targetgroup-membership passes Access Analyzer" \
    analyzer_clean "$TMP/iam/$c-lbc-policy.json" IDENTITY_POLICY
  check "$c: LBC role DescribeTargetGroups on * (Sid TargetGroupReadAll) = allowed" \
    simulate_ok "$(iam_arn "$FLEET-$c-lbc")" elasticloadbalancing:DescribeTargetGroups "*" allowed
  check "$c: LBC role RegisterTargets on a <quorum>-tg ARN (Sid TargetGroupMembership) = allowed" \
    simulate_ok "$(iam_arn "$FLEET-$c-lbc")" elasticloadbalancing:RegisterTargets \
    "arn:aws:elasticloadbalancing:$AWS_REGION:$IAM_ACCOUNT_ID:targetgroup/harness-quorum-tg/84cffabc12345678" allowed
  check "$c: LBC role RegisterTargets on a foreign target group = implicitDeny" \
    simulate_ok "$(iam_arn "$FLEET-$c-lbc")" elasticloadbalancing:RegisterTargets \
    "arn:aws:elasticloadbalancing:$AWS_REGION:$IAM_ACCOUNT_ID:targetgroup/foreign/0123456789abcdef" implicitDeny
done

# -- the harness-runner role (#45 L4), when the fleet runs one: the live
# policy equals the render and passes Access Analyzer. L4's first
# merge-batch found the deployed policy granted two actions under names
# IAM does not know (accessanalyzer:ValidatePolicy, ec2:DeleteVpcEndpoint)
# and no access-entry ARN: put-role-policy accepted it silently, and the
# runner failed only when it used them — this row fails at verify time.
RUNNER_ROLE="$FLEET-harness-runner"
if awsx iam get-role --role-name "$RUNNER_ROLE" >/dev/null 2>&1; then
  render_to "$TMP/iam/runner-policy.json" "$TPL_ROLES/harness-runner.policy.json.tpl" \
    "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$IAM_ACCOUNT_ID" \
    "RESOURCE_PREFIX=$FLEET" "ECR_REPOSITORY_PREFIX=$ECR_PREFIX"
  iam_doc_ok "runner: $RUNNER_ROLE harness-runner == rendered (harness-runner.policy)" \
    "$RUNNER_ROLE" harness-runner "$(iam_policy_live "$RUNNER_ROLE" harness-runner)" \
    "$(cat "$TMP/iam/runner-policy.json")"
  check "runner: $RUNNER_ROLE harness-runner passes Access Analyzer" \
    analyzer_clean "$TMP/iam/runner-policy.json" IDENTITY_POLICY
fi

# --- 4c. members are IAM-free (#45, note 25321100) ---------------------------
# The member operator and every member pod need ZERO IAM: the operator's
# ServiceAccount on each plane carries no IRSA annotation, and no pod in
# a quorum namespace carries IRSA credentials (env vars or a projected
# sts token). Kubernetes access flows through the access entry the
# control side owns; AWS access is none.
MEMBER_OPERATOR_NS=etcd-multicluster-member-operator
MEMBER_OPERATOR_SA=etcd-multicluster-member-operator-controller-manager
member_sa_unannotated() { # <dp>
  local ann
  ann="$(kc "$1" -n "$MEMBER_OPERATOR_NS" get serviceaccount "$MEMBER_OPERATOR_SA" \
    -o json 2>/dev/null | jq -r '.metadata.annotations["eks.amazonaws.com/role-arn"] // empty' || true)"
  [ -z "$ann" ]
}
member_pods_iam_free() { # <dp> <quorum-namespace>
  local bad
  bad="$(kc "$1" -n "$2" get pods -o json 2>/dev/null | jq -r '
    [.items[] | select(
      ([.spec.containers[]?.env[]? | select(.name == "AWS_ROLE_ARN" or .name == "AWS_WEB_IDENTITY_TOKEN_FILE")] | length > 0)
      or ([.spec.volumes[]? | select(
            .name == "aws-iam-token"
            or ([.projected.sources[]?.serviceAccountToken.audience // empty] | index("sts.amazonaws.com") != null))] | length > 0)
    )] | length' 2>/dev/null || true)"
  [ "${bad:-1}" = 0 ]
}
for c in "${DPS[@]}"; do
  check "$c: member operator ServiceAccount carries no IRSA annotation" \
    member_sa_unannotated "$c"
done
while IFS=$'\t' read -r _ns quorum fid; do
  [ -n "$quorum" ] || continue
  # The members live in the quorum's fleet namespace (#54, ADR-0049).
  for c in "${DPS[@]}"; do
    check "$c/$quorum: no pod in the quorum namespace carries IAM credentials" \
      member_pods_iam_free "$c" "$fid"
  done
done < <(jq -r '.items[] | [.metadata.namespace, .metadata.name, (.status.fleet.id // "")] | @tsv' "$TMP/etcdclusters.json" 2>/dev/null || true)

# --- 5. failure-domain policy plumbing (#8, ADR-0036) ----------------------
# Zones are observed, not declared: the dp-admin role may resolve each
# plane's subnets to zones, every sts Dataplane carries the three hydrated
# zones its VPC registers, and every plane's member capacity is one dynamic
# unpinned pool that launches nodes on demand (ADR-0036). The load-aware
# selector's inputs are gated too (#53, ADR-0048): a Ready Dataplane
# reports its plane-wide status.members, and a zoned (STS-backed) one
# reports per-zone counts that sum to it.

# The inline policy sts.sh attaches to the dp-admin role (its DP_ADMIN_POLICY).
DP_ADMIN_POLICY_NAME="etcd-dataplane-admin"

# dp_admin_describe_subnets_ok — the dp-admin inline policy allows
# ec2:DescribeSubnets alongside eks:DescribeCluster
dp_admin_describe_subnets_ok() {
  local actions
  actions="$(awsx iam get-role-policy --role-name "$DP_ADMIN_ROLE" \
    --policy-name "$DP_ADMIN_POLICY_NAME" \
    --query 'PolicyDocument.Statement[].Action' --output text 2>/dev/null || true)"
  # --output text separates list items with tabs; normalize all whitespace.
  actions=" $(printf '%s' "$actions" | tr -s '[:space:]' ' ') "
  [[ "$actions" == *" ec2:DescribeSubnets "* && "$actions" == *" eks:DescribeCluster "* ]]
}

# dataplane_zones_ok <dp> — status.zones holds exactly the zones the
# plane's VPC registers, by physical id, each with a name and a subnet.
# The expected ids are derived from the VPC stack's private subnets
# (vpc.yaml registers the first VPC_AZ_COUNT AZs of the region), never
# from a region literal — the fleet is binding-portable (#45, Task 0.3).
dataplane_zones_ok() {
  local dp="$1" ids want names bare subnets
  ids="$(kc "$MGMT" get dataplane "$dp" -o jsonpath='{.status.zones[*].id}' 2>/dev/null || true)"
  # The stack output is comma-joined; --subnet-ids takes one id per word.
  IFS=, read -r -a subnets <<< "$(stack_output "$(vpc_stack "$dp")" PrivateSubnetIds)"
  [ "${#subnets[@]}" -gt 0 ] || return 1
  want="$(awsx ec2 describe-subnets \
    --subnet-ids "${subnets[@]}" \
    --query 'Subnets[].AvailabilityZoneId' --output text | tr '\t' '\n' | sort | paste -sd' ' -)"
  names="$(kc "$MGMT" get dataplane "$dp" -o jsonpath='{.status.zones[*].name}' 2>/dev/null || true)"
  bare="$(kc "$MGMT" get dataplane "$dp" -o json 2>/dev/null \
    | jq '[.status.zones[]? | select((.name // "") == "" or ((.subnets // []) | length) == 0)] | length' || true)"
  # Both id sets sorted: physical zone-id equality, set-wise; one name
  # per zone; no zone entry missing its name or subnets.
  [ -n "$ids" ] \
    && [ "$(printf '%s\n' "$ids" | tr ' ' '\n' | sort | paste -sd' ' -)" = "$want" ] \
    && [ "$(printf '%s\n' "$names" | tr ' ' '\n' | grep -c . || true)" = "$(printf '%s\n' "$want" | tr ' ' '\n' | grep -c . || true)" ] \
    && [ "${bare:-1}" -eq 0 ]
}

# dataplane_members_ok <dp> — the load-aware selector's load inputs landed
# (#53, ADR-0048): a Ready Dataplane reports status.members (plane-wide
# Member count, every hub), and a zoned (STS-backed) one reports a
# non-null per-zone count for every zone that sums to status.members. A
# non-Ready plane is not judged (its counts are nil by contract).
dataplane_members_ok() {
  local dp="$1" doc
  doc="$(kc "$MGMT" get dataplane "$dp" -o json 2>/dev/null || true)"
  [ -n "$doc" ] || return 1
  printf '%s' "$doc" | jq -e '
    if any(.status.conditions[]?; .type == "Ready" and .status == "True")
    then (.status.members != null)
         and (if ((.status.zones // []) | length) > 0
              then ([.status.zones[].members] | all(. != null))
                   and (([.status.zones[].members] | add) == .status.members)
              else true end)
    else true end' >/dev/null
}

# member_pools_ok <dp> — the plane runs exactly ONE member NodePool, the
# dynamic one: no spec.replicas, no zone requirement. No static pool of any
# earlier shape (the zone-pinned static eqo-member, eqo-member-anchor*)
# remains, and no node still carries the retired anchor label (ADR-0036 D14).
member_pools_ok() {
  local dp="$1" pools
  pools="$(kc "$dp" get nodepools -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
  [ "$pools" = "$MEMBER_DYNAMIC_POOL" ] || return 1
  [ -z "$(kc "$dp" get nodepool "$MEMBER_DYNAMIC_POOL" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)" ] || return 1
  [ "$(kc "$dp" get nodepool "$MEMBER_DYNAMIC_POOL" -o json 2>/dev/null \
      | jq '[.spec.template.spec.requirements[]? | select(.key == "topology.kubernetes.io/zone")] | length' || true)" = 0 ] \
    || return 1
  [ -z "$(kc "$dp" get nodes -l eqo.harness/member-anchor -o name 2>/dev/null || true)" ]
}

# control_no_density_flag_ok — the control operator no longer carries the
# retired --max-members-per-node flag (the binary rejects it)
control_no_density_flag_ok() {
  ! kc "$MGMT" -n "$CONTROL_NS" get deployment etcd-multicluster-operator-controller-manager \
    -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' 2>/dev/null \
    | grep -q -- '--max-members-per-node'
}

check "mgmt: $DP_ADMIN_ROLE policy allows ec2:DescribeSubnets and eks:DescribeCluster" \
  dp_admin_describe_subnets_ok
for c in "${DPS[@]}"; do
  check "$c: Dataplane status.zones hydrated (the VPC's zone ids, with names and subnets)" \
    dataplane_zones_ok "$c"
  check "$c: Ready Dataplane reports status.members (zoned planes: per-zone counts sum to it)" \
    dataplane_members_ok "$c"
  check "$c: one member NodePool ($MEMBER_DYNAMIC_POOL), dynamic, no zone requirement; no static or anchor pool, no anchor-labelled node" \
    member_pools_ok "$c"
done
check "mgmt: control operator carries no --max-members-per-node flag" control_no_density_flag_ok

# Live harness quorums report their placement: PlacementVerified=True for
# the current generation, whichever policy they were created under.
placement_verified_ok() { # placement_verified_ok <namespace> <name>
  local gen cgen status
  gen="$(kc "$MGMT" -n "$1" get etcdcluster "$2" -o jsonpath='{.metadata.generation}')"
  cgen="$(kc "$MGMT" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].observedGeneration}')"
  status="$(kc "$MGMT" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].status}')"
  [ "$cgen" = "$gen" ] && [ "$status" = True ]
}
while IFS=$'\t' read -r ns quorum; do
  [ -n "$quorum" ] || continue
  check "$ns/$quorum: PlacementVerified=True (current generation)" placement_verified_ok "$ns" "$quorum"
done < <(jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv' "$TMP/etcdclusters.json" 2>/dev/null || true)

# Control-owned placement (#42, ADR-0039): current counts spec.members,
# and on a settled quorum target equals current set-wise (the stability
# rule — nothing is in flight).
placement_current_count_ok() { # <namespace> <quorum>
  local want cur
  want="$(kc "$MGMT" -n "$1" get etcdcluster "$2" -o jsonpath='{.spec.members}')"
  cur="$(kc "$MGMT" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.placement.current[*].name}' | wc -w)"
  [ "$cur" = "$want" ]
}
placement_target_matches_current() { # <namespace> <quorum>
  local cur tgt
  cur="$(kc "$MGMT" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.placement.current[*].name}' | tr ' ' '\n' | sort | paste -sd, -)"
  tgt="$(kc "$MGMT" -n "$1" get etcdcluster "$2" \
    -o jsonpath='{.status.placement.target[*].name}' | tr ' ' '\n' | sort | paste -sd, -)"
  [ "$cur" = "$tgt" ]
}
while IFS=$'\t' read -r ns quorum; do
  [ -n "$quorum" ] || continue
  check "$ns/$quorum: placement.current counts spec.members" placement_current_count_ok "$ns" "$quorum"
  check "$ns/$quorum: placement.target equals placement.current (settled)" \
    placement_target_matches_current "$ns" "$quorum"
done < <(jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv' "$TMP/etcdclusters.json" 2>/dev/null || true)

# --- 7. residue (#36): zero quorums = zero NLBs ----------------------------
# Only when NO EtcdCluster exists on the fleet at all (a foreign quorum
# legitimately holds a pool NLB and its volumes): the pool is empty and no
# member volume was left unattached.
if [ "$(jq '.items | length' "$TMP/etcdclusters-all.json")" = 0 ]; then
  check "no EtcdCluster on the fleet: zero pool NLBs ($FLEET-vip-*)" no_pool_nlbs
  check "no EtcdCluster on the fleet: zero available member EBS volumes" no_available_member_volumes
else
  log "EtcdClusters exist on the fleet; zero-residue checks skipped"
fi

if [ "$failures" -gt 0 ]; then fail "$failures check(s) failed"; fi
log "all fleet connectivity checks passed"

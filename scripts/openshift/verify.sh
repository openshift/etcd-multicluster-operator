#!/usr/bin/env bash
# OpenShift layer verify (#9). Run on the HOST.
#
#   scripts/openshift/verify.sh [verify]  the assertion battery for all pilots
#   scripts/openshift/verify.sh pilot-a    part A pilot: EtcdCluster rosa-one
#                                        (1 member on the ROSA plane, external VIP)
#   scripts/openshift/verify.sh pilot-b    part B pilot: EtcdCluster rosa-b-three
#                                        (3 members on the EKS planes, aws-nlb)
#   scripts/openshift/verify.sh pilot-c    the cross-plane pilot: EtcdCluster
#                                        rosa-cross-three (members on the ROSA
#                                        plane AND EKS planes, external VIP)
#
# The pilots are the acceptance quorums (the mco-quorum-lifecycle
# precedent: launch, wait on the conditions, then exercise as a
# consumer); the battery is the read-back that proves every direction —
# part A (the ROSA member plane under the control-plane target) and
# part B (control on the ROSA control side over real STS), plus the
# cross-plane proof (one quorum, members on both plane types).
#
# Targeting (#9 C3d, lib.sh's seams — never the hydration pointer,
# which mco-rosa-launch Step 13 leaves at the control record):
#   - part A's and pilot C's EtcdClusters land on the CONTROL-PLANE
#     TARGET (kcc: the fleet's EKS control member, CONTROL_PLANE_CTX,
#     or the control record);
#   - part B's lands on the CONTROL-SIDE ROSA cluster (crc: the standing
#     binding's or the control record's);
#   - member-side acts (cordon, namespaces, pull secrets, the VIP)
#     run on the MEMBER-side cluster (rmc: the dp record's, the active
#     record's, or the standing binding's). The member-side layer verb
#     deploy.sh vip reads the ACTIVE record, so the pilots invoke it
#     through with_member_pointer (re-point, run, restore).
#
# Placement is deliberate (#53, ADR-0048 — load-aware selection with a
# name tie-break; see params.env): the candidate queue orders by (zone
# overlap, plane load, plane-zone load, fleet-zone load, plane name,
# zone name), so at equal load the name tie-break decides and dp0-rosa
# still sorts before dp1. Pilot A's single member founds onto the ROSA
# plane (the only plane its internal-registry image resolves on — it
# wins the tie at load 0, and stays least-loaded once the EKS planes
# host members); pilot B pins failureDomain clusterZone so its founding
# skips the kubeconfigSecret plane (which cannot report zones) and
# lands on the fleet's EKS planes — all three on the mixed fleet, the
# only zoned ones — with the ECR operand; pilot C's default-policy
# founding takes the ROSA plane plus the two least-loaded EKS planes
# (read back from its status.placement.current, never assumed) with the
# ladder's composed operand ref ($ETCD_IMAGE_V2). NB (#71 Rev 4): that
# index is PRIVATE now (fleet ECR / internal registry copies of one
# digest), so no single ref resolves on both plane types — the true
# cross-plane mixed quorum is a filed residual (it needs an ECR-token pull
# secret on the ROSA consumers) and pilot C waits on the harness chunk.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 [verify|pilot-a|pilot-b|pilot-c]" >&2; exit 2; }
cmd="${1:-verify}"
[ $# -le 1 ] || usage
case "$cmd" in
  verify|pilot-a|pilot-b|pilot-c) ;;
  *) usage ;;
esac

# The pilot-scoped node-SG openings pilot C makes and teardown.sh
# reverts by the exact recorded triples (the arm64-cordon precedent: a
# pilot-scoped act recorded in state). The network layer's own node-SG
# opening deliberately covers only the control VPC's path (consumers
# and the control operator); the cross-plane co-member peer path and
# the SECOND external quorum's VIP port are the cross-plane pilot's
# own — see pilot_c.
PILOT_C_SG="$ROSA_STATE/pilot-c-sg"

# sg_allows <sg> <port-spec> <cidr> — the node SG already carries the
# exact ingress triple (idempotence check, network.sh up's shape).
sg_allows() {
  awsx ec2 describe-security-groups --group-ids "$1" --output json \
    | jq -e --arg c "$3" --arg p "$2" \
      '.SecurityGroups[0].IpPermissions[] | select(.FromPort==($p|split("-")[0]|tonumber) and .ToPort==($p|split("-")[-1]|tonumber)) | .IpRanges[] | select(.CidrIp==$c)' >/dev/null
}

# etcdctl_pod <kube-cmd> <namespace> <cluster-name> <endpoint> <image> —
# run a one-shot etcdctl health check against a quorum's client secret
# (<namespace>/<cluster> names the EtcdCluster), printing etcdctl's
# output. <kube-cmd> is the full client command prefix, e.g. "kcc",
# "crc" or "kc dp1"; <image> must resolve on the cluster that runs the
# probe (ECR on an EKS control member, the internal-registry copy on a
# ROSA control side, the public ladder ref anywhere).
etcdctl_pod() {
  local kcmd="$1" ns="$2" name="$3" endpoint="$4" image="$5" secret
  secret="$($kcmd -n "$ns" get etcdcluster "$name" -o jsonpath='{.status.clientSecretName}')"
  [ -n "$secret" ] || fail "no client secret on EtcdCluster $ns/$name"
  $kcmd -n "$ns" delete pod etcdctl-check --ignore-not-found >/dev/null 2>&1 || true
  cat <<EOF | $kcmd apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: etcdctl-check
  namespace: $ns
  labels: {"$OPENSHIFT_LABEL_KEY": "$(rosa_plane)"}
spec:
  restartPolicy: Never
  containers:
  - name: etcdctl
    image: $image
    command: [/usr/bin/etcdctl]
    args: ["--endpoints=$endpoint", "--cacert=/etc/etcd-client/ca.crt",
           "--cert=/etc/etcd-client/tls.crt", "--key=/etc/etcd-client/tls.key",
           "endpoint", "health", "--cluster"]
    volumeMounts:
    - {name: client, mountPath: /etc/etcd-client, readOnly: true}
  volumes:
  - name: client
    secret: {secretName: $secret}
EOF
  # Wait for the pod to settle: a short-lived etcdctl run can complete (or
  # crash) before --for=condition=Ready observes it, and a first-time image
  # pull can take minutes on a cold node — poll the phase instead.
  local deadline=$(( $(date +%s) + 600 )) phase=""
  while :; do
    phase="$($kcmd -n "$ns" get pod etcdctl-check -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "$phase" in
      Succeeded|Failed) break ;;
      Running)
        # Container may still pull; treat Ready containers as settled.
        if [ "$($kcmd -n "$ns" get pod etcdctl-check \
              -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; then
          sleep 3; break
        fi ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      $kcmd -n "$ns" describe pod etcdctl-check >&2 || true
      $kcmd -n "$ns" delete pod etcdctl-check --ignore-not-found >/dev/null 2>&1 || true
      fail "etcdctl check pod never settled (phase=$phase)"
    fi
    sleep 3
  done
  $kcmd -n "$ns" logs pod/etcdctl-check
  $kcmd -n "$ns" delete pod etcdctl-check --ignore-not-found >/dev/null
}

# control_probe_image — the consumer probe image on the control-plane
# target: the fleet ECR's composed operand index when the target is the
# fleet's EKS control member (phase 1), else the ROSA internal-registry
# copy of the SAME index digest (ROSA_IMAGE_OPERAND, written by
# images.sh up: an external or ROSA control target has no ECR node
# credentials, and the index the ladder pins is private — #71 Rev 4 — so
# there is no public ref to fall back to). The two refs name one digest;
# the probe only needs an image with etcdctl on the target.
control_probe_image() {
  if control_is_fleet_eks; then
    source "$AWS_IMAGES_ENV"; echo "$ECR_ETCD_IMAGE_V2"
  else
    rosa_images; echo "$ROSA_IMAGE_OPERAND"
  fi
}

pilot_a() {
  rosa_images
  local vip_ip plane
  plane="$(rosa_plane)"

  # The cordon below predates the composed operand (#71): the ladder's
  # index now serves arm64, and #71's harness chunk flips this block to an
  # assert-both-arches check. Until then, keep member and VIP pods off
  # arm64 workers for the pilot by cordoning them (a MIXED-ARCH member cluster — the standing binding's; the created
  # clusters are amd64-only, #9 D7, and the loop finds nothing); teardown
  # uncordons exactly the nodes recorded here.
  : > "$ROSA_STATE/cordoned-nodes"
  local n
  for n in $(rmc get nodes -o json | jq -r \
      '.items[] | select(.status.nodeInfo.architecture!="amd64") | .metadata.name'); do
    rmc adm cordon "$n" >/dev/null
    echo "$n" >> "$ROSA_STATE/cordoned-nodes"
    log "cordoned arm64 node $n (pilot A stays amd64 until the #71 harness chunk flips the cordon)"
  done

  # The VIP exists first (on the member side): its node IP is the
  # quorum's endpoint host (and a certificate SAN), declared at
  # EtcdCluster creation.
  with_member_pointer "$OPENSHIFT_DIR/deploy.sh" vip up
  vip_ip="$(vip_ip)"
  log "VIP at $vip_ip (the operator picks the quorum's port; status.endpoint carries it)"

  # Under ADR-0049 (#54) the control operator projects into status.fleet.id
  # and refuses an unlabelled pre-created namespace. Granting system:image-puller
  # to system:serviceaccounts on the member cluster's image namespace lets the
  # projected namespace's built-in OpenShift dockercfg secret pull the operand
  # at first pod creation without pre-creating the namespace.
  rmc adm policy add-role-to-group system:image-puller system:serviceaccounts \
    -n "$OPENSHIFT_IMAGE_NS" >/dev/null

  cat <<EOF | kcc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_A
  namespace: $QUORUM_NAMESPACE
  labels: {"$OPENSHIFT_LABEL_KEY": "$plane"}
spec:
  members: 1
  image: $ROSA_IMAGE_OPERAND
  deliveredVersion: $ETCD_DELIVERED_V2
  endpoint:
    provider: external
    host: $vip_ip
EOF
  log "EtcdCluster $QUORUM_A created on the control-plane target (1 member: founding placement is load-aware with a name tie-break and $plane wins the tie at load 0 — its internal-registry image resolves nowhere else)"
  quorum_wait mgmt "$QUORUM_A" QuorumHealthy 900
  with_member_pointer "$OPENSHIFT_DIR/deploy.sh" vip sync
  quorum_wait mgmt "$QUORUM_A" EndpointReady 300
  log "part A green: quorum healthy, VIP answering"
}

pilot_b() {
  rosa_images
  source "$AWS_IMAGES_ENV"
  crc create namespace "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true
  crc label namespace "$QUORUM_NAMESPACE" --overwrite "$OPENSHIFT_LABEL_KEY=$(rosa_plane)" >/dev/null
  cat <<EOF | crc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_B
  namespace: $QUORUM_NAMESPACE
  labels: {"$OPENSHIFT_LABEL_KEY": "$(rosa_plane)"}
spec:
  members: 3
  image: $ECR_ETCD_IMAGE_V2
  deliveredVersion: $ETCD_DELIVERED_V2
  failureDomain: clusterZone
  endpoint:
    provider: aws-nlb
EOF
  log "EtcdCluster $QUORUM_B created on the control side (3 members, failureDomain clusterZone: the founding selector skips the kubeconfigSecret plane — it cannot report zones — so placement takes the fleet's EKS planes, all three on the mixed fleet, each member in a distinct zone; provider aws-nlb)"
  # First aws-nlb quorum creates the NLB (~2-5 min) before targets register.
  quorum_wait rosa "$QUORUM_B" QuorumHealthy 1800
  quorum_wait rosa "$QUORUM_B" EndpointReady 900
  log "part B green: quorum healthy, NLB endpoint answering"
}

pilot_c() {
  local plane dp cidr port ep member_sg
  plane="$(rosa_plane)"; member_sg="$MEMBER_NODE_SG"

  # 1. The cross-plane PEER ingress: the member plane's node SG admits
  #    the member NodePort range from EVERY EKS plane's VPC CIDR — the
  #    peers' node-SNAT'd dials at the ROSA member's advertised node IP
  #    (ADR-0041's cross-plane address model). Every plane, not just the
  #    two pilot C ends up on: load-aware selection (#53) picks the two
  #    least-loaded EKS planes at founding (pilot B already placed one
  #    member on each), and the SG must be open before the quorum forms —
  #    which planes host its co-members is only known afterwards. The
  #    network layer's own opening deliberately covers only the control
  #    VPC's path; the co-member path is the cross-plane pilot's own,
  #    recorded here and revoked by teardown (the cordon precedent).
  : > "$PILOT_C_SG"
  for dp in "${DATA_PLANES[@]}"; do
    cidr="${VPC_CIDR[$dp]}"
    if sg_allows "$member_sg" "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END" "$cidr"; then
      log "peer ingress from $dp ($cidr) already allows $NODEPORT_RANGE_START-$NODEPORT_RANGE_END"
    else
      awsx ec2 authorize-security-group-ingress --group-id "$member_sg" \
        --protocol tcp --port "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END" --cidr "$cidr" >/dev/null
      log "peer ingress: $member_sg allows $NODEPORT_RANGE_START-$NODEPORT_RANGE_END from $cidr ($dp)"
    fi
    printf 'peer %s %s-%s %s\n' "$member_sg" "$NODEPORT_RANGE_START" "$NODEPORT_RANGE_END" "$cidr" >> "$PILOT_C_SG"
  done

  # 2. The EtcdCluster on the control-plane target: 3 members, default
  #    cluster policy (the founding is $plane — the unzoned plane wins
  #    the load-aware tie-break, #53 — plus the two least-loaded EKS
  #    planes, read back from status.placement.current), the ladder's
  #    digest-pinned operand — STALE since #71 Rev 4: the origin-etcd tag
  #    was the one ref that resolved on BOTH plane types, and the composed
  #    index is private (ROSA nodes have no ECR credentials, EKS nodes
  #    cannot resolve the ROSA internal registry); the cross-plane
  #    residual and this pilot's rework belong to the harness chunk —
  #    external endpoint on the member cluster's VIP.
  cat <<EOF | kcc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_C
  namespace: $QUORUM_NAMESPACE
  labels: {"$OPENSHIFT_LABEL_KEY": "$plane"}
spec:
  members: 3
  image: $ETCD_IMAGE_V2
  deliveredVersion: $ETCD_DELIVERED_V2
  endpoint:
    provider: external
    host: $(vip_ip)
EOF
  log "EtcdCluster $QUORUM_C created on the control-plane target (3 members, the public digest-pinned operand: founding takes $plane + the two least-loaded EKS planes, load-aware #53)"
  quorum_wait mgmt "$QUORUM_C" QuorumHealthy 1800

  # 3. The VIP's port for this quorum: the operator publishes it in
  #    status.endpoint, then health-probes it FROM the control plane —
  #    cross-VPC to the member cluster's VIP node. The network layer
  #    opened only the FIRST external quorum's port (2379); this one is
  #    the pilot's own, from the control VPC, recorded with the peer
  #    rules above.
  ep="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_C" -o jsonpath='{.status.endpoint}')"
  [ -n "$ep" ] || fail "no status.endpoint on EtcdCluster $QUORUM_C (the quorum is healthy but the operator has not published the consumer URL)"
  port="${ep##*:}"
  if sg_allows "$member_sg" "$port" "$MGMT_CIDR"; then
    log "VIP port $port from the control VPC already allowed"
  else
    awsx ec2 authorize-security-group-ingress --group-id "$member_sg" \
      --protocol tcp --port "$port" --cidr "$MGMT_CIDR" >/dev/null
    log "VIP port ingress: $member_sg allows $port from $MGMT_CIDR (the control VPC)"
  fi
  printf 'vip %s %s %s\n' "$member_sg" "$port" "$MGMT_CIDR" >> "$PILOT_C_SG"

  # 4. The VIP's config (its frontends live on the member side — the
  #    verb runs through the member pointer) and the endpoint wait.
  with_member_pointer "$OPENSHIFT_DIR/deploy.sh" vip sync
  quorum_wait mgmt "$QUORUM_C" EndpointReady 900
  log "cross-plane green: quorum healthy with members on both plane types, VIP answering"
}

verify() {
  rosa_images
  source "$AWS_IMAGES_ENV"
  local pass=0 failn=0
  v() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; failn=$((failn+1)); fi; }
  # A member's name is not its plane (ND11, #42 ADR-0039): read the
  # authoritative member names from status.placement.current — part A's
  # and pilot C's control operator runs on the control-plane target,
  # part B's on the control-side ROSA cluster.
  crc_placement_member() { # <quorum> <plane> — via the control-side operator
    crc -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
      -o jsonpath="{.status.placement.current[?(@.name==\"$2\")].member}"
  }
  local plane dp m qa_member qc_member qa_fid qb_fid qc_fid
  plane="$(rosa_plane)"

  if part_a_applies; then
    qa_member="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_A" \
      -o jsonpath='{.status.placement.current[0].member}')"
    qa_fid="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_A" \
      -o jsonpath='{.status.fleet.id}')"
    [ -n "$qa_member" ] && [ -n "$qa_fid" ] || { echo "FAIL: no member/fleet.id for $QUORUM_A"; exit 1; }

    echo "== part A: the ROSA member plane under the control-plane target =="
    v "Dataplane $plane Ready on the control-plane target" "mgmt_cond_true dataplane $plane Ready"
    v "EtcdCluster $QUORUM_A QuorumHealthy" \
      "mgmt_cond_true etcdcluster $QUORUM_A QuorumHealthy $QUORUM_NAMESPACE"
    v "EtcdCluster $QUORUM_A EndpointReady (external VIP on the member plane)" \
      "mgmt_cond_true etcdcluster $QUORUM_A EndpointReady $QUORUM_NAMESPACE"
    v "member pod Running on the member plane" \
      "[ \"\$(rmc -n $qa_fid get pod $qa_member -o jsonpath='{.status.phase}')\" = Running ]"
    v "member pod admitted without a custom SCC (default restricted-v2)" \
      "rmc -n $qa_fid get pod $qa_member -o jsonpath='{.metadata.annotations.openshift\.io/scc}' | grep -qv -e privileged -e anyuid -e hostnetwork"
    v "member data on a gp3-csi PVC (Bound)" \
      "[ \"\$(rmc -n $qa_fid get pvc $qa_member-data -o jsonpath='{.status.phase}')\" = Bound ]"
    v "member pod has no hostPath data volume" \
      "rmc -n $qa_fid get pod $qa_member -o json | jq -e '.spec.volumes[]? | select(.name==\"data\") | has(\"hostPath\") | not' >/dev/null"
    v "Member advertisement adopted (spec.advertisement.address set)" \
      "[ -n \"\$(rmc -n $qa_fid get member $qa_member -o jsonpath='{.spec.advertisement.address}')\" ]"
    v "member Service externalTrafficPolicy Local" \
      "[ \"\$(rmc -n $qa_fid get svc $qa_member -o jsonpath='{.spec.externalTrafficPolicy}')\" = Local ]"
    v "consumer URL published (status.endpoint)" \
      "[ -n \"\$(kcc -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_A -o jsonpath='{.status.endpoint}')\" ]"
  else
    echo "== part A skipped: no control-plane target with a member side =="
  fi

  if part_b_applies; then
    echo "== part B: control on the ROSA control side, members on EKS planes =="
    qb_fid="$(crc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_B" -o jsonpath='{.status.fleet.id}')"
    v "control-operator Running on the control side" \
      "[ \"\$(crc -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.status.readyReplicas}')\" = 1 ]"
    for dp in $(crc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_B" -o jsonpath='{range .status.placement.current[*]}{.name}{"\n"}{end}'); do
      m="$(crc_placement_member "$QUORUM_B" "$dp")" 
      v "Dataplane $dp Ready on the control side (sts profile, web identity)" \
        "crc_cond_true dataplane $dp Ready"
      v "$dp: member pod Running" \
        "[ \"\$(kc $dp -n $qb_fid get pod $m -o jsonpath='{.status.phase}')\" = Running ]"
      v "$dp: member data on etcd-gp3 PVC (Bound)" \
        "[ \"\$(kc $dp -n $qb_fid get pvc $m-data -o jsonpath='{.status.phase}')\" = Bound ]"
    done
    v "EtcdCluster $QUORUM_B QuorumHealthy (control on the ROSA side)" \
      "crc_cond_true etcdcluster $QUORUM_B QuorumHealthy $QUORUM_NAMESPACE"
    v "EtcdCluster $QUORUM_B EndpointReady (operator-owned NLB $ROSA_NLB_NAME)" \
      "crc_cond_true etcdcluster $QUORUM_B EndpointReady $QUORUM_NAMESPACE"
    v "EtcdCluster $QUORUM_B PlacementVerified (clusterZone: distinct zones)" \
      "crc_cond_true etcdcluster $QUORUM_B PlacementVerified $QUORUM_NAMESPACE"
    v "pool NLB $ROSA_NLB_NAME-0 exists (distinct from the fleet eqo-vip-*)" \
      "awsx elbv2 describe-load-balancers --names $ROSA_NLB_NAME-0 --query 'LoadBalancers[0].LoadBalancerArn' --output text | grep -q arn"
  else
    echo "== part B skipped: no control side =="
  fi

  if part_a_applies; then
    echo "== cross-plane: one quorum, members on both plane types =="
    qc_member="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_C" \
      -o jsonpath="{.status.placement.current[?(@.name==\"$plane\")].member}")"
    qc_fid="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_C" \
      -o jsonpath='{.status.fleet.id}')"
    v "EtcdCluster $QUORUM_C QuorumHealthy (members on both plane types)" \
      "mgmt_cond_true etcdcluster $QUORUM_C QuorumHealthy $QUORUM_NAMESPACE"
    v "EtcdCluster $QUORUM_C EndpointReady (external VIP on the member plane)" \
      "mgmt_cond_true etcdcluster $QUORUM_C EndpointReady $QUORUM_NAMESPACE"
    v "member placed on the ROSA plane ($plane)" "[ -n \"$qc_member\" ]"
    v "ROSA-plane member pod Running" \
      "[ \"\$(rmc -n $qc_fid get pod $qc_member -o jsonpath='{.status.phase}')\" = Running ]"
    v "ROSA-plane member data on a gp3-csi PVC (Bound)" \
      "[ \"\$(rmc -n $qc_fid get pvc $qc_member-data -o jsonpath='{.status.phase}')\" = Bound ]"
    # QUORUM_C's two EKS planes are read from its own placement — the
    # load-aware founding (#53) takes the two least-loaded EKS planes,
    # whichever they are, so the battery never assumes a fixed pair.
    for dp in $(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_C" \
        -o jsonpath='{range .status.placement.current[*]}{.name}{"\n"}{end}' \
        | grep -vx "$plane"); do
      m="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_C" \
        -o jsonpath="{.status.placement.current[?(@.name==\"$dp\")].member}")"
      v "$dp: member placed (the load-aware founding set)" "[ -n \"$m\" ]"
      v "$dp: member pod Running" \
        "[ \"\$(kc $dp -n $qc_fid get pod $m -o jsonpath='{.status.phase}')\" = Running ]"
      v "$dp: member data on etcd-gp3 PVC (Bound)" \
        "[ \"\$(kc $dp -n $qc_fid get pvc $m-data -o jsonpath='{.status.phase}')\" = Bound ]"
    done
  else
    echo "== cross-plane skipped: no control-plane target with a member side =="
  fi

  echo "== consumers =="
  local a_out b_out c_out a_ep b_ep c_ep
  if part_a_applies; then
    a_ep="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_A" -o jsonpath='{.status.endpoint}')"
    a_out="$(etcdctl_pod kcc "$QUORUM_NAMESPACE" "$QUORUM_A" "$a_ep" "$(control_probe_image)" || true)"
    echo "$a_out" | sed 's/^/  A /'
    if printf '%s' "$a_out" | grep -q 'is healthy'; then
      echo "PASS: part A consumer: etcdctl healthy through the VIP (control -> member plane)"; pass=$((pass+1))
    else
      echo "FAIL: part A consumer: etcdctl healthy through the VIP (control -> member plane)"; failn=$((failn+1))
    fi
  fi
  if part_b_applies; then
    link_pull_secret "$QUORUM_NAMESPACE" crc >/dev/null 2>&1 || true
    b_ep="$(crc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_B" -o jsonpath='{.status.endpoint}')"
    b_out="$(etcdctl_pod crc "$QUORUM_NAMESPACE" "$QUORUM_B" "$b_ep" "$ROSA_IMAGE_OPERAND" || true)"
    echo "$b_out" | sed 's/^/  B /'
    if printf '%s' "$b_out" | grep -q 'is healthy'; then
      echo "PASS: part B consumer: etcdctl healthy through the NLB (control side -> EKS planes)"; pass=$((pass+1))
    else
      echo "FAIL: part B consumer: etcdctl healthy through the NLB (control side -> EKS planes)"; failn=$((failn+1))
    fi
  fi
  if part_a_applies; then
    c_ep="$(kcc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_C" -o jsonpath='{.status.endpoint}')"
    c_out="$(etcdctl_pod kcc "$QUORUM_NAMESPACE" "$QUORUM_C" "$c_ep" "$ETCD_IMAGE_V2" || true)"
    echo "$c_out" | sed 's/^/  C /'
    if printf '%s' "$c_out" | grep -q 'is healthy'; then
      echo "PASS: cross-plane consumer: etcdctl healthy through the VIP (members on both plane types)"; pass=$((pass+1))
    else
      echo "FAIL: cross-plane consumer: etcdctl healthy through the VIP (members on both plane types)"; failn=$((failn+1))
    fi
  fi

  echo "== summary: $pass passed, $failn failed =="
  [ "$failn" = 0 ]
}

case "$cmd" in
  verify)  verify ;;
  pilot-a)
    part_a_applies || { log "part A skipped: no control-plane target with a member side (the launch layer's part-A gate)"; exit 0; }
    pilot_a ;;
  pilot-b)
    part_b_applies || { log "part B skipped: no control side (no standing binding, no control record)"; exit 0; }
    pilot_b ;;
  pilot-c)
    part_a_applies || { log "cross-plane pilot skipped: no control-plane target with a member side (the launch layer's part-A gate)"; exit 0; }
    pilot_c ;;
esac

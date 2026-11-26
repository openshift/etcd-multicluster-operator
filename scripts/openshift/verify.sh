#!/usr/bin/env bash
# OpenShift layer verify (#9). Run on the HOST.
#
#   scripts/openshift/verify.sh [verify]  the assertion battery for both parts
#   scripts/openshift/verify.sh pilot-a    part A pilot: EtcdCluster rosa-one
#                                        (1 member on the ROSA plane, external VIP)
#   scripts/openshift/verify.sh pilot-b    part B pilot: EtcdCluster rosa-b-three
#                                        (3 members on the planes, aws-nlb)
#
# The pilots are the acceptance quorums (the mco-quorum-lifecycle
# precedent: launch, wait on the conditions, then exercise as a
# consumer); the battery is the read-back that proves both directions —
# part A (ROSA as a data plane under the EKS mgmt) and part B (control
# on ROSA over real STS).
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0 [verify|pilot-a|pilot-b]" >&2; exit 2; }
cmd="${1:-verify}"
[ $# -le 1 ] || usage
case "$cmd" in
  verify|pilot-a|pilot-b) ;;
  *) usage ;;
esac

# etcdctl_pod <kube-cmd> <namespace> <cluster-name> <endpoint> — run a
# one-shot etcdctl health check against a quorum's client secret
# (<namespace>/<cluster> names the EtcdCluster), printing etcdctl's output.
# <kube-cmd> is the full client command prefix, e.g. "kc mgmt" or "rc".
etcdctl_pod() {
  local kcmd="$1" ns="$2" name="$3" endpoint="$4" secret image
  secret="$($kcmd -n "$ns" get etcdcluster "$name" -o jsonpath='{.status.clientSecretName}')"
  [ -n "$secret" ] || fail "no client secret on EtcdCluster $ns/$name"
  if [ "$kcmd" = "rc" ]; then
    rosa_images; image="$ROSA_IMAGE_OPERAND"
  else
    source "$AWS_IMAGES_ENV"; image="$ECR_ETCD_IMAGE_V3"
  fi
  $kcmd -n "$ns" delete pod etcdctl-check --ignore-not-found >/dev/null 2>&1 || true
  cat <<EOF | $kcmd apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: etcdctl-check
  namespace: $ns
  labels: {"$OPENSHIFT_LABEL_KEY": "$ROSA_PLANE"}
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

pilot_a() {
  rosa_images
  local vip_ip

  # The operand ladder (quay origin-etcd and its ECR mirror) is amd64-only,
  # and this ROSA HCP cluster is mixed-arch (r6g arm64 + m6a amd64 workers).
  # Keep member and VIP pods off arm64 workers for the pilot by cordoning
  # them; teardown uncordons exactly the nodes recorded here.
  : > "$ROSA_STATE/cordoned-nodes"
  local n
  for n in $(rc get nodes -o json | jq -r \
      '.items[] | select(.status.nodeInfo.architecture!="amd64") | .metadata.name'); do
    rc adm cordon "$n" >/dev/null
    echo "$n" >> "$ROSA_STATE/cordoned-nodes"
    log "cordoned arm64 node $n (operand image is amd64-only)"
  done

  # The VIP exists first: its node IP is the quorum's endpoint host (and a
  # certificate SAN), declared at EtcdCluster creation.
  "$OPENSHIFT_DIR/deploy.sh" vip up
  vip_ip="$(vip_ip)"
  log "VIP at $vip_ip (the operator picks the quorum's port; status.endpoint carries it)"

  # The member pod's namespace on the plane is the EtcdCluster's name; it is
  # pre-created so its default SA can pull the operand from the internal
  # registry before the control operator projects into it.
  ensure_ns "$QUORUM_A"
  link_pull_secret "$QUORUM_A"

  cat <<EOF | kc mgmt apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_A
  namespace: $QUORUM_NAMESPACE
  labels: {"$OPENSHIFT_LABEL_KEY": "$ROSA_PLANE"}
spec:
  members: 1
  image: $ROSA_IMAGE_OPERAND
  deliveredVersion: $ETCD_DELIVERED_V3
  endpoint:
    provider: external
    host: $vip_ip
EOF
  log "EtcdCluster $QUORUM_A created on mgmt (1 member: founding placement is name-ordered over Ready Dataplanes and $ROSA_PLANE sorts first — its internal-registry image resolves nowhere else)"
  quorum_wait mgmt "$QUORUM_A" QuorumHealthy 900
  "$OPENSHIFT_DIR/deploy.sh" vip sync
  quorum_wait mgmt "$QUORUM_A" EndpointReady 300
  log "part A green: quorum healthy, VIP answering"
}

pilot_b() {
  rosa_images
  source "$AWS_IMAGES_ENV"
  cat <<EOF | rc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_B
  namespace: $QUORUM_NAMESPACE
  labels: {"$OPENSHIFT_LABEL_KEY": "$ROSA_PLANE"}
spec:
  members: 3
  image: $ECR_ETCD_IMAGE_V3
  deliveredVersion: $ETCD_DELIVERED_V3
  endpoint:
    provider: aws-nlb
EOF
  log "EtcdCluster $QUORUM_B created on ROSA (3 members, placement control-selected on the first three planes, provider aws-nlb)"
  # First aws-nlb quorum creates the NLB (~2-5 min) before targets register.
  quorum_wait rosa "$QUORUM_B" QuorumHealthy 1800
  quorum_wait rosa "$QUORUM_B" EndpointReady 900
  log "part B green: quorum healthy, NLB endpoint answering"
}

verify() {
  rosa_images
  source "$AWS_IMAGES_ENV"
  local pass=0 failn=0
  v() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; failn=$((failn+1)); fi; }
  # A member's name is not its plane (ND11, #42 ADR-0039): read the
  # authoritative member names from status.placement.current — part A's
  # control operator runs on mgmt, part B's on ROSA.
  rosa_placement_member() { # <quorum> <plane> — via the ROSA control operator
    rc -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
      -o jsonpath="{.status.placement.current[?(@.name==\"$2\")].member}"
  }
  local qa_member dp m
  qa_member="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_A" \
    -o jsonpath='{.status.placement.current[0].member}')"
  [ -n "$qa_member" ] || { echo "FAIL: no member placed for $QUORUM_A"; exit 1; }

  echo "== part A: ROSA as a data plane, mgmt control =="
  v "Dataplane $ROSA_PLANE Ready on mgmt" "mgmt_cond_true dataplane $ROSA_PLANE Ready"
  v "EtcdCluster $QUORUM_A QuorumHealthy" \
    "mgmt_cond_true etcdcluster $QUORUM_A QuorumHealthy $QUORUM_NAMESPACE"
  v "EtcdCluster $QUORUM_A EndpointReady (external VIP on ROSA)" \
    "mgmt_cond_true etcdcluster $QUORUM_A EndpointReady $QUORUM_NAMESPACE"
  v "member pod Running on ROSA" \
    "[ \"\$(rc -n $QUORUM_A get pod $qa_member -o jsonpath='{.status.phase}')\" = Running ]"
  v "member pod admitted without a custom SCC (default restricted-v2)" \
    "rc -n $QUORUM_A get pod $qa_member -o jsonpath='{.metadata.annotations.openshift\.io/scc}' | grep -qv -e privileged -e anyuid -e hostnetwork"
  v "member data on a gp3-csi PVC (Bound)" \
    "[ \"\$(rc -n $QUORUM_A get pvc $qa_member-data -o jsonpath='{.status.phase}')\" = Bound ]"
  v "member pod has no hostPath data volume" \
    "rc -n $QUORUM_A get pod $qa_member -o json | jq -e '.spec.volumes[]? | select(.name==\"data\") | has(\"hostPath\") | not' >/dev/null"
  v "Member advertisement adopted (spec.advertisement.address set)" \
    "[ -n \"\$(rc -n $QUORUM_A get member $qa_member -o jsonpath='{.spec.advertisement.address}')\" ]"
  v "member Service externalTrafficPolicy Local" \
    "[ \"\$(rc -n $QUORUM_A get svc $qa_member -o jsonpath='{.spec.externalTrafficPolicy}')\" = Local ]"
  v "consumer URL published (status.endpoint)" \
    "[ -n \"\$(kc mgmt -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_A -o jsonpath='{.status.endpoint}')\" ]"

  echo "== part B: control on ROSA, members on EKS planes =="
  v "control-operator Running on ROSA" \
    "[ \"\$(rc -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.status.readyReplicas}')\" = 1 ]"
  for dp in "${DATA_PLANES[@]:0:3}"; do
    m="$(rosa_placement_member "$QUORUM_B" "$dp")"
    v "Dataplane $dp Ready on ROSA (sts profile, web identity)" \
      "rosa_cond_true dataplane $dp Ready"
    v "$dp: member pod Running" \
      "[ \"\$(kc $dp -n $QUORUM_B get pod $m -o jsonpath='{.status.phase}')\" = Running ]"
    v "$dp: member data on etcd-gp3 PVC (Bound)" \
      "[ \"\$(kc $dp -n $QUORUM_B get pvc $m-data -o jsonpath='{.status.phase}')\" = Bound ]"
  done
  v "EtcdCluster $QUORUM_B QuorumHealthy (control on ROSA)" \
    "rosa_cond_true etcdcluster $QUORUM_B QuorumHealthy $QUORUM_NAMESPACE"
  v "EtcdCluster $QUORUM_B EndpointReady (operator-owned NLB $ROSA_NLB_NAME)" \
    "rosa_cond_true etcdcluster $QUORUM_B EndpointReady $QUORUM_NAMESPACE"
  v "pool NLB $ROSA_NLB_NAME-0 exists (distinct from the fleet eqo-vip-*)" \
    "awsx elbv2 describe-load-balancers --names $ROSA_NLB_NAME-0 --query 'LoadBalancers[0].LoadBalancerArn' --output text | grep -q arn"

  echo "== consumers =="
  local a_out b_out a_ep b_ep
  a_ep="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_A" -o jsonpath='{.status.endpoint}')"
  a_out="$(etcdctl_pod "kc mgmt" "$QUORUM_NAMESPACE" "$QUORUM_A" "$a_ep" || true)"
  echo "$a_out" | sed 's/^/  A /'
  if printf '%s' "$a_out" | grep -q 'is healthy'; then
    echo "PASS: part A consumer: etcdctl healthy through the VIP (mgmt -> ROSA)"; pass=$((pass+1))
  else
    echo "FAIL: part A consumer: etcdctl healthy through the VIP (mgmt -> ROSA)"; failn=$((failn+1))
  fi
  link_pull_secret "$QUORUM_NAMESPACE" >/dev/null 2>&1 || true
  b_ep="$(rc -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_B" -o jsonpath='{.status.endpoint}')"
  b_out="$(etcdctl_pod rc "$QUORUM_NAMESPACE" "$QUORUM_B" "$b_ep" || true)"
  echo "$b_out" | sed 's/^/  B /'
  if printf '%s' "$b_out" | grep -q 'is healthy'; then
    echo "PASS: part B consumer: etcdctl healthy through the NLB (ROSA -> planes)"; pass=$((pass+1))
  else
    echo "FAIL: part B consumer: etcdctl healthy through the NLB (ROSA -> planes)"; failn=$((failn+1))
  fi

  echo "== summary: $pass passed, $failn failed =="
  [ "$failn" = 0 ]
}

case "$cmd" in
  verify)  verify ;;
  pilot-a) pilot_a ;;
  pilot-b) pilot_b ;;
esac

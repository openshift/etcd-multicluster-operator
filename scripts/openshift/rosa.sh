#!/usr/bin/env bash
# ROSA PoC for #9 (ad-hoc, branch 9-openshift-poc). NOT the full #9: no
# suite port, no operator-code changes — every delta lives in this harness.
#
# Two proofs, one shared ROSA HCP cluster (api.dev.dyee.p3.openshiftapps.com,
# same AWS account as the fleet, VPC 10.0.0.0/16 attached to the fleet TGW):
#
#   part A (member):     the ROSA cluster registers as a Dataplane on the
#                        EKS mgmt cluster (kubeconfigSecret profile, the
#                        kind profile's auth) and hosts a 1-member quorum
#                        managed from mgmt, on a gp3-csi PVC, fronted by the
#                        harness HAProxy VIP running on ROSA.
#   part B (control):    the control operator runs ON ROSA, reaches the EKS
#                        data planes through the REAL sts profile (web
#                        identity via the ROSA OIDC provider — no static
#                        credentials), places a 3-member quorum on dp1-3 and
#                        owns its own aws-nlb endpoint pool (eqo-rosa-vip-0..).
#
# Every created object carries the label eqo.io/rosa-poc; every AWS object
# the tag eqo:poc=rosa. teardown reverses exactly those.
#
# Run on the HOST:
#   harness/openshift/rosa.sh preflight
#   harness/openshift/rosa.sh network
#   harness/openshift/rosa.sh images
#   harness/openshift/rosa.sh member            # part A infra
#   harness/openshift/rosa.sh iam-control       # part B IAM
#   harness/openshift/rosa.sh control           # part B infra
#   harness/openshift/rosa.sh quorum-a
#   harness/openshift/rosa.sh quorum-b
#   harness/openshift/rosa.sh verify
#   harness/openshift/rosa.sh teardown
set -euo pipefail
cd "$(dirname "$0")/../.."
source "$(dirname "$0")/lib.sh"

usage() {
  cat >&2 <<EOF
usage: $0 <verb>
  preflight    check every external precondition
  network      ROSA node SG ingress + EKS publicAccessCidrs (dp1-4)
  images       copy ECR images into the ROSA internal registry + pull secrets
  member       part A: member-operator on ROSA, Dataplane rosa on mgmt
  iam-control  part B: eqo-rosa-control IAM role + dp-admin trust
  control      part B: control-operator on ROSA, Dataplanes dp1-4 (sts)
  vip up|down|sync   the HAProxy VIP on ROSA (part A endpoint tier)
  quorum-a     part A: EtcdCluster rosa-one (1 member on the rosa plane)
  quorum-b     part B: EtcdCluster rosa-b-three (3 members on dp1-3)
  verify       assertion battery for both parts
  teardown     reverse everything this PoC created
EOF
  exit 2
}
[ $# -ge 1 ] || usage
VERB="$1"; shift
case "$VERB" in
  preflight|network|images|member|iam-control|control|quorum-a|quorum-b|verify|teardown) [ $# -eq 0 ] || usage ;;
  vip) [ $# -eq 1 ] || usage ;;
  *) usage ;;
esac

# ---------------------------------------------------------------------------
# helpers shared by several verbs

ensure_ns() { # ensure_ns <name> — create namespace + PoC label, idempotent
  local ns="$1"
  rc create namespace "$ns" >/dev/null 2>&1 || true
  rc label namespace "$ns" --overwrite "$POC_LABEL=true" >/dev/null
}

# link_pull_secret <namespace> — create the internal-registry docker-registry
# secret in <namespace> (from the puller SA's token) and link it to the
# namespace's default SA and the operator controller SA when present.
link_pull_secret() {
  local ns="$1"
  [ -f "$ROSA_STATE/puller-token" ] || fail "no puller token — run rosa.sh images first"
  local token; token="$(cat "$ROSA_STATE/puller-token")"
  if ! rc -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
    rc -n "$ns" create secret docker-registry rosa-registry-pull \
      --docker-server="$(rosa_registry)" \
      --docker-username=eqo-poc-puller --docker-password="$token" >/dev/null
  fi
  local sa
  for sa in default \
            etcd-multicluster-member-operator-controller-manager \
            etcd-multicluster-operator-controller-manager; do
    if rc -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
      rc -n "$ns" patch serviceaccount "$sa" \
        -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    fi
  done
}

# cond_true helpers — passed to wait_for BY NAME (never as `bash -c`
# strings: child shells cannot see functions, and nested jsonpath filter
# quoting breaks; the skill's known wait_for pitfall).
mgmt_cond_true() { # <resource> <name> <condition> [namespace]
  local out
  if [ -n "${4:-}" ]; then out="$(kc mgmt -n "$4" get "$1" "$2" -o json 2>/dev/null)"
  else out="$(kc mgmt get "$1" "$2" -o json 2>/dev/null)"; fi
  echo "$out" | jq -e --arg c "$3" '.status.conditions[]? | select(.type==$c and .status=="True")' >/dev/null 2>&1
}
rosa_cond_true() { # <resource> <name> <condition> [namespace]
  local out
  if [ -n "${4:-}" ]; then out="$(rc -n "$4" get "$1" "$2" -o json 2>/dev/null)"
  else out="$(rc get "$1" "$2" -o json 2>/dev/null)"; fi
  echo "$out" | jq -e --arg c "$3" '.status.conditions[]? | select(.type==$c and .status=="True")' >/dev/null 2>&1
}

# quorum_wait <mgmt|rosa> <name> <condition> <timeout>
quorum_wait() {
  local cl="$1" name="$2" cond="$3" tmo="$4"
  case "$cl" in
    mgmt) wait_for "$name $cond" "$tmo" mgmt_cond_true etcdcluster "$name" "$cond" "$QUORUM_NAMESPACE" ;;
    rosa) wait_for "$name $cond" "$tmo" rosa_cond_true etcdcluster "$name" "$cond" "$QUORUM_NAMESPACE" ;;
    *) fail "unknown cluster $cl" ;;
  esac
}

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
  labels: {$POC_LABEL: "true"}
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

# ---------------------------------------------------------------------------
preflight() {
  require_identity >/dev/null
  log "AWS identity ok ($(awsx sts get-caller-identity --query Arn --output text))"
  rc whoami >/dev/null || fail "oc is not authenticated to the ROSA cluster"
  log "oc ok: $(rc whoami)"
  rc auth can-i create namespaces >/dev/null 2>&1 || fail "not cluster-admin on ROSA"
  kc mgmt get dataplanes >/dev/null || fail "fleet kubeconfig/context broken"
  log "fleet ok: $(kc mgmt get dataplanes --no-headers | wc -l) dataplanes on mgmt"

  # TGW routing: every ROSA VPC route table must send 10/8 to the fleet TGW.
  local missing=0 rt
  for rt in $(awsx ec2 describe-route-tables --filters "Name=vpc-id,Values=$ROSA_VPC" \
      --query 'RouteTables[].RouteTableId' --output text); do
    awsx ec2 describe-route-tables --route-table-ids "$rt" --output json \
      | jq -e '.RouteTables[0].Routes[] | select(.DestinationCidrBlock=="10.0.0.0/8" and (.TransitGatewayId != null))' >/dev/null \
      || { log "WARN: route table $rt has no 10.0.0.0/8 -> TGW route"; missing=1; }
  done
  [ "$missing" = 0 ] && log "ROSA VPC routes 10/8 to the fleet TGW"

  awsx iam get-open-id-connect-provider \
    --open-id-connect-provider-arn "$(oidc_provider_arn_rosa)" >/dev/null \
    || fail "ROSA OIDC provider is not registered in IAM"
  log "ROSA OIDC provider registered (clientIDs include sts.amazonaws.com)"

  [ -f "$AWS_IMAGES_ENV" ] || fail "no $AWS_IMAGES_ENV — run harness/aws/registry.sh digests"
  source "$AWS_IMAGES_ENV"
  log "images: control ${IMAGE_CONTROL_OPERATOR##*@} member ${IMAGE_MEMBER_OPERATOR##*@}"
  log "cert-manager on ROSA: $(rc -n cert-manager get deployment cert-manager -o jsonpath='{.status.readyReplicas}/{.status.replicas}') ready"
  log "preflight ok"
}

# ---------------------------------------------------------------------------
network() {
  # 1. ROSA node SG: let the mgmt control operator (and mgmt consumer pods)
  #    reach the member NodePorts and the VIP over the TGW. Narrower than
  #    the fleet's 10/8 convention: only the mgmt VPC needs in. The VIP port
  #    is the operator's pick (#36): the PoC's single external quorum is the
  #    first on the VIP host, so it takes the range's first port, 2379.
  local sg="$ROSA_NODE_SG" cidr="$MGMT_CIDR"
  for spec in "2379" "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
    if awsx ec2 describe-security-groups --group-ids "$sg" --output json \
      | jq -e --arg c "$cidr" --arg p "$spec" \
        '.SecurityGroups[0].IpPermissions[] | select(.FromPort==($p|split("-")[0]|tonumber) and .ToPort==($p|split("-")[-1]|tonumber)) | .IpRanges[] | select(.CidrIp==$c)' >/dev/null; then
      log "SG $sg already allows $spec from $cidr"
    else
      awsx ec2 authorize-security-group-ingress --group-id "$sg" \
        --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null
      log "SG $sg: allowed tcp/$spec from $cidr"
    fi
  done

  # 2. EKS public endpoint allowlist: the ROSA control operator reaches the
  #    planes' public API endpoints through the ROSA VPC's NAT instance.
  #    APPEND ONLY — every existing entry belongs to another network.
  local dp cur updated
  for dp in "${DATA_PLANES[@]}"; do
    cur="$(awsx eks describe-cluster --name "$FLEET-$dp" \
      --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
    if [[ ",$cur," == *",$ROSA_BASTION_EIP/32,"* ]]; then
      log "$dp: $ROSA_BASTION_EIP/32 already in publicAccessCidrs"
      continue
    fi
    updated="$cur,$ROSA_BASTION_EIP/32"
    awsx eks update-cluster-config --name "$FLEET-$dp" \
      --resources-vpc-config "publicAccessCidrs=[$updated]" >/dev/null
    log "$dp: appended $ROSA_BASTION_EIP/32 to publicAccessCidrs"
  done
}

# ---------------------------------------------------------------------------
images() {
  source "$AWS_IMAGES_ENV"
  local route pass name
  # Expose the internal registry's default route (reverted at teardown).
  rc patch configs.imageregistry.operator.openshift.io cluster \
    --type merge -p '{"spec":{"defaultRoute":true}}' >/dev/null
  wait_for "registry default route" 300 \
    bash -c "rc -n openshift-image-registry get route default-route >/dev/null 2>&1"
  route="$(rc -n openshift-image-registry get route default-route --template='{{.spec.host}}')"
  log "registry route: $route"

  # The image namespace must exist before the first push (the registry
  # denies manifest uploads into a missing namespace), and the destination
  # needs explicit creds: skopeo resolves the route's auth realm against
  # the INTERNAL registry hostname, so an `oc registry login` auth.json
  # entry keyed by the route host is never matched.
  ensure_ns "$POC_IMAGE_NS"
  local dest_creds
  dest_creds="$(rc whoami):$(oc --context "$ROSA_CONTEXT" whoami -t)"
  pass="$(awsx ecr get-login-password)"

  mkdir -p "$ROSA_STATE"
  local -A src=(
    [member-operator]="$IMAGE_MEMBER_OPERATOR"
    [control-operator]="$IMAGE_CONTROL_OPERATOR"
    [vip]="$IMAGE_VIP"
    [origin-etcd]="$ECR_ETCD_IMAGE_V3"
  )
  for name in member-operator control-operator vip origin-etcd; do
    if rc -n "$POC_IMAGE_NS" get imagestream "$name" >/dev/null 2>&1; then
      log "$name: already copied to the internal registry"
    else
      skopeo copy --all --retry-times 3 \
        --src-creds "AWS:$pass" \
        --dest-creds "$dest_creds" \
        "docker://${src[$name]}" \
        "docker://$route/$POC_IMAGE_NS/$name:main" >/dev/null
      log "$name: copied ECR -> internal registry"
    fi
  done

  # Pull identity: one SA granted image-puller on the image namespace, its
  # token cached (90d) and referenced by a docker-registry secret per
  # consumer namespace (linked by link_pull_secret).
  rc -n "$POC_IMAGE_NS" create serviceaccount eqo-poc-puller \
    --dry-run=client -o yaml | rc apply -f - >/dev/null
  rc adm policy add-role-to-user system:image-puller -z eqo-poc-puller \
    -n "$POC_IMAGE_NS" >/dev/null
  oc --context "$ROSA_CONTEXT" -n "$POC_IMAGE_NS" create token eqo-poc-puller \
    --duration=2160h > "$ROSA_STATE/puller-token"
  chmod 600 "$ROSA_STATE/puller-token"

  cat > "$ROSA_IMAGES_ENV" <<EOF
# Written by harness/openshift/rosa.sh images — do not edit.
ROSA_IMAGE_MEMBER_OPERATOR=$(rosa_registry)/$POC_IMAGE_NS/member-operator:main
ROSA_IMAGE_CONTROL_OPERATOR=$(rosa_registry)/$POC_IMAGE_NS/control-operator:main
ROSA_IMAGE_VIP=$(rosa_registry)/$POC_IMAGE_NS/vip:main
ROSA_IMAGE_OPERAND=$(rosa_registry)/$POC_IMAGE_NS/origin-etcd:main
EOF
  log "wrote $ROSA_IMAGES_ENV"
}

# ---------------------------------------------------------------------------
member() {
  rosa_images
  local token ca kubeconfig

  # 1. member-operator on ROSA. The operator SA is pre-created so the pull
  #    secret can be linked before the first pod starts.
  ensure_ns etcd-multicluster-member-operator
  rc -n etcd-multicluster-member-operator create serviceaccount \
    etcd-multicluster-member-operator-controller-manager \
    --dry-run=client -o yaml | rc apply -f - >/dev/null
  link_pull_secret etcd-multicluster-member-operator
  local dir; dir="$(overlay_rosa member-operator-rosa member-operator "$ROSA_IMAGE_MEMBER_OPERATOR")"
  rc apply -k "$dir" >/dev/null
  rc -n etcd-multicluster-member-operator rollout status \
    deployment/etcd-multicluster-member-operator-controller-manager --timeout=300s >/dev/null
  log "member-operator ready on ROSA"

  # 2. control identity on ROSA (the kind profile's dp-rbac: SA + ClusterRole
  #    + long-lived token Secret in the shared etcd-multicluster namespace).
  ensure_ns etcd-multicluster
  rc -n etcd-multicluster apply -f "$ROOT/harness/manifests/dp-rbac.yaml" >/dev/null
  wait_for "quorum-control token on ROSA" 60 \
    bash -c "[ -n \"\$(rc -n etcd-multicluster get secret quorum-control-token -o jsonpath='{.data.token}')\" ]"
  token="$(rc -n etcd-multicluster get secret quorum-control-token -o jsonpath='{.data.token}' | base64 -d)"
  ca="$(oc --context "$ROSA_CONTEXT" config view --raw --minify --flatten \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"

  # 3. kubeconfig Secret on mgmt (ROSA's public API; mgmt egress rides the
  #    fleet bastion).
  kubeconfig="$(mktemp)"
  cat > "$kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: rosa
  cluster:
    server: $ROSA_API
    certificate-authority-data: $ca
users:
- name: quorum-control
  user:
    token: $token
contexts:
- name: rosa
  context:
    cluster: rosa
    user: quorum-control
current-context: rosa
EOF
  kc mgmt -n "$QUORUM_NAMESPACE" create secret generic rosa-kubeconfig \
    --from-file=kubeconfig="$kubeconfig" --dry-run=client -o yaml > "$ROSA_STATE/rosa-kubeconfig.yaml"
  kc mgmt apply -f "$ROSA_STATE/rosa-kubeconfig.yaml" >/dev/null
  kc mgmt -n "$QUORUM_NAMESPACE" label secret rosa-kubeconfig --overwrite "$POC_LABEL=true" >/dev/null
  rm -f "$kubeconfig"
  log "rosa-kubeconfig secret on mgmt ($ROSA_API)"

  # 4. Dataplane rosa on mgmt: kubeconfigSecret profile (OpenShift has no
  #    EKS access entries, so the sts profile cannot apply — recorded as the
  #    PoC deviation), gp3-csi PVC backing (ROSA's default StorageClass).
  cat <<EOF | kc mgmt apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Dataplane
metadata:
  name: $ROSA_PLANE
  labels: {$POC_LABEL: "true"}
spec:
  kubeconfigSecret:
    name: rosa-kubeconfig
    namespace: $QUORUM_NAMESPACE
  volumeClaimTemplates:
  - name: data
    spec:
      accessModes: [ReadWriteOnce]
      storageClassName: gp3-csi
      resources:
        requests:
          storage: 8Gi
EOF
  wait_for "Dataplane $ROSA_PLANE Ready on mgmt" 300 \
    mgmt_cond_true dataplane "$ROSA_PLANE" Ready
  log "Dataplane $ROSA_PLANE Ready on mgmt (kubeconfigSecret profile)"
}

# ---------------------------------------------------------------------------
iam-control() {
  local provider sub trust_file
  provider="$(oidc_provider_arn_rosa)"
  sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"

  trust_file="$ROSA_STATE/rosa-control-trust.json"
  cat > "$trust_file" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Federated": "$provider"},
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "$(oidc_issuer_host_rosa):sub": "$sub",
          "$(oidc_issuer_host_rosa):aud": "sts.amazonaws.com"
        }
      }
    }
  ]
}
EOF
  python3 -m json.tool "$trust_file" >/dev/null || fail "trust doc is invalid JSON"

  if awsx iam get-role --role-name "$ROSA_CONTROL_ROLE" >/dev/null 2>&1; then
    log "IAM role $ROSA_CONTROL_ROLE exists"
  else
    awsx iam create-role --role-name "$ROSA_CONTROL_ROLE" \
      --assume-role-policy-document "file://$trust_file" \
      --tags "Key=$POC_TAG_KEY,Value=$POC_TAG_VALUE" >/dev/null
    log "IAM role $ROSA_CONTROL_ROLE created (web identity via ROSA OIDC)"
  fi

  # Policy 1: assume the fleet dp-admin role (the grant mgmt's IRSA role
  # carries; the planes' access entries already map dp-admin to the control
  # ClusterRole group).
  cat > "$ROSA_STATE/rosa-sts-policy.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AssumeDataPlaneAdmin",
      "Effect": "Allow",
      "Action": "sts:AssumeRole",
      "Resource": "$(iam_role_arn "$(dp_admin_name)")"
    }
  ]
}
EOF
  python3 -m json.tool "$ROSA_STATE/rosa-sts-policy.json" >/dev/null
  awsx iam put-role-policy --role-name "$ROSA_CONTROL_ROLE" \
    --policy-name rosa-sts --policy-document "file://$ROSA_STATE/rosa-sts-policy.json" >/dev/null

  # Policy 2: NLB lifecycle for the PoC's own NLB pool (eqo-rosa-vip-<n>,
  # #36), the same scope lbc.sh grants the mgmt control role for eqo-vip-*.
  cat > "$ROSA_STATE/rosa-nlb-policy.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "FleetEndpointLifecycle",
      "Effect": "Allow",
      "Action": [
        "elasticloadbalancing:CreateLoadBalancer",
        "elasticloadbalancing:ModifyLoadBalancerAttributes",
        "elasticloadbalancing:DeleteLoadBalancer",
        "elasticloadbalancing:CreateListener",
        "elasticloadbalancing:ModifyListener",
        "elasticloadbalancing:DeleteListener",
        "elasticloadbalancing:CreateTargetGroup",
        "elasticloadbalancing:ModifyTargetGroup",
        "elasticloadbalancing:ModifyTargetGroupAttributes",
        "elasticloadbalancing:DeleteTargetGroup"
      ],
      "Resource": [
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:loadbalancer/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:listener/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/$FLEET-*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/*-tg/*"
      ]
    },
    {
      "Sid": "EndpointInspection",
      "Effect": "Allow",
      "Action": ["elasticloadbalancing:Describe*"],
      "Resource": "*"
    },
    {
      "Sid": "EndpointTags",
      "Effect": "Allow",
      "Action": ["elasticloadbalancing:AddTags", "elasticloadbalancing:RemoveTags"],
      "Resource": [
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:loadbalancer/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:listener/net/$ROSA_NLB_NAME-*/*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/$FLEET-*",
        "arn:aws:elasticloadbalancing:$AWS_REGION:$ACCOUNT_ID:targetgroup/*-tg/*"
      ]
    }
  ]
}
EOF
  python3 -m json.tool "$ROSA_STATE/rosa-nlb-policy.json" >/dev/null
  awsx iam put-role-policy --role-name "$ROSA_CONTROL_ROLE" \
    --policy-name rosa-nlb --policy-document "file://$ROSA_STATE/rosa-nlb-policy.json" >/dev/null
  log "$ROSA_CONTROL_ROLE: rosa-sts + rosa-nlb policies attached"

  # dp-admin trust: APPEND a statement for the PoC role; the existing mgmt
  # pin (sts.sh trust_pinned) is preserved verbatim.
  local doc
  doc="$(awsx iam get-role --role-name "$(dp_admin_name)" \
    --query 'Role.AssumeRolePolicyDocument' --output json)"
  if echo "$doc" | jq -e --arg arn "$(rosa_role_arn)" \
      '.Statement[] | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))' >/dev/null; then
    log "dp-admin trust already grants $ROSA_CONTROL_ROLE"
  else
    doc="$(echo "$doc" | jq --arg arn "$(rosa_role_arn)" \
      '.Statement += [{"Effect":"Allow","Principal":{"AWS":$arn},"Action":"sts:AssumeRole"}]')"
    echo "$doc" > "$ROSA_STATE/dp-admin-trust.json"
    python3 -m json.tool "$ROSA_STATE/dp-admin-trust.json" >/dev/null
    awsx iam update-assume-role-policy --role-name "$(dp_admin_name)" \
      --policy-document "file://$ROSA_STATE/dp-admin-trust.json" >/dev/null
    log "dp-admin trust now also grants $ROSA_CONTROL_ROLE"
  fi
}

# ---------------------------------------------------------------------------
control() {
  rosa_images
  local vpc subnets dir patch_args patch_wi

  # The control operator's flags: aws-nlb provider for its OWN NLB (never
  # the fleet's eqo-vip — two operators must not co-own one NLB), the
  # dp-admin assume for sts Dataplanes, and the VIP VPC placement.
  vpc="$(stack_output "$(vpc_stack vip)" VpcId)"
  subnets="$(stack_output "$(vpc_stack vip)" PrivateSubnetIds | tr '\t' ',')"
  [ -n "$vpc" ] && [ "$vpc" != None ] || fail "no VIP VPC — run network.sh create vip"
  patch_args="$ROSA_STATE/control-rosa-args.yaml"
  cat > "$patch_args" <<YAML
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-region=$AWS_REGION
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-sts-role-arn=$(iam_role_arn "$(dp_admin_name)")
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-name=$ROSA_NLB_NAME
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-vpc-id=$vpc
- op: add
  path: /spec/template/spec/containers/0/args/-
  value: --aws-nlb-subnets=$subnets
YAML

  # Web identity: the pod's projected service-account token + the role ARN
  # are all the AWS SDK default chain needs (IRSA's mechanism on OpenShift).
  patch_wi="$ROSA_STATE/control-rosa-webidentity.yaml"
  cat > "$patch_wi" <<YAML
- op: add
  path: /spec/template/spec/volumes/-
  value:
    name: aws-token
    projected:
      sources:
      - serviceAccountToken:
          path: aws-token
          audience: sts.amazonaws.com
          expirationSeconds: 3600
- op: add
  path: /spec/template/spec/containers/0/volumeMounts/-
  value:
    name: aws-token
    mountPath: /var/run/secrets/tokens
    readOnly: true
- op: add
  path: /spec/template/spec/containers/0/env
  value:
  - name: AWS_ROLE_ARN
    value: "$(rosa_role_arn)"
  - name: AWS_WEB_IDENTITY_TOKEN_FILE
    value: /var/run/secrets/tokens/aws-token
YAML

  ensure_ns etcd-multicluster-operator
  rc -n etcd-multicluster-operator create serviceaccount \
    etcd-multicluster-operator-controller-manager \
    --dry-run=client -o yaml | rc apply -f - >/dev/null
  link_pull_secret etcd-multicluster-operator
  dir="$(overlay_rosa control-operator-rosa control-operator "$ROSA_IMAGE_CONTROL_OPERATOR" \
          "$patch_args" "$patch_wi")"
  rc apply -k "$dir" >/dev/null
  rc -n etcd-multicluster-operator rollout status \
    deployment/etcd-multicluster-operator-controller-manager --timeout=300s >/dev/null
  log "control-operator ready on ROSA (web identity -> $(rosa_role_arn))"

  # Dataplanes dp1-4 on ROSA: the REAL sts profile, in the fleet's standing
  # shape — the gp3 volumeClaimTemplates the mgmt-side Dataplanes carry
  # (harness/aws/deploy.sh's dataplanes step), so members land on etcd-gp3
  # PVCs, not the hostPath default. The planes' access entries map the
  # assumed eqo-dp-admin role to the control group; the ROSA control
  # reaches the public endpoints through the ROSA bastion EIP (network
  # verb allowlisted it).
  local dp
  for dp in "${DATA_PLANES[@]}"; do
    cat <<EOF | rc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: Dataplane
metadata:
  name: $dp
  labels: {$POC_LABEL: "true"}
spec:
  sts:
    clusterName: $FLEET-$dp
    region: $AWS_REGION
  volumeClaimTemplates:
  - name: data
    spec:
      accessModes: [ReadWriteOnce]
      storageClassName: $MEMBER_STORAGE_CLASS
      resources:
        requests:
          storage: 8Gi
EOF
  done
  for dp in "${DATA_PLANES[@]}"; do
    wait_for "Dataplane $dp Ready on ROSA" 600 rosa_cond_true dataplane "$dp" Ready
  done
  log "Dataplanes ${DATA_PLANES[*]} Ready on ROSA (sts profile, web identity)"
}

# ---------------------------------------------------------------------------
vip_node() { rc -n etcd-multicluster get pod -l app=eqo-rosa-vip -o jsonpath='{.items[0].spec.nodeName}'; }
vip_ip()   { rc get node "$(vip_node)" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'; }

vip() {
  local cmd="$1"
  rosa_images
  local name=eqo-rosa-vip ns=etcd-multicluster cm=eqo-rosa-vip-cfg
  case "$cmd" in
    up)
      # hostNetwork on OpenShift needs an SCC grant for the namespace's
      # default SA (the VIP pod declares no ServiceAccount).
      rc adm policy add-scc-to-user hostnetwork-v2 -z default -n "$ns" >/dev/null 2>&1 \
        || rc adm policy add-scc-to-user hostnetwork -z default -n "$ns" >/dev/null
      link_pull_secret "$ns"
      # The ConfigMap must exist before the Deployment: the pod mounts it,
      # and the populated config only arrives with the first `vip sync`.
      # Seed it with the empty template (no sections yet).
      sed "s/__SECTIONS__//" "$ROOT/harness/vip/haproxy.cfg.tpl" > "$ROSA_STATE/haproxy.cfg"
      if ! rc -n "$ns" get configmap "$cm" >/dev/null 2>&1; then
        rc -n "$ns" create configmap "$cm" \
          --from-file=haproxy.cfg="$ROSA_STATE/haproxy.cfg" >/dev/null
      fi
      sed -e "s/__VIP_NAME__/$name/g" -e "s/__VIP_NAMESPACE__/$ns/g" \
          -e "s/__VIP_CONFIGMAP__/$cm/g" \
          -e "s|kind-registry:5000/etcd-quorum-vip:dev|$ROSA_IMAGE_VIP|" \
          -e '/nodeSelector:/,+1d' -e '/tolerations:/,+3d' \
          "$ROOT/harness/vip/deployment.yaml" > "$ROSA_STATE/vip-deployment.yaml"
      rc apply -f "$ROSA_STATE/vip-deployment.yaml" >/dev/null
      rc -n "$ns" rollout status "deployment/$name" --timeout=180s >/dev/null
      log "VIP up on ROSA node $(vip_node)"
      ;;
    down)
      rc -n "$ns" delete deployment "$name" configmap "$cm" --ignore-not-found >/dev/null
      log "VIP down"
      ;;
    sync)
      # Render one frontend/backend pair per live mgmt quorum that declares
      # an external endpoint, binding the port the operator published in
      # status.endpoint (#36; mirrors harness/vip/vip.sh for the ROSA side).
      local sections="" name_ port endpoints host sport
      while IFS=$'\t' read -r name_ port endpoints; do
        [ -n "$name_" ] || continue
        sections+="frontend $name_$port"$'\n'"  bind *:$port"$'\n'"  default_backend $name_$port"$'\n'
        sections+="backend $name_$port"$'\n'
        for host in $endpoints; do
          sections+="  server member-$(echo "${host#https://}" | tr '.:' '--') ${host#https://} check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions"$'\n'
        done
      done < <(kc mgmt get etcdclusters -A -o json 2>/dev/null | jq -r '
        .items[]
        | select((.metadata.deletionTimestamp // null) == null)
        | select((.spec.endpoint.host // "") != "")
        | select((.status.endpoint // "") != "")
        | select(((.status.endpoints // []) | length) > 0)
        | [ ((.metadata.namespace + "-" + .metadata.name) | gsub("[^A-Za-z0-9_-]"; "_")),
            (.status.endpoint | sub("^.*:"; "")),
            ((.status.endpoints // []) | join(" ")) ]
        | @tsv' || true)
      if [ -z "$sections" ]; then
        log "VIP sync: no quorum with endpoints yet — nothing to render"
        return 0
      fi
      # Render: the template's __SECTIONS__ placeholder line is REPLACED by
      # the rendered section pairs (a literal placeholder left in place
      # makes haproxy -c reject the whole config and the pod's watch loop
      # silently never reloads).
      sed '/__SECTIONS__/d' "$ROOT/harness/vip/haproxy.cfg.tpl" > "$ROSA_STATE/haproxy.cfg"
      printf '%s' "$sections" >> "$ROSA_STATE/haproxy.cfg"
      rc -n "$ns" create configmap "$cm" \
        --from-file=haproxy.cfg="$ROSA_STATE/haproxy.cfg" \
        --dry-run=client -o yaml | rc apply -f - >/dev/null
      log "VIP sync: config rendered"
      ;;
  esac
}

# ---------------------------------------------------------------------------
quorum_a() {
  rosa_images
  local vip_ip

  # The operand ladder (quay origin-etcd and its ECR mirror) is amd64-only,
  # and this ROSA HCP cluster is mixed-arch (r6g arm64 + m6a amd64 workers).
  # Keep member and VIP pods off arm64 workers for the PoC by cordoning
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
  vip up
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
  labels: {$POC_LABEL: "true"}
spec:
  members: 1
  image: $ROSA_IMAGE_OPERAND
  endpoint:
    provider: external
    host: $vip_ip
EOF
  log "EtcdCluster $QUORUM_A created on mgmt (1 member, placement control-selected: $ROSA_PLANE is the fleet's only plane)"
  quorum_wait mgmt "$QUORUM_A" QuorumHealthy 900
  vip sync
  quorum_wait mgmt "$QUORUM_A" EndpointReady 300
  log "part A green: quorum healthy, VIP answering"
}

# ---------------------------------------------------------------------------
quorum_b() {
  rosa_images
  source "$AWS_IMAGES_ENV"
  cat <<EOF | rc apply -f - >/dev/null
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $QUORUM_B
  namespace: $QUORUM_NAMESPACE
  labels: {$POC_LABEL: "true"}
spec:
  members: 3
  image: $ECR_ETCD_IMAGE_V3
  endpoint:
    provider: aws-nlb
EOF
  log "EtcdCluster $QUORUM_B created on ROSA (3 members, placement control-selected on dp1-3, provider aws-nlb)"
  # First aws-nlb quorum creates the NLB (~2-5 min) before targets register.
  quorum_wait rosa "$QUORUM_B" QuorumHealthy 1800
  quorum_wait rosa "$QUORUM_B" EndpointReady 900
  log "part B green: quorum healthy, NLB endpoint answering"
}

# ---------------------------------------------------------------------------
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
  v "Dataplane rosa Ready on mgmt" "mgmt_cond_true dataplane $ROSA_PLANE Ready"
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
  for dp in dp1 dp2 dp3; do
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
  v "PoC pool NLB $ROSA_NLB_NAME-0 exists (distinct from the fleet eqo-vip-*)" \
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
    echo "PASS: part B consumer: etcdctl healthy through the NLB (ROSA -> dp1-3)"; pass=$((pass+1))
  else
    echo "FAIL: part B consumer: etcdctl healthy through the NLB (ROSA -> dp1-3)"; failn=$((failn+1))
  fi

  echo "== summary: $pass passed, $failn failed =="
  [ "$failn" = 0 ]
}

# ---------------------------------------------------------------------------
teardown() {
  local dp
  log "teardown: quorums"
  # Uncordon any arm64 node the PoC cordoned (operand arch gap workaround).
  if [ -f "$ROSA_STATE/cordoned-nodes" ]; then
    while read -r n; do
      [ -n "$n" ] || continue
      rc adm uncordon "$n" >/dev/null 2>&1 || true
      log "uncordoned $n"
    done < "$ROSA_STATE/cordoned-nodes"
    rm -f "$ROSA_STATE/cordoned-nodes"
  fi
  rc -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_B" --ignore-not-found >/dev/null 2>&1 || true
  wait_for "rosa $QUORUM_B gone" 600 bash -c "! rc -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_B >/dev/null 2>&1"
  kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_A" --ignore-not-found >/dev/null 2>&1 || true
  wait_for "mgmt $QUORUM_A gone" 600 bash -c "! kc mgmt -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_A >/dev/null 2>&1"
  for dp in dp1 dp2 dp3; do
    wait_for "$dp: $QUORUM_B namespace gone" 600 \
      bash -c "! kc $dp get ns $QUORUM_B >/dev/null 2>&1"
  done
  rc delete namespace "$QUORUM_A" --ignore-not-found >/dev/null 2>&1 || true

  log "teardown: VIP"
  vip down || true

  log "teardown: Dataplanes"
  for dp in "${DATA_PLANES[@]}"; do rc delete dataplane "$dp" --ignore-not-found >/dev/null 2>&1 || true; done
  kc mgmt delete dataplane "$ROSA_PLANE" --ignore-not-found >/dev/null 2>&1 || true
  kc mgmt -n "$QUORUM_NAMESPACE" delete secret rosa-kubeconfig --ignore-not-found >/dev/null 2>&1 || true

  log "teardown: operators and cluster-scoped objects"
  rc delete namespace etcd-multicluster-operator etcd-multicluster-member-operator \
    etcd-multicluster "$POC_IMAGE_NS" --ignore-not-found --timeout=300s >/dev/null 2>&1 || true
  rc delete clusterrole quorum-control clusterrolebinding quorum-control --ignore-not-found >/dev/null 2>&1 || true
  rc delete crd etcdclusters.etcd-multicluster.managed.openshift.io \
    dataplanes.etcd-multicluster.managed.openshift.io \
    members.etcd-multicluster.managed.openshift.io --ignore-not-found >/dev/null 2>&1 || true

  log "teardown: network"
  for spec in "2379" "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
    awsx ec2 revoke-security-group-ingress --group-id "$ROSA_NODE_SG" \
      --protocol tcp --port "$spec" --cidr "$MGMT_CIDR" >/dev/null 2>&1 || true
  done
  for dp in "${DATA_PLANES[@]}"; do
    local cur
    cur="$(awsx eks describe-cluster --name "$FLEET-$dp" \
      --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
    if [[ ",$cur," == *",$ROSA_BASTION_EIP/32,"* ]]; then
      cur="${cur/,$ROSA_BASTION_EIP\/32/}"; cur="${cur/$ROSA_BASTION_EIP\/32,/}"
      awsx eks update-cluster-config --name "$FLEET-$dp" \
        --resources-vpc-config "publicAccessCidrs=[$cur]" >/dev/null
      log "$dp: removed $ROSA_BASTION_EIP/32 from publicAccessCidrs"
    fi
  done
  rc patch configs.imageregistry.operator.openshift.io cluster \
    --type merge -p '{"spec":{"defaultRoute":false}}' >/dev/null 2>&1 || true

  log "teardown: IAM"
  local doc
  doc="$(awsx iam get-role --role-name "$(dp_admin_name)" --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null || echo '{}')"
  if echo "$doc" | jq -e --arg arn "$(rosa_role_arn)" \
      '.Statement[]? | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))' >/dev/null 2>&1; then
    doc="$(echo "$doc" | jq --arg arn "$(rosa_role_arn)" \
      '[.Statement[] | select(((.Principal.AWS? // "") != $arn) and (((.Principal.AWS? // []) | index($arn)) == null))] | if length > 0 then {Version: "2012-10-17", Statement: .} else {Version: "2012-10-17", Statement: []} end')"
    echo "$doc" > "$ROSA_STATE/dp-admin-trust.json"
    python3 -m json.tool "$ROSA_STATE/dp-admin-trust.json" >/dev/null \
      && awsx iam update-assume-role-policy --role-name "$(dp_admin_name)" \
        --policy-document "file://$ROSA_STATE/dp-admin-trust.json" >/dev/null \
      && log "dp-admin trust: PoC statement removed"
  fi
  # Inline policies must be detached before the role can be deleted (a bare
  # delete-role on a role with policies fails, and the failure must not be
  # swallowed into "already gone").
  local pol
  for pol in $(awsx iam list-role-policies --role-name "$ROSA_CONTROL_ROLE" \
      --query PolicyNames --output text 2>/dev/null); do
    awsx iam delete-role-policy --role-name "$ROSA_CONTROL_ROLE" \
      --policy-name "$pol" >/dev/null 2>&1 || true
  done
  if awsx iam delete-role --role-name "$ROSA_CONTROL_ROLE" >/dev/null 2>&1; then
    log "IAM role $ROSA_CONTROL_ROLE deleted"
  elif ! awsx iam get-role --role-name "$ROSA_CONTROL_ROLE" >/dev/null 2>&1; then
    log "IAM role $ROSA_CONTROL_ROLE already gone"
  else
    log "WARN: IAM role $ROSA_CONTROL_ROLE could not be deleted — remove by hand"
  fi

  log "teardown done (residue check: rc get ns -l $POC_LABEL=true should be empty)"
}

# ---------------------------------------------------------------------------
case "$VERB" in
  preflight)   preflight ;;
  network)     network ;;
  images)      images ;;
  member)      member ;;
  iam-control) iam-control ;;
  control)     control ;;
  vip)         vip "$1" ;;
  quorum-a)    quorum_a ;;
  quorum-b)    quorum_b ;;
  verify)      verify ;;
  teardown)    teardown ;;
esac

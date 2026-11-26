---
name: mco-rosa-launch
description: "Launch the system on the ROSA cluster, both directions: part A — the member operator on ROSA, the control identity (dp-rbac + kubeconfig Secret) and the kubeconfigSecret-profile Dataplane rosa on the fleet mgmt (the recorded deviation: OpenShift has no EKS access entries); part B — the control operator on ROSA over real web identity with its own NLB pool, plus the sts-profile Dataplanes in the fleet's gp3 shape; and the HAProxy VIP (part A's external endpoint tier). CI equivalent: scripts/openshift/deploy.sh."
---

# OpenShift launch layer (operators, Dataplanes, VIP — parts A and B)

Deploys the system under test through the ROSA cluster in both
directions:

- **Part A (ROSA as a data plane):** the member operator runs on
  ROSA from the internal-registry copy; the fleet's EKS mgmt
  registers the cluster as `Dataplane/rosa` through the
  **kubeconfigSecret profile** — the one real deviation from the
  fleet's sts profile, because OpenShift has no EKS access entries
  (the kind profile's documented harness posture, ADR-0014; the
  product answer is #9 scope). Members land on `gp3-csi` PVCs
  (ROSA's default StorageClass).
- **Part B (control on ROSA):** the control operator runs on ROSA
  over real web identity (projected SA token → `$FLEET-rosa-control`
  → dp-admin → the planes' access entries), with its **own NLB
  pool** (`$FLEET-rosa-vip`, never the fleet's — two operators must
  not co-own one NLB), and registers the fleet's data planes as
  sts-profile Dataplanes in the fleet's standing
  `volumeClaimTemplates` shape so members land on `$MEMBER_STORAGE_CLASS`
  PVCs, not hostPath.
- **VIP:** the kind harness's HAProxy VIP rendered for ROSA —
  part A's external endpoint tier (the `aws-nlb` provider needs an
  LBC on the plane to reconcile TargetGroupBindings and none runs on
  ROSA — also #9 scope).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values it relies on: `DATA_PLANES`, `MEMBER_STORAGE_CLASS`,
  `VIP_VPC_NAME` (the control operator's NLB placement), the shared
  quorum namespace (`QUORUM_NAMESPACE` in `scripts/lib.sh`), and the
  OpenShift layer's names from `scripts/openshift/params.env`
  (plane `rosa`, `$FLEET-rosa-vip`, `$FLEET-rosa-control`).
- OpenShift site binding: `ROSA_CONTEXT`, `ROSA_API`.
- State: consumes `$AWS_STATE_DIR/rosa/images.env` and
  `$AWS_STATE_DIR/rosa/puller-token` (written by `mco-rosa-images`)
  and the VIP VPC stack's outputs (read-only query). Writes the
  rendered overlays and patches under `$AWS_STATE_DIR/rosa/`.

## Preconditions

`mco-rosa-images` and `mco-rosa-identity` have run (the internal
registry copies, the puller token, the control role), the fleet is
launched (`mco-launch-eks`: cert-manager on mgmt, both operators,
the fleet's Dataplanes), and `mco-rosa-network` has opened the
paths. Steps below re-read what they need; a failed precondition
stops the skill before the first apply.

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

### Step 1: part A — the member operator's namespace, SA and pull secret
Command:
    ns=etcd-multicluster-member-operator
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" create namespace "$ns" 2>/dev/null || true
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" label namespace "$ns" --overwrite eqo.io/openshift=dp0-rosa
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" create serviceaccount \
      etcd-multicluster-member-operator-controller-manager --dry-run=client -o yaml \
      | oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -f - >/dev/null
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    for sa in default etcd-multicluster-member-operator-controller-manager; do
      if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
        oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" patch serviceaccount "$sa" \
          -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
      fi
    done
    echo "$ns: namespace + SA + pull secret linked"
Expect: one `namespace + SA + pull secret linked` line
Success: the namespace exists labelled `eqo.io/openshift=dp0-rosa`, the operator's serviceaccount is PRE-CREATED, and both it and `default` carry `imagePullSecrets: rosa-registry-pull` — the secret must be on the SA BEFORE the first pod starts: kubelet injects imagePullSecrets at pod creation, so patching later does not help an already-stuck pod (recycle the pod, never re-patch — see the taxonomy)
On failure: stop — report the oc error; a missing `$AWS_STATE_DIR/rosa/puller-token` means `mco-rosa-images` Step 4 did not run
Idempotent: yes (create-then-link converges)
CI equivalent: `scripts/openshift/deploy.sh member` (its `ensure_ns` + `link_pull_secret`)

### Step 2: part A — deploy the member operator from the internal registry
Command:
    img="$(sed -n 's/^ROSA_IMAGE_MEMBER_OPERATOR=//p' "$AWS_STATE_DIR/rosa/images.env")"
    dir="$AWS_STATE_DIR/rosa/kustomize/member-operator-rosa"
    mkdir -p "$dir"
    cat > "$dir/kustomization.yaml" <<EOF
    resources:
      - $(realpath --relative-to="$dir" "$PWD/member-operator/config/default")
    images:
      - name: controller
        newName: ${img%:*}
        newTag: ${img##*:}
    EOF
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -k "$dir"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n etcd-multicluster-member-operator patch deploy \
      etcd-multicluster-member-operator-controller-manager --type=strategic \
      -p '{"spec":{"template":{"spec":{"containers":[{"name":"manager","resources":{"requests":{"cpu":"100m","memory":"256Mi"},"limits":{"cpu":null,"memory":null}}}]}}}}'
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n etcd-multicluster-member-operator \
      rollout status deployment/etcd-multicluster-member-operator-controller-manager --timeout=300s
Expect: kustomize's apply lines, `deployment.apps/... patched`, then `deployment ... successfully rolled out`
Success: the member operator's Deployment is available from the internal-registry image (a mutable `:main` tag, `imagePullPolicy` per the operator's own manifest) — this is the stock `member-operator/config/default` with ONLY the image swapped plus the resources patch, zero operator-code changes. The patch is load-bearing on a busy cluster: the product default 128Mi limit OOM-kills the operator where its cluster-wide Pod/PVC/Service/ConfigMap informers cache a real fleet (#9 live finding 2026-11-26, CrashLoopBackOff exit 137 on a 228-pod ROSA within 16 s; the empty EKS planes never notice). #36 precedent: requests-only, live reading taken
On failure: stop — an ImagePullBackOff means the pull secret link (Step 1) or the copy (`mco-rosa-images`) is wrong; a CrashLoopBackOff with `lastState OOMKilled` means the patch did not land (check `oc ... get deploy -o jsonpath='{.spec.template.spec.containers[0].resources}'`); report `oc ... -n etcd-multicluster-member-operator describe pod` events
Idempotent: yes (apply + rollout converge)
CI equivalent: `scripts/openshift/deploy.sh member` (its overlay + rollout)

### Step 3: part A — the control identity on ROSA (dp-rbac)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" create namespace "$qns" 2>/dev/null || true
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" label namespace "$qns" --overwrite eqo.io/openshift=dp0-rosa
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" apply -f kind/manifests/dp-rbac.yaml
    tok=""
    for i in $(seq 1 30); do
      tok="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get secret quorum-control-token \
        -o jsonpath='{.data.token}' 2>/dev/null || true)"
      [ -n "$tok" ] && break
      sleep 2
    done
    echo "quorum-control token: ${#tok} chars (base64)"
Expect: the dp-rbac apply lines (serviceaccount, clusterrole, clusterrolebinding, secret), then a non-zero token length (bounded: 30 tries x 2s)
Success: the kind profile's control identity stands on ROSA — the `quorum-control` serviceaccount, its ClusterRole/binding, and the long-lived token Secret the kubeconfig in Step 4 carries (the recorded deviation: harness scope, not a product answer — ADR-0014)
On failure: stop — report the apply error
Idempotent: yes (apply converges; the token Secret is the API server's own projection)
CI equivalent: `scripts/openshift/deploy.sh member` (its dp-rbac half)

### Step 4: part A — the kubeconfig Secret on mgmt
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    token="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get secret quorum-control-token -o jsonpath='{.data.token}' | base64 -d)"
    ca="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" config view --raw --minify --flatten \
      -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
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
    mkdir -p "$AWS_STATE_DIR/rosa"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" create secret generic rosa-kubeconfig \
      --from-file=kubeconfig="$kubeconfig" --dry-run=client -o yaml > "$AWS_STATE_DIR/rosa/rosa-kubeconfig.yaml"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" apply -f "$AWS_STATE_DIR/rosa/rosa-kubeconfig.yaml"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" label secret rosa-kubeconfig \
      --overwrite eqo.io/openshift=dp0-rosa
    rm -f "$kubeconfig"
    echo "rosa-kubeconfig secret on mgmt ($ROSA_API)"
Expect: the secret apply line and the final echo naming the ROSA public API
Success: the Secret `rosa-kubeconfig` exists in the quorum namespace on mgmt, labelled `eqo.io/openshift=dp0-rosa`, carrying a kubeconfig whose server is `$ROSA_API` (the PUBLIC API: mgmt's egress to it rides the fleet bastion, which is why the network layer allowlisted the ROSA VPC's paths) and whose only credential is the Step 3 token
On failure: stop — an empty `$ROSA_API` or CA means the binding or the oc session is broken; report which
Idempotent: yes (the dry-run render + apply converges; the token is re-read, not cached)
CI equivalent: `scripts/openshift/deploy.sh member` (its kubeconfig half)

### Step 5: part A — the Dataplane rosa on mgmt (kubeconfigSecret profile)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: Dataplane
    metadata:
      name: dp0-rosa
      labels: {"eqo.io/openshift": "dp0-rosa"}
    spec:
      kubeconfigSecret:
        name: rosa-kubeconfig
        namespace: $qns
      volumeClaimTemplates:
      - name: data
        spec:
          accessModes: [ReadWriteOnce]
          storageClassName: gp3-csi
          resources:
            requests:
              storage: 8Gi
    EOF
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" wait --for=condition=Ready \
      dataplane/dp0-rosa --timeout=300s
Expect: `dataplane.etcd-multicluster.managed.openshift.io/rosa created` (or `configured`), then `dataplane.etcd-multicluster.managed.openshift.io/rosa condition met`
Success: the Dataplane `rosa` is Ready on mgmt through the kubeconfigSecret profile — the recorded deviation (OpenShift has no EKS access entries, so the sts profile cannot apply), with `gp3-csi` volumeClaimTemplates so members land on ROSA's default StorageClass, never hostPath
On failure: stop — a Dataplane that never turns Ready is usually the kubeconfig Secret (Step 4) or the API path (network layer); read `kubectl ... describe dataplane dp0-rosa` and the mgmt control operator's logs before reporting
Idempotent: yes (apply converges; the wait re-reads the condition)
CI equivalent: `scripts/openshift/deploy.sh member` (its Dataplane apply + wait)

### Step 6: part B — render the control operator's arg and web-identity patches
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    vip_vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --stack-name "$FLEET-$VIP_VPC_NAME-vpc" \
      --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
    vip_subnets="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --stack-name "$FLEET-$VIP_VPC_NAME-vpc" \
      --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text | tr '\t' ',')"
    mkdir -p "$AWS_STATE_DIR/rosa"
    cat > "$AWS_STATE_DIR/rosa/control-rosa-args.yaml" <<EOF
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-region=$AWS_REGION
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-sts-role-arn=arn:aws:iam::$account:role/$DP_ADMIN_ROLE
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-nlb-name=$FLEET-rosa-vip
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-nlb-vpc-id=$vip_vpc
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-nlb-subnets=$vip_subnets
    EOF
    cat > "$AWS_STATE_DIR/rosa/control-rosa-webidentity.yaml" <<EOF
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
        value: "arn:aws:iam::$account:role/$FLEET-rosa-control"
      - name: AWS_WEB_IDENTITY_TOKEN_FILE
        value: /var/run/secrets/tokens/aws-token
    EOF
    echo "patches rendered (vip vpc $vip_vpc)"
Expect: one `patches rendered (vip vpc vpc-0xxxxxxxxx)` line
Success: both patch files exist under `$AWS_STATE_DIR/rosa/` — the args name the layer's OWN NLB pool (`$FLEET-rosa-vip`) in the VIP VPC, the dp-admin assume for sts Dataplanes, and the web-identity env/volume pair for `$FLEET-rosa-control`; the env patch uses `op: add` on the whole `/env` array path because the stock manifest ships NO env list — an `add` on a present key would fail (see the taxonomy)
On failure: stop — a `None`/empty VPC or subnet output means the fleet network layer is incomplete; report the stack name
Idempotent: yes (rewrites the same patches)
CI equivalent: `scripts/openshift/deploy.sh control` (its patch render)

### Step 7: part B — the control operator's namespace, SA and pull secret
Command:
    ns=etcd-multicluster-operator
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" create namespace "$ns" 2>/dev/null || true
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" label namespace "$ns" --overwrite eqo.io/openshift=dp0-rosa
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" create serviceaccount \
      etcd-multicluster-operator-controller-manager --dry-run=client -o yaml \
      | oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -f - >/dev/null
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    for sa in default etcd-multicluster-operator-controller-manager; do
      if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
        oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" patch serviceaccount "$sa" \
          -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
      fi
    done
    echo "$ns: namespace + SA + pull secret linked"
Expect: one `namespace + SA + pull secret linked` line
Success: same shape as Step 1, for the control operator — the SA is pre-created so the pull secret is in place before the first pod starts
On failure: stop — report the oc error
Idempotent: yes (create-then-link converges)
CI equivalent: `scripts/openshift/deploy.sh control` (its `ensure_ns` + `link_pull_secret`)

### Step 8: part B — deploy the control operator on ROSA
Command:
    img="$(sed -n 's/^ROSA_IMAGE_CONTROL_OPERATOR=//p' "$AWS_STATE_DIR/rosa/images.env")"
    dir="$AWS_STATE_DIR/rosa/kustomize/control-operator-rosa"
    mkdir -p "$dir"
    cp "$AWS_STATE_DIR/rosa/control-rosa-args.yaml" "$AWS_STATE_DIR/rosa/control-rosa-webidentity.yaml" "$dir/"
    cat > "$dir/kustomization.yaml" <<EOF
    resources:
      - $(realpath --relative-to="$dir" "$PWD/control-operator/config/default")
    images:
      - name: controller
        newName: ${img%:*}
        newTag: ${img##*:}
    patches:
      - path: control-rosa-args.yaml
        target:
          kind: Deployment
          name: controller-manager
      - path: control-rosa-webidentity.yaml
        target:
          kind: Deployment
          name: controller-manager
    EOF
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -k "$dir"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n etcd-multicluster-operator \
      rollout status deployment/etcd-multicluster-operator-controller-manager --timeout=300s
Expect: kustomize's apply lines, then `deployment ... successfully rolled out`
Success: the control operator runs from the internal-registry copy with the AWS flags, the projected token volume and the web-identity env — IRSA's mechanism on OpenShift, zero operator-code changes; the pod assumes `$FLEET-rosa-control` at first AWS call
On failure: stop — read `oc ... -n etcd-multicluster-operator logs deployment/etcd-multicluster-operator-controller-manager`: a web-identity failure names the role or provider (identity layer); an ImagePullBackOff is the pull secret (Step 7)
Idempotent: yes (apply + rollout converge)
CI equivalent: `scripts/openshift/deploy.sh control` (its overlay + rollout)

### Step 9: part B — the sts-profile Dataplanes on ROSA
Command:
    for dp in "${DATA_PLANES[@]}"; do
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: Dataplane
    metadata:
      name: $dp
      labels: {"eqo.io/openshift": "dp0-rosa"}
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
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" wait --for=condition=Ready \
        "dataplane/$dp" --timeout=600s && echo "$dp: Ready"
    done
Expect: one `dataplane ... created` (or `configured`) line per data plane, then one `<dp>: Ready` line each (the first can take minutes — the operator assumes dp-admin and talks to every plane's public endpoint through the ROSA bastion EIP the network layer allowlisted)
Success: every data plane's Dataplane is Ready on ROSA through the REAL sts profile, and each carries the fleet's standing shape — `sts` + `volumeClaimTemplates` on `$MEMBER_STORAGE_CLASS` — mirrored from the mgmt-side Dataplanes (`scripts/aws/deploy.sh`): a second control registering the EKS planes WITHOUT the volumeClaimTemplates would land members hostPath-backed (the PoC's hard-won rule; see the taxonomy)
On failure: stop — read `oc ... describe dataplane <dp>` and the control operator's logs; a 403 on an API endpoint is the access-entry/dp-admin chain (identity layer), a timeout is the publicAccessCidrs append (network layer)
Idempotent: yes (apply converges; the wait re-reads the condition)
CI equivalent: `scripts/openshift/deploy.sh control` (its Dataplane loop + waits)

### Step 10: VIP — the SCC grant and the pull secret in the shared namespace
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" adm policy add-scc-to-user hostnetwork-v2 -z default -n "$qns" >/dev/null 2>&1 \
      || oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" adm policy add-scc-to-user hostnetwork -z default -n "$qns" >/dev/null
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" patch serviceaccount default \
      -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    echo "$qns: hostnetwork SCC + pull secret"
Expect: one `... hostnetwork SCC + pull secret` line
Success: the namespace's default SA holds the `hostnetwork-v2` SCC (falling back to `hostnetwork` on older clusters) and the pull secret — the VIP pod declares no ServiceAccount and runs hostNetwork, so without the grant it can never be admitted on OpenShift
On failure: stop — report the oc adm error
Idempotent: yes (the grants converge)
CI equivalent: `scripts/openshift/deploy.sh vip up` (its SCC + link half)

### Step 11: VIP — seed the ConfigMap before the Deployment
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    cm="$FLEET-rosa-vip-cfg"
    mkdir -p "$AWS_STATE_DIR/rosa"
    sed "s/__SECTIONS__//" kind/vip/haproxy.cfg.tpl > "$AWS_STATE_DIR/rosa/haproxy.cfg"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get configmap "$cm" >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" create configmap "$cm" \
        --from-file=haproxy.cfg="$AWS_STATE_DIR/rosa/haproxy.cfg" >/dev/null
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get configmap "$cm" -o jsonpath='{.data.haproxy\.cfg}' | head -3
Expect: the seeded config's first lines (the `global` section header)
Success: the ConfigMap exists BEFORE the Deployment that mounts it rolls — the populated config only arrives with the pilot's `vip sync` (`mco-rosa-verify` Step 7), so the seed carries the empty template with the `__SECTIONS__` line removed (a literal placeholder left in place makes `haproxy -c` reject the whole config and the pod's watch loop silently never reloads)
On failure: stop — report the oc error
Idempotent: yes (an existing ConfigMap is kept)
CI equivalent: `scripts/openshift/deploy.sh vip up` (its ConfigMap seed)

### Step 12: VIP — render and apply the Deployment
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    name="$FLEET-rosa-vip"
    cm="$FLEET-rosa-vip-cfg"
    img="$(sed -n 's/^ROSA_IMAGE_VIP=//p' "$AWS_STATE_DIR/rosa/images.env")"
    sed -e "s/__VIP_NAME__/$name/g" -e "s/__VIP_NAMESPACE__/$qns/g" \
        -e "s/__VIP_CONFIGMAP__/$cm/g" \
        -e "s|kind-registry:5000/etcd-quorum-vip:dev|$img|" \
        -e '/nodeSelector:/,+1d' -e '/tolerations:/,+3d' \
        kind/vip/deployment.yaml > "$AWS_STATE_DIR/rosa/vip-deployment.yaml"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -f "$AWS_STATE_DIR/rosa/vip-deployment.yaml"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" rollout status "deployment/$name" --timeout=180s
Expect: `deployment/$FLEET-rosa-vip created` (or `configured`), then `deployment ... successfully rolled out`
Success: the VIP Deployment runs from the internal-registry image with the kind template's nodeSelector/tolerations dropped (they name kind's control-plane node) — the pod is `Recreate` (hostNetwork: two pods would fight over the ports) and its node's InternalIP becomes the external quorums' endpoint host (the verify pilot reads it)
On failure: stop — a pending pod is the SCC grant (Step 10); an ImagePullBackOff is the pull secret; report the pod's events
Idempotent: yes (apply + rollout converge)
CI equivalent: `scripts/openshift/deploy.sh vip up` (its render + rollout)

## Verification

The converged end state, re-queried after the last step:

- Steps 2, 8: both operators' Deployments available on ROSA
  (`rollout status` re-runs clean), from the internal-registry
  `:main` refs in `$AWS_STATE_DIR/rosa/images.env`.
- Step 5: `Dataplane/rosa` Ready on `$FLEET-mgmt` (kubeconfigSecret
  profile, `gp3-csi` volumeClaimTemplates).
- Step 9: every `DATA_PLANES` member's Dataplane Ready on ROSA (sts
  profile, `$MEMBER_STORAGE_CLASS` volumeClaimTemplates).
- Step 12: the VIP Deployment available in the shared quorum
  namespace, its ConfigMap seeded (Step 11).
- Every namespace this skill created (`etcd-multicluster-member-operator`,
  `etcd-multicluster-operator`, the shared quorum namespace) carries
  `eqo.io/openshift=dp0-rosa`; the rosa-kubeconfig Secret on mgmt carries
  it too.

`scripts/openshift/deploy.sh member` + `control` + `vip up` re-run
clean on the same bindings (the layer is converged).

## Failure taxonomy

- **product defect** — the operators misbehave on OpenShift at
  launch (a webhook that never admits, a Dataplane controller that
  cannot reconcile an OpenShift plane). Escalate with the operator
  logs; never work around in the fleet.
- **harness-shape defect** — this skill or `deploy.sh` disagrees
  with the fleet's shape: a rendered patch that fails to apply, a
  Dataplane missing the `volumeClaimTemplates` (members land
  hostPath-backed — the PoC's rule: the second control MUST mirror
  the standing Dataplane shape, `sts` + `volumeClaimTemplates`), or
  the JSON6902 env patch failing because the stock manifest now
  ships an `env` list (the patch's `op: add` on
  `/spec/template/spec/containers/0/env` CREATES the array and only
  works while the key is absent — a base-manifest change, stop and
  report the differing base). Stop; report the step and the diff.
- **flake** — a rollout or condition wait that times out on a slow
  first pull (the internal registry is fast, but the first image
  pull on a cold node is not). Retry the step once, then stop.
- **environment blip** — expired oc/AWS sessions; the ROSA bastion
  EIP off the planes' allowlists (Step 9's API timeouts — the
  network layer's Step 5); the VIP VPC stack outputs unreadable
  (Step 6 — the fleet network layer is down).

The imagePullSecrets rule, verbatim from the PoC: the secret is
injected at POD CREATION. A pod stuck in `ImagePullBackOff` after
the SA was patched is NOT fixed by re-patching — recycle the pod
(delete it; the Deployment replaces it — a teardown-mode verb for a
control run, so a build-mode run escalates with the pod name
instead) and the replacement pulls. The executor may fix nothing
outside this skill's labelled objects.

## Blast radius

- Creates: on ROSA — the member and control operator namespaces
  (with everything their kustomize bases own: Deployments, RBAC,
  CRDs, webhooks), the shared quorum namespace's dp-rbac objects,
  the VIP Deployment + ConfigMap, the SCC grant and pull secrets; on
  mgmt — the `rosa-kubeconfig` Secret and the `Dataplane/rosa`
  object; on ROSA — one `Dataplane` per `DATA_PLANES` member. All
  k8s objects carry `eqo.io/openshift=dp0-rosa`; rendered artifacts live
  under `$AWS_STATE_DIR/rosa/`.
- Never touches: the fleet's standing operators and Dataplanes on
  mgmt (the ROSA control operator's NLB pool is its OWN,
  `$FLEET-rosa-vip-*`, never the fleet's `$FLEET-vip`), the ROSA
  cluster's own namespaces and operators, any AWS object (the
  identity layer owns the role; the NLB is created at runtime by the
  operator under its scoped policy), and the submodules' rendered
  bases beyond the image swap and the two named patches.
- No delete verbs run in the build procedure — teardown
  (`mco-rosa-teardown`, teardown mode) reverses this layer
  label-scoped.

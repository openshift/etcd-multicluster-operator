---
name: mco-launch-eks
description: "Launch the system under test on the fleet: cert-manager on the control plane, the etcd-gp3 StorageClass and the member operator per data plane, the control operator on the control plane with its aws-nlb/sts/tuning patches (kustomize overlays over the ECR digest images), and the Dataplane objects flipped to STS auth with gp3 volume templates, every step with rollout and condition read-backs. The control plane is the fleet's EKS control member, or CONTROL_PLANE_CTX (an external control cluster's context — the mixed shape's ROSA control cluster; the EKS-native control steps then skip to that cluster's own layer). fleet-reset is the teardown procedure (#57 order), running against the control-plane target. CI equivalent: scripts/aws/deploy.sh."
---

# Launch the operators on the fleet (deploy)

Deploys the system under test onto the clusters built by
`mco-aws-eks-cluster`, in `deploy.sh`'s order: cert-manager on the
control plane (the validating webhooks need it), the `etcd-gp3`
StorageClass and the member operator on every data plane, the control
operator on the control plane (from ECR, with the aws-nlb
endpoint-tier flags, the STS assume-role flag and the
throughput/resource tuning patched onto its Deployment), and the
Dataplane objects — the shared registry shape, then the gp3
volume-template stamp and the atomic flip to STS auth, waited to
`Ready`. The identity chain (`mco-aws-identity`) is a precondition,
not a step here: its access entries, control RBAC and plane LBCs are
what the operators run on.

**Control-plane target (D2a, ADR-0047).** Every step that addresses
the control plane resolves it the same way: `$CONTROL_PLANE_CTX` (an
external control cluster's context in the caller's own kubeconfig —
the mixed shape passes the ROSA control cluster's; the binding may
carry it) wins; otherwise it is the fleet's own EKS control member
(`$FLEET-mgmt`); neither — a mgmt-less shape with no target — fails
closed. When the target is NOT the fleet's EKS control member, the
EKS-native control steps (4, 5, 7, 8 and Step 9's control rows) print
their skip line with a pointer to the external control plane's own
layer (`mco-rosa-launch`); the member-operator half is identical in
both shapes. The fleet-reset teardown steps run against the resolved
target, whatever it is.

Images come from `$AWS_STATE_DIR/images.env` (written by
`mco-aws-registry`) as digest references; the kustomize overlays that
swap them in are run state under `state/aws-deploy/`, never checked
in. `fleet-reset` — destroying the fleet's whole CRD surface in the
#57 order — is this skill's teardown procedure, behind its
plan-print-and-confirm gate.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- The OpenShift pull secret, a PRIVATE FILE (`OCP_PULL_SECRET_FILE`,
  carried by the gitignored site bindings; default
  `$HOME/.docker/openshift.json`). The operand this launch pins is the composed amd64+arm64 index
  in the fleet ECR; the secret is the host prerequisite for composing and
  publishing a missing or stale rung from the official payload components
  (`scripts/operand-pin.sh`, `mco-aws-registry`), so the launch stops
  before the first apply rather than on a rung that cannot be healed from
  this host. The clusters and ECR never see it. Get it at console.redhat.com →
  OpenShift → Downloads → Pull Secret, save it to that private path
  (mode 0600), never commit or copy it; personal quay push credentials
  stay in podman's `auth.json`, never in this file. Step 0 fails closed
  without it.
- The control-plane target: `CONTROL_PLANE_CTX` (optional; an external
  control cluster's context in the caller's own kubeconfig — the mixed
  shape's ROSA control cluster). Unset means the fleet's own EKS
  control member; a shape with none REQUIRES it (the steps fail closed).
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `DP_ADMIN_ROLE`, `VIP_VPC_NAME`.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts, from
  `mco-aws-eks-cluster`) and `$AWS_STATE_DIR/images.env` (digest
  references, from `mco-aws-registry` Step 12 — each step reads its
  image line with sed, never a tag). Writes the kustomize overlays
  and patches under `state/aws-deploy/`.
- Repository artifacts: `aws/manifests/storage-class.yaml`,
  `aws/manifests/dataplane-volume-templates.yaml`,
  `aws/manifests/dataplane-sts-<c>.yaml.tpl`,
  `kind/manifests/dataplanes.yaml`, and the submodules'
  `config/default` kustomize bases. `CERT_MANAGER_VERSION` and the
  quorum namespace are read from `scripts/lib.sh` where a step needs
  them.

## Preconditions

The cluster (`mco-aws-eks-cluster`), registry (`mco-aws-registry`) and
identity (`mco-aws-identity`) layers must be complete. Steps 1–3 are
those checks; a failed precondition stops the skill before the first
apply.

## Procedure

### Step 0: confirm the site binding is loaded and the pull secret is readable
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    secret="${OCP_PULL_SECRET_FILE:-$HOME/.docker/openshift.json}"
    if [ -r "$secret" ]; then echo "pull secret: readable at $secret"; else echo "PULL-SECRET-MISSING $secret"; exit 1; fi
Expect: one line: `<profile> <region> <fleet> <member-count>`, then `pull secret: readable at <path>` (the path is printed, the contents never are)
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and the pull secret is a readable private file
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step. `PULL-SECRET-MISSING <path>` means no readable pull secret: obtain it (Inputs — console.redhat.com → Pull Secret, saved to that private path, never committed) or point `OCP_PULL_SECRET_FILE` at it in the site binding, then re-run
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env; `scripts/lib.sh` `require_pull_secret` for the pull secret

### Step 1: prove the cluster layer answers
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      st="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.status' --output text 2>/dev/null || echo NONE)"
      echo "$c: $st"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodes --no-headers 2>&1 | head -2
    done
Expect: per member a status line (`ACTIVE`) and node lines or `No resources found`
Success: every member reads `ACTIVE` and every context answers
On failure: stop — run `mco-aws-eks-cluster` first; every context timing out at once is the endpoint allowlist, not the clusters
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/clusters.sh status`

### Step 2: prove the identity layer is in place
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$DP_ADMIN_ROLE"
    for c in "${DATA_PLANES[@]}"; do
      aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --query '[accessEntry.type,accessEntry.kubernetesGroups[0]]' --output text \
        --profile "$AWS_PROFILE" --region "$AWS_REGION"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n kube-system \
        get deployment aws-load-balancer-controller -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
    done
Expect: per data plane a `STANDARD  <control-group>` line and the LBC deployment's `ready/replicas`
Success: every plane's access entry exists and its LBC deployment is ready — the member operator's TargetGroupBindings reconcile through that LBC, and the control operator reaches the planes through those entries
On failure: stop — run `mco-aws-identity` first
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/sts.sh status` + `scripts/aws/lbc.sh status`

### Step 3: prove the image digests are recorded
Command:
    for v in IMAGE_CONTROL_OPERATOR IMAGE_MEMBER_OPERATOR; do
      val="$(sed -n "s/^$v=//p" "$AWS_STATE_DIR/images.env" 2>/dev/null || true)"
      case "$val" in
        *@sha256:*) echo "ok $v $val" ;;
        *) echo "MISSING $v (not a digest reference in \$AWS_STATE_DIR/images.env)" ;;
      esac
    done
Expect: two `ok IMAGE_<...>=<registry>/<repo>@sha256:<digest>` lines
Success: both operator image references are digest references — the overlays below compose from them; a tag reference or a missing file means `mco-aws-registry` did not finish
On failure: stop — run `mco-aws-registry` first
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/deploy.sh` `load_images`

### Step 4: install cert-manager on the control plane
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    if [ "$cp_eks" != 1 ]; then
      echo "control-plane target is not the fleet's EKS control member - cert-manager on the external control plane is its own layer's (mco-rosa-preflight checks it on ROSA); step skipped"
      exit 0
    fi
    ver="$(sed -n 's/^CERT_MANAGER_VERSION="\(.*\)"$/\1/p' scripts/lib.sh)"
    [ -n "$ver" ] || { echo "SHAPE-DEFECT: no CERT_MANAGER_VERSION in scripts/lib.sh"; exit 1; }
    if kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n cert-manager \
         get deployment cert-manager >/dev/null 2>&1; then
      echo "cert-manager already installed"
    else
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" apply -f \
        "https://github.com/cert-manager/cert-manager/releases/download/${ver}/cert-manager.yaml"
    fi
    for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n cert-manager \
        rollout status "deployment/$d" --timeout=300s
    done
    echo "cert-manager $ver ready on $cp_ctx"
Expect: either `cert-manager already installed` or the apply output, then three rollout lines, then the ready line — or, on an external control-plane target, the single skip line instead
Success: all three cert-manager Deployments report rollout complete — both operators' validating webhooks need cert-manager to inject their CAs, so nothing later converges without it
On failure: stop — report the failing deployment
Idempotent: yes (the apply is a no-op when present; the version is read from `scripts/lib.sh`, never restated)
CI equivalent: `scripts/aws/deploy.sh cert-manager`

### Step 5: create the quorum namespace on the control plane
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    if [ "$cp_eks" != 1 ]; then
      echo "control-plane target is not the fleet's EKS control member - the quorum namespace there is the external control plane's own layer's (mco-rosa-launch); step skipped"
      exit 0
    fi
    ns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    [ -n "$ns" ] || { echo "SHAPE-DEFECT: no QUORUM_NAMESPACE in scripts/lib.sh"; exit 1; }
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" create namespace "$ns" 2>/dev/null || true
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get namespace "$ns" -o name
Expect: one line: `namespace/<quorum-namespace>` — or, on an external control-plane target, the single skip line instead
Success: the namespace exists — the e2e suites' EtcdClusters live there; the per-quorum namespaces on the data planes are the operator's own (it creates one named after each EtcdCluster), so nothing is pre-created there
On failure: stop
Idempotent: yes (get-or-create)
CI equivalent: `scripts/aws/deploy.sh rbac` (its namespace line)

### Step 6: deploy the member operator per data plane
Command:
    img="$(sed -n 's/^IMAGE_MEMBER_OPERATOR=//p' "$AWS_STATE_DIR/images.env")"
    for c in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" \
        apply -f "$PWD/aws/manifests/storage-class.yaml"
      dir="$PWD/state/aws-deploy/kustomize/member-operator-$c"
      mkdir -p "$dir"
      cat > "$dir/kustomization.yaml" <<EOF
    resources:
      - $(realpath --relative-to="$dir" "$PWD/member-operator/config/default")
    images:
      - name: controller
        newName: ${img%@*}
        digest: ${img#*@}
    EOF
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" apply -k "$dir"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" \
        -n etcd-multicluster-member-operator \
        rollout status deployment/etcd-multicluster-member-operator-controller-manager --timeout=300s
      found="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get deployments -A --no-headers \
        -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null \
        | awk -v n=etcd-multicluster-member-operator '$2 ~ (n "-controller-manager$") || $2 ~ /^quorum-(control|member)-operator-controller-manager$/' || true)"
      echo "$c: member-operator deployments: $(printf '%s' "$found" | grep -c . || true)"
      cab=""
      for i in $(seq 1 90); do
        cab="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get validatingwebhookconfiguration \
          etcd-multicluster-member-operator-validating-webhook-configuration \
          -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null || true)"
        [ -n "$cab" ] && break
        sleep 2
      done
      echo "$c: member webhook CA bundle ${#cab} chars"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" \
        -n etcd-multicluster-member-operator \
        logs deployment/etcd-multicluster-member-operator-controller-manager -c manager --tail=-1 2>/dev/null \
        | grep -m1 'FIPS 140-3 mode' || echo "FIPS-LINE-MISSING on $c"
    done
Expect: per data plane, the StorageClass apply, the kustomize apply, a rollout line, a deployment count of `1`, a CA-bundle length line (non-zero), and the FIPS startup line (or `FIPS-LINE-MISSING on <c>` when the pod's log has rotated past startup)
Success: every plane has the `etcd-gp3` StorageClass (EKS Auto Mode ships none; a member placed later claims gp3), exactly one member-operator Deployment rolled out, the member webhook's CA bundle injected (the webhook fails closed until the freshly rolled operator patches it — every Member write would be rejected), and the manager's own startup log reporting `FIPS 140-3 mode`. A `FIPS-LINE-MISSING` line means the log rotated, not that FIPS is off: `rollout restart` the Deployment and re-run the step (the CI verb restarts exactly so) — never accept the line as success. On a plane deployed before the namespace rename, the CI verb additionally prunes pre-rename operator objects — a no-op on this fleet, and its delete verbs stay in the CI verb
On failure: stop — report the plane and the failing row
Idempotent: yes (kubectl apply + rollout converge; the CA wait is bounded at 180s)
CI equivalent: `scripts/aws/deploy.sh operators` (its per-plane member loop)

### Step 7: deploy the control operator on the control plane
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    if [ "$cp_eks" != 1 ]; then
      echo "control-plane target is not the fleet's EKS control member - the control operator there is the external control plane's own layer's (mco-rosa-launch part B: internal-registry image, web identity, its own NLB pool); step skipped"
      exit 0
    fi
    img="$(sed -n 's/^IMAGE_CONTROL_OPERATOR=//p' "$AWS_STATE_DIR/images.env")"
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    vip_vpc="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --stack-name "$FLEET-$VIP_VPC_NAME-vpc" \
      --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
    vip_subnets="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --stack-name "$FLEET-$VIP_VPC_NAME-vpc" \
      --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text)"
    [ -n "$vip_vpc" ] && [ "$vip_vpc" != None ] || { echo "SHAPE-DEFECT: no VpcId from the $VIP_VPC_NAME stack"; exit 1; }
    mkdir -p "$PWD/state/aws-deploy/kustomize/control-operator"
    dir="$PWD/state/aws-deploy/kustomize/control-operator"
    cat > "$dir/control-operator-aws-nlb-args.yaml" <<EOF
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-region=$AWS_REGION
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-nlb-name=$FLEET-vip
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-nlb-vpc-id=$vip_vpc
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-nlb-subnets=$vip_subnets
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --endpoint-port-range=${ENDPOINT_PORT_RANGE:-2379-2428}
    EOF
    cat > "$dir/control-operator-aws-sts-args.yaml" <<EOF
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --aws-sts-role-arn=arn:aws:iam::$account:role/$DP_ADMIN_ROLE
    EOF
    cat > "$dir/control-operator-tuning.yaml" <<EOF
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --max-concurrent-reconciles=${MAX_CONCURRENT_RECONCILES:-8}
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --dataplane-qps=50
    - op: add
      path: /spec/template/spec/containers/0/args/-
      value: --dataplane-burst=100
    - op: replace
      path: /spec/template/spec/containers/0/resources/requests
      value:
        cpu: 250m
        memory: 256Mi
    - op: remove
      path: /spec/template/spec/containers/0/resources/limits
    EOF
    cat > "$dir/kustomization.yaml" <<EOF
    resources:
      - $(realpath --relative-to="$dir" "$PWD/control-operator/config/default")
    images:
      - name: controller
        newName: ${img%@*}
        digest: ${img#*@}
    patches:
      - path: control-operator-aws-nlb-args.yaml
        target:
          kind: Deployment
          name: controller-manager
      - path: control-operator-aws-sts-args.yaml
        target:
          kind: Deployment
          name: controller-manager
      - path: control-operator-tuning.yaml
        target:
          kind: Deployment
          name: controller-manager
    EOF
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" apply -k "$dir"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" \
      -n etcd-multicluster-operator \
      rollout status deployment/etcd-multicluster-operator-controller-manager --timeout=300s
    cab=""
    for i in $(seq 1 90); do
      cab="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get validatingwebhookconfiguration \
        etcd-multicluster-operator-validating-webhook-configuration \
        -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null || true)"
      [ -n "$cab" ] && break
      sleep 2
    done
    echo "control webhook CA bundle ${#cab} chars"
    found="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get deployments -A --no-headers \
      -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name 2>/dev/null \
      | awk -v n=etcd-multicluster-operator '$2 ~ (n "-controller-manager$") || $2 ~ /^quorum-(control|member)-operator-controller-manager$/' || true)"
    echo "control-operator deployments: $(printf '%s' "$found" | grep -c . || true)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" \
      -n etcd-multicluster-operator \
      logs deployment/etcd-multicluster-operator-controller-manager -c manager --tail=-1 2>/dev/null \
      | grep -m1 'FIPS 140-3 mode' || echo "FIPS-LINE-MISSING on mgmt"
Expect: the kustomize apply, a rollout line, a non-zero CA-bundle length, a deployment count of `1`, and the FIPS startup line (or `FIPS-LINE-MISSING on mgmt` when the pod's log has rotated past startup) — or, on an external control-plane target, the single skip line instead (that cluster's control operator is its own layer's)
Success: the control operator runs from the ECR digest with the endpoint-tier flags (`--aws-region`, `--aws-nlb-name=$FLEET-vip`, the VIP VPC and its private subnets — the NLB pool's placement, `--endpoint-port-range` defaulting to 2379-2428), the STS flag naming `$DP_ADMIN_ROLE` (the operator fails fast at startup when an STS Dataplane has no resolvable role), the throughput flags and the 250m/256Mi-requests-no-limits posture; its webhook's CA is injected and exactly one control operator Deployment runs. A `FIPS-LINE-MISSING` line means the log rotated, not that FIPS is off: `rollout restart` the Deployment and re-run the step (the CI verb restarts exactly so) — never accept the line as success. The retired `--max-members-per-node` flag is dropped by the CI verb on fleets predating its retirement — a re-apply of this overlay cannot remove an out-of-band patch, so it stays in the CI verb
On failure: stop — report the failing row and the operator's logs
Idempotent: yes (apply + rollout converge; the CA wait is bounded at 180s)
CI equivalent: `scripts/aws/deploy.sh operators` (its control-operator half)

### Step 8: register the Dataplane objects and wait for Ready
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    if [ "$cp_eks" != 1 ]; then
      echo "control-plane target is not the fleet's EKS control member - the Dataplane objects there are the external control plane's own layer's (mco-rosa-launch part B); step skipped"
      exit 0
    fi
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" wait --for=condition=Established \
      crd/dataplanes.etcd-multicluster.managed.openshift.io --timeout=60s
    for c in "${DATA_PLANES[@]}"; do
      if ! kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" >/dev/null 2>&1; then
        kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" apply -f \
          "$PWD/kind/manifests/dataplanes.yaml" -l "harness-dataplane=$c"
      fi
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" patch dataplane "$c" --type=merge \
        --patch-file "$PWD/aws/manifests/dataplane-volume-templates.yaml"
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" patch dataplane "$c" --type=merge \
        -p "$(sed "s/__FLEET__/$FLEET/g" "$PWD/aws/manifests/dataplane-sts-$c.yaml.tpl")"
      ok=""
      for i in $(seq 1 90); do
        ok="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" \
          -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
        [ "$ok" = True ] && break
        sleep 2
      done
      echo "$c: Dataplane Ready=$ok"
    done
Expect: the CRD-established line, then per data plane the patch outputs and a `Dataplane Ready=True` line (the control operator assumes the dp-admin role and connects through the STS client; the wait is bounded at 180s) — or, on an external control-plane target, the single skip line instead
Success: every `Dataplane <c>` reports `Ready=True` with the gp3 `data` claim template stamped and `spec.sts.clusterName` `$FLEET-<c>` carrying no `kubeconfigSecret` — the sts patch is a JSON merge patch whose explicit `null` removes the shared registry's kubeconfigSecret and installs `sts` in ONE atomic update, so the exactly-one-of webhook always sees one profile; the registry manifest is applied only to CREATE a missing plane (re-applying it on an sts-flipped plane would re-add `kubeconfigSecret` next to `sts` and be rejected)
On failure: stop — report the plane; a Dataplane that never reaches Ready means the control operator cannot reach it (check its logs for the assume-role error)
Idempotent: yes (patches are no-ops once converged)
CI equivalent: `scripts/aws/deploy.sh dataplanes`

### Step 9: read back the launched layer
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    for c in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" \
        -n etcd-multicluster-member-operator \
        get deployment etcd-multicluster-member-operator-controller-manager \
        -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
    done
    if [ "$cp_eks" = 1 ]; then
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" \
        -n etcd-multicluster-operator \
        get deployment etcd-multicluster-operator-controller-manager \
        -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplanes \
        -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{" "}{end}{"\n"}'
    else
      echo "control-plane target is not the fleet's EKS control member - the control-operator and Dataplane rows are the external control plane's own layer's (mco-rosa-verify); skipped"
    fi
Expect: one `1/1` line per data plane's member operator, one `1/1` line for the control operator, and one line listing `<dp>=True` per data plane — or, on an external control-plane target, the member `1/1` lines plus the control-rows skip note instead of the control operator and Dataplane lines
Success: every operator Deployment reports ready replicas equal to replicas, and every Dataplane reports `Ready=True`
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` (its operator rows)

### Teardown (run ONLY with --mode teardown): fleet-reset

Destroys the fleet's whole CRD surface in the #57 order. The order is
the point: the quorum CRs are deleted while the CURRENT operators
still run (their finalizers are the cleanup engine — the operator-owned
NLB listeners/target groups, the per-quorum namespaces, the member
PVCs); then both operators scale to 0 (a live reconciler would re-add
what is stripped); then the Fail-policy validating webhooks go (with
no endpoints they reject every finalizer strip and CRD delete); then
the trivially-complete Dataplane finalizers are stripped — a plane
that still hosts Members or member pods is a non-trivial evacuation
and FAILS by name; then the CRDs go, waited with a bounded timeout.
The residue sweep at the end is a no-op when the order held. Nothing
is migrated, converted or patched: `mco-launch-eks` reinstalls the API
surface from this branch.

### Step 10: print the reset plan (read-only)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    echo "PLAN — the following will be deleted:"
    echo "  EtcdClusters (mgmt, every namespace — their finalizers retire the"
    echo "  NLB listeners/target groups, the per-quorum namespaces and the member PVCs):"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A --no-headers 2>/dev/null | sed 's/^/    /' || echo "    (none)"
    for c in "${DATA_PLANES[@]}"; do
      echo "  Members on $c:"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get members -A --no-headers 2>/dev/null | sed 's/^/    /' || echo "    (none)"
    done
    echo "  Operators: both Deployments scaled to 0 (mgmt control, every plane"
    echo "  member), AFTER the quorum deletion, BEFORE anything below"
    echo "  Validating webhook configurations: both operators' (Fail-policy)"
    echo "  Dataplane finalizers: stripped on every plane that hosts no Member"
    echo "  and no member pod; a plane that still does FAILS the reset by name"
    echo "  CRDs: etcdclusters, members, dataplanes (waited, bounded 600s each)"
    echo "  Residue: quorum namespaces, member PVCs/PVs, available EBS volumes"
    echo "  tagged kubernetes.io/created-for/pvc/name, the pool NLBs ($FLEET-vip-*)"
Expect: the plan text with the live object tables inline
Success: the plan names every object that will go — this is the reset's confirm gate: the operator reads this output before Step 11 runs (the CI verb gates the same print behind `--confirm-fleet-reset`)
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/deploy.sh fleet-reset` (its plan print; the flag is the scripted form of this gate)

### Step 11: delete every EtcdCluster with the operators live, and wait
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    while IFS=$'\t' read -r ns quorum; do
      [ -n "$quorum" ] || continue
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" \
        delete etcdcluster "$quorum" --wait=false 2>/dev/null || true
    done < <(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json 2>/dev/null \
      | jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv')
    left=""
    for i in $(seq 1 450); do
      left="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o name 2>/dev/null || true)"
      [ -z "$left" ] && break
      sleep 2
    done
    echo "EtcdClusters left: $(printf '%s' "$left" | grep -c . || true)"
Expect: the per-quorum delete lines (or none), then `EtcdClusters left: 0` (bounded: 450 tries x 2s; the finalizers' cleanup can take minutes)
Success: zero EtcdClusters remain — the operators' finalizers retired the NLB listeners/target groups, the per-quorum namespaces and the member PVCs while they still ran
On failure: stop — a quorum that never disappears has a stuck finalizer; report it, never strip it yourself
Idempotent: yes (an empty list deletes nothing)
CI equivalent: `scripts/aws/deploy.sh fleet-reset` phase 1

### Step 12: sweep any Member the quorum finalizers left behind
Command:
    for c in "${DATA_PLANES[@]}"; do
      if [ -n "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get members -A --no-headers 2>/dev/null || true)" ]; then
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" delete members -A --all --ignore-not-found 2>/dev/null || true
        left=""
        for i in $(seq 1 300); do
          left="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get members -A -o name 2>/dev/null || true)"
          [ -z "$left" ] && break
          sleep 2
        done
        echo "$c: Members left: $(printf '%s' "$left" | grep -c . || true)"
      else
        echo "$c: no leftover Members"
      fi
    done
Expect: per data plane, either `no leftover Members` or the sweep and a `Members left: 0` line (bounded: 300 tries x 2s — the member operator's finalizer deletes its claims)
Success: no Member object remains on any plane
On failure: stop
Idempotent: yes
CI equivalent: `scripts/aws/deploy.sh fleet-reset` phase 1 (its belt-and-braces sweep)

### Step 13: scale both operators to 0 and wait for the pods to leave
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n etcd-multicluster-operator \
      scale deployment etcd-multicluster-operator-controller-manager --replicas=0
    for c in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-member-operator \
        scale deployment etcd-multicluster-member-operator-controller-manager --replicas=0
    done
    for i in $(seq 1 750); do
      n="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n etcd-multicluster-operator \
        get pods -l control-plane=controller-manager -o name 2>/dev/null || true | grep -c . || true)"
      for c in "${DATA_PLANES[@]}"; do
        n="$n$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-member-operator \
          get pods -l control-plane=controller-manager -o name 2>/dev/null || true | grep -c . || true)"
      done
      [ "$n" = 0 ] && break
      sleep 2
    done
    echo "operator pods left: $n"
Expect: the scale lines, then `operator pods left: 0` (bounded: 750 tries x 2s — the CI verb budgets 300 s per operator, and this loop covers all five)
Success: no operator pod runs anywhere — the finalizers already did their cleanup, and a live reconciler would re-add what the next steps strip
On failure: stop
Idempotent: yes
CI equivalent: `scripts/aws/deploy.sh fleet-reset` `scale_operators_zero`

### Step 14: delete the validating webhook configurations
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" \
      delete validatingwebhookconfiguration \
      etcd-multicluster-operator-validating-webhook-configuration --ignore-not-found
    for c in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" \
        delete validatingwebhookconfiguration \
        etcd-multicluster-member-operator-validating-webhook-configuration --ignore-not-found
    done
    echo "validating webhook configurations deleted (operators at 0)"
Expect: the delete lines (or silence when absent), then the summary line
Success: both webhook configurations are gone — they fail closed, so with their endpoints gone (Step 13) every finalizer strip and CRD delete below would be rejected
On failure: stop
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/aws/deploy.sh fleet-reset` `delete_webhook_configurations`

### Step 15: strip the trivially-complete Dataplane finalizers
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    for c in "${DATA_PLANES[@]}"; do
      members="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get members -A --no-headers 2>/dev/null | grep -c . || true)"
      pods="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get pods -A -l app.kubernetes.io/name=etcd-member --no-headers 2>/dev/null | grep -c . || true)"
      if [ "${members:-0}" -gt 0 ] || [ "${pods:-0}" -gt 0 ]; then
        echo "NON-TRIVIAL $c: still hosts ${members} Member(s) and ${pods} member pod(s) — its Dataplane finalizers are never stripped"
        continue
      fi
      if kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" >/dev/null 2>&1; then
        kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" patch dataplane "$c" --type=merge \
          -p '{"metadata":{"finalizers":[]}}'
        echo "$c: plane empty — Dataplane finalizers stripped"
      else
        echo "$c: no Dataplane object"
      fi
    done
Expect: per data plane, either a finalizers-stripped line or a NON-TRIVIAL line naming the counts
Success: every plane that hosts nothing is stripped; a NON-TRIVIAL line is a hard stop for the reset — never strip a plane that still drains (let the quorum deletion finish or investigate, then re-run)
On failure: stop on any NON-TRIVIAL line before running Step 16 on that plane
Idempotent: yes
CI equivalent: `scripts/aws/deploy.sh fleet-reset` `strip_dataplane_finalizers` (it FAILS the reset by name; this skill stops instead — same effect, the reset cannot proceed)

### Step 16: delete the CRDs, waited
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cp_ctx="$FLEET-$c"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    for crd in etcdclusters members dataplanes; do
      if kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" \
           delete crd "${crd}.etcd-multicluster.managed.openshift.io" --ignore-not-found --wait=true --timeout=600s; then
        echo "$cp_ctx: CRD $crd deleted"
      else
        echo "CRD-STUCK $cp_ctx $crd (a finalizer holds it)"
      fi
      for group in "${DATA_PLANES[@]}"; do
        if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$group" \
             delete crd "${crd}.etcd-multicluster.managed.openshift.io" --ignore-not-found --wait=true --timeout=600s; then
          echo "$group: CRD $crd deleted"
        else
          echo "CRD-STUCK $group $crd (a finalizer holds it)"
        fi
      done
    done
Expect: per CRD per cluster, a deleted line (or silence when absent)
Success: no `CRD-STUCK` line — with the webhooks gone and the trivial finalizers stripped this converges; a hang must stop the reset instead of looking done
On failure: stop on any CRD-STUCK line — investigate the holding finalizer before re-running
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/aws/deploy.sh fleet-reset` `delete_crds`

### Step 17: sweep the residue (a no-op when the order held)
Command:
    platform_ns='^(default|kube-system|kube-public|kube-node-lease|etcd-multicluster|etcd-multicluster-member-operator|etcd-multicluster-operator|cert-manager|eqo-e2e-client|eqo-multi-client|eqo-verify)$'
    found=0
    for c in "${DATA_PLANES[@]}"; do
      while read -r ns; do
        [ -n "$ns" ] || continue
        printf '%s' "$ns" | grep -Eq "$platform_ns" && continue
        found=1
        echo "RESIDUE: quorum namespace $ns on $c"
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" delete namespace "$ns" --ignore-not-found --wait=false 2>/dev/null || true
      done < <(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get namespaces --no-headers \
                 -o custom-columns=NAME:.metadata.name 2>/dev/null || true)
      while read -r pvc; do
        [ -n "$pvc" ] || continue
        found=1
        echo "RESIDUE: PVC $pvc on $c"
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" delete "$pvc" --ignore-not-found 2>/dev/null || true
      done < <(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get pvc -A -o name 2>/dev/null \
                 | grep -E '/[A-Za-z0-9-]+-[A-Za-z0-9-]+-[ab]-data$' || true)
      while read -r pv phase; do
        [ -n "$pv" ] || continue
        case "$phase" in
          Available|Released|Failed)
            found=1
            echo "RESIDUE: $phase PV $pv on $c"
            kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" delete "$pv" --ignore-not-found 2>/dev/null || true ;;
          *) echo "REPORT: PV $pv on $c is $phase (a live claim holds it) — left in place" ;;
        esac
      done < <(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get pv \
                 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase --no-headers 2>/dev/null | grep . || true)
    done
    while read -r vol; do
      [ -n "$vol" ] && [ "$vol" != None ] || continue
      found=1
      echo "RESIDUE: available EBS volume $vol (tagged kubernetes.io/created-for/pvc/name)"
      aws ec2 delete-volume --volume-id "$vol" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1 || true
    done < <(aws ec2 describe-volumes --profile "$AWS_PROFILE" --region "$AWS_REGION" \
               --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
               --query 'Volumes[?State==`available`].VolumeId' --output text 2>/dev/null | tr ' \t' '\n\n' | grep . || true)
    while read -r lb; do
      [ -n "$lb" ] && [ "$lb" != None ] || continue
      tgs="$(aws elbv2 describe-target-groups --load-balancer-arn "$lb" \
        --query 'TargetGroups[].TargetGroupArn' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null \
        | tr ' \t' '\n\n' | grep . || true)"
      while read -r listener; do
        [ -n "$listener" ] && [ "$listener" != None ] || continue
        found=1
        aws elbv2 delete-listener --listener-arn "$listener" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1 || true
      done < <(aws elbv2 describe-listeners --load-balancer-arn "$lb" \
        --query 'Listeners[].ListenerArn' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null | tr ' \t' '\n\n' | grep . || true)
      while read -r tg; do
        [ -n "$tg" ] && [ "$tg" != None ] || continue
        found=1
        aws elbv2 delete-target-group --target-group-arn "$tg" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1 || true
      done < <(printf '%s\n' "$tgs")
      found=1
      aws elbv2 delete-load-balancer --load-balancer-arn "$lb" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1 || true
    done < <(aws elbv2 describe-load-balancers --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].LoadBalancerArn" \
               --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null | tr ' \t' '\n\n' | grep . || true)
    if [ "$found" = 0 ]; then
      echo "no residue: the finalizers cleaned everything (the CRDs went last)"
    else
      echo "residue swept — everything named above is gone"
    fi
Expect: either the single `no residue` line, or RESIDUE/REPORT lines followed by `residue swept`
Success: the sweep deleted what CRD deletion (which skips finalizers) leaves behind: quorum namespaces on the planes (recovered from the residue itself, platform namespaces never touched), member claims following the `<member>-data` shape, unattached PVs, `available` EBS volumes tagged by the CSI driver, and every pool NLB `$FLEET-vip-*` with its listeners and target groups — target groups are enumerated BEFORE the listeners go, because `describe-target-groups --load-balancer-arn` only returns groups a live listener still references. The deletions are fire-and-forget: namespaces, PVs and EBS volumes drain asynchronously for minutes AFTER this line (the CI verb waits each drain out) — `residue swept` means every delete was issued and accepted, and Step 15's waits are where the drains are confirmed
On failure: stop — report what could not be deleted
Idempotent: yes (absent objects produce no lines)
CI equivalent: `scripts/aws/deploy.sh fleet-reset` `sweep_residue`

## Verification

The converged end state, re-queried after the last step (build mode):

- Step 9: every data plane's member operator and mgmt's control
  operator report `ready == replicas`, and every Dataplane reports
  `Ready=True` on `spec.sts` with the gp3 claim template.
- Step 6 + Step 7: both validating webhooks carry an injected CA
  bundle, exactly one operator Deployment runs per cluster, and every
  manager's startup log reports `FIPS 140-3 mode`.
- Step 6: every data plane holds the `etcd-gp3` StorageClass.

In teardown mode, Step 16's CRD deletions and Step 17's `no residue`
line are the verification.

`scripts/aws/verify.sh` must agree with every row above (its operator,
webhook and Dataplane rows).

## Failure taxonomy

- **product defect** — the system under test misbehaved at launch
  (an operator crash-loops, a webhook never gets its CA, a Dataplane
  never reaches Ready with the operator logging assume-role
  failures). Escalate with the operator's logs; never work around it
  in the fleet.
- **harness-shape defect** — an images.env line that is not a digest
  reference (Step 3), a missing manifest or kustomize base, an
  overlay the apply rejects. Stop; report the step and the artifact.
- **flake** — rollout waits that lag, a node launch inside a Dataplane
  wait. Retry the step once, then stop.
- **environment blip** — credentials, every context timing out at
  once (endpoint allowlist; see `mco-aws-eks-cluster`).

## Blast radius

- Creates (build mode): cert-manager on mgmt, the `etcd-gp3`
  StorageClass per data plane, the member operator (from its
  submodule's `config/default` + the ECR digest) per data plane, the
  control operator on mgmt with the aws-nlb/sts/tuning patches, the
  quorum namespace on mgmt, and the Dataplane objects — plus the
  kustomize overlays and patches under `state/aws-deploy/` (run
  state).
- Teardown (fleet-reset, Steps 10–17) destroys the fleet's whole CRD
  surface — every EtcdCluster, Member and Dataplane, the three CRDs,
  both operators (scaled to 0), both webhook configurations, and the
  residue named in Step 17 — and NOTHING else: platform namespaces
  are enumerated and excluded, the EBS sweep touches only
  `available` volumes tagged `kubernetes.io/created-for/pvc/name`, and
  the NLB sweep only `$FLEET-vip-*`. It runs only in teardown mode.
- Never touches: the clusters, VPCs, TGW, IAM or ECR (other layers'
  scope), and any object outside the fleet's namespaces and CRDs.

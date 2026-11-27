---
name: mco-rosa-launch
description: "Launch the system on the ROSA cluster(s), both directions: part A — the member operator on the member-side ROSA cluster (the standing binding's, or the dp record's in the mixed fleet), the control identity (dp-rbac + kubeconfig Secret) and the kubeconfigSecret-profile Dataplane on the control-plane target (the fleet's EKS control member, CONTROL_PLANE_CTX, or the control record — the recorded deviation: OpenShift has no EKS access entries); part B — the control operator on the control-side ROSA cluster over real web identity with its own NLB pool, plus the sts-profile Dataplanes in the fleet's gp3 shape; and the HAProxy VIP (part A's external endpoint tier). CI equivalent: scripts/openshift/deploy.sh."
---

# OpenShift launch layer (operators, Dataplanes, VIP — parts A and B)

Deploys the system under test through the ROSA cluster(s) in both
directions:

- **Part A (ROSA as a data plane):** the member operator runs on the
  MEMBER-side ROSA cluster — the standing binding's (phase 1) or the
  dp record's (the mixed fleet) — from the internal-registry copy; the
  fleet's control plane registers the cluster as `Dataplane/<plane>`
  through the **kubeconfigSecret profile** — the one real deviation
  from the fleet's sts profile, because OpenShift has no EKS access
  entries (the kind profile's documented harness posture, ADR-0014;
  D4, ADR-0047; the product answer is #9 scope). Members land on
  `gp3-csi` PVCs (ROSA's default StorageClass).
- **Part B (control on ROSA):** the control operator runs on the
  CONTROL-side ROSA cluster — the standing binding's (phase 1, both
  roles in one cluster) or the control record's (`cluster-mgmt.env`,
  the mixed fleet) — over real web identity (projected SA token →
  `$FLEET-rosa-control` → dp-admin → the planes' access entries), with
  its **own NLB pool** (`$FLEET-rosa-vip`, never the fleet's — two
  operators must not co-own one NLB), and registers the fleet's data
  planes as sts-profile Dataplanes in the fleet's standing
  `volumeClaimTemplates` shape so members land on
  `$MEMBER_STORAGE_CLASS` PVCs, not hostPath.
- **VIP:** the kind harness's HAProxy VIP rendered on the member-side
  cluster — part A's external endpoint tier (the `aws-nlb` provider
  needs an LBC on the plane to reconcile TargetGroupBindings and none
  runs on ROSA — also #9 scope).

**The control-plane target (C3c, ADR-0047 D2a mirrored).** Part A's
kubeconfig Secret and Dataplane CR land on the fleet's CONTROL PLANE,
resolved exactly the way `mco-launch-eks` resolves it: the shape's EKS
control member when it has one (phase 1 — the steps below then issue
the same kubectl invocations against `$FLEET-mgmt`'s context in the
fleet kubeconfig), or an external control cluster — `CONTROL_PLANE_CTX`
(an explicit context in the caller's own kubeconfig) or, in the mixed
fleet, the CONTROL RECORD (`$AWS_STATE_DIR/rosa/cluster-mgmt.env`, the
record `mco-rosa-create ROLE=mgmt` wrote; its context resolves in the
caller's own kubeconfig, the same file `oc login` wrote). No control
member at all — part A skips with its skip line. The member side is
the ACTIVE record (`cluster.env`, re-pointed by Step 1 at the dp
record when one stands); a control plane never registers under itself,
so a lone mgmt record with no other control member skips part A the
same way. Part B runs on the control-side ROSA cluster — the standing
binding's or the control record's — with the seam pointer re-pointed
at it (Step 9) so the CI verb and the raw steps agree.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- The control-plane target: `CONTROL_PLANE_CTX` (optional; an external
  control cluster's context in the caller's own kubeconfig). Unset
  means the shape's EKS control member, or the control record in
  hydrate mode.
- Shape values it relies on: `DATA_PLANES`, `MEMBER_STORAGE_CLASS`,
  `VIP_VPC_NAME` (the control operator's NLB placement), the shared
  quorum namespace (`QUORUM_NAMESPACE` in `scripts/lib.sh`), and the
  OpenShift layer's names from `scripts/openshift/params.env`
  (the plane — `$ROSA_PLANE` standing, `$ROSA_DP_PLANE` created —
  `$FLEET-rosa-vip`, `$FLEET-rosa-control`).
- OpenShift site binding (standing shape): `ROSA_CONTEXT`, `ROSA_API`.
  Mixed shape: the two records under `$AWS_STATE_DIR/rosa/`
  (`cluster-mgmt.env`, `cluster-dp.env` — Step 0 proves both answer).
- State: consumes `$AWS_STATE_DIR/rosa/images.env` and
  `$AWS_STATE_DIR/rosa/puller-token` (written by `mco-rosa-images`,
  one run per cluster in the mixed fleet — the token steps
  verify-and-mint per cluster, see Step 2) and the VIP VPC stack's
  outputs (read-only query). Writes the rendered overlays and patches
  under `$AWS_STATE_DIR/rosa/`.

## Preconditions

`mco-rosa-images` and `mco-rosa-identity` have run — in the mixed
fleet, per cluster: the internal-registry copies and the puller
identity on BOTH clusters, the control role on the control record's
OIDC issuer. The fleet is launched (`mco-launch-eks`: the member
operators and Dataplanes on the EKS planes — its EKS-native
control-plane steps skip on the mixed shape, pointing here), and
`mco-rosa-network` has opened the paths (per cluster, re-pointed).
Steps below re-read what they need; a failed precondition stops the
skill before the first apply.

## Procedure

Every step re-derives the member-side context (`mctx`), the
control-plane target (`cctx`/`ckcfg`) and the plane (`plane`) by
read-only query — the same self-contained rule the Phase 1 steps
follow for the binding's fields. In the standing shape the derivations
collapse to the binding's values (`$ROSA_CONTEXT`, `$FLEET-mgmt`, the
fleet kubeconfig) and every command is the phase-1 one unchanged.

### Step 0: confirm BOTH bindings (AWS fleet + the OpenShift side — standing, or both records)
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami
    else
      for r in cluster-mgmt cluster-dp; do
        rec="$AWS_STATE_DIR/rosa/$r.env"
        if [ -f "$rec" ]; then
          printf '%s: ' "$r"
          oc --kubeconfig "$HOME/.kube/config" --context "$(sed -n 's/^ROSA_CONTEXT=//p' "$rec")" whoami
        fi
      done
      [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
        || { echo "SHAPE-DEFECT: no hydration pointer at $AWS_STATE_DIR/rosa/cluster.env - run mco-rosa-create first"; exit 1; }
    fi
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the logged-in OpenShift user (standing shape) or one `<role>: <user>` line per created record (mixed shape)
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and every oc line prints a user name — the standing shape's context IS the binding, the mixed shape's TWO records each answer with their recorded context (the control record `cluster-mgmt.env` and the member record `cluster-dp.env`; a record that does not answer means its cluster-admin session expired — re-login per `mco-rosa-create`'s On-failure, then re-run this step)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root; the standing shape also sources `scripts/openshift/site.env`)
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh` failing closed on the seven `ROSA_*` site-binding fields (their record-derived form)

### Step 1: part A — the gate, and the member record wins the seam pointer
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    ctl="none"
    if [ -n "${CONTROL_PLANE_CTX:-}" ] || [ -n "$c" ]; then
      ctl="resolved"      # an EKS control member or an explicit target
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      ctl="record"        # the control record (the mixed fleet)
    fi
    if [ "$ctl" = none ]; then
      echo "part A skipped: no control member in this shape (no EKS control member, no CONTROL_PLANE_CTX, no control record)"
      exit 0
    fi
    if [ -z "${ROSA_CLUSTER_ID:-}" ]; then
      if [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
        cp "$AWS_STATE_DIR/rosa/cluster-dp.env" "$AWS_STATE_DIR/rosa/cluster.env"
        echo "seam pointer: role dp (part A's member side)"
      elif [ "$ctl" = record ] \
           && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        echo "part A skipped: the active record is the control record and no other control member stands - the control cluster registers as no member plane"
        exit 0
      else
        echo "seam pointer: role $(sed -n 's/^ROSA_ROLE=//p' "$AWS_STATE_DIR/rosa/cluster.env") (the single created cluster is the member side)"
      fi
    else
      echo "seam pointer: the standing binding (both roles in one cluster)"
    fi
Expect: one pointer line, or one of the two skip lines
Success: a control member stands (`CONTROL_PLANE_CTX`, the EKS control member, or the control record) and the ACTIVE record names the MEMBER side — the dp record when one stands (the copy is the established re-point primitive, `lib.sh`'s seam reads the pointer), the created single cluster otherwise, the standing binding in phase 1. The two skip lines are the designed shapes, not failures: no control member at all, or a lone control record with nothing else to register under
On failure: stop — report which branch tripped; a missing `cluster.env` with records present means `mco-rosa-create` did not finish
Idempotent: yes (the copy converges)
CI equivalent: `scripts/openshift/deploy.sh member` (its control-target fail-closed and `control_is_active` gate)

### Step 2: part A — the member operator's namespace, SA and pull secret
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    [ -n "$mctx" ] || { echo "SHAPE-DEFECT: no member-side context"; exit 1; }
    ns=etcd-multicluster-member-operator
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" create namespace "$ns" 2>/dev/null || true
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" label namespace "$ns" --overwrite eqo.io/openshift="$plane"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$ns" create serviceaccount \
      etcd-multicluster-member-operator-controller-manager --dry-run=client -o yaml \
      | oc --kubeconfig "$HOME/.kube/config" --context "$mctx" apply -f - >/dev/null
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$mctx" whoami --token="$token" >/dev/null 2>&1; then
      token="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n eqo-openshift create token eqo-puller --duration=2160h)"
    fi
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$ns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    for sa in default etcd-multicluster-member-operator-controller-manager; do
      if oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
        oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$ns" patch serviceaccount "$sa" \
          -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
      fi
    done
    echo "$ns: namespace + SA + pull secret linked"
Expect: one `namespace + SA + pull secret linked` line
Success: the namespace exists labelled `eqo.io/openshift=<plane>` on the MEMBER-side cluster, the operator's serviceaccount is PRE-CREATED, and both it and `default` carry `imagePullSecrets: rosa-registry-pull` — the secret must be on the SA BEFORE the first pod starts: kubelet injects imagePullSecrets at pod creation, so patching later does not help an already-stuck pod (recycle the pod, never re-patch — see the taxonomy). The token verify-and-mint is the mixed fleet's rule: ONE token file per binding, TWO clusters — the cached token is checked against THIS cluster (`oc whoami --token`) and re-minted from the puller SA `mco-rosa-images` created there when it does not authenticate
On failure: stop — report the oc error; a missing `$AWS_STATE_DIR/rosa/puller-token` means `mco-rosa-images` did not run for this cluster; a failed mint means the `eqo-puller` SA is absent there (run `mco-rosa-images` for THIS cluster, re-pointed)
Idempotent: yes (create-then-link converges)
CI equivalent: `scripts/openshift/deploy.sh member` (its `ensure_ns` + `puller_token`/`link_pull_secret`)

### Step 3: part A — deploy the member operator from the internal registry
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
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
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" apply -k "$dir"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n etcd-multicluster-member-operator patch deploy \
      etcd-multicluster-member-operator-controller-manager --type=strategic \
      -p '{"spec":{"template":{"spec":{"containers":[{"name":"manager","resources":{"requests":{"cpu":"100m","memory":"256Mi"},"limits":{"cpu":null,"memory":null}}}]}}}}'
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n etcd-multicluster-member-operator \
      rollout status deployment/etcd-multicluster-member-operator-controller-manager --timeout=300s
Expect: kustomize's apply lines, `deployment.apps/... patched`, then `deployment ... successfully rolled out`
Success: the member operator's Deployment is available on the member-side cluster from the internal-registry image (a mutable `:main` tag — the registry's service DNS resolves on EVERY hydrated cluster, so the one images.env serves both records) — this is the stock `member-operator/config/default` with ONLY the image swapped plus the resources patch, zero operator-code changes. The patch is load-bearing on a busy cluster: the product default 128Mi limit OOM-kills the operator where its cluster-wide Pod/PVC/Service/ConfigMap informers cache a real fleet (#9 live finding 2026-11-26, CrashLoopBackOff exit 137 on a 228-pod ROSA within 16 s; the empty EKS planes never notice). #36 precedent: requests-only, live reading taken
On failure: stop — an ImagePullBackOff means the pull secret link (Step 2) or the copy (`mco-rosa-images` for THIS cluster) is wrong; a CrashLoopBackOff with `lastState OOMKilled` means the patch did not land (check `oc ... get deploy -o jsonpath='{.spec.template.spec.containers[0].resources}'`); report `oc ... -n etcd-multicluster-member-operator describe pod` events
Idempotent: yes (apply + rollout converge)
CI equivalent: `scripts/openshift/deploy.sh member` (its overlay + rollout)

### Step 4: part A — the control identity on the member cluster (dp-rbac)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" create namespace "$qns" 2>/dev/null || true
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" label namespace "$qns" --overwrite eqo.io/openshift="$plane"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" apply -f kind/manifests/dp-rbac.yaml
    tok=""
    for i in $(seq 1 30); do
      tok="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get secret quorum-control-token \
        -o jsonpath='{.data.token}' 2>/dev/null || true)"
      [ -n "$tok" ] && break
      sleep 2
    done
    echo "quorum-control token: ${#tok} chars (base64)"
Expect: the dp-rbac apply lines (serviceaccount, clusterrole, clusterrolebinding, secret), then a non-zero token length (bounded: 30 tries x 2s)
Success: the kind profile's control identity stands on the MEMBER-side cluster — the `quorum-control` serviceaccount, its ClusterRole/binding, and the long-lived token Secret the kubeconfig in Step 5 carries (the recorded deviation: harness scope, not a product answer — ADR-0014; D4 keeps it for ROSA→ROSA too)
On failure: stop — report the apply error
Idempotent: yes (apply converges; the token Secret is the API server's own projection)
CI equivalent: `scripts/openshift/deploy.sh member` (its dp-rbac half)

### Step 5: part A — the kubeconfig Secret on the control-plane target
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then api="$ROSA_API"; else api="$(sed -n 's/^ROSA_API=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    [ -n "$cctx" ] || { echo "SHAPE-DEFECT: no control-plane target"; exit 1; }
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    # an EXTERNAL control target (user kubeconfig) carries this layer's own
    # quorum namespace - no fleet launch ran there; the EKS control member's
    # is mco-launch-eks's, never labelled here
    if [ "$ckcfg" != "$AWS_STATE_DIR/kubeconfig" ]; then
      kubectl --kubeconfig "$ckcfg" --context "$cctx" create namespace "$qns" 2>/dev/null || true
      kubectl --kubeconfig "$ckcfg" --context "$cctx" label namespace "$qns" --overwrite eqo.io/openshift="$plane"
    fi
    token="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get secret quorum-control-token -o jsonpath='{.data.token}' | base64 -d)"
    ca="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" config view --raw --minify --flatten \
      -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
    kubeconfig="$(mktemp)"
    cat > "$kubeconfig" <<EOF
    apiVersion: v1
    kind: Config
    clusters:
    - name: rosa
      cluster:
        server: $api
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
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" create secret generic rosa-kubeconfig \
      --from-file=kubeconfig="$kubeconfig" --dry-run=client -o yaml > "$AWS_STATE_DIR/rosa/rosa-kubeconfig.yaml"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" apply -f "$AWS_STATE_DIR/rosa/rosa-kubeconfig.yaml"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" label secret rosa-kubeconfig \
      --overwrite eqo.io/openshift="$plane"
    rm -f "$kubeconfig"
    echo "rosa-kubeconfig secret on the control plane $cctx ($api)"
Expect: the secret apply line and the final echo naming the control-plane context and the MEMBER cluster's public API
Success: the Secret `rosa-kubeconfig` exists in the quorum namespace on the CONTROL-PLANE TARGET — the fleet's EKS control member (phase 1, the fleet kubeconfig) or the external control cluster (`CONTROL_PLANE_CTX` / the control record, the caller's kubeconfig) — labelled `eqo.io/openshift=<plane>`, carrying a kubeconfig whose server is the MEMBER cluster's public API (an EKS control's egress to it rides the fleet bastion, which is why the network layer allowlisted the member VPC's paths) and whose only credential is the Step 4 token
On failure: stop — an empty API or CA means the record or the oc session is broken; report which
Idempotent: yes (the dry-run render + apply converges; the token is re-read, not cached)
CI equivalent: `scripts/openshift/deploy.sh member` (its kubeconfig half, through `kcc`)

### Step 6: VIP — the SCC grant and the pull secret in the shared namespace
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" adm policy add-scc-to-user hostnetwork-v2 -z default -n "$qns" >/dev/null 2>&1 \
      || oc --kubeconfig "$HOME/.kube/config" --context "$mctx" adm policy add-scc-to-user hostnetwork -z default -n "$qns" >/dev/null
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$mctx" whoami --token="$token" >/dev/null 2>&1; then
      token="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n eqo-openshift create token eqo-puller --duration=2160h)"
    fi
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" patch serviceaccount default \
      -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    echo "$qns: hostnetwork SCC + pull secret"
Expect: one `... hostnetwork SCC + pull secret` line
Success: the MEMBER-side cluster's shared namespace: its default SA holds the `hostnetwork-v2` SCC (falling back to `hostnetwork` on older clusters) and the pull secret — the VIP pod declares no ServiceAccount and runs hostNetwork, so without the grant it can never be admitted on OpenShift; the token verify-and-mint is Step 2's rule (one token file, two clusters)
On failure: stop — report the oc adm error
Idempotent: yes (the grants converge)
CI equivalent: `scripts/openshift/deploy.sh vip up` (its SCC + link half)

### Step 7: VIP — seed the ConfigMap before the Deployment
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    cm="$FLEET-rosa-vip-cfg"
    mkdir -p "$AWS_STATE_DIR/rosa"
    sed "s/__SECTIONS__//" kind/vip/haproxy.cfg.tpl > "$AWS_STATE_DIR/rosa/haproxy.cfg"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get configmap "$cm" >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" create configmap "$cm" \
        --from-file=haproxy.cfg="$AWS_STATE_DIR/rosa/haproxy.cfg" >/dev/null
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get configmap "$cm" -o jsonpath='{.data.haproxy\.cfg}' | head -3
Expect: the seeded config's first lines (the `global` section header)
Success: the ConfigMap exists BEFORE the Deployment that mounts it rolls — the populated config only arrives with the pilot's `vip sync` (`mco-rosa-verify` Step 7), so the seed carries the empty template with the `__SECTIONS__` line removed (a literal placeholder left in place makes `haproxy -c` reject the whole config and the pod's watch loop silently never reloads)
On failure: stop — report the oc error
Idempotent: yes (an existing ConfigMap is kept)
CI equivalent: `scripts/openshift/deploy.sh vip up` (its ConfigMap seed)

### Step 8: VIP — render and apply the Deployment
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    name="$FLEET-rosa-vip"
    cm="$FLEET-rosa-vip-cfg"
    img="$(sed -n 's/^ROSA_IMAGE_VIP=//p' "$AWS_STATE_DIR/rosa/images.env")"
    sed -e "s/__VIP_NAME__/$name/g" -e "s/__VIP_NAMESPACE__/$qns/g" \
        -e "s/__VIP_CONFIGMAP__/$cm/g" \
        -e "s|kind-registry:5000/etcd-quorum-vip:dev|$img|" \
        -e '/nodeSelector:/,+1d' -e '/tolerations:/,+3d' \
        kind/vip/deployment.yaml > "$AWS_STATE_DIR/rosa/vip-deployment.yaml"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" apply -f "$AWS_STATE_DIR/rosa/vip-deployment.yaml"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" rollout status "deployment/$name" --timeout=180s
Expect: `deployment/$FLEET-rosa-vip created` (or `configured`), then `deployment ... successfully rolled out`
Success: the VIP Deployment runs on the MEMBER-side cluster from the internal-registry image with the kind template's nodeSelector/tolerations dropped (they name kind's control-plane node) — the pod is `Recreate` (hostNetwork: two pods would fight over the ports) and its node's InternalIP becomes the external quorums' endpoint host (the verify pilot reads it)
On failure: stop — a pending pod is the SCC grant (Step 6); an ImagePullBackOff is the pull secret; report the pod's events
Idempotent: yes (apply + rollout converge)
CI equivalent: `scripts/openshift/deploy.sh vip up` (its render + rollout)

### Step 9: part B — point the seam at the control record
Command:
    if [ -z "${ROSA_CLUSTER_ID:-}" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] \
        || { echo "SHAPE-DEFECT: no control record at $AWS_STATE_DIR/rosa/cluster-mgmt.env - part B needs the control side (mco-rosa-create ROLE=mgmt)"; exit 1; }
      cp "$AWS_STATE_DIR/rosa/cluster-mgmt.env" "$AWS_STATE_DIR/rosa/cluster.env"
      echo "seam pointer: role $(sed -n 's/^ROSA_ROLE=//p' "$AWS_STATE_DIR/rosa/cluster.env") (the control side)"
    else
      echo "seam pointer: the standing binding (both roles in one cluster)"
    fi
Expect: one pointer line
Success: the ACTIVE record names the CONTROL cluster — the CI verb below (`deploy.sh control`) reads the active record, so the pointer must agree; the raw steps derive the control cluster's context from `cluster-mgmt.env` directly and hold whichever pointer stood. The standing shape prints its line and changes nothing (the binding is both roles in one)
On failure: stop — no control record means the control side was never created (the mixed fleet needs `mco-rosa-create ROLE=mgmt` and its hydration first)
Idempotent: yes (a copy)
CI equivalent: the re-point `deploy.sh control` reads (`cp $AWS_STATE_DIR/rosa/cluster-mgmt.env $AWS_STATE_DIR/rosa/cluster.env`)

### Step 10: part B — render the control operator's arg and web-identity patches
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

### Step 11: part B — the control operator's namespace, SA and pull secret
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
    [ -n "$crosa" ] || { echo "SHAPE-DEFECT: no control-side context"; exit 1; }
    ns=etcd-multicluster-operator
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" create namespace "$ns" 2>/dev/null || true
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" label namespace "$ns" --overwrite eqo.io/openshift="$plane"
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$ns" create serviceaccount \
      etcd-multicluster-operator-controller-manager --dry-run=client -o yaml \
      | oc --kubeconfig "$HOME/.kube/config" --context "$crosa" apply -f - >/dev/null
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$crosa" whoami --token="$token" >/dev/null 2>&1; then
      token="$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n eqo-openshift create token eqo-puller --duration=2160h)"
    fi
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$ns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    for sa in default etcd-multicluster-operator-controller-manager; do
      if oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$ns" get serviceaccount "$sa" >/dev/null 2>&1; then
        oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$ns" patch serviceaccount "$sa" \
          -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
      fi
    done
    echo "$ns: namespace + SA + pull secret linked"
Expect: one `namespace + SA + pull secret linked` line
Success: same shape as Step 2, for the control operator on the CONTROL-side cluster (the standing binding's, or the control record's) — the SA is pre-created so the pull secret is in place before the first pod starts, and the token verify-and-mint is Step 2's rule: with both clusters hydrated the cached token can name the MEMBER record's cluster, so it is checked against THIS cluster and re-minted from the puller SA `mco-rosa-images` created there
On failure: stop — report the oc error; a failed mint means `mco-rosa-images` did not run for the CONTROL cluster
Idempotent: yes (create-then-link converges)
CI equivalent: `scripts/openshift/deploy.sh control` (its `ensure_ns` + `puller_token`/`link_pull_secret`)

### Step 12: part B — deploy the control operator on the control-side cluster
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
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
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" apply -k "$dir"
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n etcd-multicluster-operator \
      rollout status deployment/etcd-multicluster-operator-controller-manager --timeout=300s
Expect: kustomize's apply lines, then `deployment ... successfully rolled out`
Success: the control operator runs on the CONTROL-side cluster from the internal-registry copy with the AWS flags, the projected token volume and the web-identity env — IRSA's mechanism on OpenShift, zero operator-code changes; the pod assumes `$FLEET-rosa-control` at first AWS call (the role's trust pins the CONTROL cluster's OIDC issuer — `mco-rosa-identity` scoped it there)
On failure: stop — read `oc ... -n etcd-multicluster-operator logs deployment/etcd-multicluster-operator-controller-manager`: a web-identity failure names the role or provider (identity layer); an ImagePullBackOff is the pull secret (Step 11)
Idempotent: yes (apply + rollout converge)
CI equivalent: `scripts/openshift/deploy.sh control` (its overlay + rollout)

### Step 13: part B — the sts-profile Dataplanes on the control-side cluster
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    for dp in "${DATA_PLANES[@]}"; do
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: Dataplane
    metadata:
      name: $dp
      labels: {"eqo.io/openshift": "$plane"}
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
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" wait --for=condition=Ready \
        "dataplane/$dp" --timeout=600s && echo "$dp: Ready"
    done
Expect: one `dataplane ... created` (or `configured`) line per data plane, then one `<dp>: Ready` line each (the first can take minutes — the operator assumes dp-admin and talks to every plane's public endpoint through the control cluster's bastion EIP the network layer allowlisted)
Success: every data plane's Dataplane is Ready on the CONTROL-side cluster through the REAL sts profile, and each carries the fleet's standing shape — `sts` + `volumeClaimTemplates` on `$MEMBER_STORAGE_CLASS` — mirrored from the mgmt-side Dataplanes (`scripts/aws/deploy.sh`): a second control registering the EKS planes WITHOUT the volumeClaimTemplates would land members hostPath-backed (the PoC's hard-won rule; see the taxonomy)
On failure: stop — read `oc ... describe dataplane <dp>` and the control operator's logs; a 403 on an API endpoint is the access-entry/dp-admin chain (identity layer), a timeout is the publicAccessCidrs append (network layer, run for the CONTROL record)
Idempotent: yes (apply converges; the wait re-reads the condition)
CI equivalent: `scripts/openshift/deploy.sh control` (its Dataplane loop + waits)

### Step 14: part A — the member plane's Dataplane on the control-plane target (kubeconfigSecret profile)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    kubectl --kubeconfig "$ckcfg" --context "$cctx" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: Dataplane
    metadata:
      name: $plane
      labels: {"eqo.io/openshift": "$plane"}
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
    kubectl --kubeconfig "$ckcfg" --context "$cctx" wait --for=condition=Ready \
      "dataplane/$plane" --timeout=300s
Expect: `dataplane.etcd-multicluster.managed.openshift.io/<plane> created` (or `configured`), then `dataplane.etcd-multicluster.managed.openshift.io/<plane> condition met`
Success: the Dataplane `<plane>` is Ready on the CONTROL-PLANE TARGET through the kubeconfigSecret profile — the recorded deviation (OpenShift has no EKS access entries, so the sts profile cannot apply), with `gp3-csi` volumeClaimTemplates so members land on ROSA's default StorageClass, never hostPath. The step is LAST because its reconciler is the CONTROL PLANE's operator: part B's on the mixed shape (Step 12 deployed it), the fleet launch's on the standing shape (`mco-launch-eks`, a precondition — which is why the wait holds there at any point in the sequence). The plane NAME is load-bearing: founding placement is control-selected over Ready Dataplanes in NAME ORDER (#42 ND3'), `<plane>` is `dp0-rosa` and sorts before the fleet's dp1..dpN — the pilot's single member must land on the ROSA plane, whose internal-registry image resolves nowhere else
On failure: stop — a Dataplane that never turns Ready is usually the kubeconfig Secret (Step 5) or the API path (network layer); read `kubectl ... describe dataplane <plane>` and the control operator's logs on the control plane before reporting
Idempotent: yes (apply converges; the wait re-reads the condition)
CI equivalent: `scripts/openshift/deploy.sh member` (its Dataplane apply + wait — the verb defers the wait with a log line when no control operator is deployed on the target yet; this step orders it after part B instead, so the wait is strong)

## Verification

The converged end state, re-queried after the last step (every oc
command names `--kubeconfig "$HOME/.kube/config"` and the context read
from the record the step derived it from — the standing shape's
`$ROSA_CONTEXT`, the member record's for part A and the VIP, the
control record's for part B):

- Steps 3, 12: the member operator's Deployment available on the
  member-side cluster and the control operator's on the control-side
  cluster (`rollout status` re-runs clean on each), from the
  internal-registry `:main` refs in `$AWS_STATE_DIR/rosa/images.env`
  (the registry's service DNS resolves on every hydrated cluster).
- Step 14: `Dataplane/<plane>` Ready on the control-plane target
  (kubeconfigSecret profile, `gp3-csi` volumeClaimTemplates).
- Step 13: every `DATA_PLANES` member's Dataplane Ready on the
  control-side cluster (sts profile, `$MEMBER_STORAGE_CLASS`
  volumeClaimTemplates).
- Step 8: the VIP Deployment available in the member-side cluster's
  shared quorum namespace, its ConfigMap seeded (Step 7).
- Every namespace this skill created (`etcd-multicluster-member-operator`
  on the member side, `etcd-multicluster-operator` and — on an external
  control target — the shared quorum namespace on the control side)
  carries `eqo.io/openshift=<plane>`; the rosa-kubeconfig Secret and
  the member plane's Dataplane on the control-plane target carry it
  too.

The CI verbs re-run clean on the same records with the seam pointer
set per part — part A with `cluster.env` re-pointed at the member
record (Step 1), part B at the control record (Step 9):
`scripts/openshift/deploy.sh member` + `vip up` + `control` (the layer
is converged; `member`'s Ready wait holds — the control operator is
already deployed).

## Failure taxonomy

- **product defect** — the operators misbehave on OpenShift at
  launch (a webhook that never admits, a Dataplane controller that
  cannot reconcile an OpenShift plane). Escalate with the operator
  logs; never work around in the fleet.
- **harness-shape defect** — this skill or `deploy.sh` disagrees
  with the fleet's shape: a rendered patch that fails to apply, a
  Dataplane missing the `volumeClaimTemplates` (members land
  hostPath-backed — the PoC's rule: the second control MUST mirror
  the standing Dataplane shape, `sts` + `volumeClaimTemplates`), the
  JSON6902 env patch failing because the stock manifest now ships an
  `env` list (the patch's `op: add` on
  `/spec/template/spec/containers/0/env` CREATES the array and only
  works while the key is absent — a base-manifest change, stop and
  report the differing base), or a mixed-shape step aimed at the wrong
  record (the member operator on the control cluster, the CR on the
  member cluster — re-check the step's derivation against
  `cluster.env`/`cluster-mgmt.env`). Stop; report the step and the
  diff.
- **flake** — a rollout or condition wait that times out on a slow
  first pull (the internal registry is fast, but the first image pull
  on a cold node is not). Retry the step once, then stop.
- **environment blip** — expired oc/AWS sessions (Step 0 names the
  record whose session expired); the control cluster's bastion EIP
  off the planes' allowlists (Step 13's API timeouts — the network
  layer's Step 5, run for the CONTROL record); the VIP VPC stack
  outputs unreadable (Step 10 — the fleet network layer is down).

The imagePullSecrets rule, verbatim from the PoC: the secret is
injected at POD CREATION. A pod stuck in `ImagePullBackOff` after the
SA was patched is NOT fixed by re-patching — recycle the pod
(delete it; the Deployment replaces it — a teardown-mode verb for a
control run, so a build-mode run escalates with the pod name
instead) and the replacement pulls. The executor may fix nothing
outside this skill's labelled objects.

## Blast radius

- Creates: on the MEMBER-side cluster — the member operator namespace
  (with everything its kustomize base owns: Deployments, RBAC, CRDs,
  webhooks), the shared quorum namespace's dp-rbac objects, the VIP
  Deployment + ConfigMap, the SCC grant and pull secrets; on the
  CONTROL-PLANE TARGET — the `rosa-kubeconfig` Secret, the
  `Dataplane/<plane>` object and (on an external target only) the
  shared quorum namespace; on the CONTROL-side cluster — the control
  operator namespace and Deployment, one `Dataplane` per `DATA_PLANES`
  member, the SCC grant and pull secrets. All k8s objects carry
  `eqo.io/openshift=<plane>`; rendered artifacts live under
  `$AWS_STATE_DIR/rosa/`.
- Never touches: the fleet's standing operators and Dataplanes (the
  ROSA control operator's NLB pool is its OWN, `$FLEET-rosa-vip-*`,
  never the fleet's `$FLEET-vip`), either ROSA cluster's own
  namespaces and operators beyond the labelled ones, any AWS object
  (the identity layer owns the role; the NLB is created at runtime by
  the operator under its scoped policy), and the submodules' rendered
  bases beyond the image swap and the two named patches.
- No delete verbs run in the build procedure — teardown
  (`mco-rosa-teardown`, teardown mode) reverses this layer
  label-scoped.

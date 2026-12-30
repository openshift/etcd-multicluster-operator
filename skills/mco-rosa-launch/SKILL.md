---
name: mco-rosa-launch
description: "Launch the system on the ROSA cluster(s), both directions, through scripts/openshift/deploy.sh: part A — deploy.sh member (the member operator on the member-side ROSA cluster, the dp-rbac control identity, the kubeconfig Secret and the kubeconfigSecret-profile Dataplane on the control-plane target: the fleet's EKS control member, CONTROL_PLANE_CTX, or the control record — the recorded deviation, OpenShift has no EKS access entries) and deploy.sh vip up (the HAProxy VIP, part A's external endpoint tier); part B — deploy.sh control (the control operator on the control-side ROSA cluster over real web identity with its own NLB pool, plus the sts-profile Dataplanes in the fleet's gp3 shape). Each verb runs with the hydration pointer at the record it reads (the dp record for part A, the control record for part B, left there), then live read-backs prove the rollouts, images, pull secrets, labels, SCC admission and every Dataplane Ready."
---

# OpenShift launch layer (operators, Dataplanes, VIP — parts A and B)

Deploys the system under test through the ROSA cluster(s) in both
directions with `scripts/openshift/deploy.sh` (ADR-0058: the script is
the one home of the procedure; this skill holds the gates, the order and
the read-backs):

- **Part A (ROSA as a data plane) — `deploy.sh member`:** the member
  operator on the MEMBER-side ROSA cluster from the internal-registry
  copy (the stock `member-operator/config/default` with only the image
  swapped plus a 256Mi-request/no-limit resources patch — the product's
  128Mi limit OOM-kills it on a busy cluster, #9 live finding
  2026-11-26), the kind profile's dp-rbac control identity, and on the
  fleet's CONTROL PLANE the `rosa-kubeconfig` Secret and
  `Dataplane/<plane>` through the **kubeconfigSecret profile** — the
  recorded deviation, because OpenShift has no EKS access entries
  (ADR-0014; D4, ADR-0047; the product answer is #9 scope). Members land
  on `gp3-csi` PVCs (ROSA's default StorageClass).
- **VIP — `deploy.sh vip up`:** the kind harness's HAProxy VIP on the
  member-side cluster — part A's external endpoint tier (the `aws-nlb`
  provider needs an LBC on the plane and none runs on ROSA — #9 scope).
- **Part B (control on ROSA) — `deploy.sh control`:** the control
  operator on the CONTROL-side ROSA cluster over real web identity
  (projected SA token → `$FLEET-rosa-control` → dp-admin → the planes'
  access entries), with its **own NLB pool** (`$FLEET-rosa-vip`, never
  the fleet's — two operators must not co-own one NLB), registering the
  fleet's data planes as sts-profile Dataplanes in the fleet's standing
  `volumeClaimTemplates` shape so members land on
  `$MEMBER_STORAGE_CLASS` PVCs, not hostPath.

**Targets.** The control-plane target resolves exactly the way
`mco-launch-eks` resolves it: `CONTROL_PLANE_CTX` (an explicit context
in the caller's own kubeconfig), else the shape's EKS control member
(`$FLEET-<mgmt>` in the fleet kubeconfig), else — in the mixed fleet —
the CONTROL RECORD (`$AWS_STATE_DIR/rosa/cluster-mgmt.env`, written by
`mco-rosa-create ROLE=mgmt`). The member side is the DP RECORD when one
stands (`cluster-dp.env`), else the active record, else the standing
binding. Part B runs on the control side: the standing binding's
cluster or the control record's.

**The hydration pointer.** `deploy.sh` aims every `oc` at the ACTIVE
record (`$AWS_STATE_DIR/rosa/cluster.env`), so in hydrate mode each verb
step first copies the record it needs over the pointer: the dp record
for part A (`deploy.sh member` refuses to run with the pointer at the
control record), the control record for part B. The order is part A,
the VIP, then part B, so the pointer ends at the CONTROL record — the
state `mco-rosa-verify` and the CI re-runs inherit. In binding mode
(`ROSA_CLUSTER_ID` set) there is no pointer and nothing is copied.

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
  one run per cluster in the mixed fleet — the verbs verify the cached
  token against each cluster and re-mint it from that cluster's
  `eqo-puller` SA when it does not authenticate there) and the VIP VPC
  stack's outputs. Writes the rendered overlays and patches under
  `$AWS_STATE_DIR/rosa/` and moves the hydration pointer (above).

## Preconditions

`mco-rosa-images` and `mco-rosa-identity` have run — in the mixed
fleet, per cluster: the internal-registry copies and the puller
identity on BOTH clusters, the control role on the control record's
OIDC issuer. cert-manager runs on every ROSA cluster this skill deploys
an operator to (`mco-rosa-hydrate` Step 7 on created clusters). The
fleet is launched (`mco-launch-eks`: the member operators and
Dataplanes on the EKS planes — its EKS-native control-plane steps skip
on the mixed shape, pointing here), and `mco-rosa-network` has opened
the paths (per cluster). Step 1 re-reads the state the verbs consume; a
failed precondition stops the skill before the first verb runs.

## Procedure

Each step's Command block is its OWN shell (the self-contained rule),
so every part-A step carries the part-A gate and every part-B step the
part-B gate — a gate's skip line ends ITS step only, and the other part
still runs. The gates:

- **part A applies** when a control member stands (`CONTROL_PLANE_CTX`,
  the EKS control member, or the control record) AND a member side
  exists that is not the control itself — the dp record, or the active
  record when it is not a lone control record (a lone mgmt record with
  no EKS control member registers nothing under itself).
- **part B applies** when a control side stands (the standing binding
  or the control record).

`deploy.sh` logs to stderr as `[deploy.sh] <message>`.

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

### Step 1: preconditions — the image refs, the puller token and the VIP VPC
Command:
    sed -n 's/^\(ROSA_IMAGE_[A-Z_]*\)=/\1 /p' "$AWS_STATE_DIR/rosa/images.env"
    test -s "$AWS_STATE_DIR/rosa/puller-token" && echo "puller-token present"
    aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --stack-name "$FLEET-$VIP_VPC_NAME-vpc" \
      --query "Stacks[0].Outputs[?OutputKey=='VpcId' || OutputKey=='PrivateSubnetIds'].[OutputKey,OutputValue]" --output text
Expect: the `ROSA_IMAGE_*` lines (member operator, control operator, VIP, operand), `puller-token present`, then the VIP VPC's `VpcId` and `PrivateSubnetIds` rows
Success: `ROSA_IMAGE_MEMBER_OPERATOR`, `ROSA_IMAGE_CONTROL_OPERATOR` and `ROSA_IMAGE_VIP` name `image-registry.openshift-image-registry.svc.cluster.local:5000/...` refs (the registry's service DNS resolves on EVERY hydrated cluster, so one images.env serves both records), the token file is non-empty, and the VIP VPC stack returns a `vpc-...` id and its private subnets (part B's NLB placement)
On failure: stop — a missing images.env or token means `mco-rosa-images` has not run (`deploy.sh` would fail `no .../images.env — run scripts/openshift/images.sh up first` or `no puller token`); an empty/`None` VPC means the fleet network layer is incomplete (`deploy.sh control` would fail `no VIP VPC`)
Idempotent: yes (read-only)

### Step 2: part A — the member operator, the control identity and the Dataplane (`deploy.sh member`)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$s/cluster-mgmt.env" ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
      if [ ! -f "$s/cluster-dp.env" ] && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster-mgmt.env")" ]; then
        echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0
      fi
    fi
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ -f "$s/cluster-dp.env" ]; then cp "$s/cluster-dp.env" "$s/cluster.env"; fi
    [ -n "${ROSA_CLUSTER_ID:-}" ] || echo "seam pointer: role $(sed -n 's/^ROSA_ROLE=//p' "$s/cluster.env")"
    bash scripts/openshift/deploy.sh member
Expect: (hydrate mode) `seam pointer: role dp` (or the active record's role on the single-created-cluster shape), then `[deploy.sh] member-operator ready on ROSA (256Mi request, no limit — busy-cluster OOM fix)`, `[deploy.sh] ready: quorum-control token on ROSA`, `[deploy.sh] rosa-kubeconfig secret on the control plane <control-ctx> (<member-api>)`, then EITHER `[deploy.sh] ready: Dataplane <plane> Ready on the control plane` + `[deploy.sh] Dataplane <plane> Ready on <control-ctx> (kubeconfigSecret profile)` (the EKS control member, or an external target already running a control operator) OR `[deploy.sh] CRDs applied on the external control target <control-ctx> (...)` + `[deploy.sh] Dataplane <plane> applied on <control-ctx> — no control operator deployed there yet; ...` (the mixed fleet before part B: Step 9 then holds the wait). A `the cached puller token does not authenticate on this cluster — minting a fresh one` line is normal in the mixed fleet. Or the part-A skip line
Success: Steps 3 and 4 read the result back from the live clusters
On failure: stop — report the `[deploy.sh] FAIL:` line: `part A has no control-plane target` or `the active record is the CONTROL record` is a gate/pointer mismatch (harness-shape defect, re-check against `cluster-dp.env`/`cluster-mgmt.env`); a rollout timeout means ImagePullBackOff (the pull secret or `mco-rosa-images` for THIS cluster) or OOMKilled (the resources patch did not land) — report `oc ... -n etcd-multicluster-member-operator describe pod` events
Idempotent: yes (ensure/apply/rollout converge; the pointer copy is idempotent)

### Step 3: part A read-back — the member operator on the member-side cluster
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$s/cluster-mgmt.env" ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
      if [ ! -f "$s/cluster-dp.env" ] && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster-mgmt.env")" ]; then
        echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0
      fi
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; elif [ -f "$s/cluster-dp.env" ]; then mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-dp.env")"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster.env")"; fi
    ns=etcd-multicluster-member-operator
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get namespace "$ns" -o jsonpath='label={.metadata.labels.eqo\.io/openshift}{"\n"}'
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$ns" get deployment etcd-multicluster-member-operator-controller-manager \
      -o jsonpath='ready={.status.readyReplicas} image={.spec.template.spec.containers[0].image} resources={.spec.template.spec.containers[0].resources}{"\n"}'
    for sa in default etcd-multicluster-member-operator-controller-manager; do
      oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$ns" get serviceaccount "$sa" -o jsonpath='{.metadata.name}: {.imagePullSecrets[*].name}{"\n"}'
    done
Expect: `label=<plane>`, then `ready=1 image=image-registry.openshift-image-registry.svc.cluster.local:5000/... resources={...}`, then one `<sa>: ... rosa-registry-pull ...` line per serviceaccount — or the part-A skip line
Success: on the MEMBER-side cluster the namespace carries `eqo.io/openshift=<plane>`, the Deployment has 1 ready replica from the internal-registry `ROSA_IMAGE_MEMBER_OPERATOR` ref (Step 1), its resources show `requests` cpu 100m / memory 256Mi and NO `limits` (the OOM fix), and both `default` and the operator serviceaccount list `rosa-registry-pull` — the secret must be on the SA BEFORE the first pod starts (kubelet injects imagePullSecrets at pod creation; see the taxonomy)
On failure: stop — report the short read and the pod events (`oc ... -n etcd-multicluster-member-operator describe pod`)
Idempotent: yes (read-only)

### Step 4: part A read-back — the control identity, the kubeconfig Secret and the Dataplane
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$s/cluster-mgmt.env" ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
      if [ ! -f "$s/cluster-dp.env" ] && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster-mgmt.env")" ]; then
        echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0
      fi
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; elif [ -f "$s/cluster-dp.env" ]; then mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-dp.env")"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster.env")"; fi
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"; elif [ -n "$c" ]; then cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"; else cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    tok="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get secret quorum-control-token -o jsonpath='{.data.token}')"
    echo "member side: quorum-control token ${#tok} chars (base64)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" get namespace "$qns" -o jsonpath='control target quorum namespace label=[{.metadata.labels.eqo\.io/openshift}]{"\n"}'
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get secret rosa-kubeconfig -o jsonpath='rosa-kubeconfig label={.metadata.labels.eqo\.io/openshift}{"\n"}'
    kubectl --kubeconfig "$ckcfg" --context "$cctx" get dataplane "$plane" \
      -o jsonpath='dataplane {.metadata.name}: kubeconfigSecret={.spec.kubeconfigSecret.name}/{.spec.kubeconfigSecret.namespace} storageClass={.spec.volumeClaimTemplates[0].spec.storageClassName} label={.metadata.labels.eqo\.io/openshift}{"\n"}'
Expect: a non-zero token length, the control target's quorum-namespace label line, `rosa-kubeconfig label=<plane>`, then `dataplane <plane>: kubeconfigSecret=rosa-kubeconfig/<qns> storageClass=gp3-csi label=<plane>` — or the part-A skip line
Success: the kind profile's control identity stands on the MEMBER-side cluster (the `quorum-control` token Secret is populated — the recorded deviation, harness scope: ADR-0014; D4, ADR-0047 keeps it for ROSA→ROSA too); on the CONTROL-PLANE TARGET the quorum namespace is labelled `<plane>` when the target is EXTERNAL (`CONTROL_PLANE_CTX` or the control record — this layer's own namespace) and unlabelled `[]` on the fleet's EKS control member (`mco-launch-eks`'s, never labelled here); the `rosa-kubeconfig` Secret and `Dataplane/<plane>` carry the label, the Dataplane uses the kubeconfigSecret profile and `gp3-csi` volumeClaimTemplates (never hostPath). The plane NAME is load-bearing: founding placement is load-aware with a NAME TIE-BREAK (#53, ADR-0048), and `dp0-rosa` sorts before dp1..dpN so the pilot's single member lands on the ROSA plane, whose internal-registry image resolves nowhere else. Its Ready condition is Step 9's
On failure: stop — an empty token is the dp-rbac apply; a missing Secret or Dataplane is `deploy.sh member` not having reached that half (re-read Step 2's log)
Idempotent: yes (read-only)

### Step 5: VIP — the HAProxy VIP on the member-side cluster (`deploy.sh vip up`)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$s/cluster-mgmt.env" ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
      if [ ! -f "$s/cluster-dp.env" ] && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster-mgmt.env")" ]; then
        echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0
      fi
    fi
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ -f "$s/cluster-dp.env" ]; then cp "$s/cluster-dp.env" "$s/cluster.env"; fi
    [ -n "${ROSA_CLUSTER_ID:-}" ] || echo "seam pointer: role $(sed -n 's/^ROSA_ROLE=//p' "$s/cluster.env")"
    bash scripts/openshift/deploy.sh vip up
Expect: (hydrate mode) the pointer line, then `[deploy.sh] VIP up on ROSA node <node>` (rollout bounded at 180 s) — or the part-A skip line
Success: Step 6 reads the VIP back from the live member-side cluster
On failure: stop — a rollout timeout with a Pending pod is the hostnetwork SCC grant; an ImagePullBackOff is the pull secret; report the pod's events
Idempotent: yes (the SCC grant and pull-secret link converge, an existing ConfigMap is kept, apply + rollout converge)

### Step 6: VIP read-back — admission, image, strategy and the seeded config
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$s/cluster-mgmt.env" ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
      if [ ! -f "$s/cluster-dp.env" ] && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster-mgmt.env")" ]; then
        echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0
      fi
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; elif [ -f "$s/cluster-dp.env" ]; then mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-dp.env")"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" rollout status "deployment/$FLEET-rosa-vip" --timeout=60s
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get deployment "$FLEET-rosa-vip" \
      -o jsonpath='image={.spec.template.spec.containers[0].image} strategy={.spec.strategy.type} nodeSelector=[{.spec.template.spec.nodeSelector}]{"\n"}'
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get pod -l app="$FLEET-rosa-vip" \
      -o jsonpath='{range .items[*]}{.metadata.name} node={.spec.nodeName} scc={.metadata.annotations.openshift\.io/scc}{"\n"}{end}'
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get serviceaccount default -o jsonpath='default SA pull secrets: {.imagePullSecrets[*].name}{"\n"}'
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get configmap "$FLEET-rosa-vip-cfg" -o jsonpath='{.data.haproxy\.cfg}'
Expect: `deployment ... successfully rolled out`, `image=image-registry.openshift-image-registry.svc.cluster.local:5000/... strategy=Recreate nodeSelector=[]`, one pod line with `scc=hostnetwork-v2` (or `hostnetwork` on older clusters), the default SA's pull secrets including `rosa-registry-pull`, then the haproxy config text — or the part-A skip line
Success: the VIP runs on the MEMBER-side cluster from the internal-registry `ROSA_IMAGE_VIP` ref, `Recreate` (hostNetwork: two pods would fight over the ports), with the kind template's nodeSelector/tolerations dropped (they name kind's control-plane node); the pod was ADMITTED under the hostnetwork SCC (the pod declares no ServiceAccount and runs hostNetwork — without the grant OpenShift never admits it); the config exists and carries NO literal `__SECTIONS__` line (a placeholder left in place makes `haproxy -c` reject the whole config and the watch loop silently never reloads — the seed is the empty template until `mco-rosa-verify` Step 2's `vip sync` populates it). The pod's node InternalIP becomes the external quorums' endpoint host
On failure: stop — report the failing line and the pod events
Idempotent: yes (read-only)

### Step 7: part B — the control operator and the sts Dataplanes (`deploy.sh control`)
Command:
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$s/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -z "${ROSA_CLUSTER_ID:-}" ]; then cp "$s/cluster-mgmt.env" "$s/cluster.env"; echo "seam pointer: role $(sed -n 's/^ROSA_ROLE=//p' "$s/cluster.env") (the control side)"; fi
    bash scripts/openshift/deploy.sh control
Expect: (hydrate mode) `seam pointer: role mgmt (the control side)`, then `[deploy.sh] control-operator ready on ROSA (web identity -> arn:aws:iam::<account>:role/<fleet>-rosa-control)`, one `[deploy.sh] ready: Dataplane <dp> Ready on ROSA` per data plane, and `[deploy.sh] Dataplanes <dp ...> Ready on ROSA (sts profile, web identity)` — typically a few minutes (the first Ready waits while the operator assumes dp-admin and reaches every plane's public endpoint through the control cluster's bastion EIP); bounded at 300 s for the rollout plus 600 s per plane — or the part-B skip line
Success: Step 8 reads the operator and the Dataplanes back from the live control-side cluster
On failure: stop — `[deploy.sh] FAIL: no VIP VPC` is the fleet network layer (Step 1); a rollout timeout: read `oc ... -n etcd-multicluster-operator logs deployment/etcd-multicluster-operator-controller-manager` (a web-identity failure names the role or provider — identity layer; ImagePullBackOff is the pull secret); a Dataplane wait timeout: `oc ... describe dataplane <dp>` (a 403 is the access-entry/dp-admin chain, a timeout the publicAccessCidrs append — `mco-rosa-network`, run for the CONTROL record). The verb resumes: re-run it rather than repairing by hand
Idempotent: yes (render, apply, rollout and waits converge; the pointer copy is idempotent)

### Step 8: part B read-back — the control operator's identity flags and every sts Dataplane
Command:
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$s/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-mgmt.env")"; fi
    ns=etcd-multicluster-operator
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" get namespace "$ns" -o jsonpath='label={.metadata.labels.eqo\.io/openshift}{"\n"}'
    for sa in default etcd-multicluster-operator-controller-manager; do
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$ns" get serviceaccount "$sa" -o jsonpath='{.metadata.name}: {.imagePullSecrets[*].name}{"\n"}'
    done
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$ns" get deployment etcd-multicluster-operator-controller-manager \
      -o jsonpath='ready={.status.readyReplicas} image={.spec.template.spec.containers[0].image}{"\n"}args={.spec.template.spec.containers[0].args}{"\n"}env={.spec.template.spec.containers[0].env}{"\n"}token audience={.spec.template.spec.volumes[?(@.name=="aws-token")].projected.sources[0].serviceAccountToken.audience}{"\n"}'
    for dp in "${DATA_PLANES[@]}"; do
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" get dataplane "$dp" \
        -o jsonpath='{.metadata.name}: sts={.spec.sts.clusterName}/{.spec.sts.region} storageClass={.spec.volumeClaimTemplates[0].spec.storageClassName} Ready={.status.conditions[?(@.type=="Ready")].status}{"\n"}'
    done
Expect: `label=<plane>`, two `<sa>: ... rosa-registry-pull ...` lines, `ready=1 image=image-registry...`, the args list, the env list, `token audience=sts.amazonaws.com`, then one `<dp>: sts=<fleet>-<dp>/<region> storageClass=<MEMBER_STORAGE_CLASS> Ready=True` line per data plane — or the part-B skip line
Success: on the CONTROL-side cluster the operator namespace is labelled, both serviceaccounts carry `rosa-registry-pull`, the Deployment has 1 ready replica from the internal-registry `ROSA_IMAGE_CONTROL_OPERATOR` ref, its args include `--aws-region=$AWS_REGION`, `--aws-sts-role-arn=...:role/$DP_ADMIN_ROLE`, `--aws-nlb-name=$FLEET-rosa-vip` (its OWN pool), `--aws-nlb-vpc-id=` the Step 1 `VpcId` and `--aws-nlb-subnets=` its subnets, its env sets `AWS_ROLE_ARN=...:role/$FLEET-rosa-control` and `AWS_WEB_IDENTITY_TOKEN_FILE=/var/run/secrets/tokens/aws-token` with the projected `sts.amazonaws.com` token volume (IRSA's mechanism on OpenShift, zero operator-code changes; the role's trust pins the CONTROL cluster's OIDC issuer), and EVERY `DATA_PLANES` member's Dataplane is Ready through the REAL sts profile with `$MEMBER_STORAGE_CLASS` volumeClaimTemplates — a second control registering the EKS planes WITHOUT them would land members hostPath-backed (the PoC's rule; see the taxonomy)
On failure: stop — report the short line; a missing arg or env is a patch that did not apply (harness-shape defect, see the taxonomy)
Idempotent: yes (read-only)

### Step 9: close — part A's Dataplane Ready and the seam at the control record
Command:
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${ROSA_CLUSTER_ID:-}" ]; then
      [ -f "$s/cluster-mgmt.env" ] \
        || { echo "SHAPE-DEFECT: no control record at $s/cluster-mgmt.env - part B needs the control side (mco-rosa-create ROLE=mgmt)"; exit 1; }
      echo "seam pointer: role $(sed -n 's/^ROSA_ROLE=//p' "$s/cluster.env") (the control side)"
    else
      echo "seam pointer: the standing binding (both roles in one cluster)"
    fi
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$s/cluster-mgmt.env" ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
      if [ ! -f "$s/cluster-dp.env" ] && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster-mgmt.env")" ]; then
        echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0
      fi
    fi
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"; elif [ -n "$c" ]; then cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"; else cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"; fi
    [ -n "$cctx" ] || { echo "SHAPE-DEFECT: no control-plane target"; exit 1; }
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    kubectl --kubeconfig "$ckcfg" --context "$cctx" wait --for=condition=Ready "dataplane/$plane" --timeout=300s
Expect: one pointer line (`seam pointer: role mgmt (the control side)` in hydrate mode), then `dataplane.etcd-multicluster.managed.openshift.io/<plane> condition met` — or the pointer line followed by the part-A skip line
Success: the hydration pointer names the CONTROL record (the state `deploy.sh control` re-runs against and the later skills inherit), and the member plane's Dataplane is Ready on the CONTROL-PLANE TARGET — proving the `rosa-kubeconfig` Secret's server (the member cluster's public API) and token authenticate from the control plane. The wait is LAST because its reconciler is the control plane's operator: part B's on the mixed shape (Step 7 deployed it), the fleet launch's on the standing shape
On failure: stop — a Dataplane that never turns Ready is usually the kubeconfig Secret (Step 4) or the API path (network layer); read `kubectl ... describe dataplane <plane>` and the control operator's logs on the control plane before reporting
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step (re-run the
cited read-backs; every line must hold):

- Step 3: the member operator's Deployment 1/1 on the member-side
  cluster from the internal-registry ref, 256Mi request and no limit,
  `rosa-registry-pull` on both serviceaccounts.
- Step 4 + Step 9: `Dataplane/<plane>` on the control-plane target —
  kubeconfigSecret profile, `gp3-csi` volumeClaimTemplates, Ready.
- Step 6: the VIP Deployment rolled out in the member-side cluster's
  quorum namespace (`Recreate`, no nodeSelector), its pod admitted
  under the hostnetwork SCC, its ConfigMap free of `__SECTIONS__`.
- Step 8: the control operator 1/1 on the control-side cluster with
  its own NLB pool and web-identity flags, and every `DATA_PLANES`
  Dataplane Ready (sts profile, `$MEMBER_STORAGE_CLASS`).
- Every namespace this layer created (`etcd-multicluster-member-operator`
  on the member side, `etcd-multicluster-operator` on the control side
  and — on an external control target — the shared quorum namespace)
  and the `rosa-kubeconfig` Secret and member Dataplane carry
  `eqo.io/openshift=<plane>` (Steps 3, 4, 8).
- Step 9: the hydration pointer at the control record (hydrate mode).

The verbs re-run clean on the converged layer with the pointer set per
part (Steps 2, 5 and 7 set it themselves).

## Failure taxonomy

- **product defect** — the operators misbehave on OpenShift at
  launch (a webhook that never admits, a Dataplane controller that
  cannot reconcile an OpenShift plane). Escalate with the operator
  logs; never work around in the fleet.
- **harness-shape defect** — `deploy.sh` disagrees with the fleet's
  shape: a rendered patch that fails to apply, a Dataplane missing the
  `volumeClaimTemplates` (members land hostPath-backed — the PoC's
  rule: the second control MUST mirror the standing Dataplane shape,
  `sts` + `volumeClaimTemplates`), the JSON6902 env patch failing
  because the stock manifest now ships an `env` list (its `op: add` on
  `/spec/template/spec/containers/0/env` CREATES the array and only
  works while the key is absent — a base-manifest change: stop and
  report the differing base), or a verb run with the pointer at the
  wrong record (the member operator on the control cluster, the
  control operator on the member cluster — re-check the step's
  pointer line against `cluster-dp.env`/`cluster-mgmt.env`). Stop;
  report the step and the diff.
- **flake** — a rollout or condition wait that times out on a slow
  first pull (the internal registry is fast, but the first image pull
  on a cold node is not). Retry the step once, then stop.
- **environment blip** — expired oc/AWS sessions (Step 0 names the
  record whose session expired); the control cluster's bastion EIP
  off the planes' allowlists (Step 7's Dataplane timeouts —
  `mco-rosa-network`, run for the CONTROL record); the VIP VPC stack
  outputs unreadable (Step 1 — the fleet network layer is down).

The imagePullSecrets rule, verbatim from the PoC: the secret is
injected at POD CREATION. A pod stuck in `ImagePullBackOff` after the
SA was patched is NOT fixed by re-patching — recycle the pod (delete
it; the Deployment replaces it — a teardown-mode act for a control
run, so a build-mode run escalates with the pod name instead) and the
replacement pulls. The executor may fix nothing outside this skill's
labelled objects.

## Blast radius

- Creates: on the MEMBER-side cluster — the member operator namespace
  (with everything its kustomize base owns: Deployments, RBAC, CRDs,
  webhooks), the shared quorum namespace's dp-rbac objects, the VIP
  Deployment + ConfigMap, the SCC grant and pull secrets; on the
  CONTROL-PLANE TARGET — the `rosa-kubeconfig` Secret, the
  `Dataplane/<plane>` object and (on an external target only) the
  shared quorum namespace and, before part B, the control operator's
  CRDs; on the CONTROL-side cluster — the control operator namespace
  and Deployment, the shared quorum namespace, one `Dataplane` per
  `DATA_PLANES` member and pull secrets. All k8s objects carry
  `eqo.io/openshift=<plane>`; rendered artifacts live under
  `$AWS_STATE_DIR/rosa/`, and the hydration pointer is left at the
  control record.
- Never touches: the fleet's standing operators and Dataplanes (the
  ROSA control operator's NLB pool is its OWN, `$FLEET-rosa-vip-*`,
  never the fleet's `$FLEET-vip`), either ROSA cluster's own
  namespaces and operators beyond the labelled ones, any AWS object
  (the identity layer owns the role; the NLB is created at runtime by
  the operator under its scoped policy), and the submodules' rendered
  bases beyond the image swap and the named patches.
- No delete verbs run in the build procedure — teardown
  (`mco-rosa-teardown`, teardown mode) reverses this layer
  label-scoped.

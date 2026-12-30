---
name: mco-launch-eks
description: "Launch the system under test on the fleet through scripts/aws/deploy.sh: cert-manager (deploy.sh cert-manager), the quorum namespace and the identity re-converge (deploy.sh rbac), the etcd-gp3 StorageClass, plane LBCs and member operators plus the control operator from the ECR digests with its aws-nlb/sts/tuning patches and the FIPS proof (deploy.sh operators), and the Dataplane objects flipped to STS auth with gp3 volume templates (deploy.sh dataplanes) — each verb followed by an independent read-back of rollouts, webhook CA bundles, FIPS startup lines, flags and Dataplane conditions. The control plane is the fleet's EKS control member, or CONTROL_PLANE_CTX (an external control cluster's context — the mixed shape's ROSA control cluster; the verbs then skip the EKS-native control half to that cluster's own layer). Teardown prints the reset plan as the confirm gate, then runs deploy.sh fleet-reset --confirm-fleet-reset (#57 order) and reads back the empty CRD surface and zero residue."
---

# Launch the operators on the fleet (deploy)

Deploys the system under test onto the clusters built by
`mco-aws-eks-cluster`, by running `scripts/aws/deploy.sh` one verb at a
time in its own order — `cert-manager`, `rbac`, `operators`,
`dataplanes` — and reading each result back from the live clusters.
The order is the point: cert-manager first (both operators' validating
webhooks need it to inject their CAs), the STS assume-role flag on the
control operator before any Dataplane moves to the sts profile (the
operator fails fast at startup on an sts Dataplane with no resolvable
role), and the static identity retired only after every Dataplane
reconciles through STS (`dataplanes` runs `sts.sh decommission-static`
last, so an aborted deploy never leaves a plane with neither auth
profile). The identity chain (`mco-aws-identity`) is a precondition:
`rbac` and `operators` re-converge it idempotently, they do not
replace it.

**Control-plane target (D2a, ADR-0047).** `deploy.sh` resolves the
control plane itself: `$CONTROL_PLANE_CTX` (an external control
cluster's context in the caller's own kubeconfig — the mixed shape
passes the ROSA control cluster's) wins; otherwise it is the fleet's
own EKS control member (`$FLEET-mgmt`); neither fails closed. On an
external target the verbs log a skip line for the EKS-native control
half (cert-manager, the quorum namespace and control IRSA role, the
control operator, the Dataplane objects — `mco-rosa-launch` owns
them) and the read-back steps print the matching skip note; the
member-operator half is identical in both shapes. fleet-reset runs
against the resolved target, whatever it is.

Images come from `$AWS_STATE_DIR/images.env` (written by
`mco-aws-registry`) as digest references; the kustomize overlays the
verbs render are run state under `state/aws-deploy/`, never checked
in. `fleet-reset` — destroying the fleet's whole CRD surface — is this
skill's teardown procedure, behind its plan-print-and-confirm gate.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- The OpenShift pull secret, a PRIVATE FILE (`OCP_PULL_SECRET_FILE`,
  carried by the gitignored site bindings; default
  `$HOME/.docker/openshift.json`). The operand this launch pins is the
  composed amd64+arm64 index in the fleet ECR; the secret is the host
  prerequisite for composing and publishing a missing or stale rung
  (`scripts/operand-pin.sh`, `mco-aws-registry`), so the launch stops
  before the first verb rather than on a rung that cannot be healed
  from this host. The clusters and ECR never see it. Get it at
  console.redhat.com → OpenShift → Downloads → Pull Secret, save it to
  that private path (mode 0600), never commit or copy it. Step 0 fails
  closed without it.
- The control-plane target: `CONTROL_PLANE_CTX` (optional; see above).
  Unset means the fleet's own EKS control member; a shape with none
  REQUIRES it (`deploy.sh` fails closed).
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `DP_ADMIN_ROLE`, `MEMBER_STORAGE_CLASS`.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts, from
  `mco-aws-eks-cluster`) and `$AWS_STATE_DIR/images.env` (digest
  references, from `mco-aws-registry`). The verbs write their overlays
  and patches under `state/aws-deploy/`.

## Preconditions

The cluster (`mco-aws-eks-cluster`), registry (`mco-aws-registry`) and
identity (`mco-aws-identity`) layers must be complete. Steps 1–3 are
those checks; a failed precondition stops the skill before the first
verb runs.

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

### Step 3: prove the image digests are recorded
Command:
    for v in IMAGE_CONTROL_OPERATOR IMAGE_MEMBER_OPERATOR; do
      val="$(sed -n "s/^$v=//p" "$AWS_STATE_DIR/images.env" 2>/dev/null || true)"
      case "$val" in
        *@sha256:*) echo "ok $v $val" ;;
        *) echo "MISSING $v (not a digest reference in \$AWS_STATE_DIR/images.env)" ;;
      esac
    done
Expect: two `ok IMAGE_<...> <registry>/<repo>@sha256:<digest>` lines
Success: both operator image references are digest references — the overlays compose from them; a tag reference or a missing file means `mco-aws-registry` did not finish (`deploy.sh` `load_images` fails on the same condition)
On failure: stop — run `mco-aws-registry` first
Idempotent: yes (read-only)

### Step 4: install cert-manager on the control plane
Command:
    scripts/aws/deploy.sh cert-manager
Expect: `[deploy.sh] AWS identity: <arn> (<region>)`, optionally `[deploy.sh] cert-manager already installed`, then `[deploy.sh] cert-manager <version> ready on <control-context>` — or, on an external control-plane target, `[deploy.sh] control-plane target <ctx> is not the fleet's EKS control member — cert-manager there is the external control plane's own layer (on ROSA: mco-rosa-preflight checks it); skipped`. A shape with no control member and no `CONTROL_PLANE_CTX` ends `[deploy.sh] FAIL: no control-plane target: ...`
Success: Step 5 reads all three cert-manager Deployments back as ready (the verb applies the pinned `CERT_MANAGER_VERSION` from `scripts/lib.sh` and waits each rollout, 300 s apiece)
On failure: retry once (a rollout wait that lags), then stop — report the verb's last line
Idempotent: yes (the apply is skipped when cert-manager is present; rollouts converge)

### Step 5: read back cert-manager
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ] || [ -z "$c" ]; then
      echo "control-plane target is not the fleet's EKS control member - cert-manager there is its own layer's (mco-rosa-preflight); read-back skipped"
      exit 0
    fi
    for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n cert-manager \
        get deployment "$d" -o jsonpath='{.metadata.name} {.status.readyReplicas}/{.status.replicas}{"\n"}'
    done
Expect: three lines `<deployment> 1/1` — or the single skip line on an external target
Success: all three cert-manager Deployments report ready replicas equal to replicas — nothing later converges without the CA injector
On failure: stop — report the deployment that is not ready
Idempotent: yes (read-only)

### Step 6: create the quorum namespace and re-converge the STS access (rbac)
Command:
    scripts/aws/deploy.sh rbac
Expect: the identity line, then the `lbc.sh mgmt-role` and `sts.sh up` lines (`[lbc.sh] <mgmt>: OIDC association + IAM role ...`, `[sts.sh] <plane>: access entry for <arn> exists`, `[sts.sh] <plane>: control RBAC (<group>) applied`), `[sts.sh] mgmt: <role> may now assume <arn>`, and one of `[deploy.sh] control operator restarted for STS data-plane clients` / `... restart pending (unhealthy) — the operators step redeploys it` / `... not deployed yet; the operators step starts it with STS auth`. On an external target the quorum-namespace/control-role half is replaced by its skip line and `sts.sh up` still runs for the planes
Success: Step 7 reads the quorum namespace back on the control plane — the e2e suites' EtcdClusters live there; the per-quorum namespaces on the data planes are the operator's own (it creates one per EtcdCluster), so nothing is pre-created there. The identity objects this verb re-converges were proven present in Step 2
On failure: stop — an IAM error here is `mco-aws-identity`'s layer; report the verb's last line
Idempotent: yes (get-or-create namespace; the IAM and RBAC calls converge)

### Step 7: read back the quorum namespace
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ] || [ -z "$c" ]; then
      echo "control-plane target is not the fleet's EKS control member - the quorum namespace there is its own layer's (mco-rosa-launch); read-back skipped"
      exit 0
    fi
    ns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get namespace "$ns" -o name
Expect: one line: `namespace/<quorum-namespace>` — or the single skip line on an external target
Success: the quorum namespace exists on the control plane
On failure: stop
Idempotent: yes (read-only)

### Step 8: deploy the plane LBCs, the member operators and the control operator (operators)
Command:
    scripts/aws/deploy.sh operators
Expect: the `lbc.sh up` lines (`[lbc.sh] <plane>: AWS Load Balancer Controller <version> -> kube-system`), per data plane `[deploy.sh] ready: member webhook CA injected on <plane>` and `[deploy.sh] member operator ready on <plane>`, then (EKS control member only) the `lbc.sh mgmt-role` lines, `[deploy.sh] ready: webhook CA injected` and `[deploy.sh] control operator ready on <ctx> (webhook live)` — or the control-operator skip line on an external target — then one `checking <ns>/<deployment> on <ctx>: PASS ...` line per operator, `fips-check: every operator reports FIPS 140-3 mode active` and `[deploy.sh] FIPS 140-3 mode active on every operator`. A log rotated past startup prints `... rotated past startup; restarting so fips-check reads a fresh startup line` first (the verb restarts the Deployment itself); the retired `--max-members-per-node` flag, if a pre-retirement Deployment still carried it, prints `dropped the retired --max-members-per-node=0 flag`
Success: Steps 9 and 10 read back every operator Deployment ready, exactly one per cluster, both webhooks' CA bundles injected and each manager's own `FIPS 140-3 mode` startup line. The verb itself fails on more than one operator Deployment (`scripts/lib.sh` `assert_single_operator`), on a CA bundle not injected within 180 s (`wait_for`) and on a missing or inactive FIPS line (`harness/fips-check.sh`)
On failure: retry once (rollouts and node launches lag), then stop — report the verb's last line and the failing operator's logs
Idempotent: yes (kubectl apply + rollout converge; the CA waits are bounded at 180 s)

### Step 9: read back the member operator on every data plane
Command:
    for c in "${DATA_PLANES[@]}"; do
      sc="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get storageclass "$MEMBER_STORAGE_CLASS" -o name 2>/dev/null || echo MISSING)"
      rdy="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-member-operator \
        get deployment etcd-multicluster-member-operator-controller-manager -o jsonpath='{.status.readyReplicas}/{.status.replicas}' 2>/dev/null || true)"
      n="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get deployments -A --no-headers \
        -o custom-columns=NAME:.metadata.name 2>/dev/null | grep -cE '(etcd-multicluster-member-operator|quorum-(control|member)-operator)-controller-manager$' || true)"
      cab="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get validatingwebhookconfiguration \
        etcd-multicluster-member-operator-validating-webhook-configuration -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null || true)"
      fips="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-member-operator \
        logs deployment/etcd-multicluster-member-operator-controller-manager -c manager --tail=-1 2>/dev/null | grep -m1 -o 'FIPS 140-3 mode.*' || echo FIPS-LINE-MISSING)"
      echo "$c: storageclass=$sc ready=$rdy deployments=$n caBundle=${#cab} $fips"
    done
Expect: one line per data plane: `<plane>: storageclass=storageclass.storage.k8s.io/<class> ready=1/1 deployments=1 caBundle=<n> FIPS 140-3 mode {"enabled": true, ...}`
Success: every plane holds the `$MEMBER_STORAGE_CLASS` StorageClass (EKS Auto Mode ships none; a member placed later claims gp3), exactly one member-operator Deployment rolled out `1/1`, a non-zero CA bundle on the member webhook (it fails closed until the freshly rolled operator patches it — every Member write would be rejected), and the manager's own startup line reporting `"enabled": true`. A `FIPS-LINE-MISSING` means the log rotated since the verb ran, never that FIPS passed: re-run Step 8 (it restarts exactly so) and this step
On failure: stop — report the plane and the failing field
Idempotent: yes (read-only)

### Step 10: read back the control operator
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ] || [ -z "$c" ]; then
      echo "control-plane target is not the fleet's EKS control member - the control operator there is its own layer's (mco-rosa-launch part B, mco-rosa-verify); read-back skipped"
      exit 0
    fi
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-operator \
      get deployment etcd-multicluster-operator-controller-manager -o json \
      | jq -r '"ready=\(.status.readyReplicas)/\(.status.replicas) image=\(.spec.template.spec.containers[0].image)",
               "requests=\(.spec.template.spec.containers[0].resources.requests | tojson) limits=\(.spec.template.spec.containers[0].resources.limits // "none")",
               (.spec.template.spec.containers[0].args[] | select(test("^--(aws-|endpoint-port-range|max-concurrent-reconciles|dataplane-|max-members-per-node)")))'
    echo "deployments=$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get deployments -A --no-headers \
      -o custom-columns=NAME:.metadata.name 2>/dev/null | grep -cE '(etcd-multicluster-operator|quorum-(control|member)-operator)-controller-manager$' || true)"
    cab="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get validatingwebhookconfiguration \
      etcd-multicluster-operator-validating-webhook-configuration -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null || true)"
    echo "caBundle=${#cab}"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-operator \
      logs deployment/etcd-multicluster-operator-controller-manager -c manager --tail=-1 2>/dev/null \
      | grep -m1 -o 'FIPS 140-3 mode.*' || echo FIPS-LINE-MISSING
Expect: `ready=1/1 image=<ecr-registry>/<repo>@sha256:<digest>`, `requests={"cpu":"250m","memory":"256Mi"} limits=none`, the flag lines (`--aws-region=<region>`, `--aws-nlb-name=<fleet>-vip`, `--aws-nlb-vpc-id=vpc-...`, `--aws-nlb-subnets=<ids>`, `--endpoint-port-range=<range>`, `--aws-sts-role-arn=arn:aws:iam::<account>:role/<dp-admin-role>`, `--max-concurrent-reconciles=<n>`, `--dataplane-qps=50`, `--dataplane-burst=100`), `deployments=1`, `caBundle=<n>` and the FIPS line — or the single skip line on an external target
Success: the control operator runs `1/1` from the ECR digest (Step 3's `IMAGE_CONTROL_OPERATOR`) with the endpoint-tier flags (the NLB pool `$FLEET-vip` in the VIP VPC's private subnets, the port range defaulting to 2379-2428), the STS flag naming `$DP_ADMIN_ROLE`, the throughput flags, the 250m/256Mi-requests-no-limits posture and NO `--max-members-per-node` line; exactly one control-operator Deployment; a non-zero CA bundle; and a FIPS line reporting `"enabled": true` (a `FIPS-LINE-MISSING` means the log rotated: re-run Step 8, then this step)
On failure: stop — report the failing field and the operator's logs
Idempotent: yes (read-only)

### Step 11: register the Dataplane objects, flip them to STS and wait for Ready (dataplanes)
Command:
    scripts/aws/deploy.sh dataplanes
Expect: per data plane `[deploy.sh] ready: Dataplane <plane> Ready`, then `[deploy.sh] Dataplanes <planes> registered and Ready (STS auth, gp3 volume templates)`, then the static-identity retirement (`[sts.sh] <plane>: removed <kind> <name>` or `[sts.sh] <plane>: no <kind> <name>` per object, ending `[sts.sh] static control identity removed (<planes>)`) — or, on an external target, the single Dataplane skip line. A plane that never turns Ready ends `[deploy.sh] FAIL: timed out after 180s waiting for: Dataplane <plane> Ready`
Success: Step 12 reads every Dataplane back `Ready=True` on `spec.sts` with the gp3 claim template and no `kubeconfigSecret`. The verb applies the shared registry manifest only to CREATE a missing plane (re-applying it on an sts-flipped plane would re-add `kubeconfigSecret` next to `sts` and be rejected), stamps `aws/manifests/dataplane-volume-templates.yaml`, and swaps the auth profile with ONE JSON merge patch whose explicit `null` removes `kubeconfigSecret` while installing `sts`, so the exactly-one-of webhook always sees one profile
On failure: stop — a Dataplane that never reaches Ready means the control operator cannot reach the plane; report the plane and the control operator's assume-role errors from its logs
Idempotent: yes (patches are no-ops once converged; the decommission reports absent objects instead of failing)

### Step 12: read back the launched layer
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    for p in "${DATA_PLANES[@]}"; do
      echo "$p member-operator $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" -n etcd-multicluster-member-operator \
        get deployment etcd-multicluster-member-operator-controller-manager -o jsonpath='{.status.readyReplicas}/{.status.replicas}')"
    done
    if [ -n "${CONTROL_PLANE_CTX:-}" ] || [ -z "$c" ]; then
      echo "control-plane target is not the fleet's EKS control member - the control-operator and Dataplane rows are its own layer's (mco-rosa-verify); skipped"
      exit 0
    fi
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-operator \
      get deployment etcd-multicluster-operator-controller-manager \
      -o jsonpath='control-operator {.status.readyReplicas}/{.status.replicas}{"\n"}'
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get dataplanes -o json \
      | jq -r '.items[] | "\(.metadata.name) Ready=\([.status.conditions[]? | select(.type == "Ready") | .status][0]) sts=\(.spec.sts.clusterName // "-") kubeconfigSecret=\(.spec.kubeconfigSecret.name // "-") claims=\([.spec.volumeClaimTemplates[]? | "\(.name):\(.spec.storageClassName)"] | join(","))"'
Expect: one `<plane> member-operator 1/1` line per data plane, `control-operator 1/1`, and one `<plane> Ready=True sts=<fleet>-<plane> kubeconfigSecret=- claims=data:<class>` line per data plane — or, on an external target, the member lines plus the skip note
Success: every operator Deployment reports ready replicas equal to replicas, and every Dataplane reports `Ready=True` with `spec.sts.clusterName` = `$FLEET-<plane>`, no `kubeconfigSecret`, and the `data` claim template on `$MEMBER_STORAGE_CLASS`
On failure: stop
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown): fleet-reset

Destroys the fleet's whole CRD surface in the #57 order, which is
`deploy.sh fleet-reset`'s own: every EtcdCluster is deleted while the
CURRENT operators still run (their finalizers are the cleanup engine —
the operator-owned NLB listeners/target groups, the per-quorum
namespaces, the member PVCs) and any leftover Member is swept; then
both operators scale to 0 (a live reconciler would re-add what is
stripped); then the Fail-policy validating webhooks go (with no
endpoints they reject every finalizer strip and CRD delete); then the
trivially-complete Dataplane finalizers are stripped — a plane that
still hosts Members or member pods is a non-trivial evacuation and
FAILS the reset by name; then the CRDs go, waited with a bounded
timeout; then the residue sweep (a no-op when the order held). Nothing
is migrated, converted or patched: the build steps reinstall the API
surface from this branch.

### Step 13: print the reset plan (read-only — the confirm gate)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    [ -n "${CONTROL_PLANE_CTX:-}" ] || [ -n "$c" ] || { echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset"; exit 1; }
    echo "PLAN — the following will be deleted (control plane $cp_ctx):"
    echo "  EtcdClusters (every namespace — their finalizers retire the NLB listeners/target groups, the per-quorum namespaces and the member PVCs):"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A --no-headers 2>/dev/null | sed 's/^/    /' || echo "    (none)"
    for p in "${DATA_PLANES[@]}"; do
      echo "  Members on $p:"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get members -A --no-headers 2>/dev/null | sed 's/^/    /' || echo "    (none)"
    done
    echo "  Operators: both Deployments scaled to 0, AFTER the quorum deletion, BEFORE anything below"
    echo "  Validating webhook configurations: both operators' (Fail-policy)"
    echo "  Dataplane finalizers: stripped on every plane that hosts no Member and no member pod; a plane that still does FAILS the reset by name"
    echo "  CRDs: etcdclusters, members, dataplanes on every cluster (waited, bounded 600s each)"
    echo "  Residue: non-platform namespaces on the planes, member PVCs/PVs, available EBS volumes tagged kubernetes.io/created-for/pvc/name, the pool NLBs ($FLEET-vip-*)"
Expect: the plan text with the live object tables inline
Success: the plan names every object that will go — this is the reset's confirm gate: the operator reads this output before Step 14 runs (the verb prints the same plan but proceeds at once; its `--confirm-fleet-reset` flag is the scripted form of this gate)
On failure: stop
Idempotent: yes (read-only)

### Step 14: run the fleet reset
Command:
    scripts/aws/deploy.sh fleet-reset --confirm-fleet-reset
Expect: `[deploy.sh] fleet reset: enumerating the fleet's CRD surface (control plane <ctx>)`, the PLAN block, then `[deploy.sh] deleting every EtcdCluster while the current operators run (finalizers do the cleanup)` and `[deploy.sh] every EtcdCluster is gone` (or `no EtcdClusters on the fleet`), optional `sweeping leftover Members on <plane>`, `scaling the control operator to 0 (control plane <ctx>)`, `scaling the member operator to 0 (<plane>)` per plane, `validating webhook configurations deleted (operators at 0)`, `<plane>: plane empty — stripping Dataplane finalizers` per plane, `the three CRDs deleted (waited, bounded 600s each)`, `operators at 0, webhooks and CRDs gone; ...`, and last `[deploy.sh] no residue: the finalizers cleaned everything (the CRDs went last)` — or RESIDUE lines and `residue swept — the order was inverted somewhere; everything named above is gone`. Typically 5–15 min (the finalizers' cleanup, the scale-downs and the CRD waits are each bounded; a quorum-heavy fleet runs longer)
Success: Steps 15 and 16 read back the empty CRD surface and zero residue. The verb fails by name on a plane that still hosts Members or member pods (`deploy.sh` `strip_dataplane_finalizers`: `FAIL: fleet-reset: data plane <plane> still hosts ...`) and on a CRD a finalizer holds past 600 s (`delete_crds`: `FAIL: fleet-reset: CRD ... did not delete within 600s ...`) — never strip a finalizer by hand
On failure: escalate: `fleet-reset stopped at <the verb's FAIL line>` — a non-trivial plane needs its evacuation to finish (or an investigation), a stuck CRD needs its holding finalizer found; after that, re-run this step (an empty list deletes nothing; with the control-plane etcdclusters CRD already gone the verb takes its inverted-order branch and sweeps the residue only, so Step 15 must confirm the data planes' CRDs too)
Idempotent: yes (re-runnable; see On failure)

### Step 15: read back the empty CRD surface
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    echo "control $cp_ctx: control-operator replicas=$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n etcd-multicluster-operator \
      get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.spec.replicas}' 2>/dev/null || echo absent)"
    echo "control $cp_ctx: webhook=$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get validatingwebhookconfiguration \
      etcd-multicluster-operator-validating-webhook-configuration -o name 2>/dev/null || echo gone)"
    for crd in etcdclusters members dataplanes; do
      echo "control $cp_ctx: crd $crd $(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get crd "$crd.etcd-multicluster.managed.openshift.io" -o name 2>/dev/null || echo gone)"
    done
    for p in "${DATA_PLANES[@]}"; do
      echo "$p: member-operator replicas=$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" -n etcd-multicluster-member-operator \
        get deployment etcd-multicluster-member-operator-controller-manager -o jsonpath='{.spec.replicas}' 2>/dev/null || echo absent)"
      echo "$p: webhook=$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get validatingwebhookconfiguration \
        etcd-multicluster-member-operator-validating-webhook-configuration -o name 2>/dev/null || echo gone)"
      for crd in etcdclusters members dataplanes; do
        echo "$p: crd $crd $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get crd "$crd.etcd-multicluster.managed.openshift.io" -o name 2>/dev/null || echo gone)"
      done
    done
Expect: per cluster an operator `replicas=0` line, a `webhook=gone` line and three `crd <name> gone` lines
Success: both operators sit at 0 replicas, both webhook configurations are gone and no `etcd-multicluster.managed.openshift.io` CRD remains on any cluster — with the CRDs gone no EtcdCluster, Member or Dataplane can remain
On failure: stop — a CRD still listed on a data plane after an inverted-order re-run is a stuck reset: escalate: `fleet-reset left CRD <name> on <cluster>`
Idempotent: yes (read-only)

### Step 16: read back zero residue
Command:
    platform_ns='^(default|kube-system|kube-public|kube-node-lease|etcd-multicluster|etcd-multicluster-member-operator|etcd-multicluster-operator|cert-manager|eqo-e2e-client|eqo-multi-client|eqo-verify)$'
    for p in "${DATA_PLANES[@]}"; do
      echo "$p: quorum namespaces: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get namespaces --no-headers \
        -o custom-columns=NAME:.metadata.name 2>/dev/null | grep -Ev "$platform_ns" | paste -sd' ' - || true)"
      echo "$p: member PVCs: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get pvc -A -o name 2>/dev/null \
        | grep -E '/[A-Za-z0-9-]+-[A-Za-z0-9-]+-[ab]-data$' | paste -sd' ' - || true)"
      echo "$p: unbound PVs: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get pv --no-headers \
        -o custom-columns=NAME:.metadata.name,PHASE:.status.phase 2>/dev/null | grep -E ' (Available|Released|Failed)$' | paste -sd' ' - || true)"
    done
    echo "available member EBS volumes: $(aws ec2 describe-volumes --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
      --query "length(Volumes[?State=='available'])" --output text)"
    echo "pool NLBs: $(aws elbv2 describe-load-balancers --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].[LoadBalancerName,State.Code]" --output text | paste -sd' ' -)"
Expect: per data plane three lines with nothing after the colon, then `available member EBS volumes: 0` and `pool NLBs:` with nothing after it
Success: no non-platform namespace, no member-shaped claim and no unbound PV remains on any plane, no `available` EBS volume tagged by the CSI driver remains, and no `$FLEET-vip-*` NLB remains — the verb waited each namespace drain out; a PV, EBS volume or NLB still listed is a drain in flight
On failure: retry once (volume and NLB deletes drain asynchronously), then stop — report what is left
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step (build mode):

- Step 12: every data plane's member operator and the control
  operator report `ready == replicas`, and every Dataplane reports
  `Ready=True` on `spec.sts` with the gp3 claim template.
- Steps 9 + 10: both validating webhooks carry an injected CA bundle,
  exactly one operator Deployment runs per cluster, every manager's
  startup log reports `FIPS 140-3 mode` enabled, the control operator
  carries its endpoint-tier, STS and tuning flags, and every data
  plane holds the `$MEMBER_STORAGE_CLASS` StorageClass.
- Steps 5 + 7: cert-manager ready and the quorum namespace present on
  the control plane (EKS control member only).

In teardown mode, Step 15's empty CRD surface and Step 16's zero
residue are the verification.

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
  overlay the apply rejects, a read-back that disagrees with the
  verb's own log. Stop; report the step and the artifact.
- **flake** — rollout waits that lag, a node launch inside a Dataplane
  wait. Retry the step once, then stop.
- **environment blip** — credentials, every context timing out at
  once (the workstation's egress IP off the clusters' endpoint
  allowlist; see `mco-aws-eks-cluster`). The egress IP must stay on
  every cluster's allowlist through a teardown too, or fleet-reset
  strands half-deleted state.

## Blast radius

- Creates (build mode): cert-manager on the EKS control member, the
  quorum namespace there, the `$MEMBER_STORAGE_CLASS` StorageClass and
  the member operator per data plane, the control operator with its
  aws-nlb/sts/tuning patches, and the Dataplane objects — plus the
  kustomize overlays and patches under `state/aws-deploy/` (run
  state). `rbac` and `operators` re-converge the identity layer's own
  objects (`sts.sh up` and `mgmt-policy`, `lbc.sh mgmt-role` and
  `lbc.sh up`), never anything outside it.
- Deletes in build mode, by design and scoped: `dataplanes` retires the
  static control identity (`sts.sh decommission-static`: the
  `quorum-control` ServiceAccount, ClusterRole, binding and token
  Secret on each plane and the `<plane>-kubeconfig` Secrets on the EKS
  control member — absent objects are reported, not failed);
  `operators` prunes pre-rename operator objects (`prune_legacy_operators`
  — a no-op on this fleet) and drops a retired flag from the control
  operator's Deployment.
- Teardown (fleet-reset, Steps 13–16) destroys the fleet's whole CRD
  surface — every EtcdCluster, Member and Dataplane, the three CRDs,
  both operators (scaled to 0), both webhook configurations, and the
  residue — and NOTHING else: platform namespaces are enumerated and
  excluded, the EBS sweep touches only `available` volumes tagged
  `kubernetes.io/created-for/pvc/name`, and the NLB sweep only
  `$FLEET-vip-*`. It runs only in teardown mode.
- Never touches: the clusters, VPCs, TGW or ECR (other layers'
  scope), and any object outside the fleet's namespaces and CRDs.

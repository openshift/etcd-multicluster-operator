---
name: mco-rosa-verify
description: "Prove both OpenShift directions plus the cross-plane quorum end to end: the three acceptance pilots — rosa-one (1 member on the ROSA plane behind the external VIP, the composed operand index proven to serve both arches and nothing cordoned), rosa-b-three (3 members on the fleet's first three EKS planes behind the operator's own aws-nlb, failureDomain clusterZone so the founding skips the kubeconfigSecret plane), and rosa-cross-three (members on the ROSA plane AND EKS planes in one quorum — a filed residual unless CROSS_PLANE_OPERAND names a ref pullable on both plane types) — then the assertion battery (Dataplane/EtcdCluster conditions, member pods, PVCs, SCC posture, the NLB pool, placement) and consumer etcdctl endpoint-health probes through both endpoint tiers, polling probe pods by status.phase. CI equivalent: scripts/openshift/verify.sh."
---

# OpenShift verify layer (pilots + assertion battery)

Runs the acceptance pilots and the read-back battery for every
direction: **part A** — the ROSA member plane under the fleet's control
plane (quorum `rosa-one`: one member on the ROSA plane, external HAProxy
VIP endpoint), **part B** — the control operator on the ROSA control
side driving the EKS planes over real STS (quorum `rosa-b-three`: three
members on the fleet's first three EKS data planes, the operator's own
`aws-nlb` endpoint), and **the cross-plane proof** (quorum
`rosa-cross-three`: one quorum with members on the ROSA plane AND EKS
planes — the mixed fleet's headline, ADR-0047 L5). The pilots create
the quorums `mco-rosa-launch` left ready for; the battery then proves
the conditions, pods, volumes, SCC posture, placement, the NLB pool
and — as a consumer — `etcdctl endpoint health` through both endpoint
tiers.

**Targeting (#9 C3d — never the hydration pointer, which
`mco-rosa-launch` Step 13 leaves at the control record).** Part A's and
the cross-plane pilot's EtcdClusters land on the **control-plane
target** (the fleet's EKS control member, `CONTROL_PLANE_CTX`, or the
control record), part B's on the **control-side ROSA cluster** (the
standing binding's or the control record's), and every member-side act
(namespaces, pull secrets, the VIP) on the **member-side
cluster** (the dp record's, the active record's, or the standing
binding's). Each step derives its targets the way `mco-rosa-launch`'s
steps do; the CI verb does the same through `scripts/openshift/lib.sh`'s
`kcc`/`crc`/`rmc` seams.

**Placement is deliberate (#53, ADR-0048: founding is load-aware over
Ready Dataplanes with a NAME tie-break — the successor of #42 ND3'
pure name order; see `scripts/openshift/params.env`).** The ROSA
plane's name `dp0-rosa` sorts FIRST, so it wins the tie at equal load:
pilot A's single member founds onto it (its internal-registry image
resolves nowhere else — the phase-1 live ImagePullBackOff finding) and
the cross-plane pilot's three members found onto `dp0-rosa` plus the
two least-loaded EKS planes — whichever they are, read back from
`status.placement.current`, never assumed. Pilot B must NOT include
the ROSA plane (its ECR operand does not resolve there, and the
operator's NLB targets member POD IPs, which on ROSA's OVN pod network
are not routable from the NLB's VPC), so it excludes it by POLICY:
`failureDomain: clusterZone` admits only planes with reconciled zones,
and a kubeconfigSecret-profile Dataplane cannot report zones — the
founding deterministically skips the ROSA plane and takes the fleet's
zoned EKS planes (all three on the mixed fleet), each member in a
distinct zone. Phase 1 lands the same three planes (they are the only
sts Dataplanes there), so the pilot is one path across shapes and
stronger for the policy: its battery asserts `PlacementVerified`.

Two PoC-hardened mechanics live here and nowhere else: asserting that
the composed operand index serves BOTH arches on the member plane
instead of steering pods off arm64 workers (#71: the operand is the
composed amd64+arm64 index, so nothing is cordoned; teardown still
uncordons a list a pre-#71 run recorded), and polling probe pods by
`status.phase` (a short-lived etcdctl run completes before a Ready
condition could ever observe it). The cross-plane pilot adds a third,
its own recorded state: the node-SG ingress rules it opens (the
co-member peer path and the second external quorum's VIP port) are
written to `$AWS_STATE_DIR/rosa/pilot-c-sg` and revoked by
`mco-rosa-teardown` (a pilot-scoped act, recorded and reverted; the
network layer's own opening deliberately covers only the control VPC's
path).

The operand ref is pinned PER PLANE TYPE (#71 Rev 4): the composed index
is private (the fleet ECR and the ROSA internal registry hold copies of
one digest), so EKS-side pilots and probes use the ECR ref, ROSA-only
pilots and probes use the internal-registry mirror
(`ROSA_IMAGE_OPERAND`), and the cross-plane quorum — ROSA and EKS
members in ONE quorum, one `spec.image` — has no ref that resolves on
both: it is the filed RESIDUAL (it needs an ECR-token pull secret on
the ROSA consumers or a per-plane ref rewrite). The cross-plane steps
(17-22 and the battery's cross-plane group) therefore run only when
`CROSS_PLANE_OPERAND` names a ref the operator made pullable on both
plane types, and otherwise print a `RESIDUAL` line and skip.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- The control-plane target: `CONTROL_PLANE_CTX` (optional; an external
  control cluster's context in the caller's own kubeconfig). Unset
  means the shape's EKS control member, or the control record in
  hydrate mode.
- Shape values it relies on: `DATA_PLANES` (the first three carry
  `rosa-b-three`'s members, the first two the cross-plane pilot's
  beside the ROSA-plane member), `VPC_CIDR` (the co-member planes'
  /16s — the cross-plane peer ingress's scope), the quorum names
  `rosa-one` / `rosa-b-three` / `rosa-cross-three` and the VIP name
  `$FLEET-rosa-vip` (from `scripts/openshift/params.env`), the shared
  quorum namespace (`QUORUM_NAMESPACE` in `scripts/lib.sh`).
- State: consumes `$AWS_STATE_DIR/rosa/images.env` and
  `$AWS_STATE_DIR/rosa/puller-token` (`mco-rosa-images` — one run per
  cluster in the mixed fleet), `$AWS_STATE_DIR/images.env`
  (`mco-aws-registry`, the ECR operand ref for the members on EKS
  planes). Writes
  `$AWS_STATE_DIR/rosa/pilot-c-sg` (the cross-plane pilot's node-SG
  rules, revoked by `mco-rosa-teardown`).

## Preconditions

`mco-rosa-launch` has run for the shape: the member operator rolls on
the member-side cluster, the control operator on the control side, the
Dataplanes stand both directions, the VIP Deployment is up (Step 3
re-reads it), and cert-manager runs on BOTH ROSA clusters
(`mco-rosa-preflight` Step 7's check — the operators' admission
webhooks and the member certificate issuance need it; on created
clusters `mco-rosa-hydrate` Step 7 installs it before the operators,
so the hydrate path satisfies this precondition; a cluster
without it fails at the launch layer, never here). The fleet's planes
answer. A failed precondition stops the skill before the first apply.
The hydration pointer may sit anywhere (launch Step 13 leaves it at
the control record): every step derives its targets from the binding
and the records, never from the pointer — only the CI verb's
`deploy.sh vip` calls re-point it temporarily (lib.sh's
`with_member_pointer`).

## Procedure

Step numbers 0-16 keep their phase-1 meaning (pilot A 2-8, pilot B
9-10, the battery 11-12, the consumers 13-16); Steps 17-23 are the
cross-plane pilot — it runs on every shape with a member side under a
control-plane target (phase 1's included), not only the mixed fleet.
Each step's Command block is its OWN shell (the self-contained rule),
so every part-A step carries the part-A gate and every part-B step the
part-B gate — a gate's skip line ends ITS step only, and the other
part still runs. The gates:

- **part A (and the cross-plane pilot) applies** when a control member
  stands (`CONTROL_PLANE_CTX`, the EKS control member, or the control
  record) AND a member side exists that is not the control itself —
  the dp record, or the active record when it is not a lone control
  record.
- **part B applies** when a control side stands (the standing binding
  or the control record).
- The member side is the DP RECORD when one stands (`cluster-dp.env`),
  else the active record, else the standing binding.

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
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and every oc line prints a user name — the standing shape's context IS the binding, the mixed shape's records each answer with their recorded context (the control record `cluster-mgmt.env` and the member record `cluster-dp.env`; a record that does not answer means its cluster-admin session expired — re-login per `mco-rosa-create`'s On-failure, then re-run this step)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root; the standing shape also sources `scripts/openshift/site.env`)
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh` failing closed on the seven `ROSA_*` site-binding fields (their record-derived form)

### Step 1: prove the launch layer stands (both directions, on their own clusters)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"; crosa="$ROSA_CONTEXT"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env" 2>/dev/null || sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
      crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env" 2>/dev/null || echo "$mctx")"
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n etcd-multicluster-member-operator \
      get deployment etcd-multicluster-member-operator-controller-manager -o jsonpath='{.status.readyReplicas}'
    printf ' '
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n etcd-multicluster-operator \
      get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.status.readyReplicas}'
    printf '\n'
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" get dataplanes --no-headers | wc -l
    kubectl --kubeconfig "$ckcfg" --context "$cctx" get dataplane "$( [ -n "${ROSA_CLUSTER_ID:-}" ] && sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env || sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env )" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
    printf '\n'
Expect: `<member-ready> <control-ready>`, then a Dataplane count on the control side, then `True`
Success: both operators report `1` ready replica (the member operator on the MEMBER-side cluster, the control operator on the CONTROL side), the control side holds every fleet data plane's Dataplane (`${#DATA_PLANES[@]}` when the shape has an EKS control member or `CONTROL_PLANE_CTX` where `dp0-rosa` lives, or `${#DATA_PLANES[@]} + 1` on a mgmt-less shape where the control-side ROSA cluster is also the control-plane target carrying `dp0-rosa`), and the member plane's Dataplane is Ready on the control-plane target — the pilots have something to place members with
On failure: stop — run `mco-rosa-launch` first; report which read was short and on which cluster
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh` (its opening reads, through lib.sh's rmc/crc/kcc seams)

### Step 2: pilot A — assert the operand index serves both arches (nothing is cordoned)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    want="$(sed -n 's/^ECR_ETCD_IMAGE_V2=.*@//p' "$AWS_STATE_DIR/images.env")"
    pin="$(sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env")"
    repo="$(sed -n 's/^ETCD_IMAGE_REPO="\([^"]*\)".*/\1/p' scripts/lib.sh)"; repo="${repo##*/}"
    digest="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n eqo-openshift get imagestream "$repo" \
      -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}')"
    archs="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n eqo-openshift get imagestream "$repo" -o json \
      | jq -r '[.status.tags[]? | select(.tag == "main") | .items[0].dockerImageManifests[]?.architecture] | unique | join(" ")')"
    census="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get nodes -o json \
      | jq -r '[.items[] | select(.spec.unschedulable != true) | .status.nodeInfo.architecture] | group_by(.) | map("\(.[0]) x\(length)") | join(", ")')"
    echo "operand pin ${pin##*@}; ECR rung $want; imagestream $repo main $digest archs [${archs:-recorded-by-digest}]; schedulable workers: $census"
    [ "${pin##*@}" = "$want" ] && [ "$digest" = "$want" ] \
      && { [ -z "$archs" ] || { [[ " $archs " == *" amd64 "* ]] && [[ " $archs " == *" arm64 "* ]]; }; } \
      && echo "OPERAND-BOTH-ARCHES" || echo "OPERAND-NOT-COMPOSED"
Expect: one summary line naming the pinned digest, the ECR rung's digest, the imagestream's `main` digest and the arches it lists, and the schedulable worker census (nothing is cordoned), then `OPERAND-BOTH-ARCHES`
Success: the `ROSA_IMAGE_OPERAND` pin, the ECR rung and the imagestream's `main` tag name ONE digest — the composed index, whole — and where the cluster records the manifest list it lists BOTH `amd64` and `arm64` (a single-arch child would hash to a different digest). The operand is the composed amd64+arm64 index and the first-party images are multi-arch, so no worker is cordoned: a member or VIP pod lands on whichever arch the scheduler picks (the old arm64 cordon is retired, #71). `mco-rosa-teardown` still uncordons a `cordoned-nodes` list a pre-#71 run recorded
On failure: stop — `OPERAND-NOT-COMPOSED` means the internal-registry stream is not the composed index (a single-arch tag or a leftover of the retired origin-etcd mirror): re-run `mco-rosa-images` — its imagestream rule deletes and re-copies such a stream, never patches it
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its assert-both-arches check, through rmc)

### Step 3: pilot A — prove the VIP stands and read its address
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" \
      rollout status "deployment/$FLEET-rosa-vip" --timeout=60s
    vip_ip="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get node \
      "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get pod -l app="$FLEET-rosa-vip" \
        -o jsonpath='{.items[0].spec.nodeName}')" \
      -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
    echo "VIP at $vip_ip"
Expect: `deployment ... successfully rolled out`, then `VIP at <ip>`
Success: the VIP Deployment is available on the MEMBER-side cluster and its node's InternalIP prints — that IP is the external quorum's endpoint host AND a certificate SAN, declared at EtcdCluster creation in the next step (it cannot be patched in later)
On failure: stop — run `mco-rosa-launch` Steps 10–12 (the VIP group) first
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its `vip up` + read, through with_member_pointer)

### Step 4: pilot A — the member namespace and its pull secret
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" adm policy add-role-to-group system:image-puller \
      system:serviceaccounts -n eqo-openshift >/dev/null
    echo "eqo-openshift: system:image-puller granted to system:serviceaccounts"
Expect: `eqo-openshift: system:image-puller granted to system:serviceaccounts`
Success: every projected quorum namespace (`status.fleet.id`, ADR-0049) on the MEMBER-side cluster can pull the internal-registry operand via OpenShift's built-in default ServiceAccount dockercfg secret at first pod creation — without pre-creating an unlabelled namespace that ADR-0049's ownership check refuses to adopt
On failure: stop — report the oc error; a missing `eqo-openshift` namespace means `mco-rosa-images` did not run for the MEMBER cluster
Idempotent: yes (role binding converges)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its `system:serviceaccounts` image-puller grant on `rmc`)

### Step 5: pilot A — apply EtcdCluster rosa-one (external VIP) on the control-plane target
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    vip_ip="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get node \
      "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get pod -l app="$FLEET-rosa-vip" \
        -o jsonpath='{.items[0].spec.nodeName}')" \
      -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
    img="$(sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env")"
    dv="$(sed -n 's/^ETCD_DELIVERED_V2="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: EtcdCluster
    metadata:
      name: rosa-one
      namespace: $qns
      labels: {"eqo.io/openshift": "$plane"}
    spec:
      members: 1
      image: $img
      deliveredVersion: $dv
      endpoint:
        provider: external
        host: $vip_ip
    EOF
Expect: `etcdcluster.etcd-multicluster.managed.openshift.io/rosa-one created` (or `configured` or `unchanged`)
Success: the EtcdCluster stands on the CONTROL-PLANE TARGET with ONE member, the internal-registry operand and `provider: external` whose host is the VIP's node IP — the operator picks the quorum's PORT (published in `status.endpoint`; the VIP's first quorum takes the range's first port, 2379, which is exactly the port the network layer opened). Founding placement is load-aware with a name tie-break (#53, ADR-0048) and `$plane` (`dp0-rosa`) sorts before the fleet's dp1..dpN, so it wins the tie at load 0 and the member lands on the ROSA plane — load-bearing: the internal-registry image ref resolves nowhere else (found live 2026-11-26 when placement took dp1 and the member sat in ImagePullBackOff)
On failure: stop — report the apply error
Idempotent: yes (apply converges)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its EtcdCluster apply, through kcc)

### Step 6: pilot A — wait for QuorumHealthy
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" \
      wait --for=condition=QuorumHealthy etcdcluster/rosa-one --timeout=900s
Expect: `etcdcluster.etcd-multicluster.managed.openshift.io/rosa-one condition met` (the member pod schedules, its PVC binds and the quorum forms; minutes on a cold node)
Success: the condition is met — one member Running on the ROSA plane, placed by the control-plane target's operator through the kubeconfigSecret Dataplane
On failure: stop — read `kubectl ... -n "$qns" describe etcdcluster rosa-one` and the member pod's events on the member cluster (`oc ... -n rosa-one get pods`); a pending member on an arm64 node means the operand index does not serve arm64 on that plane — re-run Step 2 (it asserts the index serves both arches), then `mco-rosa-images` if it reports `OPERAND-NOT-COMPOSED`
Idempotent: yes (the wait re-reads the condition)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its QuorumHealthy wait)

### Step 7: pilot A — sync the VIP config to the live quorum
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    cm="$FLEET-rosa-vip-cfg"
    sections=""
    while IFS=$'\t' read -r name_ port endpoints; do
      [ -n "$name_" ] || continue
      sections+="frontend $name_$port"$'\n'"  bind *:$port"$'\n'"  default_backend $name_$port"$'\n'
      sections+="backend $name_$port"$'\n'
      for host in $endpoints; do
        sections+="  server member-$(echo "${host#https://}" | tr '.:' '--') ${host#https://} check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions"$'\n'
      done
    done < <(kubectl --kubeconfig "$ckcfg" --context "$cctx" get etcdclusters -A -o json 2>/dev/null | jq -r '
      .items[]
      | select((.metadata.deletionTimestamp // null) == null)
      | select((.spec.endpoint.host // "") != "")
      | select((.status.endpoint // "") != "")
      | select(((.status.endpoints // []) | length) > 0)
      | [ ((.metadata.namespace + "-" + .metadata.name) | gsub("[^A-Za-z0-9_-]"; "_")),
          (.status.endpoint | sub("^.*:"; "")),
          ((.status.endpoints // []) | join(" ")) ]
      | @tsv')
    if [ -z "$sections" ]; then
      echo "VIP sync: no quorum with endpoints yet — nothing to render"
    else
      sed '/__SECTIONS__/d' kind/vip/haproxy.cfg.tpl > "$AWS_STATE_DIR/rosa/haproxy.cfg"
      printf '%s' "$sections" >> "$AWS_STATE_DIR/rosa/haproxy.cfg"
      oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" create configmap "$cm" \
        --from-file=haproxy.cfg="$AWS_STATE_DIR/rosa/haproxy.cfg" \
        --dry-run=client -o yaml | oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" apply -f - >/dev/null
      echo "VIP sync: config rendered"
    fi
Expect: `VIP sync: config rendered` (or the nothing-to-render line before the quorum publishes endpoints)
Success: the ConfigMap now carries one frontend/backend pair per live quorum on the CONTROL-PLANE TARGET that declares an external endpoint — the bind port is the one the operator published in `status.endpoint`, the backends are its `status.endpoints`; the VIP pod's watch loop hot-reloads it (`haproxy -sf`), so no pod restart is involved, and the `__SECTIONS__` placeholder line is REPLACED (a literal placeholder left in place makes `haproxy -c` reject the whole config and the reload silently never happens). The inventory reads the control-plane target and the ConfigMap lands on the MEMBER-side cluster — the two ends of the external tier
On failure: stop — report the jq read and whether `status.endpoint` was empty (the quorum not yet EndpointReady is the Step 8 precondition, not a sync failure)
Idempotent: yes (the render is re-derived from live state; the apply converges)
CI equivalent: `scripts/openshift/deploy.sh vip sync` (invoked by `verify.sh pilot-a` through with_member_pointer — the verb reads the quorum inventory through kcc and applies through the ACTIVE record, hence the member pointer)

### Step 8: pilot A — wait for EndpointReady
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" \
      wait --for=condition=EndpointReady etcdcluster/rosa-one --timeout=300s
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" \
      get etcdcluster rosa-one -o jsonpath='{.status.endpoint}'
    printf '\n'
Expect: `... condition met`, then the published consumer URL (`https://<vip-ip>:<port>`)
Success: the quorum's consumer endpoint is published and the VIP is answering on it — part A green (the operator health-probes the VIP FROM the control plane, cross-VPC on the port the network layer opened from the control VPC)
On failure: stop — re-run Step 7 (the sync must land before the condition can flip), then stop if it still fails
Idempotent: yes (the wait re-reads the condition)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its EndpointReady wait)

### Step 9: pilot B — apply EtcdCluster rosa-b-three (aws-nlb, clusterZone) on the control side
Command:
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    img="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    dv="$(sed -n 's/^ETCD_DELIVERED_V2="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" create namespace "$qns" >/dev/null 2>&1 || true
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" label namespace "$qns" --overwrite eqo.io/openshift="$plane" >/dev/null
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: EtcdCluster
    metadata:
      name: rosa-b-three
      namespace: $qns
      labels: {"eqo.io/openshift": "$plane"}
    spec:
      members: 3
      image: $img
      deliveredVersion: $dv
      failureDomain: clusterZone
      endpoint:
        provider: aws-nlb
    EOF
Expect: `etcdcluster.etcd-multicluster.managed.openshift.io/rosa-b-three created` (or `configured` or `unchanged`)
Success: the EtcdCluster stands on the CONTROL side with THREE members, the ECR operand ref and `failureDomain: clusterZone` — the load-bearing re-scope for the mixed fleet (#9 C3d): under one control plane carrying the whole plane set, a default-policy founding would take the ROSA plane (it wins the load-aware tie-break, #53) plus two EKS planes, and the ROSA-plane member could neither pull the ECR operand (ROSA nodes have no ECR credentials) nor be fronted by the operator's NLB (aws-nlb targets member POD IPs, not routable from the NLB's VPC on ROSA's OVN pod network). clusterZone excludes it by product rule: the founding selector admits only planes with reconciled zones and a kubeconfigSecret-profile Dataplane cannot report zones, so placement deterministically skips the ROSA plane and takes the fleet's zoned EKS planes (all three on the mixed fleet), each member in a distinct zone. `provider: aws-nlb` with no host and no port: the operator assigns the slot in its OWN pool `$FLEET-rosa-vip`
On failure: stop — report the apply error
Idempotent: yes (apply converges; the failureDomain field is immutable after creation — a shape change is a delete-and-recreate, teardown mode)
CI equivalent: `scripts/openshift/verify.sh pilot-b` (its EtcdCluster apply, through crc)

### Step 10: pilot B — wait for QuorumHealthy and EndpointReady
Command:
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" \
      wait --for=condition=QuorumHealthy etcdcluster/rosa-b-three --timeout=1800s
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" \
      wait --for=condition=EndpointReady etcdcluster/rosa-b-three --timeout=900s
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" \
      get etcdcluster rosa-b-three -o jsonpath='{.status.endpoint}'
    printf '\n'
Expect: both `condition met` lines, then the published NLB consumer URL (the FIRST aws-nlb quorum creates the NLB, 2–5 minutes, before targets register; a clusterZone member can additionally wait on a node launch in its chosen zone — about three minutes each, in parallel; bounded: 1800 s + 900 s)
Success: the three-member quorum is healthy behind the control operator's own NLB and the consumer endpoint is published — part B green; the placement's distinct zones are proved by `PlacementVerified` in Step 12's battery
On failure: stop — read `oc ... -n "$qns" describe etcdcluster rosa-b-three` and the control operator's logs; an NLB/target-group error names the role's rosa-nlb policy scope (identity layer); a placement refusal names the zone reason (the founding selector's own message)
Idempotent: yes (the waits re-read the conditions)
CI equivalent: `scripts/openshift/verify.sh pilot-b` (its waits, through crc)

### Step 11: battery — part A assertions (the ROSA member plane)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    qa_member="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-one \
      -o jsonpath='{.status.placement.current[0].member}')"
    qa_fid="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-one \
      -o jsonpath='{.status.fleet.id}')"
    echo "member placed for rosa-one: $qa_member (fleet.id=$qa_fid)"
    pass=0; failn=0
    if kubectl --kubeconfig "$ckcfg" --context "$cctx" wait --for=condition=Ready "dataplane/$plane" --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: Dataplane $plane Ready on the control-plane target"; fi
    if kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" wait --for=condition=QuorumHealthy etcdcluster/rosa-one --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-one QuorumHealthy"; fi
    if kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" wait --for=condition=EndpointReady etcdcluster/rosa-one --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-one EndpointReady"; fi
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qa_fid" get pod "$qa_member" -o jsonpath='{.status.phase}')" = Running ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member pod Running on the member plane"; fi
    ann="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qa_fid" get pod "$qa_member" -o jsonpath='{.metadata.annotations.openshift\.io/scc}')"
    case "$ann" in privileged|anyuid|hostnetwork|hostnetwork-v2) failn=$((failn+1)); echo "FAIL: member pod admitted under $ann (want restricted-v2)" ;; *) pass=$((pass+1)) ;; esac
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qa_fid" get pvc "$qa_member-data" -o jsonpath='{.status.phase}')" = Bound ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member data PVC Bound"; fi
    if oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qa_fid" get pod "$qa_member" -o json \
        | jq -e '.spec.volumes[]? | select(.name=="data") | has("hostPath") | not' >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member pod has no hostPath data volume"; fi
    if [ -n "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qa_fid" get member "$qa_member" -o jsonpath='{.spec.advertisement.address}')" ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member advertisement adopted"; fi
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qa_fid" get svc "$qa_member" -o jsonpath='{.spec.externalTrafficPolicy}')" = Local ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member Service externalTrafficPolicy Local"; fi
    if [ -n "$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-one -o jsonpath='{.status.endpoint}')" ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: consumer URL published"; fi
    echo "part A: $pass passed, $failn failed"
Expect: the placed member's name, then `part A: 10 passed, 0 failed`
Success: all ten part-A assertions hold — in particular the member pod admitted under the DEFAULT restricted-v2 SCC (no custom SCC, no anyuid: the PVC-backed member carries no securityContext and needs none on OpenShift), its data on a Bound gp3-csi PVC with no hostPath volume, and the member's NAME read from `status.placement.current` (a member's name is not its plane — ND11, ADR-0039)
On failure: stop — each `FAIL` line names its assertion; report the lines and the member name
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh verify` (its part A group)

### Step 12: battery — part B assertions (control on the ROSA side, members on EKS planes)
Command:
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    qb_fid="$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get etcdcluster rosa-b-three -o jsonpath='{.status.fleet.id}')"
    pass=0; failn=0
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n etcd-multicluster-operator \
        get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.status.readyReplicas}')" = 1 ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: control-operator Running on the control side"; fi
    for dp in $(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get etcdcluster rosa-b-three \
        -o jsonpath='{range .status.placement.current[*]}{.name}{"\n"}{end}'); do
      m="$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get etcdcluster rosa-b-three \
        -o jsonpath="{.status.placement.current[?(@.name==\"$dp\")].member}")"
      if oc --kubeconfig "$HOME/.kube/config" --context "$crosa" wait --for=condition=Ready "dataplane/$dp" --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: Dataplane $dp Ready on the control side"; fi
      if [ "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$qb_fid" get pod "$m" -o jsonpath='{.status.phase}')" = Running ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: $dp member pod Running"; fi
      if [ "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$qb_fid" get pvc "$m-data" -o jsonpath='{.status.phase}')" = Bound ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: $dp member data PVC Bound"; fi
    done
    if oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" wait --for=condition=QuorumHealthy etcdcluster/rosa-b-three --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-b-three QuorumHealthy"; fi
    if oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" wait --for=condition=EndpointReady etcdcluster/rosa-b-three --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-b-three EndpointReady"; fi
    if oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" wait --for=condition=PlacementVerified etcdcluster/rosa-b-three --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-b-three PlacementVerified (clusterZone)"; fi
    if aws elbv2 describe-load-balancers --profile "$AWS_PROFILE" --region "$AWS_REGION" --names "$FLEET-rosa-vip-0" \
        --query 'LoadBalancers[0].LoadBalancerArn' --output text | grep -q arn; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: pool NLB $FLEET-rosa-vip-0 exists"; fi
    echo "part B: $pass passed, $failn failed"
Expect: `part B: 14 passed, 0 failed`
Success: all fourteen part-B assertions hold — the control operator runs on the control side, each of the fleet's EKS planes (all three on the mixed fleet, the only zoned ones) carries a Running member on a Bound `$MEMBER_STORAGE_CLASS` PVC (member NAMES read from the control operator's own `status.placement.current`), the quorum conditions hold, `PlacementVerified` proves the clusterZone policy (each member in a distinct availability zone of its plane), and the operator's OWN pool NLB `$FLEET-rosa-vip-0` exists (distinct from the fleet's — two operators must not co-own one NLB)
On failure: stop — each `FAIL` line names its assertion and plane; report the lines
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh verify` (its part B group)

### Step 13: consumer A — etcdctl through the VIP (control plane → member plane)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    ep="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-one -o jsonpath='{.status.endpoint}')"
    secret="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-one -o jsonpath='{.status.clientSecretName}')"
    if [ "$ckcfg" = "$AWS_STATE_DIR/kubeconfig" ]; then
      img="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    else
      img="$(sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env")"
    fi
    kubectl --kubeconfig "$ckcfg" --context "$cctx" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata:
      name: etcdctl-check-a
      namespace: $qns
      labels: {"eqo.io/openshift": "$plane"}
    spec:
      restartPolicy: Never
      containers:
      - name: etcdctl
        image: $img
        command: [/usr/bin/etcdctl]
        args: ["--endpoints=$ep", "--cacert=/etc/etcd-client/ca.crt",
               "--cert=/etc/etcd-client/tls.crt", "--key=/etc/etcd-client/tls.key",
               "endpoint", "health", "--cluster"]
        volumeMounts:
        - {name: client, mountPath: /etc/etcd-client, readOnly: true}
      volumes:
      - name: client
        secret: {secretName: $secret}
    EOF
Expect: `pod/etcdctl-check-a created` — NOT `pod/etcdctl-check-a unchanged`: an unchanged pod is a PREVIOUS run's completed probe whose logs would be stale (the CI verb deletes the probe pod before and after; the control guard reserves pod deletes for teardown mode, so this skill uses the apply's own `created` line as the staleness tripwire and `mco-rosa-teardown` reaps the completed pod)
Success: the apply prints `created`, so the pod is THIS run's probe, mounting the quorum's client secret on the control-plane target; its image resolves there by target type — the ECR operand on the fleet's EKS control member, the internal-registry copy of the SAME composed-index digest (`ROSA_IMAGE_OPERAND`) on an external or ROSA control target (the index is private since #71 Rev 4, so there is no public ref to fall back to)
On failure: stop — a collision with a previous run's completed `etcdctl-check` pod means the teardown's reap step did not run; run `mco-rosa-teardown`'s probe-reap step (teardown mode) or delete the pod by hand, then re-run this step
Idempotent: no (each run needs a fresh pod; the completed pod is inert — restartPolicy Never holds no node — until reaped)
CI equivalent: `scripts/openshift/verify.sh verify` (its part A consumer probe)

### Step 14: consumer A — read the health verdict (poll by phase)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "part A skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    phase=""
    for i in $(seq 1 200); do
      phase="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get pod etcdctl-check-a \
        -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      case "$phase" in
        Succeeded|Failed) break ;;
        Running)
          if [ "$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get pod etcdctl-check-a \
            -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; then sleep 3; break; fi ;;
      esac
      sleep 3
    done
    echo "phase=$phase"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" logs pod/etcdctl-check-a
Expect: `phase=Succeeded` (or `Running` with the container ready), then one `... is healthy` line per endpoint (bounded: 200 tries x 3s — a first-time image pull can take minutes on a cold node)
Success: the probe settled by PHASE (never the Ready condition: a short-lived etcdctl run completes before `--for=condition=Ready` could observe it) and its log ends with the endpoint healthy through the VIP — the control plane → member-plane consumer path, mTLS and all
On failure: stop — a `Failed` phase or an unhealthy verdict: print the pod's logs (the command already does) and report; a probe that never settled within the budget reports `phase=` empty
Idempotent: yes (read-only against this run's pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its phase-poll + logs)

### Step 15: consumer B — etcdctl through the NLB (control side → EKS planes)
Command:
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$crosa" whoami --token="$token" >/dev/null 2>&1; then
      token="$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n eqo-openshift create token eqo-puller --duration=2160h)"
    fi
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" patch serviceaccount default \
      -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    ep="$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get etcdcluster rosa-b-three -o jsonpath='{.status.endpoint}')"
    secret="$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get etcdcluster rosa-b-three -o jsonpath='{.status.clientSecretName}')"
    img="$(sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env")"
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata:
      name: etcdctl-check-b
      namespace: $qns
      labels: {"eqo.io/openshift": "$plane"}
    spec:
      restartPolicy: Never
      containers:
      - name: etcdctl
        image: $img
        command: [/usr/bin/etcdctl]
        args: ["--endpoints=$ep", "--cacert=/etc/etcd-client/ca.crt",
               "--cert=/etc/etcd-client/tls.crt", "--key=/etc/etcd-client/tls.key",
               "endpoint", "health", "--cluster"]
        volumeMounts:
        - {name: client, mountPath: /etc/etcd-client, readOnly: true}
      volumes:
      - name: client
        secret: {secretName: $secret}
    EOF
Expect: `pod/etcdctl-check-b created` — the same staleness rule as Step 13 (the control-side probe is a different pod from the control-plane target's, same fixed name on its own cluster)
Success: the apply prints `created` — the probe runs on the CONTROL-side ROSA cluster (internal-registry operand, pull secret re-linked idempotently first with the token verify-and-mint against THAT cluster, exactly as the CI verb does) and mounts the rosa-b-three client secret
On failure: stop — same collision rule as Step 13, on the control-side cluster this time
Idempotent: no (each run needs a fresh pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its part B consumer probe)

### Step 16: consumer B — read the health verdict (poll by phase)
Command:
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    phase=""
    for i in $(seq 1 200); do
      phase="$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get pod etcdctl-check-b \
        -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      case "$phase" in
        Succeeded|Failed) break ;;
        Running)
          if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get pod etcdctl-check-b \
            -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; then sleep 3; break; fi ;;
      esac
      sleep 3
    done
    echo "phase=$phase"
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" logs pod/etcdctl-check-b
Expect: `phase=Succeeded` (or `Running` with the container ready), then one `... is healthy` line per endpoint (bounded: 200 tries x 3s)
Success: the probe settled by phase and its log ends with every endpoint healthy through the operator's NLB — the control side → EKS planes consumer path over real STS
On failure: stop — same evidence rule as Step 14
Idempotent: yes (read-only against this run's pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its phase-poll + logs)

### Step 17: cross-plane pilot — the co-member peer ingress (recorded for teardown)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      sg="$ROSA_NODE_SG"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      sg="$(sed -n 's/^ROSA_NODE_SG=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      sg="$(sed -n 's/^ROSA_NODE_SG=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    mkdir -p "$AWS_STATE_DIR/rosa"
    : > "$AWS_STATE_DIR/rosa/pilot-c-sg"
    for dp in "${DATA_PLANES[@]}"; do
      cidr="${VPC_CIDR[$dp]}"
      if aws ec2 describe-security-groups --profile "$AWS_PROFILE" --region "$AWS_REGION" --group-ids "$sg" --output json \
          | jq -e --arg c "$cidr" --arg p "30000-32767" \
            '.SecurityGroups[0].IpPermissions[] | select(.FromPort==($p|split("-")[0]|tonumber) and .ToPort==($p|split("-")[-1]|tonumber)) | .IpRanges[] | select(.CidrIp==$c)' >/dev/null; then
        echo "$dp: peer ingress from $cidr already allows tcp/30000-32767"
      else
        aws ec2 authorize-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --group-id "$sg" --protocol tcp --port 30000-32767 --cidr "$cidr" >/dev/null
        echo "$dp: peer ingress $sg tcp/30000-32767 from $cidr"
      fi
      printf 'peer %s 30000-32767 %s\n' "$sg" "$cidr" >> "$AWS_STATE_DIR/rosa/pilot-c-sg"
    done
    echo "peer ingress recorded in $AWS_STATE_DIR/rosa/pilot-c-sg"
Expect: one `peer ingress` (or `already allows`) line per EKS data plane, then the recorded line
Success: the MEMBER plane's node SG admits the member NodePort range from EVERY EKS plane's VPC CIDR — not just the two the cross-plane quorum ends up on: load-aware selection (#53) picks the two least-loaded EKS planes at founding (pilot B already placed one member on each), and the SG must be open before the quorum forms — which planes host its co-members is only known afterwards. The co-members' node-SNAT'd peer dials arrive at the ROSA member's advertised node IP (ADR-0041's cross-plane address model: cross-plane peers arrive SNAT'd to the dialing node's IP). The network layer's own node-SG opening deliberately covers only the CONTROL VPC's path (consumers and the control operator), so the co-member path is this pilot's own: recorded in `$AWS_STATE_DIR/rosa/pilot-c-sg` (the exact triples) and revoked by `mco-rosa-teardown` — a pilot-scoped act, recorded and reverted. The reverse direction needs nothing: the EKS planes' cluster SGs already admit the whole NodePort range from `FLEET_SUMMARY_CIDR`
On failure: stop — report the authorize error; never widen the CIDR set beyond the co-member planes' own /16s
Idempotent: yes (an existing exact rule is skipped; the record file is rebuilt, never appended)
CI equivalent: `scripts/openshift/verify.sh pilot-c` (its peer-ingress loop)

### Step 18: cross-plane pilot — apply EtcdCluster rosa-cross-three (CROSS_PLANE_OPERAND, external VIP)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    vip_ip="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get node \
      "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get pod -l app="$FLEET-rosa-vip" \
        -o jsonpath='{.items[0].spec.nodeName}')" \
      -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
    img="$CROSS_PLANE_OPERAND"
    dv="$(sed -n 's/^ETCD_DELIVERED_V2="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: EtcdCluster
    metadata:
      name: rosa-cross-three
      namespace: $qns
      labels: {"eqo.io/openshift": "$plane"}
    spec:
      members: 3
      image: $img
      deliveredVersion: $dv
      endpoint:
        provider: external
        host: $vip_ip
    EOF
Expect: `etcdcluster.etcd-multicluster.managed.openshift.io/rosa-cross-three created` (or `configured` or `unchanged`)
Success: the EtcdCluster stands on the CONTROL-PLANE TARGET with THREE members under the DEFAULT cluster policy — the founding is the ROSA plane (`dp0-rosa`, which wins the load-aware tie-break at equal load, #53) plus the two least-loaded EKS planes, read back from `status.placement.current`: one quorum with members on BOTH plane types. The single `spec.image` is `CROSS_PLANE_OPERAND` — a digest-pinned ref the operator has made pullable on BOTH plane types (the composed index is private since #71 Rev 4: ROSA nodes have no ECR credentials and EKS nodes cannot resolve the ROSA internal registry, so whoever supplies this ref owns the ECR-token pull secret or per-plane rewrite that makes it resolve — this skill never fakes one), and the `@sha256` form satisfies the EtcdCluster CRD's digest-pin CEL (#44 OD-2). The endpoint is the member cluster's external VIP (never the operator's NLB — aws-nlb targets member POD IPs, not routable from the NLB's VPC on ROSA's OVN pod network)
On failure: stop — report the apply error; a CEL rejection of the image means the ref is not digest-pinned (re-read the ladder digest from scripts/lib.sh, never hand-type it)
Idempotent: yes (apply converges)
CI equivalent: `scripts/openshift/verify.sh pilot-c` (its EtcdCluster apply, through kcc)

### Step 19: cross-plane pilot — QuorumHealthy, then the VIP port ingress
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      sg="$ROSA_NODE_SG"
    else
      sg="$(sed -n 's/^ROSA_NODE_SG=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env" 2>/dev/null || sed -n 's/^ROSA_NODE_SG=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -n "$c" ]; then cidr="${VPC_CIDR[$c]}"; else cidr="$(sed -n 's/^ROSA_MGMT_CIDR=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" \
      wait --for=condition=QuorumHealthy etcdcluster/rosa-cross-three --timeout=1800s
    ep="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" \
      get etcdcluster rosa-cross-three -o jsonpath='{.status.endpoint}')"
    port="${ep##*:}"
    echo "endpoint $ep (VIP port $port)"
    if aws ec2 describe-security-groups --profile "$AWS_PROFILE" --region "$AWS_REGION" --group-ids "$sg" --output json \
        | jq -e --arg c "$cidr" --arg p "$port" \
          '.SecurityGroups[0].IpPermissions[] | select(.FromPort==($p|tonumber) and .ToPort==($p|tonumber)) | .IpRanges[] | select(.CidrIp==$c)' >/dev/null; then
      echo "VIP port $port from the control VPC already allowed"
    else
      aws ec2 authorize-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --group-id "$sg" --protocol tcp --port "$port" --cidr "$cidr" >/dev/null
      echo "VIP port ingress: $sg tcp/$port from $cidr (the control VPC)"
    fi
    printf 'vip %s %s %s\n' "$sg" "$port" "$cidr" >> "$AWS_STATE_DIR/rosa/pilot-c-sg"
Expect: `... condition met` (the three members form raft ACROSS the planes over the Step 17 peer ingress; minutes — cold pulls and node launches), then `endpoint <url> (VIP port <port>)`, then one VIP-port ingress line
Success: the cross-plane quorum is healthy and the operator has published the consumer URL — the VIP port for this SECOND external quorum is then admitted into the member plane's node SG from the CONTROL VPC: the operator health-probes the VIP FROM the control plane (EndpointReady's own gate) and the network layer opened only the FIRST external quorum's port (2379), so this port is the pilot's own, recorded beside the peer rules and revoked by teardown. The scope is the control VPC's /16 — which VPC plays control follows the shape (the EKS control member's `VPC_CIDR[mgmt]`, the control record's `ROSA_MGMT_CIDR`), never a literal
On failure: stop — a QuorumHealthy timeout with a placement refusal names the missing planes; an ImagePullBackOff on a member means `CROSS_PLANE_OPERAND` does not resolve on that member's plane type (the filed residual's mechanism is missing there); an empty `status.endpoint` means the operator has not published the URL yet — wait, never guess the port
Idempotent: yes (the wait re-reads the condition; an existing exact rule is skipped)
CI equivalent: `scripts/openshift/verify.sh pilot-c` (its QuorumHealthy wait + VIP-port ingress)

### Step 20: cross-plane pilot — sync the VIP and wait for EndpointReady
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    cm="$FLEET-rosa-vip-cfg"
    sections=""
    while IFS=$'\t' read -r name_ port endpoints; do
      [ -n "$name_" ] || continue
      sections+="frontend $name_$port"$'\n'"  bind *:$port"$'\n'"  default_backend $name_$port"$'\n'
      sections+="backend $name_$port"$'\n'
      for host in $endpoints; do
        sections+="  server member-$(echo "${host#https://}" | tr '.:' '--') ${host#https://} check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions"$'\n'
      done
    done < <(kubectl --kubeconfig "$ckcfg" --context "$cctx" get etcdclusters -A -o json 2>/dev/null | jq -r '
      .items[]
      | select((.metadata.deletionTimestamp // null) == null)
      | select((.spec.endpoint.host // "") != "")
      | select((.status.endpoint // "") != "")
      | select(((.status.endpoints // []) | length) > 0)
      | [ ((.metadata.namespace + "-" + .metadata.name) | gsub("[^A-Za-z0-9_-]"; "_")),
          (.status.endpoint | sub("^.*:"; "")),
          ((.status.endpoints // []) | join(" ")) ]
      | @tsv')
    if [ -n "$sections" ]; then
      sed '/__SECTIONS__/d' kind/vip/haproxy.cfg.tpl > "$AWS_STATE_DIR/rosa/haproxy.cfg"
      printf '%s' "$sections" >> "$AWS_STATE_DIR/rosa/haproxy.cfg"
      oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" create configmap "$cm" \
        --from-file=haproxy.cfg="$AWS_STATE_DIR/rosa/haproxy.cfg" \
        --dry-run=client -o yaml | oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" apply -f - >/dev/null
      echo "VIP sync: config rendered"
    fi
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" \
      wait --for=condition=EndpointReady etcdcluster/rosa-cross-three --timeout=900s
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" \
      get etcdcluster rosa-cross-three -o jsonpath='{.status.endpoint}'
    printf '\n'
Expect: `VIP sync: config rendered`, then `... condition met`, then the published consumer URL
Success: the VIP now carries this quorum's frontend/backend pair too — the backends span BOTH plane types (the ROSA member's node IP:NodePort in-cluster, the EKS members' node IPs over the TGW, admitted by the fleet's own cluster-SG convention from `FLEET_SUMMARY_CIDR`) — and the operator's health probe through the Step 19 port ingress flips EndpointReady — the cross-plane pilot green
On failure: stop — re-run this step (the render and the probe both retry); a probe that never succeeds means the port ingress's CIDR is not the VPC the control operator's traffic actually sources from — report the rule and the operator's logs
Idempotent: yes (the render is re-derived; the wait re-reads the condition)
CI equivalent: `scripts/openshift/verify.sh pilot-c` (its vip sync + EndpointReady wait)

### Step 21: battery — cross-plane assertions (one quorum, both plane types)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    pass=0; failn=0
    if kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" wait --for=condition=QuorumHealthy etcdcluster/rosa-cross-three --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-cross-three QuorumHealthy"; fi
    if kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" wait --for=condition=EndpointReady etcdcluster/rosa-cross-three --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-cross-three EndpointReady"; fi
    qc_member="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-cross-three \
      -o jsonpath="{.status.placement.current[?(@.name==\"$plane\")].member}")"
    qc_fid="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-cross-three \
      -o jsonpath='{.status.fleet.id}')"
    if [ -n "$qc_member" ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member placed on the ROSA plane ($plane)"; fi
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qc_fid" get pod "$qc_member" -o jsonpath='{.status.phase}')" = Running ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: ROSA-plane member pod Running"; fi
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qc_fid" get pvc "$qc_member-data" -o jsonpath='{.status.phase}')" = Bound ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: ROSA-plane member data PVC Bound"; fi
    for dp in $(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-cross-three \
        -o jsonpath='{range .status.placement.current[*]}{.name}{"\n"}{end}' | grep -vx "$plane"); do
      m="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-cross-three \
        -o jsonpath="{.status.placement.current[?(@.name==\"$dp\")].member}")"
      if [ -n "$m" ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: $dp member placed (the load-aware founding set)"; fi
      if [ "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$qc_fid" get pod "$m" -o jsonpath='{.status.phase}')" = Running ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: $dp member pod Running"; fi
      if [ "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$qc_fid" get pvc "$m-data" -o jsonpath='{.status.phase}')" = Bound ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: $dp member data PVC Bound"; fi
    done
    echo "cross-plane: $pass passed, $failn failed"
Expect: `cross-plane: 11 passed, 0 failed`
Success: all eleven cross-plane assertions hold — the quorum conditions on the control-plane target, a member placed AND Running AND PVC-Bound on the ROSA plane (gp3-csi, the kubeconfigSecret Dataplane's volumeClaimTemplates), and one member each placed/Running/PVC-Bound on the two EKS planes the quorum actually holds (`$MEMBER_STORAGE_CLASS`, the sts Dataplanes') — the EKS planes are read from `status.placement.current` (the load-aware founding set, #53: the two least-loaded at founding, whichever they are), and the placement assertions assert exactly that set, never a weakened "some members somewhere"
On failure: stop — each `FAIL` line names its assertion and plane; report the lines and the members' names
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh verify` (its cross-plane group)

### Step 22: consumer C — etcdctl through the VIP (the cross-plane endpoint tier)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    ep="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-cross-three -o jsonpath='{.status.endpoint}')"
    secret="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-cross-three -o jsonpath='{.status.clientSecretName}')"
    img="$CROSS_PLANE_OPERAND"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata:
      name: etcdctl-check-c
      namespace: $qns
      labels: {"eqo.io/openshift": "$plane"}
    spec:
      restartPolicy: Never
      containers:
      - name: etcdctl
        image: $img
        command: [/usr/bin/etcdctl]
        args: ["--endpoints=$ep", "--cacert=/etc/etcd-client/ca.crt",
               "--cert=/etc/etcd-client/tls.crt", "--key=/etc/etcd-client/tls.key",
               "endpoint", "health", "--cluster"]
        volumeMounts:
        - {name: client, mountPath: /etc/etcd-client, readOnly: true}
      volumes:
      - name: client
        secret: {secretName: $secret}
    EOF
Expect: `pod/etcdctl-check-c created` — the same staleness rule as Step 13 (this probe shares the control-plane target's cluster with consumer A's, but consumer A's pod is Completed and reaped or inert; a collision means a previous run's pod stands — see Step 13's On failure)
Success: the apply prints `created` — the probe runs on the control-plane target with the SAME `CROSS_PLANE_OPERAND` ref as the quorum's members and mounts the rosa-cross-three client secret, dialing the VIP endpoint through the Step 19 port ingress
On failure: stop — same collision rule as Step 13
Idempotent: no (each run needs a fresh pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its cross-plane consumer probe)

### Step 23: consumer C — read the health verdict (poll by phase)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    pa=1
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ] || pa=0
      if [ ! -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] && [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] \
         && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")" ]; then
        pa=0
      fi
    fi
    [ "$pa" = 1 ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    phase=""
    for i in $(seq 1 200); do
      phase="$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get pod etcdctl-check-c \
        -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      case "$phase" in
        Succeeded|Failed) break ;;
        Running)
          if [ "$(kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get pod etcdctl-check-c \
            -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; then sleep 3; break; fi ;;
      esac
      sleep 3
    done
    echo "phase=$phase"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" logs pod/etcdctl-check-c
Expect: `phase=Succeeded` (or `Running` with the container ready), then one `... is healthy` line per endpoint (bounded: 200 tries x 3s)
Success: the probe settled by phase and its log ends with every endpoint healthy through the VIP — a consumer on the control plane served by one quorum whose members run on BOTH plane types, the mixed fleet's headline proof
On failure: stop — same evidence rule as Step 14
Idempotent: yes (read-only against this run's pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its phase-poll + logs)

## Verification

The converged end state, re-queried after the last step (re-run the
cited steps' queries; every line must hold):

- Step 6 + Step 8: `rosa-one` QuorumHealthy and EndpointReady on the
  control-plane target, consumer URL published, the VIP answering on
  it.
- Step 10: `rosa-b-three` QuorumHealthy and EndpointReady on the
  control side, consumer URL published, pool NLB `$FLEET-rosa-vip-0`
  existing, `PlacementVerified` (clusterZone).
- Step 19 + Step 20: `rosa-cross-three` QuorumHealthy and
  EndpointReady on the control-plane target with members on the ROSA
  plane AND the first two EKS planes, consumer URL published, the VIP
  answering on it through the pilot's recorded port ingress.
- Step 11: `part A: 10 passed, 0 failed` (member pod Running under
  the default restricted-v2 SCC, gp3-csi PVC Bound, no hostPath,
  advertisement adopted, Service `Local`, endpoint published).
- Step 12: `part B: 14 passed, 0 failed` (control operator ready,
  three EKS planes each with a Running member on a Bound
  `$MEMBER_STORAGE_CLASS` PVC, quorum conditions, PlacementVerified,
  the pool NLB).
- Step 21: `cross-plane: 11 passed, 0 failed` (the conditions, the
  ROSA-plane member placed/Running/Bound, one member each on the first
  two EKS planes placed/Running/Bound).
- Steps 13–16, 22–23: every consumer probe `phase=Succeeded` with
  every endpoint `is healthy` — 38 assertions in total across the
  battery and the consumers (10 part A + 14 part B + 11 cross-plane +
  3 consumers), zero failed, on a shape where all parts apply.

`scripts/openshift/verify.sh verify` must print
`== summary: 38 passed, 0 failed ==` on that shape (its own tally of
the same groups; a shape where a part's gate skips prints that part's
skip line and tallies the rest — the skip lines are the success in
their shapes, never a silent omission).

## Failure taxonomy

- **product defect** — the system under test misbehaves on
  OpenShift: a member pod the restricted-v2 SCC will not admit, a
  Dataplane the control operator cannot reconcile, an endpoint the
  operator never publishes, a cross-plane peer the SAN check rejects.
  Escalate with the pod logs and events; never work around in the
  fleet.
- **harness-shape defect** — a step that disagrees with `verify.sh`'s
  assertions or the fleet's shape (e.g. a member NAME derived from the
  plane instead of `status.placement.current` — ND11, ADR-0039), a
  pilot landing somewhere other than its documented founding set (the
  load-aware-with-tie-break contract, #53 — check the plane names in
  `scripts/openshift/params.env` before anything else), a probe pod
  image the registry layers did not record, or a mixed-shape step
  aimed at the wrong record (the member-side reads on the control
  cluster or the reverse — re-check the step's derivation against
  `cluster-dp.env`/`cluster-mgmt.env`). Stop; report the step and the
  value.
- **flake** — the first aws-nlb quorum's NLB creation window (Step
  10's 1800 s budget exists for it), a clusterZone member's node
  launch in its chosen zone, cold-node image pulls inside the phase
  polls, condition read-backs that lag. Retry the step once, then
  stop.
- **environment blip** — expired oc/AWS sessions; the VIP's node IP
  changing (a rescheduled VIP Deployment changes the external
  endpoint host — the EtcdCluster's SAN then mismatches: re-run from
  Step 5 after re-reading Step 3); an ImagePullBackOff on a
  composed-index ref (the internal-registry stream is not the
  composed index: `mco-rosa-images` re-copies it; the ladder's digests
  derive from immutable payload digests and never rot, #71).

Three mechanics the executor may NOT improvise around: probe pods are
polled by `status.phase` (Steps 14/16/23), never by the Ready
condition; a completed `etcdctl-check` pod from an earlier run is
stale — never read its logs as this run's verdict (Steps 13/15/22's
`created` line is the tripwire; the reap is teardown-mode); and the
cross-plane pilot's node-SG rules are opened for the EXACT recorded
triples only (Steps 17/19) — never a wider CIDR, never the summary
route's /8.

## Blast radius

- Creates: the three pilot EtcdClusters (`rosa-one` and
  `rosa-cross-three` on the control-plane target, `rosa-b-three` on
  the control side, all labelled `eqo.io/openshift=<plane>`) with
  everything the operators project for them (member namespaces, PVCs
  — the operators' own, not this skill's), the `rosa-one` namespace
  and its pull secret on the member-side cluster, the VIP ConfigMap's
  rendered content, the pilot-c-sg state file
  with its recorded node-SG rules, and three probe pods
  (`etcdctl-check`, one per cluster that ran a consumer probe,
  Completed and inert until reaped).
- Never touches: the member cluster's own nodes (nothing is cordoned,
  #71), any AWS object beyond the
  pilot's two recorded node-SG ingress triples (the NLB is the
  operator's own, created under its scoped policy), the fleet's
  quorums or operators, and no k8s object outside the
  `eqo.io/openshift=<plane>` label and the operators' projections. No
  delete verbs run in the build procedure — the quorums' teardown and
  the pilot's node-SG revocations are `mco-rosa-teardown` (teardown
  mode).

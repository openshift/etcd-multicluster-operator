---
name: mco-rosa-teardown
description: "Tear the OpenShift layer down label-scoped, leaving the ROSA cluster(s) standing and clean: uncordon any node a pre-#71 run cordoned (nothing cordons since the operand became the composed amd64+arm64 index), the three pilot quorums, the VIP, the Dataplanes both directions, the operators/namespaces/CRDs per cluster, the probe pods, the cross-plane pilot's recorded node-SG rules, the network openings and registry defaultRoute per record, the TGW detach for every CREATED cluster's VPC, and the IAM role + trust append. Only eqo.io/openshift-labelled objects and the layer's tagged IAM — never the Red Hat-managed infrastructure. CI equivalent: scripts/openshift/teardown.sh."
---

# OpenShift teardown (label-scoped reversal, ROSA clusters stay)

Reverses everything the OpenShift layers created, in the opposite
order of the build, leaving the ROSA cluster(s) themselves untouched
and clean. The scope rule is the label: only objects carrying
`eqo.io/openshift=<plane>` and the IAM objects carrying the layer's tags
are deleted, every one by EXACT name — no `--all`, no name-pattern
listing, no "clean up everything ROSA-named".

**One path, two shapes (#9 C3d).** BINDING mode (a standing cluster)
is phase 1 exactly: one cluster plays both sides, the same deletes in
the same order, and the standing cluster's TGW attachment is
deliberately NOT torn down (it was created by the fleet's TGW layer —
one path, tagged `eqo:fleet` only — so its reversal belongs to that
layer: `mco-rosa-network`'s teardown steps or `mco-aws-teardown`'s
fleet down). HYDRATE mode (the mixed fleet) spans the RECORDS —
`cluster-mgmt.env` and `cluster-dp.env`, addressed through their own
recorded contexts, never the hydration pointer (`mco-rosa-launch`
Step 13 leaves it at the control record): each created cluster loses
its own operators, namespaces, CRDs, image namespace, registry
defaultRoute flip and network openings; the control-plane target
loses the pilots' EtcdClusters, every Dataplane and the
`rosa-kubeconfig` Secret; the member side loses the VIP; and every
CREATED cluster's VPC is DETACHED from the fleet TGW (the network
layer's own verb, run with the pointer re-pointed at each record) so
`mco-rosa-create`'s delete can take the VPC stacks — a created
cluster's VPC is this fleet's own, unlike the standing cluster's.

A teardown run executes Step 0 and then ONLY the steps under the
Teardown heading: every step below stands alone and re-derives what
it needs (nothing assumes a build step ran in this session).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values it relies on: `DATA_PLANES`, `VPC_CIDR` (the control
  VPC's /16 — the SG revoke's scope — and the co-member planes'), the
  NodePort range, `DP_ADMIN_ROLE`, and the OpenShift layer's names
  (the quorums `rosa-one` / `rosa-b-three` / `rosa-cross-three`, the
  plane from `scripts/openshift/params.env`, image namespace
  `eqo-openshift`, `$FLEET-rosa-control`, `$FLEET-rosa-vip`).
- State: `$AWS_STATE_DIR/rosa/cordoned-nodes` (the cordon list a
  PRE-#71 `mco-rosa-verify` run recorded — since #71 pilot A cordons
  nothing and asserts both arches instead; absent on every current
  run) and `$AWS_STATE_DIR/rosa/pilot-c-sg` (the
  cross-plane pilot's node-SG rules, `mco-rosa-verify` Steps 17/19
  recorded; absent when the pilot never ran).

## Preconditions

None beyond Step 0 — a teardown run is valid against a partially
built layer (every step is `--ignore-not-found`-shaped or gated on a
read) and against an already-torn-down one (idempotent).

## Procedure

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
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and every oc line prints a user name — the standing shape's context IS the binding; the mixed shape's records each answer with their recorded context (a record that does not answer means its cluster-admin session expired — re-login per `mco-rosa-create`'s On-failure, then re-run this step; a record whose cluster is already deleted is skipped by every later step's file gate)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root; the standing shape also sources `scripts/openshift/site.env`)
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh` failing closed on the seven `ROSA_*` site-binding fields (their record-derived form)

### Teardown (run ONLY with --mode teardown)

Quorums first (the operators' finalizers retire the NLB listeners,
target groups, per-plane namespaces and PVCs), then the VIP, the
Dataplanes, the operators and cluster-scoped objects, the network
openings (the cross-plane pilot's recorded rules, then the layer's
own per cluster), the registry routes and the IAM objects — the
reverse of `mco-rosa-preflight` → `mco-rosa-network` →
`mco-rosa-images` → `mco-rosa-identity` → `mco-rosa-launch` →
`mco-rosa-verify`.

### Step 1: uncordon any recorded legacy-cordoned nodes (the member side)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -f "$AWS_STATE_DIR/rosa/cordoned-nodes" ]; then
      while read -r n; do
        [ -n "$n" ] || continue
        oc --kubeconfig "$HOME/.kube/config" --context "$mctx" adm uncordon "$n" >/dev/null 2>&1 || true
        echo "uncordoned $n"
      done < "$AWS_STATE_DIR/rosa/cordoned-nodes"
      rm -f "$AWS_STATE_DIR/rosa/cordoned-nodes"
    else
      echo "no cordoned-nodes file (nothing to uncordon)"
    fi
Expect: one `uncordoned <node>` line per recorded node, then nothing (or the no-file line)
Success: every node named in the recorded list is schedulable again on the MEMBER-side cluster and the state file is removed — EXACTLY the recorded list, never an "uncordon everything" sweep (a node cordoned by someone else stays cordoned)
On failure: stop — report the node and the uncordon error
Idempotent: yes (an absent file is a no-op; the file's removal makes a re-run the no-file line)
CI equivalent: `scripts/openshift/teardown.sh` (its uncordon block, through rmc)

### Step 2: delete the pilot quorums and wait for their projections to go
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
    pb=1
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then pb=0; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env" 2>/dev/null || true)"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    if [ "$pb" = 1 ]; then
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" delete etcdcluster rosa-b-three --ignore-not-found --wait=false
    fi
    if [ "$pa" = 1 ]; then
      if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
        cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
      elif [ -n "$c" ]; then
        cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
      else
        cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
      fi
      kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" delete etcdcluster rosa-one rosa-cross-three --ignore-not-found --wait=false
    fi
    if [ "$pb" = 1 ]; then
      gone=""
      for i in $(seq 1 60); do
        if oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get etcdcluster rosa-b-three >/dev/null 2>&1; then sleep 10; else gone=rosa-b-three; break; fi
      done
      echo "rosa-b-three on the control side: ${gone:-STILL PRESENT}"
    fi
    if [ "$pa" = 1 ]; then
      for q in rosa-one rosa-cross-three; do
        gone=""
        for i in $(seq 1 60); do
          if kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster "$q" >/dev/null 2>&1; then sleep 10; else gone="$q"; break; fi
        done
        echo "$q on the control-plane target: ${gone:-STILL PRESENT}"
      done
    fi
Expect: the delete lines (or `not found`), then one `<quorum> on <cluster>: <name>` gone line per deleted quorum (bounded: 60 tries x 10s each)
Success: the three EtcdClusters are gone — part B's from the CONTROL side, part A's and the cross-plane pilot's from the CONTROL-PLANE TARGET — their finalizers retired the NLB listeners and target groups (the pool NLB itself dies with its last listener), the per-plane member namespaces and the member PVCs
On failure: retry once (finalizer-driven deletion is asynchronous), then stop — a stuck finalizer is an `escalate:` with the resource's `metadata.finalizers`
Idempotent: yes (an absent quorum is a no-op)
CI equivalent: `scripts/openshift/teardown.sh` (its quorum deletes + waits, through crc/kcc)

### Step 3: wait for the per-plane member namespaces and delete the rosa-one namespace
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
    pb=1
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then pb=0; fi
    if [ "$pb" = 1 ]; then
      for dp in "${DATA_PLANES[@]}"; do
        gone=""
        for i in $(seq 1 60); do
          if [ -n "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get ns -l etcd-multicluster.managed.openshift.io/quorum-name=rosa-b-three -o name 2>/dev/null)" ]; then sleep 10; else gone=yes; break; fi
        done
        echo "$dp: rosa-b-three namespace ${gone:-STILL PRESENT}"
      done
    fi
    if [ "$pa" = 1 ]; then
      if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
        mctx="$ROSA_CONTEXT"
      elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
        mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
      else
        mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
      fi
      for dp in "${DATA_PLANES[@]}"; do
        gone=""
        for i in $(seq 1 60); do
          if [ -n "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get ns -l etcd-multicluster.managed.openshift.io/quorum-name=rosa-cross-three -o name 2>/dev/null)" ]; then sleep 10; else gone=yes; break; fi
        done
        echo "$dp: rosa-cross-three namespace ${gone:-STILL PRESENT}"
      done
      for q in rosa-one rosa-cross-three; do
        gone=""
        for i in $(seq 1 60); do
          if [ -n "$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get ns -l "etcd-multicluster.managed.openshift.io/quorum-name=$q" -o name 2>/dev/null)" ]; then sleep 10; else gone=yes; break; fi
        done
        echo "member plane: $q namespace ${gone:-STILL PRESENT}"
      done
      oc --kubeconfig "$HOME/.kube/config" --context "$mctx" delete namespace rosa-one --ignore-not-found --wait=false
    fi
Expect: one line per plane and the member plane (`namespace` gone or `STILL PRESENT`), then the rosa-one namespace delete line — all gated by the shape's parts
Success: the EKS planes' pilot namespaces are gone (the operators' projections on the EKS side — `rosa-b-three` on the first three planes, `rosa-cross-three` on the first two), the MEMBER cluster's `rosa-cross-three` namespace deletion converged, and the ROSA-side `rosa-one` namespace deletion was issued — the member namespaces the operators created for the pilots, reaped by the operators' own teardown, with this step only waiting and deleting the harness-created rosa-one namespace
On failure: retry once (the CSI driver's volume delete is asynchronous), then stop and report the plane
Idempotent: yes (absent namespaces are no-ops)
CI equivalent: `scripts/openshift/teardown.sh` (its namespace waits)

### Step 4: take the VIP down (the member side)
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
    [ "$pa" = 1 ] || { echo "VIP skipped: part A never applied in this shape"; exit 0; }
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" \
      delete deployment "$FLEET-rosa-vip" --ignore-not-found
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" \
      delete configmap "$FLEET-rosa-vip-cfg" --ignore-not-found
Expect: two delete lines (or `not found`)
Success: the VIP Deployment and its ConfigMap are gone from the MEMBER-side cluster — the exact two names, never a label sweep of the shared namespace (the operators' objects live there too)
On failure: stop
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/deploy.sh vip down` (invoked by `teardown.sh` through with_member_pointer — the verb reads the ACTIVE record, hence the member pointer)

### Step 5: delete the Dataplanes and the kubeconfig Secret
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
    pb=1
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then pb=0; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    if [ "$pa" = 1 ]; then
      if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
        cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
      elif [ -n "$c" ]; then
        cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
      else
        cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
      fi
      kubectl --kubeconfig "$ckcfg" --context "$cctx" delete dataplane "$plane" --ignore-not-found --wait=false
      kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" delete secret rosa-kubeconfig --ignore-not-found
    fi
    if [ "$pb" = 1 ]; then
      if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; fi
      for dp in "${DATA_PLANES[@]}"; do
        oc --kubeconfig "$HOME/.kube/config" --context "$crosa" delete dataplane "$dp" --ignore-not-found --wait=false
      done
    fi
Expect: the member plane's Dataplane and Secret delete lines, then one delete line per data plane — gated by the shape's parts
Success: the member plane's `Dataplane/<plane>` with its `rosa-kubeconfig` Secret are gone from the CONTROL-PLANE TARGET, and the sts Dataplanes (one per fleet data plane, by exact member name) are gone from the CONTROL side — on the mixed fleet both target the control record's cluster and the names are disjoint
On failure: stop
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/teardown.sh` (its Dataplane deletes, through kcc/crc)

### Step 6: reap the verify battery's probe pods
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"
    else
      cctx=""; ckcfg=""
    fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    if [ -n "$cctx" ]; then
      kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" delete pod etcdctl-check etcdctl-check-a etcdctl-check-c --ignore-not-found
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      crosa="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"
    else
      crosa=""
    fi
    if [ -n "$crosa" ] && [ "$crosa" != "$cctx" ]; then
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" delete pod etcdctl-check etcdctl-check-b --ignore-not-found
    fi
Expect: one or two delete lines (or `not found`) — one per DISTINCT cluster that ran a consumer probe
Success: the completed `etcdctl-check` probe pods (inert — restartPolicy Never — but this layer's litter) are gone from the control-plane target and the control side, by exact name; the guard reserves pod deletes for teardown mode, which is why the verify skill could only leave them. The two targets are the same cluster on the mixed fleet (the control record) — the second delete is skipped, not duplicated
On failure: stop
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/verify.sh` (its own pod reaps, folded here for the control runs)

### Step 7: delete the operators' namespaces and the cluster-scoped objects (per cluster)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      # binding mode: ONE cluster plays both sides - phase 1's single pass
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete namespace \
        etcd-multicluster-operator etcd-multicluster-member-operator etcd-multicluster eqo-openshift \
        --ignore-not-found --timeout=300s
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete clusterrole quorum-control --ignore-not-found
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete clusterrolebinding quorum-control --ignore-not-found
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete crd \
        etcdclusters.etcd-multicluster.managed.openshift.io \
        dataplanes.etcd-multicluster.managed.openshift.io \
        members.etcd-multicluster.managed.openshift.io --ignore-not-found
    else
      # hydrate mode: per record - the member record's pass, then the
      # control record's (a record that does not stand is skipped whole)
      if [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ] || [ ! -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
        if [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
          mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
        else
          mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
        fi
        oc --kubeconfig "$HOME/.kube/config" --context "$mctx" delete namespace \
          etcd-multicluster-member-operator etcd-multicluster eqo-openshift \
          --ignore-not-found --timeout=300s
        oc --kubeconfig "$HOME/.kube/config" --context "$mctx" delete clusterrole quorum-control --ignore-not-found
        oc --kubeconfig "$HOME/.kube/config" --context "$mctx" delete clusterrolebinding quorum-control --ignore-not-found
        oc --kubeconfig "$HOME/.kube/config" --context "$mctx" delete crd \
          etcdclusters.etcd-multicluster.managed.openshift.io \
          dataplanes.etcd-multicluster.managed.openshift.io \
          members.etcd-multicluster.managed.openshift.io --ignore-not-found
      fi
      if [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
        crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"
        oc --kubeconfig "$HOME/.kube/config" --context "$crosa" delete namespace \
          etcd-multicluster-operator etcd-multicluster eqo-openshift \
          --ignore-not-found --timeout=300s
        oc --kubeconfig "$HOME/.kube/config" --context "$crosa" delete crd \
          etcdclusters.etcd-multicluster.managed.openshift.io \
          dataplanes.etcd-multicluster.managed.openshift.io \
          members.etcd-multicluster.managed.openshift.io --ignore-not-found
      fi
    fi
Expect: the namespace deletes (up to five minutes each — namespace teardown is finalizer-driven), then the clusterrole/binding and CRD delete lines — one pass in the standing shape, one per record in the mixed shape
Success: every labelled namespace (the member record's: both operators', the shared quorum namespace with the dp-rbac objects and imagestreams, and the image namespace; the control record's: the control operator's, its own quorum namespace and image namespace) and the exact cluster-scoped names are gone from every cluster the layer touched — the CRDs go LAST among the k8s objects because the Dataplane/EtcdCluster deletes above need them to exist; a namespace stuck in Terminating past the timeout is reported, not forced
On failure: retry once (namespaces can take minutes to finalizer-drain), then stop — report which namespace or CRD remains
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/teardown.sh` (its operators block — the binding-mode single pass, or the per-record passes through rmc/crc)

### Step 8: revert the network openings (the cross-plane pilot's recorded rules, then the layer's own per cluster — and the TGW detach for every CREATED VPC)
Command:
    # 1. the cross-plane pilot's recorded rules first - the exact triples
    if [ -f "$AWS_STATE_DIR/rosa/pilot-c-sg" ]; then
      while read -r kind sg spec cidr; do
        [ -n "$sg" ] || continue
        aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --group-id "$sg" --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null 2>&1 || true
        echo "revoked $kind rule $sg tcp/$spec from $cidr"
      done < "$AWS_STATE_DIR/rosa/pilot-c-sg"
      rm -f "$AWS_STATE_DIR/rosa/pilot-c-sg"
    else
      echo "no pilot-c-sg file (the cross-plane pilot never ran)"
    fi
    # 2. the layer's own openings - per cluster
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      cidr="${VPC_CIDR[mgmt]}"
      for spec in 2379 "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
        aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --group-id "$ROSA_NODE_SG" --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null 2>&1 || true
      done
      for dp in "${DATA_PLANES[@]}"; do
        cur="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
          --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
        if [[ ",$cur," == *",$ROSA_BASTION_EIP/32,"* ]]; then
          cur="${cur/,$ROSA_BASTION_EIP\/32/}"
          cur="${cur/$ROSA_BASTION_EIP\/32,/}"
          aws eks update-cluster-config --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
            --resources-vpc-config "publicAccessCidrs=[$cur]" >/dev/null
          for i in $(seq 1 30); do
            now="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
              --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
            [[ ",$now," != *",$ROSA_BASTION_EIP/32,"* ]] && break
            sleep 10
          done
          echo "$dp: removed $ROSA_BASTION_EIP/32"
        fi
      done
    else
      c=""
      for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
      for r in mgmt dp; do
        rec="$AWS_STATE_DIR/rosa/cluster-$r.env"
        [ -f "$rec" ] || continue
        rsg="$(sed -n 's/^ROSA_NODE_SG=//p' "$rec")"
        reip="$(sed -n 's/^ROSA_BASTION_EIP=//p' "$rec")"
        if [ -n "$c" ]; then
          cidr="${VPC_CIDR[$c]}"
        else
          cidr="$(sed -n 's/^ROSA_MGMT_CIDR=//p' scripts/openshift/params.env)"
        fi
        for spec in 2379 "$NODEPORT_RANGE_START-$NODEPORT_RANGE_END"; do
          aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
            --group-id "$rsg" --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null 2>&1 || true
        done
        for dp in "${DATA_PLANES[@]}"; do
          cur="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
            --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
          if [[ ",$cur," == *",$reip/32,"* ]]; then
            cur="${cur/,$reip\/32/}"
            cur="${cur/$reip\/32,/}"
            aws eks update-cluster-config --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
              --resources-vpc-config "publicAccessCidrs=[$cur]" >/dev/null
            for i in $(seq 1 30); do
              now="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" \
                --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text | tr '\t' ',')"
              [[ ",$now," != *",$reip/32,"* ]] && break
              sleep 10
            done
            echo "$dp: removed $reip/32"
          fi
        done
        # 3. the TGW detach - a CREATED cluster's VPC is this fleet's own
        #    stack, and the stack cannot delete under a live attachment
        #    (mco-rosa-create's delete follows this layer)
        saved=""
        [ -f "$AWS_STATE_DIR/rosa/cluster.env" ] && saved="$(cat "$AWS_STATE_DIR/rosa/cluster.env")"
        cp "$rec" "$AWS_STATE_DIR/rosa/cluster.env"
        bash scripts/openshift/network.sh detach
        if [ -n "$saved" ]; then printf '%s\n' "$saved" > "$AWS_STATE_DIR/rosa/cluster.env"; fi
      done
    fi
Expect: one `revoked ...` line per recorded pilot rule (or the no-file line), then one `removed` line per data plane whose allowlist carried a record's EIP, then per created record the network layer's own detach log lines (routes removed, the attachment deleted)
Success: the cross-plane pilot's node-SG rules are revoked by their EXACT recorded triples; each cluster's two layer-added node-SG rules are revoked (the exact protocol/port/CIDR triple — the Red Hat-owned rules in the same SG are untouched) and every appended EIP is off every data plane's allowlist with every foreign entry preserved; and every CREATED record's VPC is detached from the fleet TGW through the network layer's own verb (routes first, then the attachment — `mco-rosa-network`'s teardown procedure, run with the pointer re-pointed at each record and restored after). The STANDING cluster's attachment is never touched here (fleet-layer scope)
On failure: stop — report the revoke/update/detach error; never rebuild an allowlist from scratch
Idempotent: yes (absent rules, EIPs and attachments are no-ops)
CI equivalent: `scripts/openshift/teardown.sh` (its network block — the pilot rules, the per-record `network.sh down` and detach through with_record_pointer)

### Step 9: revert the registry's default route (per cluster)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      ctxs="$ROSA_CONTEXT"
    else
      ctxs=""
      for r in mgmt dp; do
        rec="$AWS_STATE_DIR/rosa/cluster-$r.env"
        [ -f "$rec" ] && ctxs="$ctxs $(sed -n 's/^ROSA_CONTEXT=//p' "$rec")"
      done
      [ -n "$ctxs" ] || ctxs="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    for ctx in $ctxs; do
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" \
        patch configs.imageregistry.operator.openshift.io cluster \
        --type merge -p '{"spec":{"defaultRoute":false}}' >/dev/null 2>&1 || true
      for i in $(seq 1 30); do
        oc --kubeconfig "$HOME/.kube/config" --context "$ctx" -n openshift-image-registry get route default-route >/dev/null 2>&1 || break
        sleep 2
      done
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" -n openshift-image-registry get route default-route 2>&1 | tail -1
    done
Expect: one `NotFound` / `Error from server (NotFound)` line per cluster (the route drains away as the operator reverts)
Success: the `defaultRoute` flip `mco-rosa-images` made is reverted on EVERY cluster the images layer ran against (the standing binding's, or each created record's) — the host-side push route is gone; the patch names the cluster's imageregistry config and nothing else
On failure: stop — report the patch error
Idempotent: yes (the merge patch re-applies the same spec)
CI equivalent: `scripts/openshift/teardown.sh` (its defaultRoute revert, per record)

### Step 10: revert the IAM objects
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$FLEET-rosa-control"
    doc="$(aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" \
      --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null || echo '{}')"
    if printf '%s' "$doc" | jq -e --arg arn "$arn" \
        '.Statement[]? | select(.Effect=="Allow") | .Principal.AWS? // empty | select(. == $arn or (type=="array" and index($arn)))' >/dev/null 2>&1; then
      printf '%s' "$doc" | jq --arg arn "$arn" \
        '[.Statement[] | select(((.Principal.AWS? // "") != $arn) and (((.Principal.AWS? // []) | index($arn)) == null))] | if length > 0 then {Version: "2012-10-17", Statement: .} else {Version: "2012-10-17", Statement: []} end' \
        > "$AWS_STATE_DIR/rosa/dp-admin-trust.json"
      python3 -m json.tool "$AWS_STATE_DIR/rosa/dp-admin-trust.json" >/dev/null \
        && aws iam update-assume-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" \
          --policy-document "file://$AWS_STATE_DIR/rosa/dp-admin-trust.json" >/dev/null
      echo "dp-admin trust: control-role statement removed"
    fi
    for pol in $(aws iam list-role-policies --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
        --query PolicyNames --output text 2>/dev/null); do
      aws iam delete-role-policy --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
        --policy-name "$pol" >/dev/null 2>&1 || true
    done
    if aws iam delete-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" >/dev/null 2>&1; then
      echo "IAM role $FLEET-rosa-control deleted"
    elif ! aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" >/dev/null 2>&1; then
      echo "IAM role $FLEET-rosa-control already gone"
    else
      echo "WARN: IAM role $FLEET-rosa-control could not be deleted — remove by hand"
    fi
Expect: one `dp-admin trust: ... removed` line (only when the statement was present), then one role `deleted`/`already gone`/`WARN` line
Success: dp-admin's trust no longer names the control role (the mgmt IRSA pin preserved verbatim — only the appended statement is filtered out) and the `$FLEET-rosa-control` role is gone, its inline policies detached first (a bare delete-role on a role with policies fails, and the failure must not be swallowed into "already gone")
On failure: stop — a `WARN` line is an `escalate:` with the role name
Idempotent: yes (absent statements, policies and roles are no-ops)
CI equivalent: `scripts/openshift/iam.sh down`

### Step 11: read back the residue (the layer's own zero check, per cluster)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      mctx="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-dp.env" ]; then
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-dp.env")"
    else
      mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      crosa="$ROSA_CONTEXT"
    elif [ -f "$AWS_STATE_DIR/rosa/cluster-mgmt.env" ]; then
      crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster-mgmt.env")"
    else
      crosa=""
    fi
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then
      cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    elif [ -n "$crosa" ]; then
      cctx="$crosa"; ckcfg="$HOME/.kube/config"
    else
      cctx=""; ckcfg=""
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get ns -l "eqo.io/openshift=$plane" --no-headers 2>/dev/null | wc -l
    if [ -n "$crosa" ] && [ "$crosa" != "$mctx" ]; then
      oc --kubeconfig "$HOME/.kube/config" --context "$crosa" get ns -l "eqo.io/openshift=$plane" --no-headers 2>/dev/null | wc -l
    fi
    if [ -n "$cctx" ] && { [ "$ckcfg" != "$HOME/.kube/config" ] || [ "$cctx" != "$crosa" ]; }; then
      kubectl --kubeconfig "$ckcfg" --context "$cctx" get ns -l "eqo.io/openshift=$plane" --no-headers 2>/dev/null | wc -l
    fi
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
      --query 'Role.RoleName' --output text 2>/dev/null || echo NONE
Expect: `0` per distinct cluster (one line in the standing shape, up to three in the mixed fleet), then `NONE`
Success: no namespace carrying the layer's label remains on any cluster the layer touched and the control role is gone — the ROSA cluster(s) themselves, their Red Hat-managed route tables and node-SG rules, the managed NLB and the `rosa-vpc`/`bastion` CFN stacks are all still standing (they were never this layer's to touch); the fleet's own objects are untouched beside the reverted openings
On failure: stop — a non-zero count names what is left; re-run the step that owns it, never a broad delete
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/teardown.sh` (its closing residue check, through rmc/crc/kcc)

## Verification

The converged end state, re-queried after the last step:

- Step 11: zero `eqo.io/openshift=<plane>` namespaces on every cluster
  the layer touched, the control role `NONE` in IAM.
- Steps 2–7: no EtcdCluster, Dataplane, VIP Deployment, probe pod,
  `rosa-kubeconfig` Secret, operator namespace, `quorum-control`
  cluster-scoped object or layer CRD left on any of them (each by its
  exact name; the operators' own projections — member namespaces,
  PVCs, Services — reaped by the operators' finalizers, waited on in
  Steps 2–3).
- Step 8: no cluster's node SG carries the layer's two ingress triples
  nor any of the cross-plane pilot's recorded rules; no data plane's
  allowlist carries a record's `$ROSA_BASTION_EIP/32`; every CREATED
  record's VPC detached from the fleet TGW (the standing cluster's
  attachment still standing, fleet-layer scope).
- Step 10: dp-admin's trust document equals its pre-build state
  (the mgmt IRSA pin intact, the appended statement gone).

The ROSA cluster(s) must still answer `oc ... whoami` and show their
standing workloads untouched — `dev` stays.

## Failure taxonomy

- **product defect** — an operator finalizer that never releases
  its EtcdCluster/Dataplane (a stuck `Terminating`). Escalate with
  the resource's `metadata.finalizers`; never strip a finalizer by
  hand.
- **harness-shape defect** — a step that disagrees with
  `teardown.sh`'s order or scope, or an object name that does not
  match the shape, or a mixed-shape step aimed at the wrong record
  (re-check the step's derivation against
  `cluster-dp.env`/`cluster-mgmt.env`). Stop; report the step and the
  name.
- **flake** — asynchronous finalizer/CSI drains (Steps 2, 3, 7), IAM
  eventual consistency on the role read-back, and the TGW
  attachment's own delete lag (Step 8). Retry the step once, then
  stop.
- **environment blip** — expired oc/AWS sessions; a binding or record
  whose `$ROSA_NODE_SG`/`$ROSA_BASTION_EIP` no longer match the live
  cluster (the revoke/remove becomes a silent no-op — Step 8's
  read-backs are the evidence, report them); a record whose cluster
  is already deleted (every step's file gate skips it whole).

The executor never widens a delete: no `--all`, no label sweep of a
shared namespace, no name-pattern listing, no force on a stuck
namespace — every escalation carries the exact remaining names.

## Blast radius

- Destroys: exactly the objects the OpenShift layers created — the
  three pilot EtcdClusters and what their operators project, the VIP
  Deployment + ConfigMap, the Dataplanes (both directions) and the
  `rosa-kubeconfig` Secret, the labelled namespaces with everything
  their kustomize bases own (operators, RBAC, CRDs, imagestreams,
  pull secrets) on every cluster the layer touched, the
  `quorum-control` cluster-scoped pair, the probe pods, the
  cross-plane pilot's recorded node-SG rules, each cluster's two
  layer-added node-SG rules and appended allowlist entries, the
  `defaultRoute` flips, every CREATED record's TGW routes +
  attachment, the dp-admin trust statement and the
  `$FLEET-rosa-control` role. Nothing else.
- Never touches: the ROSA clusters themselves and everything Red Hat
  manages around them — the VPCs' own route tables, the node SGs'
  Red Hat-owned rules (only the exact triples this layer added are
  revoked), the managed NLB, the `rosa-vpc`/`bastion` CFN stacks; the
  standing cluster's TGW attachment (fleet-layer scope —
  `mco-rosa-network`'s teardown steps or `mco-aws-teardown`); the
  fleet's clusters, operators, quorums and NLB pool; any IAM role
  besides `$FLEET-rosa-control`; any object without the
  `eqo.io/openshift` label on the k8s side. No global deletes, no
  `--all`, no name-pattern teardown.

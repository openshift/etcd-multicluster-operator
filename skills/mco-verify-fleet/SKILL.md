---
name: mco-verify-fleet
description: "Prove the fleet's paths and policies with raw read-only queries, grouped as verify.sh groups them: cluster SG rules, the control plane to every data-plane API by name and by private IP over the TGW, the live member paths read from status.endpoints (Services, node-IP advertisement, SAN check, PVCs), the aws-nlb endpoint tier (pool slots, target groups tracking member pod IPs), NAT egress, the STS identity chain, the #38 IAM smoke (live == rendered, Access Analyzer, policy simulator), member pods IAM-free, failure-domain plumbing and placement. The control plane is the fleet's EKS control member or CONTROL_PLANE_CTX (an external control cluster's context — the mixed shape's ROSA control cluster; the EKS-control identity and control-to-plane groups then skip to that cluster's own layer). Node probes are the optional tail. CI equivalent: scripts/aws/verify.sh (+ scripts/aws/node-probe.sh)."
---

# Verify the fleet (connectivity, identity, endpoint tier)

The checks `scripts/aws/verify.sh` makes in its shared groups, as raw
read-only queries in the same groups (the script additionally checks
the harness-runner policy when that role exists — post-park it does
not — and the operator flag posture `mco-launch-eks` Step 7 reads
back): **0** cluster SG rules, **1** mgmt → data-plane API
endpoints (by name through the NAT, by private ENI IP over the TGW),
**2** the live member paths read from the EtcdClusters' own status
(never a fixed port; skipped — reported, not guessed — when no quorum
is live), **2b** the operator-owned aws-nlb endpoint tier, **3** member
node egress through the NAT, **4** the STS identity chain, **4b** the
IAM policy smoke (live documents == rendered templates, Access
Analyzer, the policy simulator on the #35 ARN shapes), **4c** member
pods IAM-free, **5** failure-domain plumbing, **6** control-owned
placement, **7** zero-quorum residue. Probe pods run in the
`eqo-verify` namespace and are deleted by the last step.

**Control-plane target (D2a, ADR-0047).** Every check that reads the
control plane (the EtcdClusters, the Dataplanes, the control operator)
resolves the target the same way: `$CONTROL_PLANE_CTX` (an external
control cluster's context in the caller's own kubeconfig — the mixed
shape passes the ROSA control cluster's) wins, otherwise it is the
fleet's own EKS control member; neither fails closed. On an external
target the EKS-control-specific groups skip with a pointer to that
cluster's own layer — group 1's control-to-plane probes (Step 3:
`mco-rosa-preflight` / `mco-rosa-verify` own the external control
plane's paths), the EKS control identity rows (Steps 10's tail, 11)
and the control-operator posture rows — while every plane-side and
control-plane-object group (member rows, endpoint tier, Dataplanes,
placement, zero-residue) runs unchanged against the target.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- The control-plane target: `CONTROL_PLANE_CTX` (optional; an external
  control cluster's context in the caller's own kubeconfig — the mixed
  shape's ROSA control cluster). Unset means the fleet's own EKS
  control member; a shape with none REQUIRES it (the steps fail closed).
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `FLEET_SUMMARY_CIDR`, `NODEPORT_RANGE_START`, `NODEPORT_RANGE_END`,
  `CLUSTER_SG_API_PORT`, `MEMBER_STORAGE_CLASS`, `MEMBER_DYNAMIC_POOL`,
  `DP_ADMIN_ROLE`, `CONTROL_K8S_GROUP`.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts). The IAM templates it
  re-renders live in the submodules and `aws/roles/` (as in
  `mco-aws-identity`). The probe image is the digest-pinned composed
  etcd operand index (`PROBE_IMAGE`, default the ECR top rung, set in
  `scripts/aws/probe-lib.sh`; ADR-0053).
- The quorum namespace is read from `scripts/lib.sh` where a check
  needs it.

## Preconditions

The fleet must be built and launched: clusters `ACTIVE`, contexts
answering, both operators deployed. Step 1 is that check. The
member-path groups read whatever is live: with no quorum they report
`skipped` and the run is still green — the skill is runnable at every
layer boundary from launch onward. When only a light "up and
communicating" check is wanted (a post-rebuild check), `scripts/aws/
fleet.sh sanity` (the `mco-aws-fleet-cycle` skill) is the cheap form;
this skill is the full assertion set.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: prove the fleet is up and launched
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    for c in "${AWS_CLUSTERS[@]}"; do
      st="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.status' --output text 2>/dev/null || echo NONE)"
      echo "$c: cluster $st"
    done
    if [ "$cp_eks" = 1 ]; then
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" \
        -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager \
        -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
    else
      echo "control operator: the control-plane target is external ($cp_ctx) - its operator rows are that cluster's own layer's (mco-rosa-verify); skipped"
    fi
    for c in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" \
        -n etcd-multicluster-member-operator get deployment etcd-multicluster-member-operator-controller-manager \
        -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
    done
Expect: one `cluster ACTIVE` line per member, then `1/1` for the control operator and per data plane's member operator — on an external control-plane target, the control-operator row is its skip note instead
Success: every cluster is `ACTIVE` and every operator Deployment reports ready — the checks below read paths only a launched fleet has
On failure: stop — the fleet is not launched (`mco-launch-eks`); if every context times out, see the failure taxonomy
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/clusters.sh status` + the operator rows of `scripts/aws/verify.sh`

### Step 2: group 0 — cluster SGs admit the NodePort range and the API port
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      sg="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"
      for spec in "$NODEPORT_RANGE_START:$NODEPORT_RANGE_END:NodePorts" "$CLUSTER_SG_API_PORT:$CLUSTER_SG_API_PORT:API"; do
        from="${spec%%:*}"; rest="${spec#*:}"; to="${rest%%:*}"; label="${rest#*:}"
        n="$(aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --filters "Name=group-id,Values=$sg" \
          --query "length(SecurityGroupRules[?!IsEgress && IpProtocol=='tcp' && FromPort==\`$from\` && ToPort==\`$to\` && CidrIpv4=='$FLEET_SUMMARY_CIDR'])" --output text)"
        if [ "$n" != 0 ]; then echo "PASS $c: cluster SG admits tcp/$from-$to from $FLEET_SUMMARY_CIDR ($label)"; else echo "FAIL $c: cluster SG tcp/$from-$to from $FLEET_SUMMARY_CIDR ($label)"; fi
      done
    done
Expect: two PASS (or FAIL) lines per member
Success: every member's cluster SG admits the whole NodePort range (members advertise allocator-assigned per-member NodePorts) and the private API port, both from `$FLEET_SUMMARY_CIDR` — and no FAIL line prints
On failure: stop — a missing rule is `mco-aws-eks-cluster`'s Step 10/17 not having run or having been reverted
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 0

### Step 3: group 1 — mgmt reaches every data-plane API, by name and by private IP
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    if [ "$cp_eks" != 1 ]; then
      echo "control-plane target is not the fleet's EKS control member - the control-plane-to-plane API paths are the external control plane's own layer's (mco-rosa-preflight / mco-rosa-verify); group 1 skipped"
      exit 0
    fi
    ns="eqo-verify"
    image="${PROBE_IMAGE:-$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")}"
    [ -n "$image" ] || { echo "no probe image: run mco-aws-registry (writes ECR_ETCD_IMAGE_V2 to images.env) or set PROBE_IMAGE"; exit 1; }
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" wait --for=delete "namespace/$ns" --timeout=180s >/dev/null 2>&1 || true
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" create namespace "$ns" --dry-run=client -o yaml \
      | kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" apply -f -
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" label namespace "$ns" \
      pod-security.kubernetes.io/enforce=privileged --overwrite
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata: {name: client}
    spec:
      hostNetwork: false
      restartPolicy: Never
      terminationGracePeriodSeconds: 1
      containers:
      - name: c
        image: $image
        command: ["/bin/bash", "-c", $(printf '%s' "exec sleep infinity" | jq -Rs .)]
        securityContext: {runAsUser: 0}
    EOF
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" \
      wait --for=condition=Ready pod/client --timeout=360s
    for c in "${DATA_PLANES[@]}"; do
      ep="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query cluster.endpoint --output text)"
      host="${ep#https://}"
      if kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" exec client \
           -- curl -sk -m 10 -o /dev/null "$ep/version" 2>/dev/null; then
        echo "PASS mgmt -> $c API by name (public endpoint via NAT)"
      else
        echo "FAIL mgmt -> $c API by name"
      fi
      # EKS rotates its control-plane ENIs (old and new coexist for a while,
      # and a fresh one may not answer yet): probe every in-use ENI, retry
      # each, and pass when one answers over the TGW.
      pips="$(aws ec2 describe-network-interfaces --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=description,Values=Amazon EKS $FLEET-$c" "Name=status,Values=in-use" \
        --query 'NetworkInterfaces[].PrivateIpAddress' --output text | tr '\t\n' '  ')"
      ok=""; tried=0
      for pip in $pips; do
        tried=$((tried+1))
        for _ in 1 2 3; do
          if kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" exec client \
               -- curl -sk -m 10 -o /dev/null --resolve "$host:443:$pip" "$ep/version" 2>/dev/null; then
            ok="$pip"; break 2
          fi
          sleep 5
        done
      done
      if [ -n "$ok" ]; then
        echo "PASS mgmt -> $c API private endpoint $ok over TGW ($tried of $(echo $pips | wc -w) ENIs tried)"
      else
        echo "FAIL mgmt -> $c API private endpoint: none of [$pips] answered over TGW"
      fi
    done
Expect: the namespace/label/apply/wait output, then per data plane two PASS (or FAIL) lines — on an external control-plane target, the single group-1 skip line instead
Success: every data plane answers BOTH paths — any HTTP status proves the path (a TLS answer from the API server is 401/403 here; `curl -f` is deliberately not used), and the private-endpoint row proves the TGW path by IP (an EKS endpoint name resolves to its private addresses only inside its own VPC)
On failure: stop — report the failing plane and which of the two paths
Idempotent: yes (the probe namespace and pod are reused; a terminating namespace is waited out first)
CI equivalent: `scripts/aws/verify.sh` group 1 (its `run_pod` + curl rows)

### Step 4: group 2 setup — hostNetwork probe pods on every data plane
Command:
    ns="eqo-verify"
    image="${PROBE_IMAGE:-$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")}"
    [ -n "$image" ] || { echo "no probe image: run mco-aws-registry (writes ECR_ETCD_IMAGE_V2 to images.env) or set PROBE_IMAGE"; exit 1; }
    for c in "${DATA_PLANES[@]}"; do
      node="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get pods -A \
        -l app.kubernetes.io/name=etcd-member -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true)"
      sel=""
      [ -n "$node" ] && sel="  nodeName: $node"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" wait --for=delete "namespace/$ns" --timeout=180s >/dev/null 2>&1 || true
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" create namespace "$ns" --dry-run=client -o yaml \
        | kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" apply -f -
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" label namespace "$ns" \
        pod-security.kubernetes.io/enforce=privileged --overwrite
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$ns" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata: {name: client}
    spec:
    $sel
      hostNetwork: true
      restartPolicy: Never
      terminationGracePeriodSeconds: 1
      containers:
      - name: c
        image: $image
        command: ["/bin/bash", "-c", $(printf '%s' "exec sleep infinity" | jq -Rs .)]
        securityContext: {runAsUser: 0}
    EOF
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$ns" \
        wait --for=condition=Ready pod/client --timeout=360s
      echo "$c: hostNetwork client ready (node: ${node:-unpinned})"
    done
Expect: per data plane, the namespace/apply/wait output and a ready line naming the node (or `unpinned`)
Success: every plane runs one hostNetwork probe pod — pinned to a member node when the plane hosts one (the source address is then a member node's, as a member pod's would be), unpinned otherwise (the plane launches a node for it; the wait budget includes a node launch)
On failure: stop — report the plane
Idempotent: yes (reused like Step 3's)
CI equivalent: `scripts/aws/verify.sh` group 2 (its source probe pods)

### Step 5: group 2 — read the live member rows
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json > "$tmp/all.json" 2>/dev/null || true
    jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' "$tmp/all.json" > "$tmp/ours.json"
    foreign="$(jq '[.items[] | select(.metadata.labels["harness-quorum"] != "true")] | length' "$tmp/all.json")"
    [ "${foreign:-0}" -gt 0 ] && echo "$foreign EtcdCluster(s) not harness-owned, ignored (harness-quorum != true)"
    jq -r '.items[]
           | .metadata.namespace as $ns
           | .metadata.name as $q
           | (.status.fleet.id // "") as $fid
           | .status.memberStatuses[]?
           | [$ns, $q, $fid, .dataPlane, .name, .clientEndpoint, .peerEndpoint] | @tsv' "$tmp/ours.json" > "$tmp/members.tsv" 2>/dev/null || true
    echo "harness quorums: $(jq '.items | length' "$tmp/ours.json")"
    cat "$tmp/members.tsv"
    rm -rf "$tmp"
Expect: an optional foreign-quorum note, a `harness quorums: <n>` count, then one TSV row per live member: `<ns> <quorum> <fleet-id> <plane> <member> <client-url> <peer-url>`
Success: the count matches the live harness quorums and every row has seven columns (`status.fleet.id` non-empty) — checks are scoped to harness-owned quorums (the fleet is shared); foreign quorums are reported and ignored
On failure: stop — a jq or kubectl error here poisons every later member row
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 2 (its members.tsv build)

### Step 6: group 2 — the member path checks (per live member)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json 2>/dev/null \
      | jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' > "$tmp/ours.json"
    jq -r '.items[]
           | .metadata.namespace as $ns
           | .metadata.name as $q
           | (.status.fleet.id // "") as $fid
           | .status.memberStatuses[]?
           | [$ns, $q, $fid, .dataPlane, .name, .clientEndpoint, .peerEndpoint] | @tsv' "$tmp/ours.json" > "$tmp/members.tsv" 2>/dev/null || true
    if ! grep -q . "$tmp/members.tsv"; then
      echo "no live member endpoints published; member-path checks skipped (run after launch)"
    else
      while IFS=$'\t' read -r ns quorum fid dp member client_url peer_url; do
        [ -n "$dp" ] || continue
        cport="${client_url##*:}"; pport="${peer_url##*:}"
        got_c="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get service "$member" \
          -o jsonpath='{.spec.ports[?(@.name=="client")].nodePort}' 2>/dev/null || true)"
        got_p="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get service "$member" \
          -o jsonpath='{.spec.ports[?(@.name=="peer")].nodePort}' 2>/dev/null || true)"
        policy="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get service "$member" \
          -o jsonpath='{.spec.externalTrafficPolicy}' 2>/dev/null || true)"
        [ "$got_c" = "$cport" ] && [ "$got_p" = "$pport" ] && [ "$policy" = Local ] \
          && echo "PASS $dp/$quorum: Service $member publishes NodePorts $cport/$pport (Local)" \
          || echo "FAIL $dp/$quorum: Service $member NodePorts/policy ($got_c/$got_p/$policy)"
        addr="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get member "$member" \
          -o jsonpath='{.spec.advertisement.address}' 2>/dev/null || true)"
        anode="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get member "$member" \
          -o jsonpath='{.spec.advertisement.nodeName}' 2>/dev/null || true)"
        stip="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get member "$member" \
          -o jsonpath='{.status.nodeIP}' 2>/dev/null || true)"
        podip="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pod "$member" \
          -o jsonpath='{.status.hostIP}' 2>/dev/null || true)"
        podnode="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pod "$member" \
          -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)"
        [ -n "$addr" ] && [ "$addr" = "$podip" ] && [ "$addr" = "$stip" ] && [ -n "$anode" ] && [ "$anode" = "$podnode" ] \
          && echo "PASS $dp/$quorum: member $member advertises its pod's node IP ($addr)" \
          || echo "FAIL $dp/$quorum: member $member advertisement ($addr/$stip/$podip $anode/$podnode)"
        skip="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pod "$member" -o json 2>/dev/null \
          | jq -r '[.spec.containers[]? | ((.args // []) + (.command // []))[] | select(contains("skip-client-san"))] | length' 2>/dev/null || true)"
        [ "$skip" = 0 ] \
          && echo "PASS $dp/$quorum: no pod flag skips the peer SAN check on $member" \
          || echo "FAIL $dp/$quorum: a container of $member skips the peer SAN check"
        ips="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get endpointslice \
          -l "kubernetes.io/service-name=$member" -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true)"
        [ -n "$ips" ] \
          && echo "PASS $dp/$quorum: kube-proxy has a ready endpoint for $member" \
          || echo "FAIL $dp/$quorum: no ready endpoint for $member"
        phase="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pvc "$member-data" \
          -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        class="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pvc "$member-data" \
          -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
        mode="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pvc "$member-data" \
          -o jsonpath='{.spec.volumeMode}' 2>/dev/null || true)"
        [ "$phase" = Bound ] && [ "$class" = "$MEMBER_STORAGE_CLASS" ] && { [ -z "$mode" ] || [ "$mode" = Filesystem ]; } \
          && echo "PASS $dp/$quorum: PVC $member-data Bound on $MEMBER_STORAGE_CLASS (Filesystem)" \
          || echo "FAIL $dp/$quorum: PVC $member-data ($phase/$class/$mode)"
        mnt="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pod "$member" -o json 2>/dev/null \
          | jq -r --arg path /var/lib/etcd-member --arg claim "$member-data" '
            .spec as $s
            | [ $s.containers[]? | select(.name == "etcd") | .volumeMounts[]?
                | select(.mountPath == $path) | .name ] as $mounted
            | [ $s.volumes[]? | select(.persistentVolumeClaim.claimName == $claim) | .name ] as $claims
            | any($mounted[]; . as $n | any($claims[]; . == $n))' 2>/dev/null || true)"
        [ "$mnt" = true ] \
          && echo "PASS $dp/$quorum: member pod $member mounts PVC $member-data at /var/lib/etcd-member" \
          || echo "FAIL $dp/$quorum: member pod $member data mount"
      done < "$tmp/members.tsv"
    fi
    rm -rf "$tmp"
Expect: either the single skipped line, or six PASS (or FAIL) rows per live member
Success: with no live quorum, exactly the skipped line (nothing is guessed); with quorums, every member's Service publishes exactly the status NodePorts with `externalTrafficPolicy: Local` (every member, whatever its backing — ADR-0036 D12), the member advertises its pod's node IP (spec address == status nodeIP == pod hostIP, and the node names agree), no container carries the peer SAN-verification skip, kube-proxy has a ready EndpointSlice, and the data claim is Bound on `$MEMBER_STORAGE_CLASS` (Filesystem) and mounted at `/var/lib/etcd-member` — the quorum's fleet namespace on the data planes is `status.fleet.id`, NOT the EtcdCluster name and NOT the mgmt-side namespace (ADR-0049)
On failure: stop — a FAIL row names the member and the check; classify it before touching anything (a member created before the storage rollout keeps hostPath until replaced and fails the PVC rows by design)
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 2 (its six per-member checks)

### Step 7: group 2b — the aws-nlb endpoint tier
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json 2>/dev/null \
      | jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' > "$tmp/ours.json"
    jq -r '.items[]
           | select((.spec.endpoint.provider // "external") == "aws-nlb")
           | [.metadata.namespace, .metadata.name, (.status.fleet.id // ""), (.status.endpoint // "")] | @tsv' "$tmp/ours.json" > "$tmp/nlb.tsv" 2>/dev/null || true
    if ! grep -q . "$tmp/nlb.tsv"; then
      echo "no live aws-nlb quorums; endpoint-tier checks skipped (run after launch)"
    else
      urls=""
      range="${ENDPOINT_PORT_RANGE:-2379-2428}"
      while IFS=$'\t' read -r ns quorum fid url; do
        [ -n "$quorum" ] && [ -n "$fid" ] || continue
        urls+="$url"$'\n'
        slot=""
        while read -r name arn dns state; do
          [ -n "$name" ] || continue
          tagged="$(aws elbv2 describe-listeners --load-balancer-arn "$arn" \
              --query 'Listeners[].ListenerArn' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null \
            | tr '\t' '\n' | grep . \
            | xargs -r -n 20 aws --profile "$AWS_PROFILE" --region "$AWS_REGION" elbv2 describe-tags \
                --query "TagDescriptions[?Tags[?Key=='etcdcluster' && Value=='$fid']].ResourceArn" \
                --output text --resource-arns 2>/dev/null \
            | tr '\t' '\n' | grep . || true)"
          for larn in $tagged; do
            lport="$(aws elbv2 describe-listeners --listener-arns "$larn" \
              --query 'Listeners[0].Port' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
            slot="$name $dns:$lport"
          done
        done < <(aws elbv2 describe-load-balancers \
            --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].[LoadBalancerName,LoadBalancerArn,DNSName,State.Code]" \
            --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null \
            | grep -E "^$FLEET-vip-[0-9]+[[:space:]]" | sort -V || true)
        port="${url##*:}"
        if [ -n "$slot" ] && [ "$url" = "https://${slot#* }" ] \
           && [ "$port" -ge "${range%-*}" ] && [ "$port" -le "${range#*-}" ]; then
          echo "PASS $ns/$quorum: status.endpoint is the pool slot AWS holds for it, port in $range"
        else
          echo "FAIL $ns/$quorum: status.endpoint ($url) vs the pool slot ($slot)"
        fi
        tgname="$fid-tg"
        tg="$(aws elbv2 describe-target-groups --names "$tgname" \
          --query 'TargetGroups[0].TargetGroupArn' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
        have="$(aws elbv2 describe-target-health --target-group-arn "$tg" \
          --query 'TargetHealthDescriptions[].[Target.Id,Target.Port]' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null \
          | awk 'NF >= 2 {print $1 ":" $2}' | sort -u || true)"
        want=""
        for c in "${DATA_PLANES[@]}"; do
          for svc in $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$fid" get services -o name 2>/dev/null \
              | sed -n "s|^service/$quorum-||p" || true); do
            [ -n "$svc" ] || continue
            for ip in $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$fid" get endpointslice \
                -l "kubernetes.io/service-name=$quorum-$svc" \
                -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true); do
              want+="$ip:2379"$'\n'
            done
          done
        done
        want="$(printf '%s' "$want" | sort -u)"
        if [ -n "$have" ] && [ "$have" = "$want" ]; then
          echo "PASS $ns/$quorum: TG targets equal the member pod IPs on :2379"
        else
          echo "FAIL $ns/$quorum: TG targets vs member pod IPs"
          printf 'have:\n%s\nwant:\n%s\n' "$have" "$want"
        fi
      done < "$tmp/nlb.tsv"
      dups="$(printf '%s' "$urls" | sort | uniq -d | grep -c . || true)"
      [ "$dups" = 0 ] && echo "PASS no two live aws-nlb quorums publish the same (NLB, port)" \
        || echo "FAIL $dups duplicated endpoint(s)"
      over=0
      while read -r name arn dns state; do
        [ -n "$name" ] || continue
        n="$(aws elbv2 describe-listeners --load-balancer-arn "$arn" \
          --query 'length(Listeners)' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || echo 0)"
        [ "$n" -le 50 ] || over=1
        echo "$name: $n listeners"
      done < <(aws elbv2 describe-load-balancers \
          --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].[LoadBalancerName,LoadBalancerArn,DNSName,State.Code]" \
          --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null \
          | grep -E "^$FLEET-vip-[0-9]+[[:space:]]" | sort -V || true)
      [ "$over" = 0 ] && echo "PASS no pool NLB exceeds the 50-listener quota" || echo "FAIL a pool NLB exceeds 50 listeners"
    fi
    rm -rf "$tmp"
Expect: either the single skipped line, or per aws-nlb quorum two PASS (or FAIL) rows, a per-NLB listener count, and the uniqueness/quota rows
Success: every live aws-nlb quorum's `status.endpoint` is exactly the pool NLB DNS and the port of the listener AWS holds TAGGED with that quorum (the published URL agrees with the store, and the port lies inside the operator's `--endpoint-port-range`), its target group holds exactly the member pod IPs on `:2379` (what the planes' LBCs reconcile through TargetGroupBindings — targets outside the NLB's VPC carry `AvailabilityZone: all`, which is expected), no two quorums share an (NLB, port), and no pool NLB exceeds 50 listeners
On failure: stop — a target-group mismatch means the LBC reconciliation or the EndpointSlices are behind; re-run once before reporting
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 2b (via the read-only nlb.sh verbs: `slot`, `status`, `pool`)

### Step 8: node-to-node NodePort paths over the TGW
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json 2>/dev/null \
      | jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' > "$tmp/ours.json"
    jq -r '.items[]
           | .metadata.namespace as $ns
           | .metadata.name as $q
           | .status.memberStatuses[]?
           | [$ns, $q, .dataPlane, .name, .clientEndpoint, .peerEndpoint] | @tsv' "$tmp/ours.json" > "$tmp/members.tsv" 2>/dev/null || true
    ns="eqo-verify"
    if ! grep -q . "$tmp/members.tsv"; then
      echo "no live member endpoints; node-to-node checks skipped (run after launch)"
    else
      IFS=$'\t' read -r mns quorum dstdp _member client_url peer_url < "$tmp/members.tsv"
      dst_ip="${client_url#https://}"; dst_ip="${dst_ip%:*}"
      cport="${client_url##*:}"; pport="${peer_url##*:}"
      for src in "${DATA_PLANES[@]}"; do
        [ "$src" != "$dstdp" ] || continue
        if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$src" -n "$ns" exec client -- \
             bash -c "timeout 5 bash -c 'exec 3<>/dev/tcp/$dst_ip/$cport'" 2>/dev/null; then
          echo "PASS $src -> $dstdp $dst_ip:$cport (client NodePort over TGW)"
        else
          echo "FAIL $src -> $dstdp $dst_ip:$cport"
        fi
        if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$src" -n "$ns" exec client -- \
             bash -c "timeout 5 bash -c 'exec 3<>/dev/tcp/$dst_ip/$pport'" 2>/dev/null; then
          echo "PASS $src -> $dstdp $dst_ip:$pport (peer NodePort over TGW)"
        else
          echo "FAIL $src -> $dstdp $dst_ip:$pport"
        fi
      done
    fi
    rm -rf "$tmp"
Expect: either the skipped line, or per source plane two PASS (or FAIL) rows dialing ONE member's client and peer NodePorts
Success: every other data plane's node reaches the destination member's node on BOTH NodePorts over the TGW — the raft peer path; connection refused means packets arrived (the member may be down), a timeout means the path is dead
On failure: stop — routes green plus this dead is a security-group gap; report both planes' cluster SG rules
Idempotent: yes (read-only probes through the Step 4 pods)
CI equivalent: `scripts/aws/verify.sh` group 2 (its node-to-node tail)

### Step 9: group 3 — member node egress through the NAT
Command:
    ns="eqo-verify"
    for c in "${DATA_PLANES[@]}"; do
      if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$ns" exec client \
           -- curl -s -m 10 -o /dev/null https://quay.io/v2/ 2>/dev/null; then
        echo "PASS $c member node -> internet (NAT)"
      else
        echo "FAIL $c member node -> internet (NAT)"
      fi
    done
Expect: one PASS (or FAIL) line per data plane
Success: every plane's node completes an HTTPS round trip to a public registry — image pulls work without ECR endpoints because egress rides the NAT instance (any HTTP status proves the path; 401 is normal)
On failure: stop — a plane whose node cannot egress blackholes every image pull; check that plane's bastion NAT service
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 3

### Step 10: group 4 — the STS identity chain
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    arn="arn:aws:iam::$account:role/$DP_ADMIN_ROLE"
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    for c in "${DATA_PLANES[@]}"; do
      ae="$(aws eks describe-access-entry --cluster-name "$FLEET-$c" --principal-arn "$arn" \
        --query '[accessEntry.type,accessEntry.username,accessEntry.kubernetesGroups]' --output text \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null | tr '\t\n' '  ' || true)"
      [ "${ae%% *}" = STANDARD ] && [[ " $ae " == *" $CONTROL_K8S_GROUP "* ]] \
        && echo "PASS $c: access entry maps $DP_ADMIN_ROLE to $CONTROL_K8S_GROUP (STANDARD)" \
        || echo "FAIL $c: access entry ($ae)"
      if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get clusterrole "$CONTROL_K8S_GROUP" >/dev/null 2>&1 \
         && kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get clusterrolebinding "$CONTROL_K8S_GROUP" >/dev/null 2>&1; then
        echo "PASS $c: control ClusterRole + group binding present"
      else
        echo "FAIL $c: control ClusterRole + group binding missing"
      fi
      if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$qns" get serviceaccount quorum-control >/dev/null 2>&1; then
        echo "FAIL $c: static quorum-control ServiceAccount remains"
      else
        echo "PASS $c: no static quorum-control ServiceAccount"
      fi
      cluster_name="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" \
        -o jsonpath='{.spec.sts.clusterName}' 2>/dev/null || true)"
      kcs="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" \
        -o jsonpath='{.spec.kubeconfigSecret.name}' 2>/dev/null || true)"
      [ "$cluster_name" = "$FLEET-$c" ] && [ -z "$kcs" ] \
        && echo "PASS $c: Dataplane on spec.sts with no kubeconfigSecret" \
        || echo "FAIL $c: Dataplane profile ($cluster_name/$kcs)"
      if kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$qns" get secret "$c-kubeconfig" >/dev/null 2>&1; then
        echo "FAIL mgmt: $c-kubeconfig Secret remains"
      else
        echo "PASS mgmt: no $c-kubeconfig Secret"
      fi
    done
    if [ "$cp_eks" = 1 ]; then
      doc="$(aws iam get-role --role-name "$DP_ADMIN_ROLE" --query 'Role.AssumeRolePolicyDocument' --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
      if printf '%s' "$doc" | grep -q "system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager" \
         && printf '%s' "$doc" | grep -q "oidc-provider"; then
        echo "PASS mgmt: $DP_ADMIN_ROLE trust pins the control operator SA via OIDC"
      else
        echo "FAIL mgmt: $DP_ADMIN_ROLE trust is not pinned"
      fi
      if aws iam get-role-policy --role-name "$FLEET-$cp_member-control-operator" --policy-name sts-assume-role \
           --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        echo "PASS mgmt: $FLEET-$cp_member-control-operator carries the sts-assume-role policy"
      else
        echo "FAIL mgmt: sts-assume-role policy missing"
      fi
      args="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n etcd-multicluster-operator \
        get deployment etcd-multicluster-operator-controller-manager \
        -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' 2>/dev/null || true)"
      printf '%s\n' "$args" | grep -Fqx -- "--aws-sts-role-arn=$arn" \
        && echo "PASS mgmt: control operator Deployment carries --aws-sts-role-arn" \
        || echo "FAIL mgmt: control operator Deployment lacks --aws-sts-role-arn"
    else
      echo "control-plane identity rows: the control-plane target is external ($cp_ctx) - the control identity and operator flag rows are that cluster's own layer's (mco-rosa-identity / mco-rosa-verify); skipped"
    fi
Expect: five PASS (or FAIL) rows per data plane (the fifth is the per-plane `mgmt: no <c>-kubeconfig Secret` row), then the three mgmt rows (trust pin, assume-role policy, operator flag) — on an external control-plane target, the per-plane rows plus the control-identity skip note instead of the three mgmt rows
Success: the whole AWS-native chain holds — every plane's STANDARD access entry maps the dp-admin role to the control group, the control RBAC is present, nothing static remains (no quorum-control SA, no per-plane kubeconfig Secret), every Dataplane is on `spec.sts`, the dp-admin trust pins the control SA through the mgmt OIDC provider, the mgmt role may assume it, and the operator carries the flag
On failure: stop — a FAIL here is an identity-layer defect (see `mco-aws-identity`); report the row
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 4

### Step 11: group 4b — IAM policy smoke, mgmt rows (live == rendered, analyzer, simulator)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    if [ "$cp_eks" != 1 ]; then
      echo "control-plane target is not the fleet's EKS control member - the EKS control identity documents do not exist (that cluster's identity is mco-rosa-identity's); group 4b mgmt rows skipped"
      exit 0
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$cp_member" \
      --query 'cluster.identity.oidc.issuer' --output text)"
    key="${issuer#https://}"
    sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
    role="$FLEET-$cp_member-control-operator"
    trust="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator.trust.json.tpl \
      "OIDC_PROVIDER_ARN=arn:aws:iam::$account:oidc-provider/$key" "OIDC_ISSUER=$key" "CONTROL_SERVICE_ACCOUNT_SUBJECT=$sub")"
    nlb="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator-nlb.policy.json.tpl \
      "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$account" "RESOURCE_PREFIX=$FLEET" "NLB_NAME=$FLEET-vip")"
    assume="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/control-operator-assume-dataplane.policy.json.tpl \
      "DATAPLANE_ADMIN_ROLE_ARN=arn:aws:iam::$account:role/$DP_ADMIN_ROLE")"
    live="$(aws iam get-role --role-name "$role" --query 'Role.AssumeRolePolicyDocument' --output json \
      --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$trust" | jq -S .)" ] \
      && echo "PASS mgmt: $role trust == rendered" || echo "FAIL mgmt: $role trust != rendered"
    for pol in nlb-lifecycle sts-assume-role; do
      case "$pol" in
        nlb-lifecycle) doc="$nlb" ;;
        sts-assume-role) doc="$assume" ;;
      esac
      live="$(aws iam get-role-policy --role-name "$role" --policy-name "$pol" --query PolicyDocument --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$doc" | jq -S .)" ] \
        && echo "PASS mgmt: $role $pol == rendered" || echo "FAIL mgmt: $role $pol != rendered"
    done
    for spec in "trust RESOURCE_POLICY" "nlb-lifecycle IDENTITY_POLICY" "sts-assume-role IDENTITY_POLICY"; do
      label="${spec%% *}"; ptype="${spec#* }"
      rtype=""; [ "$ptype" = RESOURCE_POLICY ] && rtype=AWS::IAM::AssumeRolePolicyDocument
      case "$label" in trust) doc="$trust" ;; nlb-lifecycle) doc="$nlb" ;; sts-assume-role) doc="$assume" ;; esac
      found="$(aws accessanalyzer validate-policy --policy-document "$doc" --policy-type "$ptype" \
        ${rtype:+--validate-policy-resource-type "$rtype"} \
        --query 'findings' --output json --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      n="$(printf '%s' "$found" | jq '[.[]? | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")] | length')"
      [ "$n" = 0 ] && echo "PASS mgmt: $role $label passes Access Analyzer" || echo "FAIL mgmt: $role $label analyzer findings"
    done
    got="$(aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::$account:role/$role" \
      --action-names elasticloadbalancing:CreateLoadBalancer \
      --resource-arns "arn:aws:elasticloadbalancing:$AWS_REGION:$account:loadbalancer/net/$FLEET-vip-0/0123456789abcdef" \
      --query 'EvaluationResults[0].EvalDecision' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
    [ "$got" = allowed ] && echo "PASS mgmt: $role CreateLoadBalancer on a $FLEET-vip-0 NLB ARN = allowed" \
      || echo "FAIL mgmt: $role CreateLoadBalancer on the pool NLB ARN ($got)"
    got="$(aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::$account:role/$role" \
      --action-names elasticloadbalancing:CreateLoadBalancer \
      --resource-arns "arn:aws:elasticloadbalancing:$AWS_REGION:$account:loadbalancer/net/other/0123456789abcdef" \
      --query 'EvaluationResults[0].EvalDecision' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
    [ "$got" = implicitDeny ] && echo "PASS mgmt: $role CreateLoadBalancer on a foreign NLB ARN = implicitDeny" \
      || echo "FAIL mgmt: $role CreateLoadBalancer on a foreign NLB ARN ($got)"
Expect: three `== rendered` rows, three analyzer rows and two simulator rows, all PASS — on an external control-plane target, the single skip line instead
Success: the live mgmt documents equal the versioned templates rendered for THIS binding (canonical JSON), Access Analyzer returns zero ERROR/SECURITY_WARNING findings on each rendered document, and the simulator answers the exact #35 ARN shapes — the pool NLB name allowed, a foreign NLB denied
On failure: stop — a `!= rendered` row is drift (report the role, the policy and the canonical diff); a simulator FAIL names the Sid that is wrong
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 4b (its mgmt rows)

### Step 12: group 4b — IAM policy smoke, dp-admin and per-plane LBC rows
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    sub="system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager"
    lbcsub="system:serviceaccount:kube-system:aws-load-balancer-controller"
    if [ "$cp_eks" = 1 ]; then
      issuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$cp_member" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      key="${issuer#https://}"
      trust="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/dataplane-admin.trust.json.tpl \
        "CONTROL_ROLE_ARN=arn:aws:iam::$account:role/$FLEET-$cp_member-control-operator" \
        "OIDC_PROVIDER_ARN=arn:aws:iam::$account:oidc-provider/$key" "OIDC_ISSUER=$key" \
        "CONTROL_SERVICE_ACCOUNT_SUBJECT=$sub")"
    else
      trust="$(jq -n '{Version: "2012-10-17", Statement: []}')"
      echo "control-plane target is external - the dp-admin trust's control identity is the OpenShift layer's appended statement (mco-rosa-identity checks it); only the empty-statement base is rendered here"
    fi
    arns="$(printf '%s\n' "${DATA_PLANES[@]}" | jq -R -s -r \
      --arg region "$AWS_REGION" --arg account "$account" --arg prefix "$FLEET" \
      'split("\n")[:-1]
       | map("arn:aws:eks:" + $region + ":" + $account + ":cluster/" + $prefix + "-" + .)
       | "[\n" + (map("        \"" + . + "\"") | join(",\n")) + "\n      ]"')"
    policy="$(scripts/aws/iam-render.sh control-operator/config/aws/iam/dataplane-admin.policy.json.tpl \
      "DATAPLANE_CLUSTER_ARNS=$arns")"
    if [ "$cp_eks" = 1 ]; then
      live="$(aws iam get-role --role-name "$DP_ADMIN_ROLE" --query 'Role.AssumeRolePolicyDocument' --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$trust" | jq -S .)" ] \
        && echo "PASS mgmt: $DP_ADMIN_ROLE trust == rendered" || echo "FAIL mgmt: $DP_ADMIN_ROLE trust != rendered"
    fi
    live="$(aws iam get-role-policy --role-name "$DP_ADMIN_ROLE" --policy-name etcd-dataplane-admin --query PolicyDocument --output json \
      --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$policy" | jq -S .)" ] \
      && echo "PASS mgmt: $DP_ADMIN_ROLE etcd-dataplane-admin == rendered" || echo "FAIL mgmt: $DP_ADMIN_ROLE etcd-dataplane-admin != rendered"
    for c in "${DATA_PLANES[@]}"; do
      cissuer="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" \
        --query 'cluster.identity.oidc.issuer' --output text)"
      ckey="${cissuer#https://}"
      role="$FLEET-$c-lbc"
      ttrust="$(scripts/aws/iam-render.sh aws/roles/plane-lbc.trust.json.tpl \
        "OIDC_PROVIDER_ARN=arn:aws:iam::$account:oidc-provider/$ckey" "OIDC_ISSUER=$ckey" \
        "LBC_SERVICE_ACCOUNT_SUBJECT=$lbcsub")"
      tpolicy="$(scripts/aws/iam-render.sh aws/roles/plane-lbc.policy.json.tpl \
        "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$account" "RESOURCE_PREFIX=$FLEET")"
      live="$(aws iam get-role --role-name "$role" --query 'Role.AssumeRolePolicyDocument' --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$ttrust" | jq -S .)" ] \
        && echo "PASS $c: LBC role trust == rendered" || echo "FAIL $c: LBC role trust != rendered"
      live="$(aws iam get-role-policy --role-name "$role" --policy-name targetgroup-membership --query PolicyDocument --output json \
        --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [ "$(printf '%s' "$live" | jq -S .)" = "$(printf '%s' "$tpolicy" | jq -S .)" ] \
        && echo "PASS $c: LBC role targetgroup-membership == rendered" || echo "FAIL $c: LBC role targetgroup-membership != rendered"
      for spec in "trust RESOURCE_POLICY" "policy IDENTITY_POLICY"; do
        kind="${spec%% *}"; ptype="${spec#* }"
        rtype=""; [ "$ptype" = RESOURCE_POLICY ] && rtype=AWS::IAM::AssumeRolePolicyDocument
        case "$kind" in trust) doc="$ttrust" ;; policy) doc="$tpolicy" ;; esac
        found="$(aws accessanalyzer validate-policy --policy-document "$doc" --policy-type "$ptype" \
        ${rtype:+--validate-policy-resource-type "$rtype"} \
          --query 'findings' --output json --profile "$AWS_PROFILE" --region "$AWS_REGION")"
        n="$(printf '%s' "$found" | jq '[.[]? | select(.findingType == "ERROR" or .findingType == "SECURITY_WARNING")] | length')"
        [ "$n" = 0 ] && echo "PASS $c: LBC role $kind passes Access Analyzer" || echo "FAIL $c: LBC role $kind analyzer findings"
      done
      got="$(aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::$account:role/$role" \
        --action-names elasticloadbalancing:DescribeTargetGroups --resource-arns "*" \
        --query 'EvaluationResults[0].EvalDecision' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
      [ "$got" = allowed ] && echo "PASS $c: LBC role DescribeTargetGroups on * = allowed" \
        || echo "FAIL $c: LBC role DescribeTargetGroups on * ($got)"
      got="$(aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::$account:role/$role" \
        --action-names elasticloadbalancing:RegisterTargets \
        --resource-arns "arn:aws:elasticloadbalancing:$AWS_REGION:$account:targetgroup/harness-quorum-tg/84cffabc12345678" \
        --query 'EvaluationResults[0].EvalDecision' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
      [ "$got" = allowed ] && echo "PASS $c: LBC role RegisterTargets on a <quorum>-tg ARN = allowed" \
        || echo "FAIL $c: LBC role RegisterTargets on a quorum TG ARN ($got)"
      got="$(aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::$account:role/$role" \
        --action-names elasticloadbalancing:RegisterTargets \
        --resource-arns "arn:aws:elasticloadbalancing:$AWS_REGION:$account:targetgroup/foreign/0123456789abcdef" \
        --query 'EvaluationResults[0].EvalDecision' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
      [ "$got" = implicitDeny ] && echo "PASS $c: LBC role RegisterTargets on a foreign target group = implicitDeny" \
        || echo "FAIL $c: LBC role RegisterTargets on a foreign target group ($got)"
    done
Expect: two dp-admin `== rendered` rows, then per data plane two `== rendered`, two analyzer and three simulator rows — on an external control-plane target, the dp-admin policy row (not its trust row) plus the per-plane rows
Success: every harness/product role's live documents equal the renders and pass the analyzer, and the simulator answers the exact #35 ARN shapes per plane — quorum target groups allowed (`DescribeTargetGroups` with `Resource *`, `RegisterTargets` on a `<quorum>-tg/<16-hex-id>` ARN), a foreign target group implicitDeny
On failure: stop — as Step 11; a FAIL names the role and the Sid
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 4b (its dp-admin and per-plane rows)

### Step 13: group 4c — members are IAM-free
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    mons=etcd-multicluster-member-operator
    msa=etcd-multicluster-member-operator-controller-manager
    for c in "${DATA_PLANES[@]}"; do
      ann="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$mons" get serviceaccount "$msa" \
        -o json 2>/dev/null | jq -r '.metadata.annotations["eks.amazonaws.com/role-arn"] // empty' || true)"
      [ -z "$ann" ] && echo "PASS $c: member operator ServiceAccount carries no IRSA annotation" \
        || echo "FAIL $c: member operator ServiceAccount is annotated ($ann)"
    done
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json 2>/dev/null \
      | jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' > "$tmp/ours.json"
    jq -r '.items[] | [.metadata.name, (.status.fleet.id // "")] | @tsv' "$tmp/ours.json" 2>/dev/null | while IFS=$'\t' read -r quorum fid; do
      [ -n "$quorum" ] && [ -n "$fid" ] || continue
      for c in "${DATA_PLANES[@]}"; do
        bad="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$fid" get pods -o json 2>/dev/null \
          | jq -r '
            [.items[] | select(
              ([.spec.containers[]?.env[]? | select(.name == "AWS_ROLE_ARN" or .name == "AWS_WEB_IDENTITY_TOKEN_FILE")] | length > 0)
              or ([.spec.volumes[]? | select(
                    .name == "aws-iam-token"
                    or ([.projected.sources[]?.serviceAccountToken.audience // empty] | index("sts.amazonaws.com") != null))] | length > 0)
            )] | length' 2>/dev/null || true)"
        [ "${bad:-1}" = 0 ] && echo "PASS $c/$quorum: no pod in the quorum namespace carries IAM credentials" \
          || echo "FAIL $c/$quorum: pods carry IAM credentials"
      done
    done
    rm -rf "$tmp"
Expect: one row per data plane for the ServiceAccount, and (when quorums are live) one row per plane per quorum namespace
Success: the member operator's ServiceAccount carries no IRSA annotation and no pod in any quorum namespace carries IRSA credentials (env vars or a projected sts token) — the member operator and member pods need ZERO IAM; Kubernetes access flows through the access entry the control side owns
On failure: stop — a FAIL is a contract violation (note 25321100); report the plane and the offending shape
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 4c

### Step 14: group 5 — failure-domain policy plumbing
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    actions="$(aws iam get-role-policy --role-name "$DP_ADMIN_ROLE" --policy-name etcd-dataplane-admin \
      --query 'PolicyDocument.Statement[].Action' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
    actions=" $(printf '%s' "$actions" | tr -s '[:space:]' ' ') "
    [[ "$actions" == *" ec2:DescribeSubnets "* && "$actions" == *" eks:DescribeCluster "* ]] \
      && echo "PASS mgmt: $DP_ADMIN_ROLE policy allows ec2:DescribeSubnets and eks:DescribeCluster" \
      || echo "FAIL mgmt: $DP_ADMIN_ROLE policy actions ($actions)"
    for c in "${DATA_PLANES[@]}"; do
      subnets="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --stack-name "$FLEET-$c-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text)"
      want="$(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" --subnet-ids ${subnets//,/ } \
        --query 'Subnets[].AvailabilityZoneId' --output text | tr '\t' '\n' | sort | paste -sd' ' -)"
      ids="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" \
        -o jsonpath='{.status.zones[*].id}' 2>/dev/null || true)"
      bare="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" -o json 2>/dev/null \
        | jq '[.status.zones[]? | select((.name // "") == "" or ((.subnets // []) | length) == 0)] | length' || true)"
      got="$(printf '%s\n' "$ids" | tr ' ' '\n' | sort | paste -sd' ' -)"
      [ -n "$ids" ] && [ "$got" = "$want" ] && [ "${bare:-1}" -eq 0 ] \
        && echo "PASS $c: Dataplane status.zones hydrated (the VPC's zone ids, with names and subnets)" \
        || echo "FAIL $c: Dataplane status.zones ($got vs $want, bare $bare)"
      doc="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$c" -o json 2>/dev/null || true)"
      if [ -n "$doc" ] && printf '%s' "$doc" | jq -e '
        if any(.status.conditions[]?; .type == "Ready" and .status == "True")
        then (.status.members != null)
             and (if ((.status.zones // []) | length) > 0
                  then ([.status.zones[].members] | all(. != null))
                       and (([.status.zones[].members] | add) == .status.members)
                  else true end)
        else true end' >/dev/null; then
        echo "PASS $c: Ready Dataplane reports status.members (zoned planes: per-zone counts sum to it)"
      else
        echo "FAIL $c: Dataplane member counts (status.members / zones[].members)"
      fi
      pools="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodepools \
        -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
      replicas="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodepool "$MEMBER_DYNAMIC_POOL" \
        -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
      zones="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodepool "$MEMBER_DYNAMIC_POOL" -o json 2>/dev/null \
        | jq '[.spec.template.spec.requirements[]? | select(.key == "topology.kubernetes.io/zone")] | length' || true)"
      anchors="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodes \
        -l eqo.harness/member-anchor -o name 2>/dev/null || true)"
      [ "$pools" = "$MEMBER_DYNAMIC_POOL" ] && [ -z "$replicas" ] && [ "$zones" = 0 ] && [ -z "$anchors" ] \
        && echo "PASS $c: one member NodePool ($MEMBER_DYNAMIC_POOL), dynamic, no zone requirement; no static or anchor pool, no anchor-labelled node" \
        || echo "FAIL $c: member NodePool shape ($pools/$replicas/$zones/$anchors)"
    done
    if [ "$cp_eks" = 1 ]; then
      args="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n etcd-multicluster-operator \
        get deployment etcd-multicluster-operator-controller-manager \
        -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' 2>/dev/null || true)"
      if printf '%s\n' "$args" | grep -q -- '--max-members-per-node'; then
        echo "FAIL mgmt: control operator carries the retired --max-members-per-node flag"
      else
        echo "PASS mgmt: control operator carries no --max-members-per-node flag"
      fi
    else
      echo "control-operator flag row: the control-plane target is external ($cp_ctx) - that cluster's operator posture is mco-rosa-verify's; skipped"
    fi
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json 2>/dev/null \
      | jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' > "$tmp/ours.json"
    jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv' "$tmp/ours.json" 2>/dev/null | while IFS=$'\t' read -r ns quorum; do
      [ -n "$quorum" ] || continue
      gen="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" get etcdcluster "$quorum" \
        -o jsonpath='{.metadata.generation}')"
      cgen="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" get etcdcluster "$quorum" \
        -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].observedGeneration}')"
      status="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" get etcdcluster "$quorum" \
        -o jsonpath='{.status.conditions[?(@.type=="PlacementVerified")].status}')"
      [ "$cgen" = "$gen" ] && [ "$status" = True ] \
        && echo "PASS $ns/$quorum: PlacementVerified=True (current generation)" \
        || echo "FAIL $ns/$quorum: PlacementVerified ($status, gen $cgen/$gen)"
    done
    rm -rf "$tmp"
Expect: the dp-admin action row, per data plane a zones row, a member-counts row and a NodePool row, the flag row, and (when quorums are live) one PlacementVerified row per quorum — on an external control-plane target, the flag row is its skip note instead
Success: zones are observed not declared (every Dataplane carries the three hydrated zone ids of its VPC — derived from its private subnets, region-agnostic), every Ready Dataplane reports its plane-wide `status.members` with per-zone counts that sum to it on zoned planes (the load-aware selector's inputs, #53/ADR-0048), every plane runs exactly one dynamic unpinned member NodePool with no anchor residue, the control operator carries no retired density flag, and every live harness quorum reports `PlacementVerified=True` for its current generation; no node count is asserted anywhere — planes scale from zero
On failure: stop — a zones FAIL means the dp-admin policy or the operator's zone hydration is broken; report the plane
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 5

### Step 15: group 6 — control-owned placement
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json 2>/dev/null \
      | jq '{items: [.items[] | select(.metadata.labels["harness-quorum"] == "true")]}' > "$tmp/ours.json"
    jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv' "$tmp/ours.json" 2>/dev/null | while IFS=$'\t' read -r ns quorum; do
      [ -n "$quorum" ] || continue
      want="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" get etcdcluster "$quorum" \
        -o jsonpath='{.spec.members}')"
      cur="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" get etcdcluster "$quorum" \
        -o jsonpath='{.status.placement.current[*].name}' | wc -w)"
      [ "$cur" = "$want" ] \
        && echo "PASS $ns/$quorum: placement.current counts spec.members" \
        || echo "FAIL $ns/$quorum: placement.current ($cur) vs spec.members ($want)"
      cur_l="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" get etcdcluster "$quorum" \
        -o jsonpath='{.status.placement.current[*].name}' | tr ' ' '\n' | sort | paste -sd, -)"
      tgt="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$ns" get etcdcluster "$quorum" \
        -o jsonpath='{.status.placement.target[*].name}' | tr ' ' '\n' | sort | paste -sd, -)"
      [ "$cur_l" = "$tgt" ] \
        && echo "PASS $ns/$quorum: placement.target equals placement.current (settled)" \
        || echo "FAIL $ns/$quorum: placement target ($tgt) vs current ($cur_l)"
    done
    if [ "$(jq '.items | length' "$tmp/ours.json" 2>/dev/null || echo 0)" = 0 ]; then
      echo "no harness quorums live; placement checks skipped (run after launch)"
    fi
    rm -rf "$tmp"
Expect: per live harness quorum, two PASS (or FAIL) rows; or the skipped line when none are live
Success: every live quorum's `status.placement.current` counts `spec.members` and its target equals its current set-wise — a settled quorum, nothing in flight
On failure: stop — a mismatch means a placement change is mid-flight; re-run once before reporting
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 6

### Step 16: group 7 — zero-quorum residue
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac
    done
    cp_member="$c"
    cp_eks=0
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      cp_ctx="$CONTROL_PLANE_CTX"; cp_cfg="$HOME/.kube/config"
    elif [ -n "$cp_member" ]; then
      cp_ctx="$FLEET-$cp_member"; cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_eks=1
    else
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context (the mixed shape passes the ROSA control cluster's)"
      exit 1
    fi
    n="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o name 2>/dev/null | grep -c . || true)"
    if [ "$n" = 0 ]; then
      nlbs="$(aws elbv2 describe-load-balancers \
        --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].LoadBalancerName" \
        --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null \
        | tr '\t' '\n' | grep -cE "^$FLEET-vip-[0-9]+$" || true)"
      [ "$nlbs" = 0 ] && echo "PASS no EtcdCluster on the fleet: zero pool NLBs ($FLEET-vip-*)" \
        || echo "FAIL $nlbs pool NLB(s) remain with zero quorums"
      vols="$(aws ec2 describe-volumes --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
        --query "length(Volumes[?State=='available'])" --output text 2>/dev/null || echo 0)"
      [ "$vols" = 0 ] && echo "PASS no EtcdCluster on the fleet: zero available member EBS volumes" \
        || echo "FAIL $vols available member EBS volume(s) remain"
    else
      echo "EtcdClusters exist on the fleet; zero-residue checks skipped"
    fi
Expect: either the two zero-residue rows, or the skipped line
Success: with NO EtcdCluster on the fleet at all (a foreign quorum legitimately holds a pool NLB and its volumes), the pool is empty and no member volume was left unattached
On failure: stop — residue with zero quorums is the operator's delete path failing to reap; report the names
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` group 7

### Step 17: delete the probe namespaces
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" delete namespace eqo-verify --ignore-not-found --wait=false
    done
Expect: one `namespace/eqo-verify deleted` (or `not found`) line per cluster
Success: the probe namespaces are gone or terminating — a probe pod left behind holds a paid node on a zero-scale plane, which is why the cleanup runs in build mode (the control guard admits exactly this delete for exactly these namespaces)
On failure: stop — report the cluster
Idempotent: yes (`--ignore-not-found`; a terminating namespace is waited out by the next run's Step 3)
CI equivalent: `scripts/aws/verify.sh` `cleanup` (its EXIT trap)

### Step 18 (OPTIONAL — measurement, no assertions): node probes — storage
Command:
    c="${DATA_PLANES[0]}"
    ns="eqo-probe"
    image="${PROBE_IMAGE:-$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")}"
    [ -n "$image" ] || { echo "no probe image: run mco-aws-registry (writes ECR_ETCD_IMAGE_V2 to images.env) or set PROBE_IMAGE"; exit 1; }
    data_root="${MEMBER_DATA_ROOT:-/var/lib/etcd-quorum}"
    node="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get pods -A \
      -l app.kubernetes.io/name=etcd-member -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true)"
    if [ -z "$node" ]; then
      node="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    fi
    if [ -z "$node" ]; then
      echo "$c: no node on the plane (it scales from zero; launch a quorum first) — skipped"
    else
      echo "$c: probing node $node"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" wait --for=delete "namespace/$ns" --timeout=180s >/dev/null 2>&1 || true
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" create namespace "$ns" --dry-run=client -o yaml \
        | kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" apply -f -
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" label namespace "$ns" \
        pod-security.kubernetes.io/enforce=privileged --overwrite
      probe() {
        name="$1"; setype="$2"; priv="$3"; script="$4"; sel=""
        [ -n "$setype" ] && sel="      seLinuxOptions: {type: $setype}"
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$ns" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata: {name: $name}
    spec:
      nodeName: $node
      hostNetwork: true
      restartPolicy: Never
      containers:
      - name: probe
        image: $image
        command: ["/bin/sh", "-c", $(printf '%s' "$script" | jq -Rs .)]
        securityContext:
          runAsUser: 0
          privileged: $priv
    $sel
        volumeMounts:
        - {name: data, mountPath: /data}
        - {name: host, mountPath: /host, readOnly: true}
      volumes:
      - name: data
        hostPath: {path: $data_root, type: DirectoryOrCreate}
      - name: host
        hostPath: {path: /}
    EOF
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$ns" wait --for=condition=Ready "pod/$name" --timeout=300s >/dev/null 2>&1 || true
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$name" --timeout=300s >/dev/null 2>&1 || true
        kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$ns" logs "$name" 2>&1 || true
      }
      echo "== 1. mounts"
      probe mounts "" true "
    chroot /host findmnt -no SOURCE,FSTYPE,OPTIONS -T $data_root 2>/dev/null || findmnt -no SOURCE,FSTYPE,OPTIONS -T /data
    echo kubelet: \$(chroot /host findmnt -no SOURCE,FSTYPE -T /var/lib/kubelet 2>/dev/null)
    echo root:    \$(chroot /host findmnt -no SOURCE,FSTYPE,OPTIONS -T / 2>/dev/null)
    chroot /host lsblk -o NAME,SIZE,TYPE,MOUNTPOINTS,MODEL 2>/dev/null || cat /proc/partitions
    "
      echo "== 2/3. write as root, no SELinux options, unprivileged"
      probe write-plain "" false 'set -e; mkdir -p /data/probe && echo ok > /data/probe/w && cat /data/probe/w && rm -rf /data/probe && echo WRITE_OK'
      echo "== 3. write with seLinuxOptions type=spc_t, unprivileged"
      probe write-spct spc_t false 'set -e; mkdir -p /data/probe && echo ok > /data/probe/w && cat /data/probe/w && rm -rf /data/probe && echo WRITE_OK'
      echo "== 3. write privileged"
      probe write-priv "" true 'set -e; mkdir -p /data/probe && echo ok > /data/probe/w && cat /data/probe/w && rm -rf /data/probe && echo WRITE_OK'
      echo "== 4. fdatasync latency on the data path (2300-byte dsync writes x 2000)"
      probe fsync "" true '
    mkdir -p /data/fsync-probe
    start=$(date +%s%N)
    dd if=/dev/zero of=/data/fsync-probe/wal bs=2300 count=2000 oflag=dsync 2>&1 | tail -1
    end=$(date +%s%N)
    echo "avg_per_dsync_write_us=$(( (end-start)/2000/1000 ))"
    rm -rf /data/fsync-probe
    '
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" delete namespace eqo-probe --ignore-not-found --wait=false
    fi
Expect: the node line, then four sections of probe output (mount table, three write probes each ending `WRITE_OK` or the denial, and the dd line with `avg_per_dsync_write_us=<n>`)
Success: the hostPath under `$data_root` is created and written by a root pod with no SELinux options (or with `spc_t`, or privileged — the smallest context that works decides the member's pod security context), the mount table shows which device the data path lands on (instance-store NVMe versus EBS is a 10x fsync difference), and the dsync average is RECORDED, not asserted — this is a measurement, and the storage decision it feeds is already made
On failure: stop — report the probe name and its output
Idempotent: yes (probe pods run to completion; the namespace is deleted at the end)
CI equivalent: `scripts/aws/node-probe.sh <c> storage`

### Step 19 (OPTIONAL — measurement, no assertions): node probes — peer-path and density
Command:
    c="${DATA_PLANES[0]}"
    ns="eqo-probe"
    image="${PROBE_IMAGE:-$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")}"
    [ -n "$image" ] || { echo "no probe image: run mco-aws-registry (writes ECR_ETCD_IMAGE_V2 to images.env) or set PROBE_IMAGE"; exit 1; }
    ca=/etc/etcd/tls/ca/ca.crt; cert=/etc/etcd/tls/server/tls.crt; keyf=/etc/etcd/tls/server/tls.key
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" get members -A -o json 2>/dev/null \
      | jq -r '.items[]
               | select(.status.clientNodePort > 0 and .status.peerNodePort > 0)
               | [(.status.podName // .metadata.name), .metadata.namespace, .spec.advertisement.address, .status.clientNodePort] | @tsv' \
      > "$tmp/members.tsv" 2>/dev/null || true
    if ! grep -q . "$tmp/members.tsv"; then
      echo "$c: no live member endpoints; nothing measured (run after launch)"
    else
      echo "== peer path through the per-member NodePort Services (ADR-0030 D8); all numbers RECORDED, not asserted"
      echo "ADR-0028 direct-path baseline: peer RTT avg 3.40-4.01 ms; WAL fsync avg 50-290 us; backend commit avg 180-1180 us"
      pct() { awk -v m="$2" -v q="$3" '
        index($1, m "_bucket{") == 1 {
          if (match($1, /le="[^"]*"/)) { le = substr($1, RSTART + 4, RLENGTH - 5); cnt[le] += $NF }
          next
        }
        ($1 == m "_count" || index($1, m "_count{") == 1) { total += $NF }
        END {
          if (total <= 0) { print "n/a"; exit }
          t = q * total; best = -1
          for (le in cnt) if (cnt[le] + 0 >= t) { b = (le == "+Inf") ? 1e18 : le + 0; if (best < 0 || b < best) { best = b; bestle = le } }
          if (best < 0) print "n/a"; else if (bestle == "+Inf") print "inf"; else print best
        }' "$1"; }
      avgs() { awk -v m="$2" '
        ($1 == m "_sum" || index($1, m "_sum{") == 1) { s += $NF; next }
        ($1 == m "_count" || index($1, m "_count{") == 1) { n += $NF; next }
        END { if (n > 0) printf "%.6f", s / n; else print "n/a" }' "$1"; }
      ms() { case "$1" in n/a|inf) printf '%s' "$1" ;; *) awk -v v="$1" 'BEGIN { printf "%.3f", v * 1000 }' ;; esac; }
      printf '%-28s %10s %10s %10s %11s %11s %11s %10s %10s %10s\n' \
        MEMBER RTT_P50 RTT_P99 RTT_AVG FSYNC_P50 FSYNC_P99 FSYNC_AVG CMT_P50 CMT_P99 CMT_AVG
      while IFS=$'\t' read -r pod mns addr cport; do
        [ -n "$pod" ] || continue
        out="$tmp/m.$pod.metrics"
        url="https://$addr:$cport/metrics"
        if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n "$mns" exec "$pod" -c etcd -- \
             curl -s --max-time 10 --cacert "$ca" --cert "$cert" --key "$keyf" "$url" \
             > "$out" 2>/dev/null && [ -s "$out" ]; then
          rtt=etcd_network_peer_round_trip_time_seconds
          fsync=etcd_disk_wal_fsync_duration_seconds
          commit=etcd_disk_backend_commit_duration_seconds
          printf '%-28s %10s %10s %10s %11s %11s %11s %10s %10s %10s\n' "$mns/$pod" \
            "$(ms "$(pct "$out" $rtt 0.5)")" "$(ms "$(pct "$out" $rtt 0.99)")" "$(ms "$(avgs "$out" $rtt)")" \
            "$(ms "$(pct "$out" $fsync 0.5)")" "$(ms "$(pct "$out" $fsync 0.99)")" "$(ms "$(avgs "$out" $fsync)")" \
            "$(ms "$(pct "$out" $commit 0.5)")" "$(ms "$(pct "$out" $commit 0.99)")" "$(ms "$(avgs "$out" $commit)")"
        else
          printf '%-28s  no /metrics from the advertised client endpoint\n' "$mns/$pod"
        fi
      done < "$tmp/members.tsv"
    fi
    rm -rf "$tmp"
Expect: either the nothing-measured line, or the baseline note, a header, and one table row per live member on the plane (milliseconds; `n/a`/`inf` possible)
Success: every live member's OWN `/metrics` was scraped through its advertised client NodePort with the pod's own mTLS material (the readiness probe's path) — peer RTT, WAL fsync and backend-commit percentiles are recorded for the ADR-0030 measurement; nothing is asserted. The density mode (the same table restricted to one probe node, plus a raw WAL-shaped fsync under load, labelled with K) is `scripts/aws/node-probe.sh <c> density` — run it at K=1, 2, 3 as quorums are added
On failure: stop — report the member and whether the scrape or the exec failed
Idempotent: yes (read-only scrapes)
CI equivalent: `scripts/aws/node-probe.sh <c> peer-path` (and `density`)

## Verification

The converged end state — this skill IS the verification; its own
Success criteria are the fleet's. Summary of what must hold after the
last step:

- Steps 2–9: every path PASS — cluster SGs, mgmt to every data-plane
  API both ways, the member rows (or their explicit skips), the
  endpoint tier, node-to-node NodePorts, NAT egress.
- Steps 10–13: every identity row PASS — the STS chain, live ==
  rendered with zero analyzer findings, the simulator's allowed/denied
  answers, member pods IAM-free.
- Steps 14–15: zones hydrated, Ready planes reporting their member
  counts (per-zone sums included), one dynamic pool per plane,
  `PlacementVerified=True`, placement settled.
- Step 16: zero residue when zero quorums.
- Step 17: the probe namespaces are gone.

`scripts/aws/verify.sh` must agree with every row the two share (a
disagreement between them is a harness-shape defect; the script's
runner-policy rows exist only while `$FLEET-harness-runner` does).

## Failure taxonomy

- **product defect** — the system under test misbehaved: a quorum's
  Service not publishing its status NodePorts, a member not
  advertising its node IP, a TargetGroup not tracking the pod IPs, a
  Dataplane not hydrating zones. Escalate with the failing row; never
  work around it in the fleet.
- **harness-shape defect** — a check in this skill disagreeing with
  `verify.sh`'s, a rendered template that fails to render, a stack
  output a derivation cannot find. Stop; report the step and the
  differing values.
- **flake** — a fresh allowlist or endpoint change flapping (retry
  once: these are read-only queries), an LBC registration lagging an
  EndpointSlice churn.
- **environment blip** — credentials; and **every context timing out
  at once is the workstation's egress IP falling off the clusters'
  publicAccessCidrs**, not the fleet: compare `curl -s
  https://checkip.amazonaws.com` with the allowlist read-back in
  `mco-aws-eks-cluster` (Step 9/16) and let the owner update
  `EKS_ADMIN_CIDRS` in the binding (the old and new addresses
  together, so a move back does not lock you out again).

## Blast radius

- Creates (build mode): the `eqo-verify` (and, in the optional probe
  steps, `eqo-probe`) namespaces, probe pods inside them, and nothing
  else — every check is a read-only query or an exec into a probe
  pod; the optional probe steps run pods to completion on an existing
  node.
- Deletes: exactly those probe namespaces (Step 17 and the storage
  probe's tail) — the control guard's one build-mode delete exception,
  scoped to these two names.
- Never touches: any quorum, member, Dataplane, NLB, target group,
  IAM role or security group (all read-only here), and any resource
  outside the fleet.

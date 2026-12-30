---
name: mco-verify-fleet
description: "Prove the fleet's paths and policies by running scripts/aws/verify.sh (it starts and deletes its own eqo-verify probe pods) and judging its PASS/FAIL rows: cluster SG rules, the control plane to every data-plane API by name and by private IP over the TGW, the live member paths read from status.endpoints (Services, node-IP advertisement, SAN check, PVCs, node-to-node NodePorts), the aws-nlb endpoint tier, NAT egress, the STS identity chain, the #38 IAM smoke (live == rendered, Access Analyzer, policy simulator), member pods IAM-free, failure-domain plumbing, placement and zero-quorum residue — then independent read-only read-backs of the SG rules, member rows, STS chain, Dataplane zones, placement, residue and probe cleanup. The control plane is the fleet's EKS control member or CONTROL_PLANE_CTX (an external control cluster's context); verify.sh targets only the EKS control member, so on an external target only the read-backs run. Optional tail: scripts/aws/node-probe.sh storage and peer-path measurements."
---

# Verify the fleet (connectivity, identity, endpoint tier)

Runs `scripts/aws/verify.sh` — the fleet's one assertion battery,
grouped **0** cluster SG rules, **1** mgmt → data-plane API endpoints
(by name through the NAT, by private ENI IP over the TGW), **2** the
live member paths read from the EtcdClusters' own status (never a fixed
port; skipped — reported, not guessed — when no quorum is live) with
the node-to-node NodePort ring, **2b** the operator-owned aws-nlb
endpoint tier, **3** member node egress through the NAT, **4** the STS
identity chain and the control operator's flag posture, **4b** the IAM
policy smoke (live documents == rendered templates, Access Analyzer,
the policy simulator on the #35 ARN shapes; plus the harness-runner
policy while that role exists), **4c** member pods IAM-free, **5**
failure-domain plumbing, **6** control-owned placement, **7**
zero-quorum residue — and then re-queries the decisive end states
directly, independently of the script's log. Every `verify.sh` row
retries three times (`(try N)` marks a flap that recovered). Probe pods
run in the `eqo-verify` namespace; the script deletes it on exit.

**Control-plane target (D2a, ADR-0047).** The read-back steps resolve
the control plane the same way `deploy.sh` does: `$CONTROL_PLANE_CTX`
(an external control cluster's context in the caller's own kubeconfig
— the mixed shape passes the ROSA control cluster's) wins, otherwise
the fleet's own EKS control member; neither fails closed (Step 1).
`verify.sh` itself targets only the fleet's EKS control member
(`$FLEET-mgmt`). On an external target Step 2 prints its skip line and
only the read-backs (Steps 3–11) run. They still prove the SG rules,
the member paths, IAM-freedom, the NodePool shape, the STS chain,
zones, placement and residue. The battery's probe-pod groups (1, 2's
node ring, 3), the endpoint tier, the IAM smoke and the control-operator
flag rows are NOT proven there. The external control plane's own paths
are `mco-rosa-preflight` / `mco-rosa-verify`'s.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- The control-plane target: `CONTROL_PLANE_CTX` (optional; see above).
- Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `FLEET_SUMMARY_CIDR`, `NODEPORT_RANGE_START`, `NODEPORT_RANGE_END`,
  `CLUSTER_SG_API_PORT`, `MEMBER_STORAGE_CLASS`, `MEMBER_DYNAMIC_POOL`,
  `DP_ADMIN_ROLE`, `CONTROL_K8S_GROUP`.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts) and
  `$AWS_STATE_DIR/images.env` — the probe image is the digest-pinned
  composed etcd operand index (`PROBE_IMAGE`, default the ECR top rung
  `ECR_ETCD_IMAGE_V2`, `scripts/aws/probe-lib.sh`; ADR-0053). The IAM
  templates `verify.sh` re-renders live in the submodules and
  `aws/roles/`.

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

### Step 1: prove the fleet is up and launched
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      echo "NO-CONTROL-PLANE-TARGET: the shape has no EKS control member and CONTROL_PLANE_CTX is unset - pass the external control cluster's context"
      exit 1
    fi
    for m in "${AWS_CLUSTERS[@]}"; do
      echo "$m: cluster $(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$m" \
        --query 'cluster.status' --output text 2>/dev/null || echo NONE)"
    done
    if [ -z "${CONTROL_PLANE_CTX:-}" ]; then
      echo "control operator $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" -n etcd-multicluster-operator \
        get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.status.readyReplicas}/{.status.replicas}')"
    else
      echo "control operator: the control-plane target is external ($CONTROL_PLANE_CTX) - its operator rows are that cluster's own layer's (mco-rosa-verify); skipped"
    fi
    for p in "${DATA_PLANES[@]}"; do
      echo "$p member operator $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" -n etcd-multicluster-member-operator \
        get deployment etcd-multicluster-member-operator-controller-manager -o jsonpath='{.status.readyReplicas}/{.status.replicas}')"
    done
Expect: one `cluster ACTIVE` line per member, then `control operator 1/1` and one `<plane> member operator 1/1` line per data plane — on an external target, the control-operator row is its skip note instead
Success: every cluster is `ACTIVE` and every operator Deployment reports ready — the checks below read paths only a launched fleet has
On failure: stop — the fleet is not launched (`mco-launch-eks`); if every context times out, see the failure taxonomy
Idempotent: yes (read-only)

### Step 2: run the fleet verification battery
Command:
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then
      echo "VERIFY-SH-SKIPPED: scripts/aws/verify.sh targets only the fleet's EKS control member; the control plane is external ($CONTROL_PLANE_CTX) - read-backs only"
      exit 0
    fi
    scripts/aws/verify.sh
Expect: `[verify.sh] AWS identity: <arn> (<region>)`, then `PASS  <label>` rows (a recovered flap reads `PASS  <label> (try N)`) through groups 0–7 — `[verify.sh] no live member endpoints published; member-path checks skipped (run after launch)` and `[verify.sh] EtcdClusters exist on the fleet; zero-residue checks skipped` are the legitimate skip lines — ending `[verify.sh] all fleet connectivity checks passed`. A failing run prints `FAIL  <label>` rows (the IAM rows add the canonical diff naming the role and policy) and ends `[verify.sh] FAIL: <n> check(s) failed`. About 10–15 min (an empty plane launches a node for its probe pod); on an external target, the single `VERIFY-SH-SKIPPED` line
Success: no `FAIL` row and the closing `all fleet connectivity checks passed` line — and Steps 3–11 re-query the decisive end states directly. On an external target this step proves nothing. The probe-pod paths (control plane to plane API, node-to-node NodePorts, NAT egress), the aws-nlb endpoint tier, the IAM smoke and the control-operator flag rows stay unproven there; Steps 5–6 still read the member-path and IAM-free facts back. That is a `verify.sh` control-plane-target gap: report it with the run
On failure: stop — every row already retried three times; report each `FAIL` row verbatim and classify it (failure taxonomy) before touching anything. A target-group row failing right after a member churn is the LBC catching up: re-run this step once first
Idempotent: yes (read-only checks; the probe namespace is reused and deleted on exit)

### Step 3: read back the cluster SG rules (group 0)
Command:
    for m in "${AWS_CLUSTERS[@]}"; do
      sg="$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$m" \
        --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)"
      for spec in "$NODEPORT_RANGE_START:$NODEPORT_RANGE_END" "$CLUSTER_SG_API_PORT:$CLUSTER_SG_API_PORT"; do
        from="${spec%%:*}"; to="${spec#*:}"
        n="$(aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" \
          --filters "Name=group-id,Values=$sg" \
          --query "length(SecurityGroupRules[?!IsEgress && IpProtocol=='tcp' && FromPort==\`$from\` && ToPort==\`$to\` && CidrIpv4=='$FLEET_SUMMARY_CIDR'])" --output text)"
        echo "$m: $sg tcp/$from-$to from $FLEET_SUMMARY_CIDR rules=$n"
      done
    done
Expect: two lines per member, each ending `rules=<n>`
Success: every member's cluster SG admits the whole NodePort range (members advertise allocator-assigned per-member NodePorts) and the private API port, both from `$FLEET_SUMMARY_CIDR` — no line reads `rules=0`
On failure: stop — a missing rule is `mco-aws-eks-cluster`'s SG step not having run or having been reverted
Idempotent: yes (read-only)

### Step 4: read back the live member rows (group 2's input)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o json \
      | jq -r '"foreign quorums ignored: \([.items[] | select(.metadata.labels["harness-quorum"] != "true")] | length)",
               "harness quorums: \([.items[] | select(.metadata.labels["harness-quorum"] == "true")] | length)",
               (.items[] | select(.metadata.labels["harness-quorum"] == "true")
                | .metadata.namespace as $ns | .metadata.name as $q | (.status.fleet.id // "") as $fid
                | .status.memberStatuses[]? | [$ns, $q, $fid, .dataPlane, .name, .clientEndpoint, .peerEndpoint] | @tsv)'
Expect: the foreign and harness quorum counts, then one TSV row per live member: `<ns> <quorum> <fleet-id> <plane> <member> <client-url> <peer-url>`
Success: the harness count matches the quorums the operator expects live, every row has seven non-empty columns (`status.fleet.id` set) and each URL is `https://<node-ip>:<port>` with the port inside `$NODEPORT_RANGE_START`–`$NODEPORT_RANGE_END` — checks are scoped to harness-owned quorums (the fleet is shared); foreign quorums are reported and ignored. The quorum's namespace on the data planes is `status.fleet.id`, NOT the EtcdCluster name and NOT the control-side namespace (ADR-0049)
On failure: stop — a jq or kubectl error here means every member row is unreadable
Idempotent: yes (read-only)

### Step 5: read back every live member's path posture (group 2, any target)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -l harness-quorum=true -o json \
      | jq -r '.items[] | (.status.fleet.id // "") as $fid | .status.memberStatuses[]? | [$fid, .dataPlane, .name, .clientEndpoint, .peerEndpoint] | @tsv' \
      | while IFS=$'\t' read -r fid dp member curl purl; do
          [ -n "$member" ] || continue
          svc="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get service "$member" \
            -o jsonpath='{.spec.ports[?(@.name=="client")].nodePort}/{.spec.ports[?(@.name=="peer")].nodePort}/{.spec.externalTrafficPolicy}' 2>/dev/null || true)"
          adv="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get member "$member" \
            -o jsonpath='{.spec.advertisement.address}/{.status.nodeIP}/{.spec.advertisement.nodeName}' 2>/dev/null || true)"
          pod="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pod "$member" -o json 2>/dev/null \
            | jq -r --arg claim "$member-data" '.spec as $s
                | "\(.status.hostIP)/\($s.nodeName) sanSkip=\([$s.containers[]? | ((.args // []) + (.command // []))[] | select(contains("skip-client-san"))] | length)"
                  + " dataMount=\([$s.containers[]? | select(.name == "etcd") | .volumeMounts[]? | select(.mountPath == "/var/lib/etcd-member") | .name] as $m
                      | [$s.volumes[]? | select(.persistentVolumeClaim.claimName == $claim) | .name] as $c | any($m[]; . as $n | any($c[]; . == $n)))"' || true)"
          eps="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get endpointslice \
            -l "kubernetes.io/service-name=$member" -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true)"
          pvc="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n "$fid" get pvc "$member-data" \
            -o jsonpath='{.status.phase}/{.spec.storageClassName}/{.spec.volumeMode}' 2>/dev/null || true)"
          echo "$dp/$member: want=${curl##*:}/${purl##*:} svc=$svc adv=$adv pod=$pod endpoints=[$eps] pvc=$pvc"
        done
    echo "member path rows read"
Expect: one line per live harness member: `<plane>/<member>: want=<client-np>/<peer-np> svc=<client-np>/<peer-np>/Local adv=<ip>/<ip>/<node> pod=<ip>/<node> sanSkip=0 dataMount=true endpoints=[<pod-ip>] pvc=Bound/<class>/Filesystem`, then `member path rows read` (only that line when no harness quorum is live — nothing is guessed)
Success: for every member, the Service publishes exactly the status NodePorts (`svc` equals `want`) with `externalTrafficPolicy: Local`. The member advertises its pod's node IP: `adv`'s address, its status nodeIP and the pod's hostIP are one address, and the advertised node is the pod's node. No container carries the peer SAN-verification skip (`sanSkip=0`). kube-proxy has a ready EndpointSlice address. The data claim is `Bound` on `$MEMBER_STORAGE_CLASS` (`Filesystem`, or an empty mode) and mounted at `/var/lib/etcd-member` (`dataMount=true`). These are the same facts as `verify.sh`'s group-2 rows (`member_service_ok`, `member_address_ok`, `member_san_check_on`, `member_endpoints_ok`, `member_pvc_ok`, `member_pvc_mount_ok`), read independently. They are also the only proof of them on an external control-plane target, where Step 2 does not run
On failure: stop — report the member and the field; a member created before the storage rollout keeps hostPath until replaced and fails the pvc/dataMount fields by design (classify it, never "fix" it here)
Idempotent: yes (read-only)

### Step 6: read back the member planes' IAM-freedom and NodePool shape (groups 4c and 5, any target)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    fids="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -l harness-quorum=true -o jsonpath='{range .items[*]}{.status.fleet.id}{" "}{end}')"
    for p in "${DATA_PLANES[@]}"; do
      iam=0
      for fid in $fids; do
        n="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" -n "$fid" get pods -o json 2>/dev/null \
          | jq '[.items[] | select(([.spec.containers[]?.env[]? | select(.name == "AWS_ROLE_ARN" or .name == "AWS_WEB_IDENTITY_TOKEN_FILE")] | length > 0)
                 or ([.spec.volumes[]? | select(.name == "aws-iam-token" or ([.projected.sources[]?.serviceAccountToken.audience // empty] | index("sts.amazonaws.com") != null))] | length > 0))] | length' || true)"
        iam=$((iam + ${n:-1}))
      done
      pools="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get nodepools -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
      replicas="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get nodepool "$MEMBER_DYNAMIC_POOL" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
      zreq="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get nodepool "$MEMBER_DYNAMIC_POOL" -o json 2>/dev/null \
        | jq '[.spec.template.spec.requirements[]? | select(.key == "topology.kubernetes.io/zone")] | length' || true)"
      anchors="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get nodes -l eqo.harness/member-anchor -o name 2>/dev/null || true)"
      echo "$p: podsWithIAM=$iam nodepools=[$pools] dynamicReplicas=[$replicas] zoneRequirements=$zreq anchorNodes=[$anchors]"
    done
Expect: one line per data plane: `<plane>: podsWithIAM=0 nodepools=[<member-dynamic-pool>] dynamicReplicas=[] zoneRequirements=0 anchorNodes=[]`
Success: no pod in any harness quorum's fleet namespace carries IAM credentials, neither `AWS_ROLE_ARN`/`AWS_WEB_IDENTITY_TOKEN_FILE` env nor a projected `sts.amazonaws.com` token (`podsWithIAM=0`; a failed read counts as 1, so it fails closed). Member pods need ZERO IAM, and Kubernetes access flows through the access entry the control side owns. Every plane runs exactly one member NodePool, `$MEMBER_DYNAMIC_POOL`: dynamic (no `replicas`), with no zone requirement, no static or anchor pool and no anchor-labelled node. No node count is asserted, because planes scale from zero. These are the same facts as `verify.sh`'s `member_pods_iam_free` and `member_pools_ok`, read on any target
On failure: stop — a pod carrying IAM credentials is a contract violation (report the plane and namespace); a NodePool shape mismatch is `mco-aws-eks-cluster`'s NodePool step drifting
Idempotent: yes (read-only)

### Step 7: read back the STS identity chain and the IAM-free member operator
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    for p in "${DATA_PLANES[@]}"; do
      ae="$(aws eks describe-access-entry --cluster-name "$FLEET-$p" --principal-arn "arn:aws:iam::$account:role/$DP_ADMIN_ROLE" \
        --query '[accessEntry.type,accessEntry.username,accessEntry.kubernetesGroups]' --output text \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null | tr '\t\n' '  ' || echo NONE)"
      rbac="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" get clusterrole,clusterrolebinding \
        "$CONTROL_K8S_GROUP" -o name 2>/dev/null | wc -l)"
      static="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" -n "$qns" get serviceaccount quorum-control -o name 2>/dev/null || echo none)"
      irsa="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$p" -n etcd-multicluster-member-operator \
        get serviceaccount etcd-multicluster-member-operator-controller-manager -o json 2>/dev/null \
        | jq -r '.metadata.annotations["eks.amazonaws.com/role-arn"] // "none"')"
      dp="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$p" \
        -o jsonpath='{.spec.sts.clusterName}/{.spec.kubeconfigSecret.name}' 2>/dev/null || true)"
      kcs="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" -n "$qns" get secret "$p-kubeconfig" -o name 2>/dev/null || echo none)"
      echo "$p: entry=[$ae] controlRBAC=$rbac staticSA=$static memberIRSA=$irsa dataplane=$dp kubeconfigSecret=$kcs"
    done
Expect: one line per data plane: `<plane>: entry=[STANDARD <control-group> <control-group>] controlRBAC=2 staticSA=none memberIRSA=none dataplane=<fleet>-<plane>/ kubeconfigSecret=none`
Success: every plane's STANDARD access entry maps the dp-admin role to `$CONTROL_K8S_GROUP` (username and group), the control ClusterRole and its binding are both present, nothing static remains (no `quorum-control` ServiceAccount, no `<plane>-kubeconfig` Secret on the control plane), the member operator's ServiceAccount carries no IRSA annotation (the member plane is IAM-free), and every Dataplane is on `spec.sts` = `$FLEET-<plane>` with an empty `kubeconfigSecret`
On failure: stop — a FAIL here is an identity-layer defect (`mco-aws-identity`); report the plane and field
Idempotent: yes (read-only)

### Step 8: read back the Dataplane zones and member counts (group 5)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    for p in "${DATA_PLANES[@]}"; do
      subnets="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-$p-vpc" \
        --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text)"
      want="$(aws ec2 describe-subnets --profile "$AWS_PROFILE" --region "$AWS_REGION" --subnet-ids ${subnets//,/ } \
        --query 'Subnets[].AvailabilityZoneId' --output text | tr '\t' '\n' | sort | paste -sd' ' -)"
      kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get dataplane "$p" -o json \
        | jq -r --arg p "$p" --arg want "$want" '
            "\($p): vpc zones [\($want)] status.zones [\([.status.zones[]?.id] | sort | join(" "))]"
            + " bare=\([.status.zones[]? | select((.name // "") == "" or ((.subnets // []) | length) == 0)] | length)"
            + " ready=\([.status.conditions[]? | select(.type == "Ready") | .status][0])"
            + " members=\(.status.members) zoneSum=\([.status.zones[]?.members] | add)"'
    done
Expect: one line per data plane: `<plane>: vpc zones [<ids>] status.zones [<ids>] bare=0 ready=True members=<n> zoneSum=<n>`
Success: zones are observed, not declared — every Dataplane's `status.zones` ids equal its VPC's private-subnet zone ids set-wise, each with a name and subnets (`bare=0`); and every Ready Dataplane reports a plane-wide `status.members` that its per-zone counts sum to (the load-aware selector's inputs, #53/ADR-0048). No node count is asserted — planes scale from zero
On failure: stop — a zones mismatch means the dp-admin policy (`ec2:DescribeSubnets`) or the operator's zone hydration is broken; report the plane
Idempotent: yes (read-only)

### Step 9: read back placement for every live harness quorum (groups 5–6)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -l harness-quorum=true -o json \
      | jq -r 'if (.items | length) == 0 then "no harness quorums live; placement read-back skipped" else
               (.items[] | "\(.metadata.namespace)/\(.metadata.name): members=\(.spec.members) current=\([.status.placement.current[]?.name] | sort | join(","))"
                 + " target=\([.status.placement.target[]?.name] | sort | join(","))"
                 + " PlacementVerified=\([.status.conditions[]? | select(.type == "PlacementVerified") | "\(.status)@\(.observedGeneration)"][0]) generation=\(.metadata.generation)") end'
Expect: per live harness quorum one line `<ns>/<quorum>: members=<n> current=<planes> target=<planes> PlacementVerified=True@<g> generation=<g>` — or the skipped line
Success: every live harness quorum's `placement.current` lists `spec.members` planes, `target` equals `current` (settled — nothing in flight), and `PlacementVerified=True` at the current generation
On failure: retry once (a placement change may be mid-flight), then stop — report the quorum's line
Idempotent: yes (read-only)

### Step 10: read back zero-quorum residue (group 7)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cp_cfg="$HOME/.kube/config"; cp_ctx="$CONTROL_PLANE_CTX"; else cp_cfg="$AWS_STATE_DIR/kubeconfig"; cp_ctx="$FLEET-$c"; fi
    n="$(kubectl --kubeconfig "$cp_cfg" --context "$cp_ctx" get etcdclusters -A -o name | grep -c . || true)"
    echo "EtcdClusters on the fleet (any label): $n"
    echo "pool NLBs: $(aws elbv2 describe-load-balancers --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].LoadBalancerName" --output text | paste -sd' ' -)"
    echo "available member EBS volumes: $(aws ec2 describe-volumes --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" --query "length(Volumes[?State=='available'])" --output text)"
Expect: the EtcdCluster count, the pool NLB names (possibly none) and the available-volume count
Success: with ZERO EtcdClusters on the fleet the pool NLB list is empty and the available-volume count is 0 (zero quorums = zero NLBs); with any EtcdCluster standing — a foreign quorum legitimately holds a pool NLB and its volumes — the two values are recorded, not judged
On failure: stop — residue with zero quorums is the operator's delete path failing to reap; report the names
Idempotent: yes (read-only)

### Step 11: read back the probe cleanup
Command:
    for m in "${AWS_CLUSTERS[@]}"; do
      echo "$m: eqo-verify $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$m" get namespace eqo-verify \
        -o jsonpath='{.status.phase}' 2>/dev/null || echo gone)"
    done
Expect: one line per cluster: `gone` or `Terminating`
Success: no probe namespace is `Active` — `verify.sh`'s EXIT trap deletes it on every cluster (`--wait=false`, so `Terminating` is the trap having run); a probe pod left behind holds a paid node on a zero-scale plane
On failure: escalate: `eqo-verify still Active on <cluster> after verify.sh exited` — a second verify run deletes it again on exit; the namespace is the control guard's one build-mode delete exception if an operator must remove it by hand
Idempotent: yes (read-only)

### Step 12 (OPTIONAL — measurement, no assertions): node probe — storage
Command:
    scripts/aws/node-probe.sh "${DATA_PLANES[0]}" storage
Expect: `[node-probe.sh] <plane>: probing node <node> (<instance-type> <zone>)`, then four sections — `== 1. mounts` (the data-path and kubelet mounts and the block devices), `== 2/3. write as root, no SELinux options, unprivileged`, `== 3. write with seLinuxOptions type=spc_t, unprivileged` and `== 3. write privileged` (each `phase=Succeeded` and `WRITE_OK`, or the denial), and `== 4. fdatasync latency ...` ending `avg_per_dsync_write_us=<n>`. A plane with no node at all ends `[node-probe.sh] FAIL: <plane>: no node on the plane (it scales from zero; launch a quorum first ...)`
Success: the four sections printed — the smallest security context that writes the hostPath decides the member pod's context, the mount table shows which device the data path lands on (instance-store NVMe versus EBS is a 10x fsync difference), and the dsync average is RECORDED, not asserted — and a re-run of Step 11's read-back for `eqo-probe` on that plane (`kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-<plane>" get namespace eqo-probe`) answers NotFound or Terminating (the script deletes its namespace on exit)
On failure: stop — report the probe section and its output; "no node on the plane" is a skip, not a failure: launch a quorum first
Idempotent: yes (probe pods run to completion; the namespace is deleted on exit)

### Step 13 (OPTIONAL — measurement, no assertions): node probe — peer path
Command:
    scripts/aws/node-probe.sh "${DATA_PLANES[0]}" peer-path
Expect: `== peer path through the per-member NodePort Services (ADR-0030 D8)`, the ADR-0028 baseline line, a header (`MEMBER RTT_P50 RTT_P99 RTT_AVG D_AVG FSYNC_P50 ...`, milliseconds) and one row per live member on the plane (`n/a`/`inf` possible; `no /metrics from the advertised client endpoint` for a member it cannot scrape) — or `no live member endpoints on <plane>; nothing measured (run after launch)`
Success: every live member's OWN `/metrics` was scraped through its advertised client NodePort with the pod's own mTLS material (the readiness probe's path) and its row recorded — peer RTT, WAL fsync and backend-commit percentiles for the ADR-0030 measurement; nothing is asserted. The density mode (`scripts/aws/node-probe.sh <plane> density`) is the same table for one probe node plus a raw fsync under load, labelled with K — run it at K=1, 2, 3 as quorums are added
On failure: stop — report the member and whether the scrape or the exec failed
Idempotent: yes (read-only scrapes)

## Verification

The converged end state — this skill IS the verification; its own
Success criteria are the fleet's:

- Step 2: `verify.sh` closes `all fleet connectivity checks passed`
  with no `FAIL` row (EKS control member only).
- Step 3: every cluster SG admits the NodePort range and the API port
  from the fleet summary CIDR.
- Steps 4–9: the live member rows read cleanly, every member's
  Service, advertisement, SAN posture, EndpointSlice and claim hold,
  member pods carry no IAM and each plane runs its one dynamic member
  NodePool, the STS chain holds with nothing static left and the member
  operator IAM-free, zones hydrated with member counts summing,
  placement settled with `PlacementVerified=True`.
- Step 10: zero residue when zero quorums.
- Step 11: no probe namespace left `Active`.

A disagreement between a read-back and `verify.sh`'s row for the same
fact is a harness-shape defect.

## Failure taxonomy

- **product defect** — the system under test misbehaved: a quorum's
  Service not publishing its status NodePorts, a member not
  advertising its node IP, a target group not tracking the pod IPs, a
  Dataplane not hydrating zones, a simulator decision flipping on a
  #35 ARN shape. Escalate with the failing row; never work around it
  in the fleet.
- **harness-shape defect** — a read-back disagreeing with `verify.sh`,
  a template that fails to render (`verify.sh` writes an empty doc and
  the `== rendered` row FAILs loudly), a stack output a derivation
  cannot find, a FAIL naming an empty host/port or a shifted column (a
  parsing defect — compare with a sibling row reading the same data).
  Stop; report the step and the differing values.
- **flake** — a fresh allowlist or endpoint change flapping (the rows
  already retried three times), an LBC registration lagging an
  EndpointSlice churn. Re-run the step once.
- **environment blip** — credentials; and **every context timing out
  at once is the workstation's egress IP falling off the clusters'
  publicAccessCidrs**, not the fleet: compare `curl -s
  https://checkip.amazonaws.com` with the allowlist read-back in
  `mco-aws-eks-cluster` and let the owner update `EKS_ADMIN_CIDRS` in
  the binding (the old and new addresses together, so a move back
  does not lock you out again).

## Blast radius

- Creates (build mode, through the verbs only): `verify.sh`'s
  `eqo-verify` namespace and probe pods on every cluster, and — in the
  optional probe steps — `node-probe.sh`'s `eqo-probe` namespace and
  run-to-completion probe pods on one existing node. Every other step
  is a read-only query.
- Deletes: exactly those probe namespaces, by the scripts' own EXIT
  traps.
- Never touches: any quorum, member, Dataplane, NLB, target group,
  IAM role or security group (all read-only here), and any resource
  outside the fleet.

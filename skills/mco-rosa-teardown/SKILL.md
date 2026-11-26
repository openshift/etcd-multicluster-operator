---
name: mco-rosa-teardown
description: "Tear the OpenShift layer down label-scoped, leaving the ROSA cluster standing and clean: uncordon the recorded arm64 nodes, the pilot quorums, the VIP, the Dataplanes both directions, the operators/namespaces/CRDs, the probe pods, the network openings, the registry defaultRoute and the IAM role + trust append. Only eqo.io/openshift-labelled objects and the layer's tagged IAM — never the Red Hat-managed infrastructure. CI equivalent: scripts/openshift/teardown.sh."
---

# OpenShift teardown (label-scoped reversal, ROSA cluster stays)

Reverses everything the OpenShift layers created, in the opposite
order of the build, leaving the standing ROSA cluster untouched and
clean. The scope rule is the label: only objects carrying
`eqo.io/openshift=dp0-rosa` and the IAM objects carrying the layer's tags
are deleted, every one by EXACT name — no `--all`, no name-pattern
listing, no "clean up everything ROSA-named". The TGW attachment of
the ROSA VPC is deliberately NOT torn down here: it was created by
the fleet's TGW layer (one path, tagged `eqo:fleet` only), so its
reversal belongs to that layer — `mco-rosa-network`'s teardown steps
(routes + detach) or `mco-aws-teardown`'s fleet down, which detaches
every attached VPC before deleting the TGW.

A teardown run executes Step 0 and then ONLY the steps under the
Teardown heading: every step below stands alone and re-derives what
it needs (nothing assumes a build step ran in this session).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values it relies on: `DATA_PLANES`, `VPC_CIDR` (the mgmt
  member's /16 — the SG revoke's scope), `NODEPORT_RANGE_START` /
  `NODEPORT_RANGE_END`, `DP_ADMIN_ROLE`, and the OpenShift layer's
  names (quorums `rosa-one` / `rosa-b-three`, plane `rosa`, image
  namespace `eqo-openshift`, `$FLEET-rosa-control`, `$FLEET-rosa-vip`).
- State: `$AWS_STATE_DIR/rosa/cordoned-nodes` (the cordon list
  `mco-rosa-verify` Step 2 recorded; absent on a single-arch cluster
  or after a clean run).

## Preconditions

None beyond Step 0 — a teardown run is valid against a partially
built layer (every step is `--ignore-not-found`-shaped or gated on a
read) and against an already-torn-down one (idempotent).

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

### Teardown (run ONLY with --mode teardown)

Quorums first (the operators' finalizers retire the NLB listeners,
target groups, per-plane namespaces and PVCs), then the VIP, the
Dataplanes, the operators and cluster-scoped objects, the network
openings, the registry route and the IAM objects — the reverse of
`mco-rosa-preflight` → `mco-rosa-network` → `mco-rosa-images` →
`mco-rosa-identity` → `mco-rosa-launch` → `mco-rosa-verify`.

### Step 1: uncordon the recorded arm64 nodes
Command:
    if [ -f "$AWS_STATE_DIR/rosa/cordoned-nodes" ]; then
      while read -r n; do
        [ -n "$n" ] || continue
        oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" adm uncordon "$n" >/dev/null 2>&1 || true
        echo "uncordoned $n"
      done < "$AWS_STATE_DIR/rosa/cordoned-nodes"
      rm -f "$AWS_STATE_DIR/rosa/cordoned-nodes"
    else
      echo "no cordoned-nodes file (nothing to uncordon)"
    fi
Expect: one `uncordoned <node>` line per recorded node, then nothing (or the no-file line)
Success: every node named in the recorded list is schedulable again and the state file is removed — EXACTLY the recorded list, never a "uncordon everything" sweep (a node cordoned by someone else stays cordoned)
On failure: stop — report the node and the uncordon error
Idempotent: yes (an absent file is a no-op; the file's removal makes a re-run the no-file line)
CI equivalent: `scripts/openshift/teardown.sh` (its uncordon block)

### Step 2: delete the pilot quorums and wait for their projections to go
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" delete etcdcluster rosa-b-three --ignore-not-found --wait=false
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" delete etcdcluster rosa-one --ignore-not-found --wait=false
    gone=""
    for i in $(seq 1 60); do
      if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get etcdcluster rosa-b-three >/dev/null 2>&1; then sleep 10; else gone=rosa-b-three; break; fi
    done
    echo "rosa-b-three on ROSA: ${gone:-STILL PRESENT}"
    gone=""
    for i in $(seq 1 60); do
      if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster rosa-one >/dev/null 2>&1; then sleep 10; else gone=rosa-one; break; fi
    done
    echo "rosa-one on mgmt: ${gone:-STILL PRESENT}"
Expect: two delete lines (or `not found`), then two `<quorum> on <cluster>: <name>` gone lines (bounded: 60 tries x 10s each)
Success: both EtcdClusters are gone — their finalizers retired the NLB listeners and target groups (the pool NLB itself dies with its last listener), the per-plane member namespaces and the member PVCs
On failure: retry once (finalizer-driven deletion is asynchronous), then stop — a stuck finalizer is an `escalate:` with the resource's `metadata.finalizers`
Idempotent: yes (an absent quorum is a no-op)
CI equivalent: `scripts/openshift/teardown.sh` (its quorum deletes + waits)

### Step 3: wait for the per-plane member namespaces and delete the rosa-one namespace
Command:
    for dp in "${DATA_PLANES[@]:0:3}"; do
      gone=""
      for i in $(seq 1 60); do
        if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get ns rosa-b-three >/dev/null 2>&1; then sleep 10; else gone=yes; break; fi
      done
      echo "$dp: rosa-b-three namespace ${gone:-STILL PRESENT}"
    done
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete namespace rosa-one --ignore-not-found --wait=false
Expect: one line per plane (`namespace` gone or `STILL PRESENT`), then the rosa-one namespace delete line
Success: the three planes' `rosa-b-three` namespaces are gone (the operators' projections on the EKS side) and the ROSA-side `rosa-one` namespace deletion was issued — the member namespaces the operators created for the pilots, reaped by the operators' own teardown, with this step only waiting and deleting the harness-created rosa-one namespace
On failure: retry once (the CSI driver's volume delete is asynchronous), then stop and report the plane
Idempotent: yes (absent namespaces are no-ops)
CI equivalent: `scripts/openshift/teardown.sh` (its namespace waits)

### Step 4: take the VIP down
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" \
      delete deployment "$FLEET-rosa-vip" configmap "$FLEET-rosa-vip-cfg" --ignore-not-found
Expect: two delete lines (or `not found`)
Success: the VIP Deployment and its ConfigMap are gone — the exact two names, never a label sweep of the shared namespace (the operators' objects live there too)
On failure: stop
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/deploy.sh vip down`

### Step 5: delete the Dataplanes and the kubeconfig Secret
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    for dp in "${DATA_PLANES[@]}"; do
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete dataplane "$dp" --ignore-not-found --wait=false
    done
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" delete dataplane dp0-rosa --ignore-not-found --wait=false
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" delete secret rosa-kubeconfig --ignore-not-found
Expect: one delete line per data plane, then the mgmt Dataplane and Secret delete lines
Success: the ROSA-side Dataplanes (one per fleet data plane, by exact member name) and the mgmt-side `Dataplane/rosa` with its `rosa-kubeconfig` Secret are gone
On failure: stop
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/teardown.sh` (its Dataplane deletes)

### Step 6: reap the verify battery's probe pods
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" delete pod etcdctl-check --ignore-not-found
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" delete pod etcdctl-check --ignore-not-found
Expect: two delete lines (or `not found`)
Success: the completed `etcdctl-check` probe pods (inert — restartPolicy Never — but this layer's litter) are gone from both clusters, by exact name; the guard reserves pod deletes for teardown mode, which is why the verify skill could only leave them
On failure: stop
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/verify.sh` (its own pod reaps, folded here for the control runs)

### Step 7: delete the operators' namespaces and the cluster-scoped objects
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete namespace \
      etcd-multicluster-operator etcd-multicluster-member-operator etcd-multicluster eqo-openshift \
      --ignore-not-found --timeout=300s
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete clusterrole quorum-control \
      clusterrolebinding quorum-control --ignore-not-found
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" delete crd \
      etcdclusters.etcd-multicluster.managed.openshift.io \
      dataplanes.etcd-multicluster.managed.openshift.io \
      members.etcd-multicluster.managed.openshift.io --ignore-not-found
Expect: the namespace delete (up to five minutes — namespace teardown is finalizer-driven), then the clusterrole/binding and CRD delete lines
Success: the four labelled namespaces (both operators', the shared quorum namespace with the dp-rbac objects and imagestreams, and the image namespace) and the exact cluster-scoped names are gone — the CRDs go LAST among the k8s objects because the Dataplane/EtcdCluster deletes above need them to exist; a namespace stuck in Terminating past the timeout is reported, not forced
On failure: retry once (namespaces can take minutes to finalizer-drain), then stop — report which namespace or CRD remains
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `scripts/openshift/teardown.sh` (its namespace/cluster-scoped block)

### Step 8: revert the network openings
Command:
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
        echo "$dp: removed $ROSA_BASTION_EIP/32"
      fi
    done
Expect: one `removed` line per data plane whose allowlist carried the EIP (silence for the rest)
Success: the two node-SG rules this layer added are revoked (the exact protocol/port/CIDR triple — the Red Hat-owned rules in the same SG are untouched) and the appended EIP is off every data plane's allowlist, with every foreign entry preserved
On failure: stop — report the revoke/update error; never rebuild an allowlist from scratch
Idempotent: yes (absent rules and EIPs are no-ops)
CI equivalent: `scripts/openshift/network.sh down`

### Step 9: revert the registry's default route
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" \
      patch configs.imageregistry.operator.openshift.io cluster \
      --type merge -p '{"spec":{"defaultRoute":false}}' >/dev/null 2>&1 || true
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n openshift-image-registry get route default-route 2>&1 | tail -1
Expect: a `NotFound` / `Error from server (NotFound)` line (the route drains away as the operator reverts)
Success: the `defaultRoute` flip `mco-rosa-images` made is reverted — the host-side push route is gone; the patch names the cluster's imageregistry config and nothing else
On failure: stop — report the patch error
Idempotent: yes (the merge patch re-applies the same spec)
CI equivalent: `scripts/openshift/teardown.sh` (its defaultRoute revert)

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

### Step 11: read back the residue (the layer's own zero check)
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" get ns -l eqo.io/openshift=dp0-rosa --no-headers | wc -l
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get ns -l eqo.io/openshift=dp0-rosa --no-headers 2>/dev/null | wc -l
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" \
      --query 'Role.RoleName' --output text 2>/dev/null || echo NONE
Expect: `0`, then `0`, then `NONE`
Success: no namespace carrying the layer's label remains on either cluster and the control role is gone — the ROSA cluster itself, its Red Hat-managed route tables and node-SG rules, the managed NLB and the `rosa-vpc`/`bastion` CFN stacks are all still standing (they were never this layer's to touch); the fleet's own objects are untouched beside the reverted openings
On failure: stop — a non-zero count names what is left; re-run the step that owns it, never a broad delete
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/teardown.sh` (its closing residue check)

## Verification

The converged end state, re-queried after the last step:

- Step 11: zero `eqo.io/openshift=dp0-rosa` namespaces on both clusters,
  the control role `NONE` in IAM.
- Steps 2–7: no EtcdCluster, Dataplane, VIP Deployment, probe pod,
  `rosa-kubeconfig` Secret, operator namespace, `quorum-control`
  cluster-scoped object or layer CRD left on either cluster (each
  by its exact name; the operators' own projections — member
  namespaces, PVCs, Services — reaped by the operators'
  finalizers, waited on in Steps 2–3).
- Step 8: the node SG carries no ingress from `${VPC_CIDR[mgmt]}`
  this layer added; no data plane's allowlist carries
  `$ROSA_BASTION_EIP/32`.
- Step 10: dp-admin's trust document equals its pre-build state
  (the mgmt IRSA pin intact, the appended statement gone).

The ROSA cluster must still answer `oc ... whoami` and show its
standing workloads untouched — `dev` stays.

## Failure taxonomy

- **product defect** — an operator finalizer that never releases
  its EtcdCluster/Dataplane (a stuck `Terminating`). Escalate with
  the resource's `metadata.finalizers`; never strip a finalizer by
  hand.
- **harness-shape defect** — a step that disagrees with
  `teardown.sh`'s order or scope, or an object name that does not
  match the shape. Stop; report the step and the name.
- **flake** — asynchronous finalizer/CSI drains (Steps 2, 3, 7) and
  IAM eventual consistency on the role read-back. Retry the step
  once, then stop.
- **environment blip** — expired oc/AWS sessions; a binding whose
  `$ROSA_NODE_SG`/`$ROSA_BASTION_EIP` no longer match the live
  cluster (the revoke/remove becomes a silent no-op — Step 8's
  read-backs are the evidence, report them).

The executor never widens a delete: no `--all`, no label sweep of a
shared namespace, no name-pattern listing, no force on a stuck
namespace — every escalation carries the exact remaining names.

## Blast radius

- Destroys: exactly the objects the OpenShift layers created — the
  two pilot EtcdClusters and what their operators project, the VIP
  Deployment + ConfigMap, the Dataplanes (both directions) and the
  `rosa-kubeconfig` Secret, the four labelled namespaces with
  everything their kustomize bases own (operators, RBAC, CRDs,
  imagestreams, pull secrets), the `quorum-control` cluster-scoped
  pair, the probe pods, the two node-SG rules, the appended
  allowlist entries, the `defaultRoute` flip, the dp-admin trust
  statement and the `$FLEET-rosa-control` role. Nothing else.
- Never touches: the ROSA cluster itself and everything Red Hat
  manages around it — the VPC's own route tables, the node SG's
  Red Hat-owned rules (only the two triples this layer added are
  revoked), the managed NLB, the `rosa-vpc`/`bastion` CFN stacks;
  the fleet's clusters, operators, quorums and NLB pool; the TGW
  attachment of the ROSA VPC (fleet-layer scope —
  `mco-rosa-network`'s teardown steps or `mco-aws-teardown`); any
  IAM role besides `$FLEET-rosa-control`; any object without the
  `eqo.io/openshift` label on the k8s side. No global deletes, no
  `--all`, no name-pattern teardown.

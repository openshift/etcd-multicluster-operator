---
name: mco-rosa-teardown
description: "Tear the OpenShift layer down label-scoped with ONE scripts/openshift/teardown.sh run, leaving the ROSA cluster(s) standing and clean — the legacy cordon list, the three pilot quorums and their projections, the VIP, the Dataplanes both directions, the operators/namespaces/CRDs per cluster, the probe pods, the cross-plane pilot's recorded node-SG rules, network.sh down and the registry defaultRoute per cluster, network.sh detach for every CREATED cluster's VPC, and iam.sh down — then read-only read-backs proving each layer gone: the EKS planes' pilot namespaces, the control-plane target's objects, every ROSA cluster's labelled namespaces/CRDs/route, the node-SG triples, the allowlists, the TGW attachments and the IAM role and trust. Only eqo.io/openshift-labelled objects and the layer's tagged IAM — never the Red Hat-managed infrastructure."
---

# OpenShift teardown (label-scoped reversal, ROSA clusters stay)

`scripts/openshift/teardown.sh` reverses everything the OpenShift
layers created, in the opposite order of the build, leaving the ROSA
cluster(s) themselves untouched and clean. The scope rule is the
label: only objects carrying `eqo.io/openshift=<plane>` and the IAM
objects carrying the layer's tags are deleted, every one by EXACT name
— no `--all`, no name-pattern listing. Quorums go first (the operators'
finalizers retire the NLB listeners, target groups, per-plane
namespaces and PVCs — the verb waits for them), then the VIP, the
Dataplanes, the operators and cluster-scoped objects (the CRDs last
among the k8s objects: the CR deletes need them), the network openings
and registry routes, and the IAM objects — the reverse of
`mco-rosa-preflight` → `mco-rosa-network` → `mco-rosa-images` →
`mco-rosa-identity` → `mco-rosa-launch` → `mco-rosa-verify`.

**One path, two shapes (#9 C3d).** BINDING mode (a standing cluster)
is phase 1 exactly: one cluster plays both sides, and the standing
cluster's TGW attachment is deliberately NOT torn down (the fleet's TGW
layer created it; its reversal is `mco-rosa-network`'s teardown or
`mco-aws-teardown`'s fleet down). HYDRATE mode (the mixed fleet) spans
the RECORDS `cluster-mgmt.env` and `cluster-dp.env` through their own
recorded contexts, never the hydration pointer (`mco-rosa-launch`
leaves it at the control record): each created cluster loses its
operators, namespaces, CRDs, image namespace, registry defaultRoute
flip and network openings; the control-plane target loses the pilots'
EtcdClusters, every Dataplane and the `rosa-kubeconfig` Secret; the
member side loses the VIP; and every CREATED cluster's VPC is DETACHED
from the fleet TGW so `mco-rosa-create`'s delete can take its stacks.

A teardown run executes Step 0 and then ONLY the steps under the
Teardown heading; every read-back re-derives the contexts it needs.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values: `DATA_PLANES`, `VPC_CIDR`, `ROSA_MGMT_CIDR`, the
  NodePort range, `FLEET_SUMMARY_CIDR`, `DP_ADMIN_ROLE`, and the
  OpenShift layer's names (quorums `rosa-one` / `rosa-b-three` /
  `rosa-cross-three`, the plane from `scripts/openshift/params.env`,
  image namespace `eqo-openshift`, `$FLEET-rosa-control`).
- State: `$AWS_STATE_DIR/rosa/cordoned-nodes` (a PRE-#71 cordon list —
  since #71 nothing cordons; absent on every current run) and
  `$AWS_STATE_DIR/rosa/pilot-c-sg` (the cross-plane pilot's recorded
  node-SG triples; absent when the pilot never ran). The verb removes
  both after reverting them; Step 1 prints them first.

## Preconditions

None beyond Step 0 — a teardown is valid against a partially built
layer (every delete is `--ignore-not-found`-shaped or gated on the
shape's parts) and against an already-torn-down one. The operator's
egress IP must be in every EKS data plane's API allowlist: the verb
waits on the planes' projected namespaces and rewrites their
allowlists through their public endpoints.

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

### Teardown (run ONLY with --mode teardown)

One verb run, then read-backs per layer — each a live query
independent of the verb's log, each scoped by label or exact name.

### Step 1: print the recorded state the verb will revert
Command:
    for f in cordoned-nodes pilot-c-sg; do
      if [ -f "$AWS_STATE_DIR/rosa/$f" ]; then echo "== $f"; cat "$AWS_STATE_DIR/rosa/$f"; else echo "== $f: none"; fi
    done
Expect: `== cordoned-nodes: none` (every post-#71 run), then `== pilot-c-sg: none` or `== pilot-c-sg` followed by one `<peer|vip> <sg-id> <port-spec> <cidr>` line per recorded rule
Success: both files are accounted for — the listed nodes and triples are exactly what the verb uncordons and revokes (never a sweep), and Steps 5–6 check them reverted
On failure: stop — report the unreadable file
Idempotent: yes (read-only)

### Step 2: tear the layer down
Command:
    scripts/openshift/teardown.sh
Expect: on stderr, in order and gated by the shape's parts: `[teardown.sh] teardown: quorums` (with `uncordoned <node>` per Step 1 node), `ready: control side rosa-b-three gone`, `ready: control-plane target rosa-one gone`, `ready: control-plane target rosa-cross-three gone`, per data plane `ready: <dp>: rosa-b-three projected namespace gone` and `ready: <dp>: rosa-cross-three projected namespace gone`, `ready: member plane: <quorum> projected namespace gone`; `teardown: VIP` (`[deploy.sh] VIP down`), `teardown: Dataplanes`, `teardown: probe pods`, `teardown: operators and cluster-scoped objects`, `teardown: network` (`revoked <kind> rule <sg> tcp/<spec> from <cidr>` per Step 1 triple, then per cluster `[network.sh] <dp>: removing <eip>/32 from publicAccessCidrs` and `[network.sh] ready: <dp> publicAccessCidrs lacks <eip>/32`, and in the mixed shape per record `[tgw.sh] <vpc-id> (<name>): rtb-… route removed` and `… deleting attachment tgw-attach-…`), `teardown: IAM` (`[iam.sh] dp-admin trust: control-role statement removed`, `[iam.sh] IAM role <fleet>-rosa-control deleted` or `already gone`), then `teardown done (residue check: …)` and on stdout one `0` per distinct cluster and `NONE`. Typically 10–20 minutes; each quorum and projection wait may take 600 s and each namespace delete 300 s, so give this call the 60-minute timeout
Success: the run ends with the residue lines (`0` per cluster, `NONE`) and no `FAIL:` line; Steps 3–9 prove every layer gone by independent read-backs
On failure: if the call times out, re-run this step once — the verb resumes (every delete is `--ignore-not-found` or gated). `FAIL: timed out after 600s waiting for: <what>` is an asynchronous drain that did not finish: re-run once; if it fails again on the same wait, escalate: `SOP-ESCALATE: <quorum or namespace> stuck terminating — metadata.finalizers <list>` (read them with `get … -o jsonpath='{.metadata.finalizers}'`; never strip a finalizer by hand). An EKS read that cannot connect is the egress-allowlist precondition
Idempotent: yes (absent objects, rules, EIPs and attachments are no-ops)

### Step 3: read back the EKS data planes (no pilot projections left)
Command:
    for dp in "${DATA_PLANES[@]}"; do
      printf '%s: %s\n' "$dp" "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get ns -l 'etcd-multicluster.managed.openshift.io/quorum-name in (rosa-one,rosa-b-three,rosa-cross-three)' -o name)"
    done
Expect: one `<dp>: ` line per data plane with nothing after the colon
Success: no per-plane member namespace of the three pilot quorums remains on any EKS plane — the operators' finalizers reaped their projections (namespaces, PVCs, Services)
On failure: retry once (the CSI volume delete is asynchronous), then stop — report the plane and namespace
Idempotent: yes (read-only)

### Step 4: read back the control-plane target (EKS control member or CONTROL_PLANE_CTX)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"
    elif [ -n "$c" ]; then cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"
    else echo "control-plane target: the control record (Step 5 reads it)"; exit 0; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-one rosa-cross-three --ignore-not-found -o name 2>&1
    kubectl --kubeconfig "$ckcfg" --context "$cctx" get dataplane "$plane" --ignore-not-found -o name 2>&1
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get secret rosa-kubeconfig --ignore-not-found -o name
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get pod etcdctl-check etcdctl-check-a etcdctl-check-c --ignore-not-found -o name
Expect: no output — or, on the mixed shape, the single `control-plane target: the control record …` line; on an external target whose CRDs the verb also removed, an `error: the server doesn't have a resource type …` line counts as gone
Success: no pilot EtcdCluster (`rosa-one`, `rosa-cross-three`), no `Dataplane/<plane>`, no `rosa-kubeconfig` Secret and no probe pod remains on the control-plane target — and the fleet's own Dataplanes and quorums there are untouched (never queried, never deleted)
On failure: stop — report the remaining object; a stuck EtcdCluster or Dataplane is a product defect (Failure taxonomy)
Idempotent: yes (read-only)

### Step 5: read back every ROSA cluster (namespaces, CRDs, cluster-scoped pair, registry route, cordons)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then ctxs="$ROSA_CONTEXT"; else
      ctxs=""
      for r in mgmt dp; do rec="$AWS_STATE_DIR/rosa/cluster-$r.env"; [ -f "$rec" ] && ctxs="$ctxs $(sed -n 's/^ROSA_CONTEXT=//p' "$rec")"; done
      [ -n "$ctxs" ] || ctxs="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then plane="$(sed -n 's/^ROSA_PLANE=//p' scripts/openshift/params.env)"; else plane="$(sed -n 's/^ROSA_DP_PLANE=//p' scripts/openshift/params.env)"; fi
    for ctx in $ctxs; do
      echo "== $ctx: $(oc --kubeconfig "$HOME/.kube/config" --context "$ctx" whoami)"
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get ns etcd-multicluster-operator etcd-multicluster-member-operator etcd-multicluster eqo-openshift rosa-one --ignore-not-found -o name
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get ns -l "eqo.io/openshift=$plane" -o name
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get ns -l 'etcd-multicluster.managed.openshift.io/quorum-name in (rosa-one,rosa-b-three,rosa-cross-three)' -o name
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get crd etcdclusters.etcd-multicluster.managed.openshift.io dataplanes.etcd-multicluster.managed.openshift.io members.etcd-multicluster.managed.openshift.io --ignore-not-found -o name
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get clusterrole,clusterrolebinding quorum-control --ignore-not-found -o name
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" -n openshift-image-registry get route default-route --ignore-not-found -o name
      echo "defaultRoute=$(oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get configs.imageregistry.operator.openshift.io cluster -o jsonpath='{.spec.defaultRoute}')"
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get nodes --field-selector spec.unschedulable=true -o name
    done
Expect: per cluster exactly two lines: `== <ctx>: <user>` and `defaultRoute=false`
Success: every ROSA cluster the layer touched still answers (the clusters stay — `dev` stays) and carries none of the layer's namespaces (both operators', the shared quorum namespace with the VIP, dp-rbac objects and pull secrets, the image namespace with its imagestreams, `rosa-one`), no `eqo.io/openshift=<plane>` namespace, no pilot projection, none of the three layer CRDs (so no EtcdCluster or Dataplane survives there), no `quorum-control` pair, and no host-side push route (`defaultRoute` reverted); no node is cordoned — a node listed here that Step 1 named is a failed uncordon, any other is someone else's and is reported, never touched
On failure: retry once (namespaces finalizer-drain in minutes, the route drains after the revert), then stop — report the cluster and the remaining names; never force a Terminating namespace
Idempotent: yes (read-only)

### Step 6: read back the node SGs (the layer's and the pilot's triples gone)
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    if [ -n "$c" ]; then cidrs="${VPC_CIDR[mgmt]}"; else cidrs="$(sed -n 's/^ROSA_MGMT_CIDR=//p' scripts/openshift/params.env)"; fi
    for dp in "${DATA_PLANES[@]}"; do cidrs="$cidrs ${VPC_CIDR[$dp]}"; done
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then sgs="$ROSA_NODE_SG"; else
      sgs=""
      for r in mgmt dp; do rec="$AWS_STATE_DIR/rosa/cluster-$r.env"; [ -f "$rec" ] && sgs="$sgs $(sed -n 's/^ROSA_NODE_SG=//p' "$rec")"; done
    fi
    echo "control + data-plane CIDRs: $cidrs"
    for sg in $sgs; do
      for cidr in $cidrs; do
        aws ec2 describe-security-group-rules --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=group-id,Values=$sg" \
          --query "SecurityGroupRules[?to_string(IsEgress)=='false' && CidrIpv4=='$cidr'].[GroupId,IpProtocol,FromPort,ToPort,CidrIpv4]" --output text
      done
    done
Expect: the CIDR line, then no rule lines (on a created control cluster's own node SG, whose VPC IS the control CIDR, Red Hat-owned lines from that CIDR may appear)
Success: no node SG still admits the layer's two triples (tcp 2379 and the NodePort range from the control CIDR) nor any `<sg> <port-spec> <cidr>` triple Step 1 listed — the revokes named exact triples, so every other rule (Red Hat-owned) is untouched
On failure: stop — report the remaining triple; the verb's revokes are silent, so a remaining triple means the binding's or record's SG id no longer matches the live cluster
Idempotent: yes (read-only)

### Step 7: read back every data plane's allowlist (no ROSA bastion EIP left)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then eips="$ROSA_BASTION_EIP"; else
      eips=""
      for r in mgmt dp; do rec="$AWS_STATE_DIR/rosa/cluster-$r.env"; [ -f "$rec" ] && eips="$eips $(sed -n 's/^ROSA_BASTION_EIP=//p' "$rec")"; done
    fi
    echo "ROSA bastion EIPs: $eips"
    for dp in "${DATA_PLANES[@]}"; do
      printf '%s: %s\n' "$dp" "$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$dp" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text)"
    done
Expect: the EIP line, then one `<dp>: <cidr> …` line per data plane
Success: no data plane's list contains any listed EIP as `<eip>/32`, and each still carries its foreign entries — only the appended `/32`s were removed, by exact string
On failure: stop — report the plane and its list; never rebuild an allowlist from scratch
Idempotent: yes (read-only)

### Step 8: read back the TGW (created VPCs detached, the standing attachment kept)
Command:
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then
      printf 'standing %s: ' "$ROSA_VPC"
      aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=vpc-id,Values=$ROSA_VPC" "Name=state,Values=pendingAcceptance,pending,available,modifying" --query 'TransitGatewayVpcAttachments[].State' --output text
    else
      for r in mgmt dp; do
        rec="$AWS_STATE_DIR/rosa/cluster-$r.env"
        [ -f "$rec" ] || continue
        vpc="$(sed -n 's/^ROSA_VPC=//p' "$rec")"
        echo "created $r $vpc: routes [$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=vpc-id,Values=$vpc" "Name=route.destination-cidr-block,Values=$FLEET_SUMMARY_CIDR" --query 'RouteTables[].RouteTableId' --output text)] attachments [$(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=vpc-id,Values=$vpc" "Name=state,Values=pendingAcceptance,pending,available,modifying,deleting" --query 'TransitGatewayVpcAttachments[].TransitGatewayAttachmentId' --output text)]"
      done
    fi
Expect: standing shape — `standing <vpc-id>: available`; mixed shape — one `created <role> <vpc-id>: routes [] attachments []` line per record
Success: every CREATED record's VPC has no summary route and no live or deleting attachment (so `mco-rosa-create`'s delete can take its stacks); the STANDING cluster's attachment is still `available` — fleet-layer scope, never this layer's
On failure: retry once (the attachment delete lags), then stop — report the remaining route table or attachment
Idempotent: yes (read-only)

### Step 9: read back the IAM objects (role gone, dp-admin trust reverted)
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --query 'Role.RoleName' --output text 2>/dev/null || echo NONE
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query "length(Role.AssumeRolePolicyDocument.Statement[?contains(to_string(Principal.AWS), 'arn:aws:iam::$account:role/$FLEET-rosa-control') || contains(to_string(Principal.AWS), 'AROA')])" --output text
    aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$DP_ADMIN_ROLE" --query 'Role.AssumeRolePolicyDocument.Statement[].Principal.Federated' --output text
Expect: `NONE`, then `0`, then the mgmt IRSA pin's provider ARN (shape with an EKS control member)
Success: `$FLEET-rosa-control` is gone and dp-admin's trust names it neither by ARN nor as a dangling `AROA…` unique id (IAM rewrites a deleted role's principal to its id — a statement the revert failed to remove shows up that way); the mgmt IRSA pin is untouched
On failure: stop — a non-zero count on a mgmt-less shape is the known revert gap (the filtered trust is an empty Statement list, which IAM rejects, and the verb does not surface the rejection): escalate: `SOP-ESCALATE: dp-admin trust still carries the rosa-control statement — iam.sh down cannot write an empty trust (mgmt-less shape); restore the sts.sh placeholder statement`
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step:

- Step 3: no pilot projection namespace on any EKS data plane.
- Step 4: no pilot EtcdCluster, `Dataplane/<plane>`, `rosa-kubeconfig`
  Secret or probe pod on the control-plane target (EKS control member
  or `CONTROL_PLANE_CTX`).
- Step 5: every ROSA cluster still answers `oc whoami` and carries no
  layer namespace, no `eqo.io/openshift=<plane>` namespace, no layer
  CRD, no `quorum-control` pair, no registry default route
  (`defaultRoute=false`), no cordoned node from the legacy list.
- Step 6: no node SG carries the layer's two triples or a recorded
  pilot-C triple.
- Step 7: no data plane's allowlist carries a ROSA bastion EIP.
- Step 8: every CREATED record's VPC detached from the fleet TGW; the
  standing cluster's attachment still standing.
- Step 9: the control role `NONE`; dp-admin's trust equals its
  pre-build state (the mgmt IRSA pin intact, the appended statement
  gone).

## Failure taxonomy

- **product defect** — an operator finalizer that never releases its
  EtcdCluster/Dataplane (a stuck `Terminating`, Step 2's wait fails
  twice). Escalate with the resource's `metadata.finalizers`; never
  strip a finalizer by hand.
- **harness-shape defect** — a read-back that disagrees with what the
  verb logged, an object name that does not match the shape, or a
  context derivation aimed at the wrong record (re-check it against
  `cluster-dp.env`/`cluster-mgmt.env`). Stop; report the step and the
  name. The mgmt-less dp-admin revert gap (Step 9) is a known script
  defect: escalate, never hand-edit the trust.
- **flake** — asynchronous finalizer/CSI drains, namespace
  termination, the registry route drain and the TGW attachment's
  delete lag. Retry the step once, then stop.
- **environment blip** — expired oc/AWS sessions; the operator's
  egress IP missing from a data plane's allowlist (EKS reads time
  out); a binding or record whose node SG or EIP no longer matches the
  live cluster (the verb's revokes become silent no-ops — Steps 6–7
  are the evidence, report them); a record whose cluster is already
  deleted (every file gate skips it).

The executor never widens a delete: no `--all`, no label sweep of a
shared namespace, no name-pattern listing, no force on a stuck
namespace — every escalation carries the exact remaining names.

## Blast radius

- Destroys: exactly the objects the OpenShift layers created — the
  three pilot EtcdClusters and what their operators project, the VIP
  Deployment + ConfigMap, the Dataplanes (both directions) and the
  `rosa-kubeconfig` Secret, the labelled namespaces with everything
  their kustomize bases own (operators, RBAC, CRDs, imagestreams, pull
  secrets) on every cluster the layer touched, the `quorum-control`
  cluster-scoped pair, the probe pods, the cross-plane pilot's
  recorded node-SG rules, each cluster's two layer-added node-SG rules
  and appended allowlist entries, the `defaultRoute` flips, every
  CREATED record's TGW routes + attachment, the dp-admin trust
  statement and the `$FLEET-rosa-control` role. Nothing else.
- Never touches: the ROSA clusters themselves and everything Red Hat
  manages around them — the VPCs' own route tables, the node SGs'
  Red Hat-owned rules (only the exact triples this layer added are
  revoked), the managed NLB, the `rosa-vpc`/`bastion` CFN stacks; the
  standing cluster's TGW attachment (fleet-layer scope); the fleet's
  clusters, operators, quorums, Dataplanes and NLB pool; any IAM role
  besides `$FLEET-rosa-control`; any object without the
  `eqo.io/openshift` label on the k8s side. No global deletes, no
  `--all`, no name-pattern teardown.

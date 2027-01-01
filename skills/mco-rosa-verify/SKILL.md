---
name: mco-rosa-verify
description: "Prove both OpenShift directions plus the cross-plane quorum end to end through scripts/openshift/verify.sh: pilot-a (rosa-one — 1 member on the ROSA plane behind the external VIP; the verb first asserts the composed operand index serves both arches, nothing cordoned), pilot-b (rosa-b-three — 3 members on the fleet's EKS planes behind the operator's own aws-nlb, failureDomain clusterZone so the founding skips the kubeconfigSecret plane), pilot-c (rosa-cross-three — members on the ROSA plane AND EKS planes in one quorum, its node-SG rules recorded for teardown; a filed residual unless CROSS_PLANE_OPERAND names a ref pullable on both plane types), then verify — the assertion battery (Dataplane/EtcdCluster conditions, member pods, PVCs, SCC posture, the NLB pool, placement) and the consumer etcdctl endpoint-health probes through both endpoint tiers, judged by its summary line. Each pilot's state is read back live after its verb."
---

# OpenShift verify layer (pilots + assertion battery)

Runs the acceptance pilots and the read-back battery for every
direction with `scripts/openshift/verify.sh` (ADR-0058: the script is
the one home of the procedure; this skill holds the order, the
read-backs and the judgment): **part A** — the ROSA member plane under
the fleet's control plane (`verify.sh pilot-a`, quorum `rosa-one`: one
member on the ROSA plane, external HAProxy VIP endpoint), **part B** —
the control operator on the ROSA control side driving the EKS planes
over real STS (`verify.sh pilot-b`, quorum `rosa-b-three`: three
members on the fleet's EKS data planes, the operator's own `aws-nlb`
endpoint), and **the cross-plane proof** (`verify.sh pilot-c`, quorum
`rosa-cross-three`: one quorum with members on the ROSA plane AND EKS
planes — the mixed fleet's headline, ADR-0047 L5). `verify.sh verify`
then proves the conditions, pods, volumes, SCC posture, placement, the
NLB pool and — as a consumer — `etcdctl endpoint health` through both
endpoint tiers.

**Targeting (#9 C3d — never the hydration pointer, which
`mco-rosa-launch` leaves at the control record).** Part A's and the
cross-plane pilot's EtcdClusters land on the **control-plane target**
(the fleet's EKS control member, `CONTROL_PLANE_CTX`, or the control
record), part B's on the **control-side ROSA cluster** (the standing
binding's or the control record's), and every member-side act (the
image-puller grant, the VIP) on the **member-side cluster** (the dp
record's, the active record's, or the standing binding's). The verbs
resolve them through `scripts/openshift/lib.sh`'s `kcc`/`crc`/`rmc`
seams; the read-back steps derive the same targets from the binding
and the records.

**Placement is deliberate (#53, ADR-0048: founding is load-aware over
Ready Dataplanes with a NAME tie-break; see
`scripts/openshift/params.env`).** The ROSA plane's name `dp0-rosa`
sorts FIRST, so it wins the tie at equal load: pilot A's single member
founds onto it (its internal-registry image resolves nowhere else —
the phase-1 live ImagePullBackOff finding) and the cross-plane pilot's
three members found onto `dp0-rosa` plus the two least-loaded EKS
planes — whichever they are, read back from `status.placement.current`,
never assumed. Pilot B must NOT include the ROSA plane (its ECR operand
does not resolve there, and the operator's NLB targets member POD IPs,
which on ROSA's OVN pod network are not routable from the NLB's VPC),
so it excludes it by POLICY: `failureDomain: clusterZone` admits only
planes with reconciled zones, and a kubeconfigSecret-profile Dataplane
cannot report zones — the founding skips the ROSA plane and takes the
fleet's zoned EKS planes, each member in a distinct zone (the battery
asserts `PlacementVerified`).

**The operand ref is pinned PER PLANE TYPE (#71 Rev 4).** The composed
amd64+arm64 index is private (the fleet ECR and the ROSA internal
registry hold copies of one digest): EKS-side pilots and probes use the
ECR ref, ROSA-only pilots and probes the internal-registry mirror
(`ROSA_IMAGE_OPERAND`), and the cross-plane quorum — one `spec.image`
for ROSA and EKS members — has no ref that resolves on both: it is the
filed RESIDUAL (it needs an ECR-token pull secret on the ROSA consumers
or a per-plane ref rewrite). `verify.sh pilot-c` and the battery's
cross-plane group therefore run only when `CROSS_PLANE_OPERAND` names a
ref the operator made pullable on both plane types, and otherwise log a
`RESIDUAL` line and skip. Nothing is cordoned (#71: the operand serves
both arches); `mco-rosa-teardown` still uncordons a list a pre-#71 run
recorded.

The cross-plane pilot opens node-SG ingress of its own — the co-member
peer path (the NodePort range from every EKS plane's VPC CIDR) and the
second external quorum's VIP port (from the control VPC) — and records
the exact triples in `$AWS_STATE_DIR/rosa/pilot-c-sg` for
`mco-rosa-teardown` to revoke (the network layer's own opening covers
only the control VPC's path to the first quorum's port, 2379).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- The control-plane target: `CONTROL_PLANE_CTX` (optional; an external
  control cluster's context in the caller's own kubeconfig). Unset
  means the shape's EKS control member, or the control record in
  hydrate mode. `CROSS_PLANE_OPERAND` (optional; see above).
- Shape values it relies on: `DATA_PLANES`, `VPC_CIDR` (the co-member
  planes' /16s — the cross-plane peer ingress's scope), the quorum names
  `rosa-one` / `rosa-b-three` / `rosa-cross-three` and the VIP name
  `$FLEET-rosa-vip` (from `scripts/openshift/params.env`), the shared
  quorum namespace (`QUORUM_NAMESPACE` in `scripts/lib.sh`).
- State: consumes `$AWS_STATE_DIR/rosa/images.env` and
  `$AWS_STATE_DIR/rosa/puller-token` (`mco-rosa-images` — one run per
  cluster in the mixed fleet), `$AWS_STATE_DIR/images.env`
  (`mco-aws-registry`, the ECR operand ref for the members on EKS
  planes). Writes `$AWS_STATE_DIR/rosa/pilot-c-sg` (the cross-plane
  pilot's node-SG rules, revoked by `mco-rosa-teardown`).

## Preconditions

`mco-rosa-launch` has run for the shape: the member operator rolls on
the member-side cluster, the control operator on the control side, the
Dataplanes stand both directions, the VIP Deployment is up (Step 1
re-reads the operators and Dataplanes), and cert-manager runs on BOTH
ROSA clusters (`mco-rosa-preflight` Step 7's check; on created clusters
`mco-rosa-hydrate` Step 7 installs it before the operators — a cluster
without it fails at the launch layer, never here). The fleet's planes
answer. A failed precondition stops the skill before the first verb.
The hydration pointer may sit anywhere: the verbs target through the
seams, and only their internal `deploy.sh vip` calls re-point it
temporarily (lib.sh's `with_member_pointer`, restored after).

## Procedure

The order is load-bearing: pilot A founds first (the ROSA plane wins
the tie at load 0), pilot B next (one member on each zoned EKS plane),
the cross-plane pilot after both (its EKS co-members are the two
least-loaded planes then), and the battery LAST (it asserts every
group, the cross-plane one included). Each read-back step is its OWN
shell and carries its part's gate — a skip line ends ITS step only:

- **part A (and the cross-plane pilot) applies** when a control member
  stands (`CONTROL_PLANE_CTX`, the EKS control member, or the control
  record) AND a member side exists that is not the control itself —
  the dp record, or the active record when it is not a lone control
  record.
- **part B applies** when a control side stands (the standing binding
  or the control record).

The verbs apply the same gates themselves (`part_a_applies` /
`part_b_applies`) and log their skip lines. `verify.sh` and the
`deploy.sh vip` calls it makes log to stderr as `[verify.sh] <message>`
/ `[deploy.sh] <message>`.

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

### Step 2: pilot A — EtcdCluster rosa-one behind the external VIP (`verify.sh pilot-a`)
Command:
    bash scripts/openshift/verify.sh pilot-a
Expect: `[verify.sh] operand index <digest> serves <archs> on the member plane; schedulable workers: <census> (nothing cordoned)` (`<archs>` lists amd64 and arm64, or reads `both arches (digest-equal to the ECR rung)` where the cluster records no manifest list), `[deploy.sh] VIP up on ROSA node <node>`, `[verify.sh] VIP at <ip> (...)`, `[verify.sh] EtcdCluster rosa-one created on the control-plane target (...)`, `[verify.sh] ready: rosa-one QuorumHealthy`, `[deploy.sh] VIP sync: config rendered`, `[verify.sh] ready: rosa-one EndpointReady`, `[verify.sh] part A green: quorum healthy, VIP answering` — minutes on a cold node (bounded: 180 s VIP rollout + 900 s QuorumHealthy + 300 s EndpointReady) — or `[verify.sh] part A skipped: no control-plane target with a member side (the launch layer's part-A gate)`
Success: Step 3 reads the quorum, its placement and the VIP back from the live clusters
On failure: stop — report the `[verify.sh] FAIL:` line: `pilot A operand ... is not the ECR rung's composed index` or `imagestream ... is '...', not the composed index` or `lists only '...'` means the internal-registry stream is not the composed index (re-run `mco-rosa-images` — it deletes and re-copies such a stream, never patches it); a QuorumHealthy timeout: read `kubectl ... describe etcdcluster rosa-one` on the control-plane target and the member pod's events on the member cluster (an ImagePullBackOff means placement left the ROSA plane — check the plane names in params.env); an EndpointReady timeout: the VIP sync or the control VPC's port 2379 path (`mco-rosa-network`)
Idempotent: yes (assert, `vip up`, the grant and the apply converge; the waits re-read the conditions)

### Step 3: pilot A read-back — the quorum, its placement and the VIP config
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
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"; elif [ -n "$c" ]; then cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"; else cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then mctx="$ROSA_CONTEXT"; elif [ -f "$s/cluster-dp.env" ]; then mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-dp.env")"; else mctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-one \
      -o jsonpath='members={.spec.members} provider={.spec.endpoint.provider} host={.spec.endpoint.host} placement={.status.placement.current[*].name} QuorumHealthy={.status.conditions[?(@.type=="QuorumHealthy")].status} EndpointReady={.status.conditions[?(@.type=="EndpointReady")].status} endpoint={.status.endpoint}{"\n"}image={.spec.image}{"\n"}'
    echo "operand pin: $(sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$s/images.env")"
    vnode="$(oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get pod -l app="$FLEET-rosa-vip" -o jsonpath='{.items[0].spec.nodeName}')"
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" get node "$vnode" -o jsonpath='VIP node {.metadata.name} InternalIP={.status.addresses[?(@.type=="InternalIP")].address}{"\n"}'
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n eqo-openshift get rolebindings \
      -o jsonpath='{range .items[?(@.roleRef.name=="system:image-puller")]}{.metadata.name}: {.subjects[*].name}{"\n"}{end}'
    oc --kubeconfig "$HOME/.kube/config" --context "$mctx" -n "$qns" get configmap "$FLEET-rosa-vip-cfg" -o jsonpath='{.data.haproxy\.cfg}'
Expect: `members=1 provider=external host=<ip> placement=<plane> QuorumHealthy=True EndpointReady=True endpoint=https://<ip>:<port>`, an `image=` line, the `operand pin:` line, `VIP node <node> InternalIP=<ip>`, the image-puller rolebinding line(s), then the haproxy config text — or the part-A skip line
Success: on the CONTROL-PLANE TARGET `rosa-one` has ONE member placed on `<plane>` (`dp0-rosa`, the ROSA plane — its internal-registry image resolves nowhere else), both conditions `True`, a published consumer URL whose host equals the VIP node's InternalIP (the endpoint host AND a certificate SAN, fixed at creation) and whose port the operator chose (the VIP's first quorum takes 2379, the port the network layer opened); `image=` equals the operand pin (the internal-registry copy of the composed index); on the MEMBER-side cluster a `system:image-puller` rolebinding in `eqo-openshift` lists `system:serviceaccounts` (every projected quorum namespace — `status.fleet.id`, ADR-0049 — pulls the operand through its default dockercfg secret, with no pre-created unlabelled namespace); the VIP config carries a `frontend <qns>-rosa-one<port>` with `bind *:<port>` matching the endpoint's port and a `server member-...` backend, and NO literal `__SECTIONS__` line (a placeholder left in place makes `haproxy -c` reject the config and the watch loop silently never reloads)
On failure: stop — report the short field; a host that differs from the VIP node IP means the VIP was rescheduled after creation (see the taxonomy)
Idempotent: yes (read-only)

### Step 4: pilot B — EtcdCluster rosa-b-three on the control side, aws-nlb, clusterZone (`verify.sh pilot-b`)
Command:
    bash scripts/openshift/verify.sh pilot-b
Expect: `[verify.sh] EtcdCluster rosa-b-three created on the control side (3 members, failureDomain clusterZone: ...; provider aws-nlb)`, `[verify.sh] ready: rosa-b-three QuorumHealthy`, `[verify.sh] ready: rosa-b-three EndpointReady`, `[verify.sh] part B green: quorum healthy, NLB endpoint answering` — typically 5-15 minutes (the FIRST aws-nlb quorum creates the NLB, 2–5 minutes, before targets register; a clusterZone member can wait ~3 minutes for a node launch in its zone, in parallel); the verb's own bound is 1800 s + 900 s, past the runner's 30-minute default — run it with the 60-minute budget — or `[verify.sh] part B skipped: no control side (no standing binding, no control record)`
Success: Step 5 reads the quorum, its placement and the NLB back live
On failure: retry once — re-run the verb (the apply converges and the waits re-read the conditions; never clean up by hand), then stop — read `oc ... -n "$qns" describe etcdcluster rosa-b-three` and the control operator's logs on the control side; an NLB/target-group error names the role's rosa-nlb policy scope (identity layer); a placement refusal names the zone reason (the founding selector's own message)
Idempotent: yes (apply converges — `failureDomain` is immutable after creation, so a shape change is a delete-and-recreate, teardown mode)

### Step 5: pilot B read-back — three EKS planes, distinct zones, the operator's own NLB
Command:
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${ROSA_CLUSTER_ID:-}" ] && [ ! -f "$s/cluster-mgmt.env" ]; then
      echo "part B skipped: no control side (no standing binding, no control record)"
      exit 0
    fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then crosa="$ROSA_CONTEXT"; else crosa="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-mgmt.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" get namespace "$qns" -o jsonpath='quorum namespace label={.metadata.labels.eqo\.io/openshift}{"\n"}'
    oc --kubeconfig "$HOME/.kube/config" --context "$crosa" -n "$qns" get etcdcluster rosa-b-three \
      -o jsonpath='members={.spec.members} failureDomain={.spec.failureDomain} provider={.spec.endpoint.provider} host=[{.spec.endpoint.host}] placement={.status.placement.current[*].name} QuorumHealthy={.status.conditions[?(@.type=="QuorumHealthy")].status} EndpointReady={.status.conditions[?(@.type=="EndpointReady")].status} PlacementVerified={.status.conditions[?(@.type=="PlacementVerified")].status} endpoint={.status.endpoint}{"\n"}image={.spec.image}{"\n"}'
    echo "ECR rung: $(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    aws elbv2 describe-load-balancers --profile "$AWS_PROFILE" --region "$AWS_REGION" --names "$FLEET-rosa-vip-0" \
      --query 'LoadBalancers[0].[LoadBalancerName,State.Code]' --output text
Expect: `quorum namespace label=<plane>`, `members=3 failureDomain=clusterZone provider=aws-nlb host=[] placement=<dp> <dp> <dp> QuorumHealthy=True EndpointReady=True PlacementVerified=True endpoint=<url>`, an `image=` line, the `ECR rung:` line, then `<fleet>-rosa-vip-0  active` — or the part-B skip line
Success: on the CONTROL side `rosa-b-three` has THREE members placed on three EKS data planes and NEVER on `<plane>` (clusterZone excludes the kubeconfigSecret plane by product rule), `PlacementVerified=True` (each member in a distinct zone), both quorum conditions `True`, no host and no port declared (the operator assigned the slot) and a published NLB consumer URL; `image=` equals the ECR rung (ROSA nodes cannot pull it — which is why the ROSA plane must be excluded); the operator's OWN pool NLB `$FLEET-rosa-vip-0` exists and is `active`, distinct from the fleet's `$FLEET-vip` (two operators must not co-own one NLB)
On failure: stop — report the short field; `<plane>` in the placement is a harness-shape defect (the policy did not apply)
Idempotent: yes (read-only)

### Step 6: cross-plane pilot — EtcdCluster rosa-cross-three, members on both plane types (`verify.sh pilot-c`)
Command:
    bash scripts/openshift/verify.sh pilot-c
Expect: with `CROSS_PLANE_OPERAND` set: one `[verify.sh] peer ingress: <sg> allows <nodeport-range> from <cidr> (<dp>)` (or `peer ingress from <dp> (<cidr>) already allows ...`) line per EKS data plane, `[verify.sh] EtcdCluster rosa-cross-three created on the control-plane target (...)`, `[verify.sh] ready: rosa-cross-three QuorumHealthy`, `[verify.sh] VIP port ingress: <sg> allows <port> from <cidr> (the control VPC)` (or `VIP port <port> from the control VPC already allowed`), `[deploy.sh] VIP sync: config rendered`, `[verify.sh] ready: rosa-cross-three EndpointReady`, `[verify.sh] cross-plane green: quorum healthy with members on both plane types, VIP answering` — typically 10-20 minutes (cold pulls and node launches on three planes; raft forms across the planes over the peer ingress); the verb's own bound is 1800 s + 900 s, past the runner's 30-minute default — run it with the 60-minute budget. Without `CROSS_PLANE_OPERAND`: the single `[verify.sh] RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run — ...` line. Or `[verify.sh] cross-plane pilot skipped: no control-plane target with a member side (the launch layer's part-A gate)`
Success: Step 7 reads the quorum, its placement and the recorded node-SG rules back live; the RESIDUAL and skip lines ARE the success in their shapes (never a silent omission)
On failure: retry once — re-run the verb (the SG rules are skipped when present and the record is rebuilt, the apply converges, the waits re-read the conditions; never clean up by hand), then stop — a QuorumHealthy timeout with a placement refusal names the missing planes; an ImagePullBackOff on a member means `CROSS_PLANE_OPERAND` does not resolve on that member's plane type (the residual's mechanism is missing there); `no status.endpoint on EtcdCluster rosa-cross-three` means the operator has not published the URL (never guess the port); an EndpointReady timeout means the port ingress's CIDR is not the VPC the control operator's probe sources from — report the rule and the operator's logs
Idempotent: yes (existing exact SG rules are skipped; the record file is rebuilt, never appended across runs)

### Step 7: cross-plane read-back — one quorum on both plane types, the recorded SG triples live
Command:
    c=""
    for m in "${AWS_CLUSTERS[@]}"; do case " ${DATA_PLANES[*]} " in *" $m "*) ;; *) c="$m" ;; esac; done
    s="$AWS_STATE_DIR/rosa"
    if [ -z "${CONTROL_PLANE_CTX:-}" ] && [ -z "$c" ]; then
      [ -f "$s/cluster-mgmt.env" ] || { echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0; }
      if [ ! -f "$s/cluster-dp.env" ] && [ "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster.env")" = "$(sed -n 's/^ROSA_CLUSTER_ID=//p' "$s/cluster-mgmt.env")" ]; then
        echo "cross-plane pilot skipped: no control member in this shape, or the only created cluster is the control record"; exit 0
      fi
    fi
    [ -n "${CROSS_PLANE_OPERAND:-}" ] || { echo "RESIDUAL (#71 Rev 4): the cross-plane mixed quorum is not run - no operand ref resolves on both plane types (the composed index is private); set CROSS_PLANE_OPERAND to a ref pullable on both plane types to run it"; exit 0; }
    if [ -n "${CONTROL_PLANE_CTX:-}" ]; then cctx="$CONTROL_PLANE_CTX"; ckcfg="$HOME/.kube/config"; elif [ -n "$c" ]; then cctx="$FLEET-$c"; ckcfg="$AWS_STATE_DIR/kubeconfig"; else cctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$s/cluster-mgmt.env")"; ckcfg="$HOME/.kube/config"; fi
    if [ -n "${ROSA_CLUSTER_ID:-}" ]; then sg="$ROSA_NODE_SG"; elif [ -f "$s/cluster-dp.env" ]; then sg="$(sed -n 's/^ROSA_NODE_SG=//p' "$s/cluster-dp.env")"; else sg="$(sed -n 's/^ROSA_NODE_SG=//p' "$s/cluster.env")"; fi
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$ckcfg" --context "$cctx" -n "$qns" get etcdcluster rosa-cross-three \
      -o jsonpath='members={.spec.members} provider={.spec.endpoint.provider} host={.spec.endpoint.host} placement={.status.placement.current[*].name} QuorumHealthy={.status.conditions[?(@.type=="QuorumHealthy")].status} EndpointReady={.status.conditions[?(@.type=="EndpointReady")].status} endpoint={.status.endpoint}{"\n"}image={.spec.image}{"\n"}'
    echo "CROSS_PLANE_OPERAND=$CROSS_PLANE_OPERAND"
    cat "$s/pilot-c-sg"
    aws ec2 describe-security-groups --profile "$AWS_PROFILE" --region "$AWS_REGION" --group-ids "$sg" \
      --query 'SecurityGroups[0].IpPermissions[].[FromPort,ToPort,join(`,`,IpRanges[].CidrIp)]' --output text
Expect: `members=3 provider=external host=<vip-ip> placement=<plane> <dp> <dp> QuorumHealthy=True EndpointReady=True endpoint=https://<vip-ip>:<port>`, the `image=` and `CROSS_PLANE_OPERAND=` lines, the record (`peer <sg> <from>-<to> <cidr>` per EKS data plane, then `vip <sg> <port> <cidr>`), then the member node SG's live `<from> <to> <cidrs>` rows — or the RESIDUAL line, or the skip line
Success: on the CONTROL-PLANE TARGET `rosa-cross-three` holds THREE members — one on `<plane>` (the ROSA plane) and two on EKS planes (the load-aware founding set, whichever they are) — both conditions `True`, the consumer URL published on the member cluster's VIP (never the operator's NLB: aws-nlb targets member POD IPs, unroutable on ROSA's OVN pod network), and `image=` equals `CROSS_PLANE_OPERAND` (digest-pinned — the EtcdCluster CRD's CEL demands the `@sha256` form); every recorded triple appears among the live rows of the MEMBER plane's node SG — the NodePort range from EVERY EKS plane's VPC CIDR (load-aware selection picks the co-members only at founding, so the SG must be open to all of them first; the peers' dials arrive SNAT'd to the dialing node's IP, ADR-0041) and the quorum's VIP port from the control VPC's /16 (the operator health-probes the VIP from the control plane; the network layer opened only 2379) — and no rule this pilot recorded is wider than those /16s (never the summary route's /8)
On failure: stop — report the short field or the recorded triple missing from the live SG
Idempotent: yes (read-only)

### Step 8: the assertion battery and the consumer probes (`verify.sh verify`)
Command:
    bash scripts/openshift/verify.sh verify
Expect: `== part A: the ROSA member plane under the control-plane target ==` with ten `PASS:` lines, `== part B: control on the ROSA control side, members on EKS planes ==` with fourteen (the control operator, then Dataplane Ready + member pod Running + PVC Bound on each of the three placed planes, the two quorum conditions, PlacementVerified, the pool NLB), then either `== cross-plane: one quorum, members on both plane types ==` with eleven or the `RESIDUAL` log line plus `== cross-plane skipped: RESIDUAL (#71 Rev 4) — ... ==`, then `== consumers ==` with each probe's etcdctl output prefixed `  A ` / `  B ` / `  C ` (`... is healthy` per endpoint) and one `PASS:` per consumer, ending `== summary: <n> passed, 0 failed ==` — minutes (each probe pod's pull and run is bounded at 600 s)
Success: the summary line reads `0 failed` with the tally the shape owes: `38 passed` with all parts and `CROSS_PLANE_OPERAND` set (10 part A + 14 part B + 11 cross-plane + 3 consumers), `26 passed` on the residual default (10 + 14 + 2 consumers); a shape where a part's gate skips prints that part's skip line and tallies the rest (part A only: 11, or 23 with the cross-plane pilot; part B only: 15). The battery's member NAMES come from `status.placement.current` (a member's name is not its plane — ND11, ADR-0039); the part-A member pod must be admitted under the DEFAULT restricted-v2 SCC (no custom SCC, no anyuid, no hostnetwork: a PVC-backed member carries no securityContext), its data on a Bound gp3-csi PVC with no hostPath volume, its advertisement adopted and its Service `externalTrafficPolicy: Local`; each probe is polled by `status.phase` (a short-lived etcdctl run completes before a Ready condition could observe it) and its `is healthy` verdict proves the consumer path — control plane → member plane through the VIP, control side → EKS planes through the operator's NLB over real STS, and (cross-plane) one quorum on BOTH plane types through the VIP
On failure: stop — each `FAIL:` line names its assertion and plane; report the lines, the member names and the probe output (`FAIL: no member/fleet.id for rosa-one` means pilot A did not converge — Step 2; a consumer whose output reads `etcdctl check pod never settled` timed out pulling or running its probe image)
Idempotent: yes (the assertions are read-only; each probe deletes its own `etcdctl-check` pod before and after it runs)

## Verification

The converged end state, re-queried after the last step (re-run the
cited read-backs; every line must hold):

- Step 3: `rosa-one` — one member on the ROSA plane, QuorumHealthy and
  EndpointReady on the control-plane target, the consumer URL on the
  VIP node's InternalIP, the internal-registry operand, the VIP config
  carrying its frontend, the image-puller grant in place.
- Step 5: `rosa-b-three` — three members on three EKS planes (never the
  ROSA plane), QuorumHealthy, EndpointReady and PlacementVerified on
  the control side, the ECR operand, pool NLB `$FLEET-rosa-vip-0`
  active.
- Step 7: `rosa-cross-three` — members on the ROSA plane AND two EKS
  planes, both conditions on the control-plane target, the consumer URL
  on the VIP, every `pilot-c-sg` triple live on the member node SG — or
  the RESIDUAL line when `CROSS_PLANE_OPERAND` is unset.
- Step 8: `== summary: 38 passed, 0 failed ==` on a shape where every
  part applies and `CROSS_PLANE_OPERAND` is set; `26 passed, 0 failed`
  on the residual default — the skip and RESIDUAL lines are the success
  in their shapes, never a silent omission.

## Failure taxonomy

- **product defect** — the system under test misbehaves on
  OpenShift: a member pod the restricted-v2 SCC will not admit, a
  Dataplane the control operator cannot reconcile, an endpoint the
  operator never publishes, a cross-plane peer the SAN check rejects.
  Escalate with the pod logs and events; never work around in the
  fleet.
- **harness-shape defect** — a read-back that disagrees with
  `verify.sh`'s assertions or the fleet's shape (e.g. a member NAME
  derived from the plane instead of `status.placement.current` — ND11,
  ADR-0039), a pilot landing somewhere other than its documented
  founding set (the load-aware-with-tie-break contract, #53 — check the
  plane names in `scripts/openshift/params.env` before anything else),
  a probe image the registry layers did not record, or a read-back
  aimed at the wrong record (the member-side reads on the control
  cluster or the reverse — re-check the step's derivation against
  `cluster-dp.env`/`cluster-mgmt.env`). Stop; report the step and the
  value.
- **flake** — the first aws-nlb quorum's NLB creation window (Step 4's
  1800 s budget exists for it), a clusterZone member's node launch in
  its chosen zone, cold-node image pulls inside the probe polls,
  condition read-backs that lag. Retry the step once, then stop.
- **environment blip** — expired oc/AWS sessions; the VIP's node IP
  changing (a rescheduled VIP Deployment changes the external endpoint
  host — the EtcdCluster's SAN then mismatches: re-run from Step 2,
  whose verb re-reads the VIP node IP before its apply);
  an ImagePullBackOff on a composed-index ref (the internal-registry
  stream is not the composed index: `mco-rosa-images` re-copies it;
  the ladder's digests derive from immutable payload digests and never
  rot, #71).

The executor may NOT improvise around the verbs' mechanics: probe pods
are polled by phase and reaped by `verify.sh verify` itself, and the
cross-plane pilot's node-SG rules are the EXACT recorded triples only
(Step 7 reads them back) — never a wider CIDR, never a hand-added rule.

## Blast radius

- Creates: the three pilot EtcdClusters (`rosa-one` and
  `rosa-cross-three` on the control-plane target, `rosa-b-three` on
  the control side, all labelled `eqo.io/openshift=<plane>`) with
  everything the operators project for them (member namespaces, PVCs
  — the operators' own, not this skill's; the operator's own NLB under
  its scoped policy), the quorum namespace on the control side, the
  `system:image-puller` grant to `system:serviceaccounts` in
  `eqo-openshift` on the member-side cluster, the VIP ConfigMap's
  rendered content (the VIP Deployment itself is re-converged by
  `deploy.sh vip up`), the `pilot-c-sg` state file with its recorded
  node-SG ingress triples, and transient `etcdctl-check` probe pods
  that `verify.sh verify` deletes before and after each probe.
- Never touches: the member cluster's own nodes (nothing is cordoned,
  #71), any AWS object beyond the cross-plane pilot's recorded node-SG
  triples, the fleet's quorums or operators, and no k8s object outside
  the `eqo.io/openshift=<plane>` label, the operators' projections and
  the probe pods. The quorums' teardown and the pilot's node-SG
  revocations are `mco-rosa-teardown` (teardown mode).

---
name: mco-rosa-verify
description: "Prove both OpenShift directions end to end: the two acceptance pilots — rosa-one (1 member on the ROSA plane behind the external VIP, arm64 workers cordoned and recorded) and rosa-b-three (3 members on the fleet's first three planes behind the operator's own aws-nlb) — then the assertion battery (Dataplane/EtcdCluster conditions, member pods, PVCs, SCC posture, the NLB pool) and consumer etcdctl endpoint-health probes through both endpoint tiers, polling probe pods by status.phase. CI equivalent: scripts/openshift/verify.sh."
---

# OpenShift verify layer (pilots + assertion battery)

Runs the acceptance pilots and the read-back battery for both
parts: **part A** — the ROSA cluster as a data plane under the EKS
mgmt (quorum `rosa-one`: one member on the ROSA plane, external HAProxy
VIP endpoint), and **part B** — the control operator on ROSA driving
the EKS planes over real STS (quorum `rosa-b-three`: three members on
the fleet's first three data planes, the operator's own `aws-nlb`
endpoint). The pilots create the quorums `mco-rosa-launch` left
ready for; the battery then proves the conditions, pods, volumes,
SCC posture, the NLB pool and — as a consumer — `etcdctl endpoint
health` through both endpoint tiers.

Two PoC-hardened mechanics live here and nowhere else: cordoning
the cluster's arm64 workers for the amd64-only operand ladder (the
node list recorded to state, uncordoned by `mco-rosa-teardown`), and
polling probe pods by `status.phase` (a short-lived etcdctl run
completes before a Ready condition could ever observe it).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- Shape values it relies on: `DATA_PLANES` (the first three carry
  `rosa-b-three`'s members), the quorum names `rosa-one` /
  `rosa-b-three` and the VIP name `$FLEET-rosa-vip` (from
  `scripts/openshift/params.env`), the shared quorum namespace
  (`QUORUM_NAMESPACE` in `scripts/lib.sh`).
- State: consumes `$AWS_STATE_DIR/rosa/images.env` and
  `$AWS_STATE_DIR/rosa/puller-token` (`mco-rosa-images`),
  `$AWS_STATE_DIR/images.env` (`mco-aws-registry`, the ECR operand
  ref for the members on EKS planes). Writes
  `$AWS_STATE_DIR/rosa/cordoned-nodes` (the arm64 cordon list
  `mco-rosa-teardown` uncordones).

## Preconditions

`mco-rosa-launch` has run: both operators roll on ROSA, the
Dataplanes stand both directions, the VIP Deployment is up (Step 3
re-reads it). The fleet's planes answer. A failed precondition
stops the skill before the first apply.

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

### Step 1: prove the launch layer stands
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n etcd-multicluster-member-operator \
      get deployment etcd-multicluster-member-operator-controller-manager -o jsonpath='{.status.readyReplicas}'
    printf ' '
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n etcd-multicluster-operator \
      get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.status.readyReplicas}'
    printf '\n'
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" get dataplanes --no-headers | wc -l
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get dataplane dp0-rosa -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
    printf '\n'
Expect: `<member-ready> <control-ready>`, then a Dataplane count on ROSA, then `True`
Success: both operators report `1` ready replica, the ROSA side holds one Dataplane per fleet data plane, and mgmt's `Dataplane/rosa` is Ready — the pilots have something to place members with
On failure: stop — run `mco-rosa-launch` first; report which read was short
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh` (its opening reads)

### Step 2: pilot A — cordon the arm64 workers (recorded for teardown)
Command:
    mkdir -p "$AWS_STATE_DIR/rosa"
    : > "$AWS_STATE_DIR/rosa/cordoned-nodes"
    for n in $(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" get nodes -o json \
        | jq -r '.items[] | select(.status.nodeInfo.architecture!="amd64") | .metadata.name'); do
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" adm cordon "$n" >/dev/null
      echo "$n" >> "$AWS_STATE_DIR/rosa/cordoned-nodes"
      echo "cordoned arm64 node $n (operand image is amd64-only)"
    done
    echo "cordoned $(wc -l < "$AWS_STATE_DIR/rosa/cordoned-nodes") node(s)"
Expect: one `cordoned arm64 node <n>` line per non-amd64 worker, then the count (zero on a single-arch cluster — fine)
Success: every non-amd64 worker is cordoned and its name recorded in `$AWS_STATE_DIR/rosa/cordoned-nodes` — the operand ladder (quay origin-etcd and its ECR mirror) is amd64-only and this cluster is mixed-arch, so member and VIP pods must stay off arm64 workers for the pilot; `mco-rosa-teardown` uncordons EXACTLY the recorded list (a recorded gap: #9's created clusters are amd64-only and retire this mechanism)
On failure: stop — report the node and the cordon error
Idempotent: yes (re-cordoning is a no-op; the list is rebuilt from the live node query, never appended)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its cordon loop)

### Step 3: pilot A — prove the VIP stands and read its address
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" \
      rollout status "deployment/$FLEET-rosa-vip" --timeout=60s
    vip_ip="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" get node \
      "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get pod -l app="$FLEET-rosa-vip" \
        -o jsonpath='{.items[0].spec.nodeName}')" \
      -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
    echo "VIP at $vip_ip"
Expect: `deployment ... successfully rolled out`, then `VIP at <ip>`
Success: the VIP Deployment is available and its node's InternalIP prints — that IP is the external quorum's endpoint host AND a certificate SAN, declared at EtcdCluster creation in the next step (it cannot be patched in later)
On failure: stop — run `mco-rosa-launch` Steps 10–12 (the VIP group) first
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its `vip up` + read)

### Step 4: pilot A — the member namespace and its pull secret
Command:
    ns=rosa-one
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" create namespace "$ns" 2>/dev/null || true
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" label namespace "$ns" --overwrite eqo.io/openshift=dp0-rosa
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$ns" patch serviceaccount default \
      -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    echo "$ns: namespace + pull secret"
Expect: one `namespace + pull secret` line
Success: the member pod's namespace (the EtcdCluster's name) is pre-created with the pull secret on its default SA — the member pod must pull the operand from the internal registry BEFORE the control operator has projected anything into the namespace
On failure: stop — report the oc error
Idempotent: yes (create-then-link converges)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its `ensure_ns` + `link_pull_secret`)

### Step 5: pilot A — apply EtcdCluster rosa-one (external VIP)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    vip_ip="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" get node \
      "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get pod -l app="$FLEET-rosa-vip" \
        -o jsonpath='{.items[0].spec.nodeName}')" \
      -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
    img="$(sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env")"
    dv="$(sed -n 's/^ETCD_DELIVERED_V3="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: EtcdCluster
    metadata:
      name: rosa-one
      namespace: $qns
      labels: {"eqo.io/openshift": "dp0-rosa"}
    spec:
      members: 1
      image: $img
      deliveredVersion: $dv
      endpoint:
        provider: external
        host: $vip_ip
    EOF
Expect: `etcdcluster.etcd-multicluster.managed.openshift.io/rosa-one created` (or `configured`)
Success: the EtcdCluster stands on mgmt with ONE member, the internal-registry operand and `provider: external` whose host is the VIP's node IP — the operator picks the quorum's PORT (published in `status.endpoint`; the VIP's first quorum takes the range's first port, 2379, which is exactly the port the network layer opened). Founding placement is name-ordered over Ready Dataplanes and `$ROSA_PLANE` (dp0-rosa) sorts before the fleet's dp1..dp4, so the member lands on the ROSA plane — load-bearing: the internal-registry image ref resolves nowhere else (found live 2026-11-26 when placement took dp1 and the member sat in ImagePullBackOff)
On failure: stop — report the apply error
Idempotent: yes (apply converges)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its EtcdCluster apply)

### Step 6: pilot A — wait for QuorumHealthy
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" \
      wait --for=condition=QuorumHealthy etcdcluster/rosa-one --timeout=900s
Expect: `etcdcluster.etcd-multicluster.managed.openshift.io/rosa-one condition met` (the member pod schedules, its PVC binds and the quorum forms; minutes on a cold node)
Success: the condition is met — one member Running on the ROSA plane, placed by the mgmt control operator through the kubeconfigSecret Dataplane
On failure: stop — read `kubectl ... -n "$qns" describe etcdcluster rosa-one` and the member pod's events on ROSA (`oc ... -n rosa-one get pods`); a pending member on an arm64 node is Step 2's cordon missing — re-run Step 2, then this step
Idempotent: yes (the wait re-reads the condition)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its QuorumHealthy wait)

### Step 7: pilot A — sync the VIP config to the live quorum
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    cm="$FLEET-rosa-vip-cfg"
    sections=""
    while IFS=$'\t' read -r name_ port endpoints; do
      [ -n "$name_" ] || continue
      sections+="frontend $name_$port"$'\n'"  bind *:$port"$'\n'"  default_backend $name_$port"$'\n'
      sections+="backend $name_$port"$'\n'
      for host in $endpoints; do
        sections+="  server member-$(echo "${host#https://}" | tr '.:' '--') ${host#https://} check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions"$'\n'
      done
    done < <(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get etcdclusters -A -o json 2>/dev/null | jq -r '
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
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" create configmap "$cm" \
        --from-file=haproxy.cfg="$AWS_STATE_DIR/rosa/haproxy.cfg" \
        --dry-run=client -o yaml | oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" apply -f - >/dev/null
      echo "VIP sync: config rendered"
    fi
Expect: `VIP sync: config rendered` (or the nothing-to-render line before the quorum publishes endpoints)
Success: the ConfigMap now carries one frontend/backend pair per live mgmt quorum that declares an external endpoint — the bind port is the one the operator published in `status.endpoint`, the backends are its `status.endpoints`; the VIP pod's watch loop hot-reloads it (`haproxy -sf`), so no pod restart is involved, and the `__SECTIONS__` placeholder line is REPLACED (a literal placeholder left in place makes `haproxy -c` reject the whole config and the reload silently never happens)
On failure: stop — report the jq read and whether `status.endpoint` was empty (the quorum not yet EndpointReady is the Step 8 precondition, not a sync failure)
Idempotent: yes (the render is re-derived from live state; the apply converges)
CI equivalent: `scripts/openshift/deploy.sh vip sync` (invoked by `verify.sh pilot-a`)

### Step 8: pilot A — wait for EndpointReady
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" \
      wait --for=condition=EndpointReady etcdcluster/rosa-one --timeout=300s
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" \
      get etcdcluster rosa-one -o jsonpath='{.status.endpoint}'
    printf '\n'
Expect: `... condition met`, then the published consumer URL (`https://<vip-ip>:<port>`)
Success: the quorum's consumer endpoint is published and the VIP is answering on it — part A green
On failure: stop — re-run Step 7 (the sync must land before the condition can flip), then stop if it still fails
Idempotent: yes (the wait re-reads the condition)
CI equivalent: `scripts/openshift/verify.sh pilot-a` (its EndpointReady wait)

### Step 9: pilot B — apply EtcdCluster rosa-b-three (aws-nlb)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    img="$(sed -n 's/^ECR_ETCD_IMAGE_V3=//p' "$AWS_STATE_DIR/images.env")"
    dv="$(sed -n 's/^ETCD_DELIVERED_V3="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: EtcdCluster
    metadata:
      name: rosa-b-three
      namespace: $qns
      labels: {"eqo.io/openshift": "dp0-rosa"}
    spec:
      members: 3
      image: $img
      deliveredVersion: $dv
      endpoint:
        provider: aws-nlb
    EOF
Expect: `etcdcluster.etcd-multicluster.managed.openshift.io/rosa-b-three created` (or `configured`)
Success: the EtcdCluster stands on ROSA with THREE members (placement control-selected on the fleet's first three planes) and the ECR operand ref — members land on EKS planes, which pull from ECR directly; `provider: aws-nlb` with no host and no port: the operator assigns the slot in its OWN pool `$FLEET-rosa-vip`
On failure: stop — report the apply error
Idempotent: yes (apply converges)
CI equivalent: `scripts/openshift/verify.sh pilot-b` (its EtcdCluster apply)

### Step 10: pilot B — wait for QuorumHealthy and EndpointReady
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" \
      wait --for=condition=QuorumHealthy etcdcluster/rosa-b-three --timeout=1800s
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" \
      wait --for=condition=EndpointReady etcdcluster/rosa-b-three --timeout=900s
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" \
      get etcdcluster rosa-b-three -o jsonpath='{.status.endpoint}'
    printf '\n'
Expect: both `condition met` lines, then the published NLB consumer URL (the FIRST aws-nlb quorum creates the NLB, 2–5 minutes, before targets register; bounded: 1800 s + 900 s)
Success: the three-member quorum is healthy behind the ROSA control operator's own NLB and the consumer endpoint is published — part B green
On failure: stop — read `oc ... -n "$qns" describe etcdcluster rosa-b-three` and the control operator's logs; an NLB/target-group error names the role's rosa-nlb policy scope (identity layer)
Idempotent: yes (the waits re-read the conditions)
CI equivalent: `scripts/openshift/verify.sh pilot-b` (its waits)

### Step 11: battery — part A assertions (ROSA as a data plane)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    qa_member="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster rosa-one \
      -o jsonpath='{.status.placement.current[0].member}')"
    echo "member placed for rosa-one: $qa_member"
    pass=0; failn=0
    if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" wait --for=condition=Ready dataplane/dp0-rosa --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: Dataplane rosa Ready on mgmt"; fi
    if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" wait --for=condition=QuorumHealthy etcdcluster/rosa-one --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-one QuorumHealthy"; fi
    if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" wait --for=condition=EndpointReady etcdcluster/rosa-one --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-one EndpointReady"; fi
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n rosa-one get pod "$qa_member" -o jsonpath='{.status.phase}')" = Running ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member pod Running on ROSA"; fi
    ann="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n rosa-one get pod "$qa_member" -o jsonpath='{.metadata.annotations.openshift\.io/scc}')"
    case "$ann" in privileged|anyuid|hostnetwork|hostnetwork-v2) failn=$((failn+1)); echo "FAIL: member pod admitted under $ann (want restricted-v2)" ;; *) pass=$((pass+1)) ;; esac
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n rosa-one get pvc "$qa_member-data" -o jsonpath='{.status.phase}')" = Bound ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member data PVC Bound"; fi
    if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n rosa-one get pod "$qa_member" -o json \
        | jq -e '.spec.volumes[]? | select(.name=="data") | has("hostPath") | not' >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member pod has no hostPath data volume"; fi
    if [ -n "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n rosa-one get member "$qa_member" -o jsonpath='{.spec.advertisement.address}')" ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member advertisement adopted"; fi
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n rosa-one get svc "$qa_member" -o jsonpath='{.spec.externalTrafficPolicy}')" = Local ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: member Service externalTrafficPolicy Local"; fi
    if [ -n "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster rosa-one -o jsonpath='{.status.endpoint}')" ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: consumer URL published"; fi
    echo "part A: $pass passed, $failn failed"
Expect: the placed member's name, then `part A: 10 passed, 0 failed`
Success: all ten part-A assertions hold — in particular the member pod admitted under the DEFAULT restricted-v2 SCC (no custom SCC, no anyuid: the PVC-backed member carries no securityContext and needs none on OpenShift), its data on a Bound gp3-csi PVC with no hostPath volume, and the member's NAME read from `status.placement.current` (a member's name is not its plane — ND11, ADR-0039)
On failure: stop — each `FAIL` line names its assertion; report the lines and the member name
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh verify` (its part A group)

### Step 12: battery — part B assertions (control on ROSA, members on EKS planes)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    pass=0; failn=0
    if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n etcd-multicluster-operator \
        get deployment etcd-multicluster-operator-controller-manager -o jsonpath='{.status.readyReplicas}')" = 1 ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: control-operator Running on ROSA"; fi
    for dp in "${DATA_PLANES[@]:0:3}"; do
      m="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get etcdcluster rosa-b-three \
        -o jsonpath="{.status.placement.current[?(@.name==\"$dp\")].member}")"
      if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" wait --for=condition=Ready "dataplane/$dp" --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: Dataplane $dp Ready on ROSA"; fi
      if [ "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n rosa-b-three get pod "$m" -o jsonpath='{.status.phase}')" = Running ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: $dp member pod Running"; fi
      if [ "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" -n rosa-b-three get pvc "$m-data" -o jsonpath='{.status.phase}')" = Bound ]; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: $dp member data PVC Bound"; fi
    done
    if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" wait --for=condition=QuorumHealthy etcdcluster/rosa-b-three --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-b-three QuorumHealthy"; fi
    if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" wait --for=condition=EndpointReady etcdcluster/rosa-b-three --timeout=10s >/dev/null 2>&1; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: rosa-b-three EndpointReady"; fi
    if aws elbv2 describe-load-balancers --profile "$AWS_PROFILE" --region "$AWS_REGION" --names "$FLEET-rosa-vip-0" \
        --query 'LoadBalancers[0].LoadBalancerArn' --output text | grep -q arn; then pass=$((pass+1)); else failn=$((failn+1)); echo "FAIL: pool NLB $FLEET-rosa-vip-0 exists"; fi
    echo "part B: $pass passed, $failn failed"
Expect: `part B: 13 passed, 0 failed`
Success: all thirteen part-B assertions hold — the control operator runs on ROSA, each of the first three planes carries a Running member on a Bound `$MEMBER_STORAGE_CLASS` PVC (member NAMES read from the ROSA control operator's own `status.placement.current`), the quorum conditions hold, and the operator's OWN pool NLB `$FLEET-rosa-vip-0` exists (distinct from the fleet's — two operators must not co-own one NLB)
On failure: stop — each `FAIL` line names its assertion and plane; report the lines
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/verify.sh verify` (its part B group)

### Step 13: consumer A — etcdctl through the VIP (mgmt → ROSA)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    ep="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster rosa-one -o jsonpath='{.status.endpoint}')"
    secret="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster rosa-one -o jsonpath='{.status.clientSecretName}')"
    img="$(sed -n 's/^ECR_ETCD_IMAGE_V3=//p' "$AWS_STATE_DIR/images.env")"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata:
      name: etcdctl-check
      namespace: $qns
      labels: {"eqo.io/openshift": "dp0-rosa"}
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
Expect: `pod/etcdctl-check created` — NOT `pod/etcdctl-check unchanged`: an unchanged pod is a PREVIOUS run's completed probe whose logs would be stale (the CI verb deletes the probe pod before and after; the control guard reserves pod deletes for teardown mode, so this skill uses the apply's own `created` line as the staleness tripwire and `mco-rosa-teardown` reaps the completed pod)
Success: the apply prints `created`, so the pod is THIS run's probe, mounting the quorum's client secret and the ECR operand image on mgmt
On failure: stop — a collision with a previous run's completed `etcdctl-check` pod means the teardown's reap step did not run; run `mco-rosa-teardown`'s probe-reap step (teardown mode) or delete the pod by hand, then re-run this step
Idempotent: no (each run needs a fresh pod; the completed pod is inert — restartPolicy Never holds no node — until reaped)
CI equivalent: `scripts/openshift/verify.sh verify` (its part A consumer probe)

### Step 14: consumer A — read the health verdict (poll by phase)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    phase=""
    for i in $(seq 1 200); do
      phase="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get pod etcdctl-check \
        -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      case "$phase" in
        Succeeded|Failed) break ;;
        Running)
          if [ "$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get pod etcdctl-check \
            -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; then sleep 3; break; fi ;;
      esac
      sleep 3
    done
    echo "phase=$phase"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" logs pod/etcdctl-check
Expect: `phase=Succeeded` (or `Running` with the container ready), then one `... is healthy` line per endpoint (bounded: 200 tries x 3s — a first-time image pull can take minutes on a cold node)
Success: the probe settled by PHASE (never the Ready condition: a short-lived etcdctl run completes before `--for=condition=Ready` could observe it) and its log ends with the endpoint healthy through the VIP — the mgmt → ROSA consumer path, mTLS and all
On failure: stop — a `Failed` phase or an unhealthy verdict: print the pod's logs (the command already does) and report; a probe that never settled within the budget reports `phase=` empty
Idempotent: yes (read-only against this run's pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its phase-poll + logs)

### Step 15: consumer B — etcdctl through the NLB (ROSA → planes)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    token="$(cat "$AWS_STATE_DIR/rosa/puller-token")"
    if ! oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get secret rosa-registry-pull >/dev/null 2>&1; then
      oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" create secret docker-registry rosa-registry-pull \
        --docker-server="image-registry.openshift-image-registry.svc.cluster.local:5000" \
        --docker-username="eqo-puller" --docker-password="$token" >/dev/null
    fi
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" patch serviceaccount default \
      -p '{"imagePullSecrets":[{"name":"rosa-registry-pull"}]}' >/dev/null
    ep="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get etcdcluster rosa-b-three -o jsonpath='{.status.endpoint}')"
    secret="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get etcdcluster rosa-b-three -o jsonpath='{.status.clientSecretName}')"
    img="$(sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env")"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata:
      name: etcdctl-check
      namespace: $qns
      labels: {"eqo.io/openshift": "dp0-rosa"}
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
Expect: `pod/etcdctl-check created` — the same staleness rule as Step 13 (the ROSA-side probe is a different pod from mgmt's, same fixed name on its own cluster)
Success: the apply prints `created` — the probe runs on ROSA (internal-registry operand, pull secret re-linked idempotently first, exactly as the CI verb does) and mounts the rosa-b-three client secret
On failure: stop — same collision rule as Step 13, on the ROSA cluster this time
Idempotent: no (each run needs a fresh pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its part B consumer probe)

### Step 16: consumer B — read the health verdict (poll by phase)
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    phase=""
    for i in $(seq 1 200); do
      phase="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get pod etcdctl-check \
        -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      case "$phase" in
        Succeeded|Failed) break ;;
        Running)
          if [ "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" get pod etcdctl-check \
            -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = true ]; then sleep 3; break; fi ;;
      esac
      sleep 3
    done
    echo "phase=$phase"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n "$qns" logs pod/etcdctl-check
Expect: `phase=Succeeded` (or `Running` with the container ready), then one `... is healthy` line per endpoint (bounded: 200 tries x 3s)
Success: the probe settled by phase and its log ends with every endpoint healthy through the operator's NLB — the ROSA → planes consumer path over real STS
On failure: stop — same evidence rule as Step 14
Idempotent: yes (read-only against this run's pod)
CI equivalent: `scripts/openshift/verify.sh verify` (its phase-poll + logs)

## Verification

The converged end state, re-queried after the last step (re-run the
cited steps' queries; every line must hold):

- Step 6 + Step 8: `rosa-one` QuorumHealthy and EndpointReady on
  mgmt, consumer URL published, the VIP answering on it.
- Step 10: `rosa-b-three` QuorumHealthy and EndpointReady on ROSA,
  consumer URL published, pool NLB `$FLEET-rosa-vip-0` existing.
- Step 11: `part A: 10 passed, 0 failed` (member pod Running under
  the default restricted-v2 SCC, gp3-csi PVC Bound, no hostPath,
  advertisement adopted, Service `Local`, endpoint published).
- Step 12: `part B: 13 passed, 0 failed` (control operator ready,
  three planes each with a Running member on a Bound
  `$MEMBER_STORAGE_CLASS` PVC, quorum conditions, the pool NLB).
- Steps 13–16: both consumer probes `phase=Succeeded` with every
  endpoint `is healthy` — 25 assertions in total across Steps 11–16
  (10 part A + 13 part B + 2 consumers), zero failed.

`scripts/openshift/verify.sh verify` must print
`== summary: 25 passed, 0 failed ==` (its own tally of the same
groups — the PoC's 25/0 battery).

## Failure taxonomy

- **product defect** — the system under test misbehaves on
  OpenShift: a member pod the restricted-v2 SCC will not admit, a
  Dataplane the control operator cannot reconcile, an endpoint the
  operator never publishes. Escalate with the pod logs and events;
  never work around in the fleet.
- **harness-shape defect** — a step that disagrees with `verify.sh`'s
  assertions or the fleet's shape (e.g. a member NAME derived from
  the plane instead of `status.placement.current` — ND11,
  ADR-0039), or a probe pod image the registry layers did not
  record. Stop; report the step and the value.
- **flake** — the first aws-nlb quorum's NLB creation window (Step
  10's 1800 s budget exists for it), cold-node image pulls inside
  the phase polls, condition read-backs that lag. Retry the step
  once, then stop.
- **environment blip** — expired oc/AWS sessions; the VIP's node IP
  changing (a rescheduled VIP Deployment changes the external
  endpoint host — the EtcdCluster's SAN then mismatches: re-run from
  Step 5 after re-reading Step 3); an arm64 member placement (Step 2
  not run — the cordon list is the record, re-run Step 2 then the
  pilot step).

Two mechanics the executor may NOT improvise around: probe pods are
polled by `status.phase` (Step 14/16), never by the Ready condition;
and a completed `etcdctl-check` pod from an earlier run is stale —
never read its logs as this run's verdict (Step 13/15's `created`
line is the tripwire; the reap is teardown-mode).

## Blast radius

- Creates: the two pilot EtcdClusters (`rosa-one` on mgmt,
  `rosa-b-three` on ROSA, both labelled `eqo.io/openshift=dp0-rosa`) with
  everything the operators project for them (member namespaces, PVCs
  — the operators' own, not this skill's), the `rosa-one` namespace
  and its pull secret on ROSA, the VIP ConfigMap's rendered content,
  the cordon state file, and two probe pods (`etcdctl-check`, one
  per cluster, Completed and inert until reaped).
- Never touches: the ROSA cluster's own nodes beyond the cordon
  (recorded, uncordoned by teardown), any AWS object (the NLB is the
  operator's own, created under its scoped policy), the fleet's
  quorums or operators, and no k8s object outside the
  `eqo.io/openshift=dp0-rosa` label and the operators' projections. No
  delete verbs run in the build procedure — the quorums' teardown is
  `mco-rosa-teardown` (teardown mode).

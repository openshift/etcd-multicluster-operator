---
name: mco-quorum-lifecycle
description: "Launch, use and stop one EtcdCluster on the fleet with raw kubectl — the acceptance-8 pilot: apply a harness-quorum-labelled quorum (aws-nlb provider, no host, no port: the operator assigns the slot), kubectl wait on QuorumHealthy/EndpointReady, read status.endpoint and status.placement, exercise it the way a consumer does (etcdctl through a client pod on the spare plane with the quorum's client Secret: put/get, member list, endpoint health, txn, TLS rejections), then stop it and wait for every per-plane namespace, PVC and PV to be gone. One- and three-member profiles via a parameter. Move (Dataplane delete -> evacuation) and a second coexisting quorum are optional teardown-mode acts. CI equivalent: the launch/operate/stop suites."
---

# Quorum lifecycle with raw kubectl (launch → operate → stop)

The pilot of the SOP contract (#45 acceptance 8): everything the
`launch.sh` / `operate.sh` / `stop.sh` suites do, as raw `kubectl` calls
a careful junior operator can follow literally — same names, same
labels, same waits, no suite script in sight. The quorum declares
`provider: aws-nlb` with **no host and no port** (ADR-0031/0043): the
control operator picks the listener slot on its NLB pool and publishes
the consumer URL in `status.endpoint`; the skill never creates, syncs or
detaches an AWS resource. Placement is the operator's too
(ADR-0039): the spec names no plane, and the skill reads the result from
`status.placement.current`.

CI equivalent: `harness/aws/e2e/launch.sh`, `operate.sh`, `stop.sh`
(one profile per invocation); the chain runner
(`harness/aws/e2e/run.sh smoke`) is the scripted form of this whole
skill.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). Shape values it relies on: `DATA_PLANES`, `NODE_LAUNCH_S`,
  `MEMBER_STORAGE_CLASS`, `ENDPOINT_PORT_RANGE` (default 2379-2428).
- **Profile parameter** — `MCO_QUORUM_PROFILE` in the environment of
  the shell that runs the steps: `one` (default; `eqo-one`, 1 member on
  dp1) or `three` (`eqo-three`, 3 members on dp1–dp3). Every step reads
  it itself (shell state does not persist between steps); the control
  runner passes it via `--task`, a human exports it once. The
  failure-domain policy is `cluster` (the suites' default;
  `clusterZone` is the suites' `FAILURE_DOMAIN` variant, not this
  skill's).
- State: `$AWS_STATE_DIR/kubeconfig` (contexts) and
  `$AWS_STATE_DIR/images.env` (the ECR operand digest
  `ECR_ETCD_IMAGE_V2`, written by `mco-aws-registry`). The quorum
  namespace and the delivered rung are read from `scripts/lib.sh` where
  a step needs them.
- The spare plane is `dp4` (the fleet's `DATA_PLANES` minus the
  profile's planes): it hosts no member, so its pod reaches the quorum
  across the Transit Gateway like a real consumer.

## Preconditions

The fleet must be built and launched (`mco-launch-eks`): clusters
ACTIVE, both operators deployed, every Dataplane Ready, the ECR operand
mirrored. Step 1 is that check. No quorum of the chosen name may stand
(Step 2) — a standing one means the Teardown section ran short, so run
it first (or pick the other profile). Other harness quorums may coexist
(operator-assigned ports); foreign quorums are never touched.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: prove the fleet is launched (operators and Dataplanes)
Command:
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager \
      -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
    for dp in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" \
        -n etcd-multicluster-member-operator get deployment etcd-multicluster-member-operator-controller-manager \
        -o jsonpath='{.status.readyReplicas}/{.status.replicas}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get dataplane "$dp" \
        -o jsonpath='{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}'
    done
Expect: one `1/1` line for the control operator, then per data plane a `1/1` line and a `<dp>=True` line
Success: every operator Deployment reports ready and every Dataplane reports `Ready=True` — a quorum projects Members through exactly these operators and planes
On failure: stop — run `mco-launch-eks` first; if every context times out at once, see the failure taxonomy
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` (its operator rows)

### Step 2: prove no quorum of the chosen name stands
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in
      one) qname=eqo-one ;;
      three) qname=eqo-three ;;
      *) echo "MCO_QUORUM_PROFILE must be one or three (got '$profile')"; exit 1 ;;
    esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o name 2>&1 | tail -1
Expect: `Error from server (NotFound)` naming `etcdclusters.etcd-multicluster.managed.openshift.io "<qname>"` (or the object name if one stands)
Success: the get answers NotFound — the name is free for a clean-slate create; the suites reach the same slate by deleting every harness quorum (their `clear_harness_quorums`), this skill only needs ITS name free
On failure: stop — a quorum of this name stands (an earlier run's); run this skill's Teardown section first, then re-run from Step 0
Idempotent: yes (read-only)
CI equivalent: `harness/aws/e2e/launch.sh` (its clean slate)

### Step 3: apply the EtcdCluster (aws-nlb provider, no host, no port)
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in
      one) qname=eqo-one; qmembers=1 ;;
      three) qname=eqo-three; qmembers=3 ;;
      *) echo "MCO_QUORUM_PROFILE must be one or three (got '$profile')"; exit 1 ;;
    esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    image="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    delivered="$(sed -n 's/^ETCD_DELIVERED_V2="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    [ -n "$image" ] || { echo "no ECR_ETCD_IMAGE_V2 in \$AWS_STATE_DIR/images.env — run mco-aws-registry"; exit 1; }
    [ -n "$delivered" ] || { echo "no ETCD_DELIVERED_V2 in scripts/lib.sh — SHAPE-DEFECT"; exit 1; }
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: EtcdCluster
    metadata:
      name: $qname
      namespace: $qns
      labels:
        # Harness-owned (#18 steer): fleet-wide listings ignore foreign
        # quorums on the shared fleet; cleanup names exact objects.
        harness-quorum: "true"
    spec:
      members: $qmembers
      image: $image
      deliveredVersion: "$delivered"
      failureDomain: cluster
      endpoint:
        provider: aws-nlb
    EOF
Expect: one line: `etcdcluster.etcd-multicluster.managed.openshift.io/<qname> created` (or `unchanged` on a re-run)
Success: re-reading the object shows `spec.members` = the profile's member count, `spec.endpoint.provider` = aws-nlb, an empty `spec.endpoint.host` and an empty `spec.endpoint.port` (the operator assigns the slot), and the `harness-quorum: "true"` label — the label is what every fleet-wide harness listing and the zero-state checks scope to
On failure: stop — an admission denial names the field the webhook rejected (check the message); a wrong member count means the profile parameter was not `one` or `three`
Idempotent: yes (kubectl apply on the same spec is a no-op)
CI equivalent: `harness/aws/e2e/launch.sh` (its apply block)

### Step 4: wait for QuorumHealthy=True
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" wait --for=condition=QuorumHealthy "etcdcluster/$qname" \
      --timeout="$((5 * ${NODE_LAUNCH_S:-180}))s"
Expect: one line: `etcdcluster.etcd-multicluster.managed.openshift.io/<qname> condition met`
Success: the quorum is healthy — every member pod was scheduled (each plane launches its node on demand, about NODE_LAUNCH_S per member, in parallel across planes — the 5 × NODE_LAUNCH_S budget covers a slow launch plus a retry), etcd formed, and the operator's health probe answers
On failure: stop — report the EtcdCluster's `status.conditions` (a member stuck Pending means its plane cannot launch a node; a peer x509 error means a SAN/advertisement defect — see the failure taxonomy)
Idempotent: yes (wait on a converged condition returns at once)
CI equivalent: `harness/aws/e2e/launch.sh` (its QuorumHealthy wait)

### Step 5: wait for EndpointReady=True and read the consumer URL
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" wait --for=condition=EndpointReady "etcdcluster/$qname" --timeout=600s
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.endpoint}{"\n"}'
Expect: the condition-met line, then one URL line: `https://<nlb-dns>:<port>`
Success: `status.endpoint` is a `https://` URL whose port lies inside `ENDPOINT_PORT_RANGE` (default 2379-2428) — for an aws-nlb quorum EndpointReady means the listener exists AND every target of the quorum's target group is healthy (ADR-0031 D1), and the URL is the operator's pick, never a spec declaration
On failure: stop — a missing `status.endpoint` after the wait means the operator's aws-nlb path failed; read `status.conditions` (EndpointReady reasons like `ProviderNotConfigured`, `PortConflict`, `NoTargets`, `TargetsUnhealthy`) and the control operator's logs before touching AWS
Idempotent: yes (read-only once converged)
CI equivalent: `harness/aws/e2e/launch.sh` (its EndpointReady wait + `quorum_endpoint`)

### Step 6: read the placement the operator chose
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o jsonpath='{.spec.members}{"\n"}'
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" \
      -o jsonpath='{range .status.placement.current[*]}{.name} {.member}{"\n"}{end}'
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o jsonpath='target: {.status.placement.target[*].name}{"\n"}'
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" \
      -o jsonpath='{range .status.memberStatuses[*]}{.dataPlane} {.name} {.clientEndpoint} {.peerEndpoint}{"\n"}{end}'
Expect: the member count, one `<plane> <member>` row per member (member names carry the `-a`/`-b` suffix, not the plane's name), the target plane list, and one status row per member with its client and peer URLs
Success: `status.placement.current` counts `spec.members`, its plane names are pairwise distinct (the `cluster` policy), `target` equals `current` set-wise (a settled quorum — nothing in flight), and every memberStatus carries both endpoints — the founding set is the first eligible planes in name order, which is dp1 for `one` and dp1,dp2,dp3 for `three` on this fleet's shape
On failure: retry once — placement settles with health; a target that keeps differing from current means a placement change is mid-flight (report the two lists)
Idempotent: yes (read-only)
CI equivalent: `harness/aws/e2e/launch.sh` (its `placement_settled` assert)

### Step 7: per-member read-backs on the planes the operator chose
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o json \
      | jq -r '.status.placement.current[] | [.name, .member] | @tsv' > "$tmp/placement.tsv"
    while IFS=$'\t' read -r plane member; do
      [ -n "$member" ] || continue
      echo "== $plane / $member"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
        -n "$qname" get member "$member" -o name
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
        -n "$qname" get pod "$member" \
        -o jsonpath='pod: {.status.phase}/{.status.conditions[?(@.type=="Ready")].status} on {.spec.nodeName}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
        -n "$qname" get service "$member" \
        -o jsonpath='svc: client={.spec.ports[?(@.name=="client")].nodePort} peer={.spec.ports[?(@.name=="peer")].nodePort} policy={.spec.externalTrafficPolicy}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
        -n "$qname" get pvc "$member-data" \
        -o jsonpath='pvc: {.status.phase} on {.spec.storageClassName}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
        -n "$qname" get member "$member" \
        -o jsonpath='advertisement: {.spec.advertisement.address} (node {.spec.advertisement.nodeName}){"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
        -n "$qname" get pod "$member" -o jsonpath='pod hostIP: {.status.hostIP}{"\n"}'
    done < "$tmp/placement.tsv"
    rm -rf "$tmp"
Expect: per member a header and five rows (member name, pod phase/ready/node, service NodePorts and policy, PVC phase/class, advertisement address/node, pod hostIP)
Success: every member pod is `Running/True` on an ordinary worker, its Service publishes the client and peer NodePorts with `externalTrafficPolicy: Local`, its `<member>-data` claim is `Bound` on `$MEMBER_STORAGE_CLASS`, and the member advertises its pod's node IP (`spec.advertisement.address` == the pod's `status.hostIP`, and the node names agree) — the quorum's fleet namespace on each data plane is `status.fleet.id` (`$(fleet_ns <mgmt-ns> <qname>)` in `harness/e2e/lib.sh`; prefix + short hash, NOT the EtcdCluster name and NOT the mgmt-side namespace — ADR-0049)
On failure: stop — report the member and the row; a PVC stuck Pending means the StorageClass is missing on that plane (`mco-launch-eks` Step 6); an advertisement that disagrees with the pod's hostIP is a product defect
Idempotent: yes (read-only)
CI equivalent: `harness/aws/e2e/launch.sh` (its per-plane assert block)

### Step 8: etcdctl from inside a member pod (member list, health, status)
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one; qmembers=1 ;; three) qname=eqo-three; qmembers=3 ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o json \
      | jq -r '.status.memberStatuses[0] | [.dataPlane, .name, .clientEndpoint] | @tsv' > "$tmp/first.tsv"
    IFS=$'\t' read -r plane member ep < "$tmp/first.tsv"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
      -n "$qname" exec "$member" -c etcd -- /usr/bin/etcdctl \
      --endpoints="$ep" --cacert=/etc/etcd/tls/ca/ca.crt \
      --cert=/etc/etcd/tls/server/tls.crt --key=/etc/etcd/tls/server/tls.key \
      member list -w json | jq -c '{members: [.members[].name], learners: [.members[] | select(.isLearner)] | length}'
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
      -n "$qname" exec "$member" -c etcd -- /usr/bin/etcdctl \
      --endpoints="$ep" --cacert=/etc/etcd/tls/ca/ca.crt \
      --cert=/etc/etcd/tls/server/tls.crt --key=/etc/etcd/tls/server/tls.key \
      endpoint health --cluster
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" \
      -n "$qname" exec "$member" -c etcd -- /usr/bin/etcdctl \
      --endpoints="$ep" --cacert=/etc/etcd/tls/ca/ca.crt \
      --cert=/etc/etcd/tls/server/tls.crt --key=/etc/etcd/tls/server/tls.key \
      endpoint status --cluster -w table
    rm -rf "$tmp"
Expect: a one-line JSON summary of the member list, one `is healthy` line per member, and the endpoint status table
Success: the member list has exactly `$qmembers` voters and zero learners, every endpoint reports healthy, and the status table shows one leader with the same raft term across members — run against the member's OWN advertised client endpoint with the pod's own mTLS material (the readiness probe's path)
On failure: stop — an `etcdctl` timeout against the member's own endpoint with a healthy condition means the endpoint publication lags; re-run once, then report
Idempotent: yes (read-only etcdctl)
CI equivalent: `harness/aws/e2e/launch.sh` (its member list / health / status asserts)

### Step 9: stand up the consumer client pod on the spare plane
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    image="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    cns=eqo-e2e-client
    tmp="$(mktemp -d)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" \
      create namespace "$cns" --dry-run=client -o yaml \
      | kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" apply -f -
    for _ in $(seq 1 30); do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" \
        get serviceaccount default >/dev/null 2>&1 && break
      sleep 1
    done
    for k in ca.crt tls.crt tls.key; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get secret "$qname-client-tls" \
        -o jsonpath="{.data.${k//./\\.}}" | base64 -d > "$tmp/$k"
      [ -s "$tmp/$k" ] || { echo "client secret $qname-client-tls lacks $k"; exit 1; }
    done
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" \
      create secret generic client-tls --from-file="$tmp/ca.crt" --from-file="$tmp/tls.crt" \
      --from-file="$tmp/tls.key" --dry-run=client -o yaml \
      | kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" apply -f -
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" apply -f - <<EOF
    apiVersion: v1
    kind: Pod
    metadata:
      name: etcd-client
      namespace: $cns
    spec:
      terminationGracePeriodSeconds: 0
      containers:
      - name: etcdctl
        image: $image
        command: ["/bin/sh", "-c", "sleep 3600"]
        volumeMounts:
        - {name: certs, mountPath: /certs, readOnly: true}
      volumes:
      - name: certs
        secret: {secretName: client-tls}
    EOF
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" \
      wait --for=condition=Ready pod/etcd-client --timeout="$((2 * ${NODE_LAUNCH_S:-180}))s"
    rm -rf "$tmp"
Expect: the namespace/secret/apply outputs, then `pod/etcd-client condition met`
Success: the client pod is Ready on the spare plane (dp4 hosts no member, so the pod reaches the quorum across the Transit Gateway like a consumer; the wait budget includes a Karpenter node launch — the plane keeps no node warm) with the quorum's client Secret mounted at `/certs`
On failure: stop — report the pod's events; a pending pod past the budget means the plane cannot launch a node; a REUSED standing pod after a teardown-and-relaunch of the same quorum name may briefly serve the previous quorum's client certificate (kubelet has not re-synced the secret volume) — delete the `eqo-e2e-client` namespace and re-run this step
Idempotent: yes (namespace/secret/pod are created-or-reused; a standing pod with the same spec is reused)
CI equivalent: `harness/aws/e2e/operate.sh` (its client setup)

### Step 10: use the quorum the way a consumer does (put/get, member list, txn, TLS rejections)
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one; qmembers=1 ;; three) qname=eqo-three; qmembers=3 ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    cns=eqo-e2e-client
    VIP="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.endpoint}')"
    EPS="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.endpoints[*]}')"
    EPS_CSV="${EPS// /,}"
    KEY="/eqo/e2e/$qname"
    VAL="v-$(date +%s)"
    cl() {
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" \
        exec etcd-client -- /usr/bin/etcdctl --endpoints="$1" \
        --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key "${@:2}"
    }
    # A fresh pool NLB is EndpointReady (target healthy) before every
    # zone's NLB node serves: one answer can come from a ready node and
    # the next from one that is not. Require 5 CONSECUTIVE answers
    # (each a fresh client, so a fresh DNS pick) within 300 s before
    # asserting anything through the VIP.
    streak=0
    for _ in $(seq 1 60); do
      if cl "$VIP" endpoint health --dial-timeout=3s --command-timeout=5s >/dev/null 2>&1; then
        streak=$((streak + 1)); [ "$streak" -ge 5 ] && break
      else
        streak=0
      fi
      sleep 3
    done
    [ "$streak" -ge 5 ] && echo "VIP answers endpoint health (5 consecutive)" || echo "VIP never answered 5 times in a row within the loop's budget (60 tries, each up to ~8s plus a 3s backoff)"
    cl "$VIP" put "$KEY" "$VAL"
    echo "get through the VIP: $(cl "$VIP" get "$KEY" --print-value-only)"
    echo "voters over the endpoint list: $(cl "$EPS_CSV" member list -w json | jq '.members | length')"
    for ep in $EPS; do
      echo "read via $ep: $(cl "$ep" get "$KEY" --print-value-only)"
    done
    printf 'value("%s") = "%s"\n\nput %s swapped\n\nput %s lost\n\n' "$KEY" "$VAL" "$KEY" "$KEY" \
      | kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" \
        exec -i etcd-client -- /usr/bin/etcdctl --endpoints="$EPS_CSV" \
        --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key txn | tail -1
    echo "value after the txn: $(cl "$EPS_CSV" get "$KEY" --print-value-only)"
    echo "deleted: $(cl "$EPS_CSV" del "$KEY")"
    if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" \
        exec etcd-client -- /usr/bin/etcdctl --endpoints="$VIP" \
        --cacert=/certs/ca.crt --command-timeout=5s get "$KEY" 2>/dev/null; then
      echo "UNEXPECTED: a client without a certificate was served"
    else
      echo "rejected: client without a certificate"
    fi
    if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" -n "$cns" \
        exec etcd-client -- /usr/bin/etcdctl --endpoints="${VIP/https:/http:}" \
        --command-timeout=5s get "$KEY" 2>/dev/null; then
      echo "UNEXPECTED: plain HTTP was served"
    else
      echo "rejected: plain HTTP"
    fi
Expect: the put's OK, the value read back through the VIP, the voter count, one read-back per member endpoint, the txn's SUCCESS, the swapped value, the delete count `1`, and the two `rejected:` lines
Success: a PUT and GET through the published `status.endpoint` verify TLS and succeed, the member list over the endpoint list counts `$qmembers` voters, every member answers a linearizable read of the write (replication across the VPCs, one endpoint at a time), the compare-and-swap txn succeeds and swaps the value, the delete removes the key, and a client without a certificate or over plain HTTP is rejected — the published URL, not the member list, is what a consumer is wired to
On failure: stop — report which check; a healthy quorum with a failing VIP path is the endpoint tier (see the failure taxonomy); re-run the step once first (a replaced member's target may still be registering)
Idempotent: yes (each check writes a unique key and deletes it)
CI equivalent: `harness/aws/e2e/operate.sh` (its whole assert block)

### Step 11: read back the launched quorum's settled state
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one; qmembers=1 ;; three) qname=eqo-three; qmembers=3 ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" \
      -o jsonpath='{.metadata.name} healthy={.status.conditions[?(@.type=="QuorumHealthy")].status} endpoint={.status.conditions[?(@.type=="EndpointReady")].status} members={.status.memberStatuses[*].name}{"\n"}'
Expect: one line naming the quorum with `healthy=True endpoint=True` and the member names
Success: both conditions are still True and the member set matches Step 6's placement — the quorum this skill created is live, healthy, fronted by the operator's NLB slot, and settled
On failure: stop
Idempotent: yes (read-only)
CI equivalent: `harness/aws/e2e/launch.sh` (its tail read-backs)

### Teardown (run ONLY with --mode teardown): the optional move and multi acts, then stop

The stop semantics mirror `stop.sh` call for call: the EtcdCluster is
deleted and everything it projected must go — the operators' finalizers
retire the NLB listener and target group, the per-quorum namespaces on
the planes and the member PVCs, so the steps only DELETE the quorum and
WAIT. Before the stop, two optional acts exercise the heavier lifecycle
paths (they delete Kubernetes objects the suite recreates, which is why
they live here and not in build mode): the **move** (a Dataplane
deletion evacuates the member onto the spare plane, ADR-0027/0039) and
the **multi** coexistence proof (a second quorum through the same NLB
pool). An operator who only wants the stop skips straight to Step 14.

### Step 12 (OPTIONAL act — move): evacuate dp1's member by deleting its Dataplane
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    others="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp1" \
      get members -A -o json 2>/dev/null | jq -r --arg q "$qname" \
      '.items[] | select(.metadata.namespace != $q) | .metadata.namespace' | sort -u)"
    if [ -n "$others" ]; then
      echo "REFUSING: dp1 hosts members of other quorums (${others//$'\n'/ }) — a Dataplane deletion would evacuate them too (shared fleet)"
      exit 1
    fi
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get dataplane dp1 \
      -o jsonpath='before: {.status.conditions[?(@.type=="Ready")].status}{"\n"}'
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      delete dataplane dp1 --wait=false
    for i in $(seq 1 $((5 * ${NODE_LAUNCH_S:-180} / 2))); do
      planes="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
        -n "$qns" get etcdcluster "$qname" \
        -o jsonpath='{.status.placement.current[*].name}' 2>/dev/null)"
      healthy="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
        -n "$qns" get etcdcluster "$qname" \
        -o jsonpath='{.status.conditions[?(@.type=="QuorumHealthy")].status}')"
      [ "$healthy" = True ] && ! printf '%s\n' "$planes" | grep -qw dp1 && break
      sleep 2
    done
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdcluster "$qname" \
      -o jsonpath='after: healthy={.status.conditions[?(@.type=="QuorumHealthy")].status} planes={.status.placement.current[*].name} settled={.status.placement.target[*].name}{"\n"}'
Expect: `before: True`, the dataplane delete line, then a bounded wait, then the `after:` line showing dp1 gone from the plane set and the quorum healthy
Success: the evacuated member's replacement joined on a free plane (dp2 for `one`, dp4 for `three` — the first eligible plane that was not already hosting the quorum) with `QuorumHealthy=True` and `target` equal to `current` set-wise — the join-first evacuation never dropped the quorum below its member count
On failure: stop — report the plane lists and the quorum's conditions; a Dataplane object that never disappears has a stuck finalizer (report it, never strip it yourself)
Idempotent: no (a destructive act: deleting a Dataplane that already exists-as-deleted is a no-op, but the evacuation moves a member)
CI equivalent: `harness/aws/e2e/move.sh` (Act A)

### Step 13 (OPTIONAL act — move, continued): restore dp1 in the fleet's AWS shape
Command:
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: Dataplane
    metadata:
      name: dp1
      labels:
        harness-dataplane: dp1
    spec:
      volumeClaimTemplates:
        - name: data
          spec:
            accessModes:
              - ReadWriteOnce
            storageClassName: $MEMBER_STORAGE_CLASS
            resources:
              requests:
                storage: 8Gi
      sts:
        clusterName: $FLEET-dp1
    EOF
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      wait --for=condition=Ready dataplane/dp1 --timeout=300s
Expect: the apply line, then `dataplane.etcd-multicluster.managed.openshift.io/dp1 condition met`
Success: dp1 is registered and Ready again in the fleet's AWS shape (STS auth + the gp3 claim template — re-applying the shared kind-shaped registry would trip the exactly-one-of Dataplane webhook on sts-flipped planes), so the fleet ends whole
On failure: stop — report the Dataplane's conditions
Idempotent: yes (apply + wait converge)
CI equivalent: `harness/aws/e2e/move.sh` (`restore_plane`)

### Step 14 (OPTIONAL act — multi): prove a second quorum coexists through the same pool
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    image="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    delivered="$(sed -n 's/^ETCD_DELIVERED_V2="\([^"]*\)".*$/\1/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" apply -f - <<EOF
    apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
    kind: EtcdCluster
    metadata:
      name: eqo-second
      namespace: $qns
      labels:
        harness-quorum: "true"
    spec:
      members: 3
      image: $image
      deliveredVersion: "$delivered"
      failureDomain: cluster
      endpoint:
        provider: aws-nlb
    EOF
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" wait --for=condition=QuorumHealthy etcdcluster/eqo-second \
      --timeout="$((5 * ${NODE_LAUNCH_S:-180}))s"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" wait --for=condition=EndpointReady etcdcluster/eqo-second --timeout=600s
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get etcdclusters -l harness-quorum=true \
      -o jsonpath='{range .items[*]}{.metadata.name} -> {.status.endpoint}{"\n"}{end}'
Expect: the apply line, both condition-met lines (a brand-new NLB takes 2–5 min to provision if the pool was empty), then one URL row per live harness quorum
Success: `eqo-second` is healthy with its own `status.endpoint` distinct from the first quorum's — operator-assigned ports mean two quorums coexist on the shared planes and the shared NLB pool with no coordination; every member port is distinct on every plane (the plane's API server is the allocator)
On failure: stop — a `PortConflict` EndpointReady reason is a product defect (the allocator must re-pick); report both endpoints
Idempotent: yes (apply + wait converge)
CI equivalent: `harness/aws/e2e/multi.sh` (its create act)

### Step 15: delete the quorums this skill created
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" delete etcdcluster eqo-second --ignore-not-found --wait=false
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" delete etcdcluster "$qname" --wait=false
    for q in eqo-second "$qname"; do
      for i in $(seq 1 300); do
        if ! kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
             -n "$qns" get etcdcluster "$q" >/dev/null 2>&1; then break; fi
        sleep 2
      done
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
        -n "$qns" get etcdcluster "$q" 2>&1 | tail -1
    done
Expect: the two delete lines (or `not found` for the optional act's quorum when it was skipped), then per quorum a bounded wait and a `NotFound` line
Success: both EtcdClusters are gone — their finalizers retired the NLB listeners and target groups (the pool NLB itself is deleted with its last listener), the per-quorum namespaces on the planes and the member PVCs; the harness never deletes an AWS resource here (ADR-0031 D2/D7)
On failure: stop — a quorum that never disappears has a stuck finalizer; report it, never strip it yourself
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `harness/aws/e2e/stop.sh` (its delete)

### Step 16: wait for every per-plane namespace, claim and volume to be gone
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    for dp in "${DATA_PLANES[@]}"; do
      for i in $(seq 1 300); do
        if ! kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" \
             get namespace "$qname" >/dev/null 2>&1; then break; fi
        sleep 2
      done
      if kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" \
           get namespace "$qname" >/dev/null 2>&1; then
        echo "$dp: namespace $qname STILL PRESENT"
      else
        echo "$dp: namespace $qname gone"
      fi
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" \
        get pvc -A -o name 2>/dev/null | grep -F "/$qname-" || echo "$dp: no PVCs of $qname"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" \
        get pv -o jsonpath='{range .items[*]}{.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}{end}' 2>/dev/null \
        | grep -F "^$qname/" || echo "$dp: no PVs of $qname"
    done
Expect: per data plane a namespace line and a PVC/PV line each
Success: on EVERY data plane the quorum's namespace is gone, no PVC named for its members remains, and no PV's claimRef names the quorum — the claims go with the namespace and the volumes follow asynchronously, so re-run this step once if a PV row still lists one
On failure: retry once (the CSI driver's volume delete is asynchronous), then stop and report the plane and the object
Idempotent: yes (read-only waits)
CI equivalent: `harness/aws/e2e/stop.sh` (its per-plane asserts)

### Step 17: sweep the mgmt-side objects and the client namespace
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n "$qns" get secret,certificate,issuer -o name 2>/dev/null | grep -F "/$qname-" \
      || echo "mgmt: no Secret/Certificate/Issuer of $qname left"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" \
      delete namespace eqo-e2e-client --ignore-not-found --wait=false
Expect: the mgmt row (or its `no ... left` line), then the client namespace delete line
Success: no Secret, Certificate or Issuer named for the quorum remains on mgmt, and the consumer namespace on the spare plane is gone or terminating — a client pod left behind holds a paid node on a zero-scale plane, which is why this delete runs
On failure: stop — report the leftover names
Idempotent: yes (`--ignore-not-found`)
CI equivalent: `harness/aws/e2e/stop.sh` (its mgmt sweep) + `operate.sh` (its EXIT trap)

## Verification

The converged end state, re-queried after the last step:

- Build mode: the quorum is `QuorumHealthy=True` and
  `EndpointReady=True`, `status.endpoint`'s port lies in
  `ENDPOINT_PORT_RANGE`, placement counts `spec.members` with target
  equal to current, every member pod is Running/Ready behind a Local
  Service publishing its status NodePorts with its claim Bound on
  `$MEMBER_STORAGE_CLASS`, etcdctl answers member list/health/status
  from inside a member, and the consumer checks (Step 10) all held.
- Teardown mode: no EtcdCluster of the skill's names on mgmt, the
  per-plane namespaces, PVCs and PVs are gone on every data plane, no
  Secret/Certificate/Issuer of the names remains on mgmt, the client
  namespace is gone, and (if the optional acts ran) `Dataplane/dp1` is
  Ready again.

## Failure taxonomy

- **product defect** — the system under test misbehaved: a quorum that
  never turns healthy with members Pending on a launchable plane, a
  `PortConflict` on the second quorum, a member advertising an address
  that is not its pod's node IP, an `EndpointReady` reason naming a
  provider failure (`NoTargets`, `TargetsUnhealthy`,
  `ProviderNotConfigured`). Escalate with the EtcdCluster's conditions
  and the operator's logs; never work around it in the fleet.
- **harness-shape defect** — this skill disagreeing with the suites or
  the fleet's shape (a missing `images.env` line, a name the profile
  table does not carry, a manifest the apply rejects). Stop; report the
  step and the mismatch.
- **flake** — an endpoint-tier registration lagging a member churn, a
  fresh NLB provisioning (2–5 min, budgeted in the waits). Retry the
  step once, then stop.
- **environment blip** — credentials; and **every context timing out at
  once is the workstation's egress IP falling off the clusters'
  publicAccessCidrs**, not the fleet: compare `curl -s
  https://checkip.amazonaws.com` with the allowlist read-back in
  `mco-aws-eks-cluster` and let the owner update `EKS_ADMIN_CIDRS` in
  the binding (the old and new addresses together, so a move back does
  not lock you out again).

## Blast radius

- Creates (build mode): one EtcdCluster labelled `harness-quorum: "true"`
  in the quorum namespace on mgmt (and, through the operators, its
  Members, pods, Services, claims and per-plane namespaces on the
  chosen planes, its client Secret and certificates on mgmt, its NLB
  listener/target-group slot on the operator's pool), and the
  `eqo-e2e-client` namespace with a client pod and Secret on the spare
  plane.
- Teardown mode: the optional move deletes and re-registers
  `Dataplane/dp1` (it refuses when dp1 hosts another quorum's members);
  the optional multi act creates and removes a second labelled quorum
  `eqo-second`; the stop deletes exactly the quorums, namespaces,
  claims and mgmt objects this skill created. The pool NLB itself is
  the operator's to delete (with its last listener) — never deleted
  here.
- Never touches: AWS resources (every AWS-facing decision is the
  operators'), foreign quorums and their namespaces, any Dataplane
  other than dp1 in the optional move, and any resource outside the
  fleet's names.

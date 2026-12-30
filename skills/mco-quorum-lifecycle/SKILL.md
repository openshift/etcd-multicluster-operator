---
name: mco-quorum-lifecycle
description: "Launch, use and stop one EtcdCluster on the fleet through the AWS e2e suites — the acceptance-8 pilot: harness/aws/e2e/launch.sh one|three (clean slate, a harness-quorum-labelled aws-nlb quorum with no host and no port, QuorumHealthy/EndpointReady, placement, per-member and endpoint-tier asserts), then independent read-backs of the conditions, status.endpoint, status.placement, the member pods/Services/claims/advertisement and etcdctl member list/health/status through kubectl exec; operate.sh one|three (a consumer on the spare plane: put/get through status.endpoint, per-member reads, txn, TLS rejections) with a settled-state read-back. One- and three-member profiles via MCO_QUORUM_PROFILE, the failure-domain policy via FAILURE_DOMAIN. Teardown: stop.sh with its namespace/claim/volume read-back, then the optional move.sh (Dataplane delete -> evacuation) and multi.sh (coexisting quorums through the shared NLB pool) acts, each behind a foreign-member precondition and followed by a fleet-whole read-back."
---

# Quorum lifecycle (launch → operate → stop)

The pilot of the SOP contract (#45 acceptance 8): one quorum's whole
life through the suites that own it — `harness/aws/e2e/launch.sh`,
`operate.sh`, `stop.sh` — with the judgment and the independent
read-backs here. The quorum declares `provider: aws-nlb` with **no host
and no port** (ADR-0031/0043): the control operator picks the listener
slot on its NLB pool and publishes the consumer URL in
`status.endpoint`; nothing here creates, syncs or detaches an AWS
resource. Placement is the operator's too (ADR-0039, load-aware per
ADR-0048): the spec names no plane, and every read-back takes the
planes from `status.placement.current`. On the data planes the quorum
lives in its fleet namespace `status.fleet.id` (ADR-0049) — never the
EtcdCluster name, never the control-side namespace.

The chain runner (`harness/aws/e2e/run.sh smoke`, `mco-suite-run`) is
the scripted form of this whole skill.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). Shape values it relies on: `DATA_PLANES`,
  `MEMBER_STORAGE_CLASS`, `NODEPORT_RANGE_START`, `NODEPORT_RANGE_END`,
  `ENDPOINT_PORT_RANGE` (default 2379-2428).
- **Profile** — `MCO_QUORUM_PROFILE`: `one` (default; `eqo-one`, 1
  member) or `three` (`eqo-three`, 3 members). **Policy** —
  `FAILURE_DOMAIN`: `cluster` (default) or `clusterZone` (the suites
  then also assert one distinct zone per member). Every step reads
  them itself (shell state does not persist between steps); the
  control runner forwards both through CLAUDE_ENV_FILE
  (`scripts/sop-control/run.sh`), a human exports them once.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts) and
  `$AWS_STATE_DIR/images.env` (the ECR operand digest
  `ECR_ETCD_IMAGE_V2`, written by `mco-aws-registry`). The quorum
  namespace is read from `scripts/lib.sh`.
- The consumer side: `operate.sh` runs its client pod on `dp4` (the
  suites' fixed `CLIENT_DP`). When placement left dp4 without a member
  of the quorum, the client reaches it across the Transit Gateway like a
  real consumer. Placement is load-aware, so Step 5 shows whether dp4
  hosts one.

## Preconditions

The fleet must be built and launched (`mco-launch-eks`): both operators
deployed, every Dataplane Ready, the ECR operand mirrored (Step 1). The
suites start from a clean slate: `launch.sh`, `move.sh` and `multi.sh`
each delete EVERY harness-labelled quorum on the fleet first (the
`clear_harness_quorums` helper, operators live so the finalizers do the
cleanup) — Step 2 lists what that would remove, and a harness quorum
other than this profile's own is an escalation, not a silent loss.
Foreign (unlabelled) quorums are never deleted by the suites; but a
Dataplane deletion evacuates every member on that plane, foreign ones
included, so each optional teardown act first proves its plane hosts no
foreign member (Steps 12 and 15).

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: prove the fleet is launched (operators, Dataplanes, operand)
Command:
    echo "control operator $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager \
      -o jsonpath='{.status.readyReplicas}/{.status.replicas}')"
    for dp in "${DATA_PLANES[@]}"; do
      echo "$dp member operator $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" \
        -n etcd-multicluster-member-operator get deployment etcd-multicluster-member-operator-controller-manager \
        -o jsonpath='{.status.readyReplicas}/{.status.replicas}') Dataplane Ready=$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" \
        --context "$FLEET-mgmt" get dataplane "$dp" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
    done
    echo "operand: $(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
Expect: `control operator 1/1`, one `<dp> member operator 1/1 Dataplane Ready=True` line per data plane, and `operand: <ecr-registry>/<repo>@sha256:<digest>`
Success: every operator Deployment reports ready, every Dataplane reports `Ready=True`, and the operand is a digest reference — a quorum projects Members through exactly these operators and planes
On failure: stop — run `mco-launch-eks` (and `mco-aws-registry` for a missing operand) first; if every context times out at once, see the failure taxonomy
Idempotent: yes (read-only)

### Step 2: list what launch.sh's clean slate will delete
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) echo "MCO_QUORUM_PROFILE must be one or three (got '$profile')"; exit 1 ;; esac
    case "${FAILURE_DOMAIN:-cluster}" in cluster|clusterZone) ;; *) echo "FAILURE_DOMAIN must be cluster or clusterZone (got '$FAILURE_DOMAIN')"; exit 1 ;; esac
    echo "profile $profile -> $qname, failureDomain ${FAILURE_DOMAIN:-cluster}"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get etcdclusters -A -l harness-quorum=true \
      -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' | while read -r q; do
      [ -n "$q" ] || continue
      case "$q" in */"$qname") echo "own: $q (launch.sh deletes and recreates it)" ;; *) echo "OTHER: $q" ;; esac
    done
Expect: the profile line, then zero or more `own:` / `OTHER:` lines
Success: no `OTHER:` line — the clean slate removes at most this profile's own earlier quorum (a standing one is an earlier run's, and launch.sh recreates it from scratch)
On failure: escalate: `harness quorums <the OTHER names> stand; launch.sh deletes every harness quorum (its clean slate) — confirm they may go, or let their owner tear them down first`
Idempotent: yes (read-only)

### Step 3: launch the quorum
Command:
    harness/aws/e2e/launch.sh "${MCO_QUORUM_PROFILE:-one}"
Expect: `[launch.sh] no harness quorums to clear` (or `deleting harness EtcdClusters: <list>`), `[launch.sh] creating EtcdCluster <qname> (<n> member(s), placement load-aware and control-selected; failureDomain <policy>)`, `[launch.sh] ready: QuorumHealthy=True`, `[launch.sh] ready: EndpointReady=True on <qname>`, `[launch.sh] endpoint https://<nlb-dns>:<port> healthy <s>s after apply`, `[launch.sh] <qname> placed on: <planes>`, then `PASS  <row>` lines (placement and failure domain, per placed plane: Member exists, pod Running/Ready on an ordinary worker, advertisement == the pod's node IP, Local Service with the SAN check on, the ECR operand by digest, the data claim Bound on the gp3 class and mounted, the status NodePorts published, a ready EndpointSlice; then member list, endpoint health, endpoint status, status.endpoints, EndpointReady, the pool slot, an empty `spec.endpoint.host`, target-group targets == member pod IPs), the member list and endpoint status tables, and last `== launch.sh: <n> passed, 0 failed`. About 15–25 min (one Karpenter node launch per member in parallel; a brand-new pool NLB adds 2–5 min)
Success: Steps 4–7 read the converged quorum back independently: healthy, published, placed, every member serving
On failure: stop — report every `FAIL  <row>` line, the closing tally and the failure-state file the suite names (`state/aws-deploy/failure-<qname>.txt`); a member stuck Pending means its plane cannot launch a node, a peer x509 error a SAN/advertisement defect (failure taxonomy). A flake (a lagging target registration) may be re-run once: the suite starts over from its clean slate
Idempotent: yes (the clean slate deletes and recreates the profile's quorum)

### Step 4: read back the quorum's spec, conditions and consumer URL
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    echo "mirrored operand: $(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" -o json \
      | jq -r '"label=\(.metadata.labels["harness-quorum"]) members=\(.spec.members) failureDomain=\(.spec.failureDomain)",
               "provider=\(.spec.endpoint.provider) host=[\(.spec.endpoint.host // "")] port=[\(.spec.endpoint.port // "")]",
               "image=\(.spec.image)",
               "QuorumHealthy=\([.status.conditions[]? | select(.type == "QuorumHealthy") | .status][0]) EndpointReady=\([.status.conditions[]? | select(.type == "EndpointReady") | .status][0])",
               "endpoint=\(.status.endpoint)", "fleet.id=\(.status.fleet.id)"'
Expect: the mirrored operand, then `label=true members=<1|3> failureDomain=<policy>`, `provider=aws-nlb host=[] port=[]`, `image=<same digest reference>`, `QuorumHealthy=True EndpointReady=True`, `endpoint=https://<nlb-dns>:<port>` and `fleet.id=<prefix>-<hash>`
Success: the `harness-quorum: "true"` label is set (every fleet-wide harness listing and the zero-state checks scope to it), `spec.members` is the profile's count, the policy is `${FAILURE_DOMAIN:-cluster}`, the provider is aws-nlb with an empty host and port (the operator assigns the slot), the image is the mirrored digest, both conditions are `True` — for an aws-nlb quorum EndpointReady means the listener exists AND every target is healthy (ADR-0031 D1) — and `status.endpoint` is an `https://` URL whose port lies inside `ENDPOINT_PORT_RANGE`
On failure: stop — read `status.conditions` (EndpointReady reasons `ProviderNotConfigured`, `PortConflict`, `NoTargets`, `TargetsUnhealthy`) and the control operator's logs before touching AWS
Idempotent: yes (read-only)

### Step 5: read back the placement the operator chose
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" \
      -o jsonpath='{range .status.placement.current[*]}current {.name} {.member}{"\n"}{end}target: {.status.placement.target[*].name}{"\n"}{range .status.memberStatuses[*]}status {.dataPlane} {.name} {.clientEndpoint} {.peerEndpoint}{"\n"}{end}PlacementVerified={.status.conditions[?(@.type=="PlacementVerified")].status}{"\n"}'
Expect: one `current <plane> <member>` row per member (member names carry the `-a`/`-b` suffix, not the plane's name), the target plane list, one `status <plane> <member> <client-url> <peer-url>` row per member, and `PlacementVerified=True`
Success: `placement.current` counts `spec.members`, its plane names are pairwise distinct (both policies promise distinct planes), `target` equals `current` set-wise (settled — nothing in flight), every memberStatus carries both URLs with ports inside `$NODEPORT_RANGE_START`–`$NODEPORT_RANGE_END`, and `PlacementVerified=True`
On failure: retry once — placement settles with health; a target that keeps differing from current means a placement change is mid-flight (report the two lists)
Idempotent: yes (read-only)

### Step 6: read back every member on the planes the operator chose
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    fid="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.fleet.id}')"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" \
      -o jsonpath='{range .status.placement.current[*]}{.name} {.member}{"\n"}{end}' | while read -r plane member; do
      [ -n "$member" ] || continue
      echo "== $plane / $member (namespace $fid)"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" -n "$fid" get pod "$member" \
        -o jsonpath='pod: {.status.phase}/{.status.conditions[?(@.type=="Ready")].status} on {.spec.nodeName} hostIP {.status.hostIP}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" -n "$fid" get service "$member" \
        -o jsonpath='svc: client={.spec.ports[?(@.name=="client")].nodePort} peer={.spec.ports[?(@.name=="peer")].nodePort} policy={.spec.externalTrafficPolicy}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" -n "$fid" get pvc "$member-data" \
        -o jsonpath='pvc: {.status.phase} on {.spec.storageClassName}{"\n"}'
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" -n "$fid" get member "$member" \
        -o jsonpath='member: advertises {.spec.advertisement.address} (node {.spec.advertisement.nodeName}) status.nodeIP {.status.nodeIP}{"\n"}'
    done
Expect: per member a header and four rows: the pod (phase/ready, node, hostIP), the Service (NodePorts, policy), the claim (phase, class), the Member (advertised address and node, status node IP)
Success: every member pod is `Running/True`, its Service publishes exactly the client and peer NodePorts of its Step 5 status URLs with `externalTrafficPolicy: Local`, its `<member>-data` claim is `Bound` on `$MEMBER_STORAGE_CLASS`, and the member advertises its pod's node IP (`spec.advertisement.address` == `status.nodeIP` == the pod's `hostIP`, and the advertised node is the pod's node)
On failure: stop — report the member and the row; a claim stuck Pending means the StorageClass is missing on that plane (`mco-launch-eks`); an advertisement that disagrees with the pod's hostIP is a product defect
Idempotent: yes (read-only)

### Step 7: etcdctl from inside a member pod (member list, health, status)
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    fid="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.fleet.id}')"
    plane="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.memberStatuses[0].dataPlane}')"
    member="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.memberStatuses[0].name}')"
    ep="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" -o jsonpath='{.status.memberStatuses[0].clientEndpoint}')"
    for args in "member list -w json" "endpoint health --cluster" "endpoint status --cluster -w table"; do
      echo "== etcdctl $args (via $plane/$member)"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$plane" -n "$fid" exec "$member" -c etcd -- \
        /usr/bin/etcdctl --endpoints="$ep" --cacert=/etc/etcd/tls/ca/ca.crt \
        --cert=/etc/etcd/tls/server/tls.crt --key=/etc/etcd/tls/server/tls.key $args
    done
Expect: the member list JSON, one `is healthy` line per member, and the endpoint status table
Success: the member list has exactly the profile's member count of voters and zero learners (`"isLearner": true` appears nowhere), every endpoint reports healthy, and the status table shows one leader with the same raft term on every member — run against the member's OWN advertised client endpoint with the pod's own mTLS material (the readiness probe's path)
On failure: retry once (an endpoint publication can lag a healthy condition), then stop and report
Idempotent: yes (read-only etcdctl)

### Step 8: use the quorum the way a consumer does
Command:
    harness/aws/e2e/operate.sh "${MCO_QUORUM_PROFILE:-one}"
Expect: `[operate.sh] consumer endpoint: https://<nlb-dns>:<port> (from status.endpoint)`, `[operate.sh] ready: client pod Ready on dp4`, `[operate.sh] ready: the published status.endpoint answers 5 times in a row`, then `PASS  <row>` lines — the placement still satisfied, a PUT through the published status.endpoint verifies TLS and succeeds, the GET returns the value, the client sees the profile's voter count over the endpoint list, put/get through the endpoint list, one linearizable read of the write per member endpoint, txn compare-and-swap succeeds, the value after the txn is `swapped`, delete removes the key, a client without a certificate is rejected, plain HTTP is rejected — and last `== operate.sh: <n> passed, 0 failed`. About 8–12 min (the client pod may launch a node on dp4)
Success: Step 9 reads the quorum back still healthy and the consumer namespace gone; the consumer checks themselves are the suite's (a fresh pool NLB is EndpointReady before every zone's NLB node serves, so it requires five consecutive answers before asserting through the URL)
On failure: stop — report each `FAIL  <row>`; a linearizable read failing on ONE member only is a replication or endpoint lag (re-run the step once), all of them failing is the write path; a healthy quorum with a failing URL path is the endpoint tier (failure taxonomy)
Idempotent: yes (each run writes a unique value and deletes its key; the client namespace is recreated and removed on exit)

### Step 9: read back the quorum's settled state after use
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" \
      -o jsonpath='{.metadata.name} healthy={.status.conditions[?(@.type=="QuorumHealthy")].status} endpoint={.status.conditions[?(@.type=="EndpointReady")].status} members={.status.memberStatuses[*].name}{"\n"}'
    echo "dp4 eqo-e2e-client: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" get namespace eqo-e2e-client \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo gone)"
Expect: one line naming the quorum with `healthy=True endpoint=True` and the member names, then `dp4 eqo-e2e-client: gone` (or `Terminating`)
Success: both conditions are still True and the member set matches Step 5's placement — the quorum is live, healthy, fronted by the operator's NLB slot and settled — and the consumer namespace is gone or terminating (`operate.sh` removes it on exit; a client pod left behind holds a paid node on a zero-scale plane)
On failure: stop
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown): stop, then the optional move and multi acts

The stop is `stop.sh`: it deletes the EtcdCluster and asserts that
everything it projected is gone — the operators' finalizers retire the
NLB listener and target group (the operator deletes a pool NLB with its
last listener), the per-quorum namespaces on the planes and the member
claims, and the volumes follow. Nothing here deletes an AWS resource.
The two optional acts exercise the heavier lifecycle paths with their
OWN quorums (each starts from its clean slate, so the stop runs first):
the **move** (`move.sh`: a Dataplane deletion evacuates a member onto
the spare plane join-first under a continuous writer, ADR-0027/0039)
and the **multi** proof (`multi.sh`: independent quorums through the
one NLB pool, lifecycle isolation, a shared evacuation, a one-quorum
failover). Skip them with the control runner's `--task` (for example
"skip the OPTIONAL steps").

### Step 10: stop the quorum
Command:
    harness/aws/e2e/stop.sh "${MCO_QUORUM_PROFILE:-one}"
Expect: `[stop.sh] deleting EtcdCluster <qname> (placed on: <planes>)`, `[stop.sh] ready: EtcdCluster <qname> removed`, one `[stop.sh] ready: namespace <fleet-id> gone on <plane>` per data plane, `[stop.sh] stopped <s>s after delete`, then `PASS  <row>` lines (each member pod existed before the stop, the EtcdCluster is gone, every member pod terminated and Member object gone, the fleet namespace gone and no member pod left on every plane, no Secret/Certificate/Issuer of the quorum on the control plane, no hostPath data on PVC-backed planes, no data claim and no PersistentVolume left) and last `== stop.sh: <n> passed, 0 failed` — or `[stop.sh] <qname> does not exist — checking for leftovers only` before the rows. About 5–10 min
Success: Step 11 reads every leftover class back empty, independently of the suite
On failure: stop — report each `FAIL  <row>`; a quorum that never disappears has a stuck finalizer: report it, never strip it yourself
Idempotent: yes (with no quorum standing it checks for leftovers only)

### Step 11: read back that nothing of the quorum survives
Command:
    profile="${MCO_QUORUM_PROFILE:-one}"
    case "$profile" in one) qname=eqo-one ;; three) qname=eqo-three ;; *) exit 1 ;; esac
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    echo "control: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster "$qname" -o name 2>&1 | tail -1)"
    echo "control objects: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" \
      get secret,certificate,issuer -o name 2>/dev/null | grep -F "/$qname-" | paste -sd' ' - || true)"
    for dp in "${DATA_PLANES[@]}"; do
      pods="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get pods -A \
        -l "etcd-multicluster.managed.openshift.io/cluster=$qname" -o name 2>/dev/null | paste -sd' ' - || true)"
      pvcs="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get pvc -A -o name 2>/dev/null \
        | grep -F "/$qname-" | paste -sd' ' - || true)"
      pvs="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get pv \
        -o jsonpath='{range .items[*]}{.metadata.name}={.spec.claimRef.name}{"\n"}{end}' 2>/dev/null | grep -F "=$qname-" | paste -sd' ' - || true)"
      echo "$dp: pods=[$pods] pvcs=[$pvcs] pvs=[$pvs]"
    done
Expect: `control: Error from server (NotFound): ... "<qname>" not found`, `control objects:` with nothing after it, and one `<dp>: pods=[] pvcs=[] pvs=[]` line per data plane
Success: the EtcdCluster is gone, no Secret, Certificate or Issuer named for it remains on the control plane, and on EVERY data plane no member pod of it, no claim named for its members and no PV whose claim was one of them remains — the claims go with the fleet namespace and the volumes follow asynchronously
On failure: retry once (the CSI driver's volume delete is asynchronous), then stop and report the plane and the object
Idempotent: yes (read-only)

### Step 12 (OPTIONAL act — move): prove dp1 hosts no foreign member
Command:
    harness="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get etcdclusters -A -l harness-quorum=true \
      -o jsonpath='{range .items[*]}{.status.fleet.id}{"\n"}{end}')"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp1" get members -A \
      -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | sort -u | while read -r ns; do
      [ -n "$ns" ] || continue
      if printf '%s\n' "$harness" | grep -qx "$ns"; then echo "harness: $ns (cleared by move.sh's clean slate)"; else echo "FOREIGN: $ns"; fi
    done
    echo "dp1 member namespaces checked"
Expect: zero or more `harness:` lines, then `dp1 member namespaces checked`
Success: no `FOREIGN:` line — `move.sh` deletes dp1's Dataplane (Act A), which evacuates EVERY member on dp1; on a shared fleet a foreign quorum's member there must never be moved by this skill
On failure: escalate: `dp1 hosts members of foreign quorums (<namespaces>) — the move act would evacuate them; skip it`
Idempotent: yes (read-only)

### Step 13 (OPTIONAL act — move): evacuate a member by Dataplane deletion and restore the plane
Command:
    harness/aws/e2e/move.sh
Expect: the clean slate, `[move.sh] ready: eqo-move healthy on dp1 dp2 dp3`, `[move.sh] Act A: deleting Dataplane dp1 (operator-driven evacuation onto dp4)`, `[move.sh] ready: Dataplane dp1 Ready again`, then `[move.sh] Act B: dp4 hosts other quorums (<namespaces>) — shared fleet; act B SKIPPED ...`. That skip is what this fleet prints: the suite compares dp4's Member namespaces against the quorum NAME, but members live in fleet-id namespaces (ADR-0049), so its own moved member counts as "other". Or, where the comparison holds, `Act B: deleting Dataplane dp4 (operator-driven evacuation to dp1)`. Then `[move.sh] writer: ok=<n> fail=0 last=<n>`, `[move.sh] tearing down eqo-move`, and `PASS  <row>` lines ending `== move.sh: <n> passed, 0 failed`. The rows cover: launched healthy, the placement policy after each act, TG targets tracking the pods, the moved member advertising its pod's node IP, exactly three voters, each vacated Dataplane released and re-registered Ready, `status.endpoint` unchanged across the acts, the writer with at least 40 acknowledged writes and zero failures, and the last value readable. Budgeted 45–75 min. That is over the control runner's 30-min default, so give the call the 60-min maximum; the top of the budget can exceed even that
Success: Step 14 reads the fleet back whole — every Dataplane Ready on `spec.sts`, the suite's `eqo-move` quorum gone, its client namespace gone. The join-first evacuation never dropping the quorum below its member count is the suite's writer verdict (zero failed writes)
On failure: on `[move.sh] FAIL: timed out after <n>s waiting for: eqo-move healthy on dp1 dp2 dp3`, escalate: `move.sh expects its quorum founded on dp1,dp2,dp3; load-aware placement (#53) chose <status.placement.current> — harness-shape defect`. Never re-run into it. Any other failure: re-run this step once. The suite starts over from its clean slate and deletes a half-done `eqo-move`. If a run died between deleting a Dataplane and restoring it, Step 14 shows that plane missing. Re-register it first with `scripts/aws/deploy.sh dataplanes` (`mco-launch-eks` Step 11), which creates a missing plane and flips it to sts. A Dataplane that never disappears has a stuck finalizer: report it, never strip it yourself
Idempotent: yes (re-runnable from its clean slate; see On failure)

### Step 14 (OPTIONAL act — move): read back the fleet whole after the move
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    for dp in "${DATA_PLANES[@]}"; do
      echo "$dp: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get dataplane "$dp" \
        -o jsonpath='Ready={.status.conditions[?(@.type=="Ready")].status} sts={.spec.sts.clusterName} claims={.spec.volumeClaimTemplates[*].spec.storageClassName}' 2>&1)"
    done
    echo "eqo-move: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdcluster eqo-move -o name 2>&1 | tail -1)"
    for dp in "${DATA_PLANES[@]}"; do
      echo "$dp eqo-move pods: [$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get pods -A \
        -l etcd-multicluster.managed.openshift.io/cluster=eqo-move -o name 2>/dev/null | paste -sd' ' - || true)]"
    done
    echo "dp4 eqo-e2e-client: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" get namespace eqo-e2e-client \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo gone)"
Expect: one `<dp>: Ready=True sts=<fleet>-<dp> claims=<class>` line per data plane, `eqo-move: Error from server (NotFound) ...`, one `<dp> eqo-move pods: []` line per data plane, and `dp4 eqo-e2e-client: gone` (or `Terminating`)
Success: every Dataplane is `Ready=True` in the fleet's AWS shape (STS auth + the gp3 claim template): dp1, and dp4 too when Act B ran. The suite's quorum is gone, no member pod of it is left on any plane, and its client namespace is gone or terminating. The fleet ends whole. The suite's own teardown waits cannot prove the pods gone (see the report), so this read-back is the proof
On failure: retry once (the finalizer's namespace cleanup can trail the suite's exit by minutes), then stop — a missing or non-Ready Dataplane: see Step 13's On failure
Idempotent: yes (read-only)

### Step 15 (OPTIONAL act — multi): prove dp2 hosts no foreign member
Command:
    harness="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get etcdclusters -A -l harness-quorum=true \
      -o jsonpath='{range .items[*]}{.status.fleet.id}{"\n"}{end}')"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp2" get members -A \
      -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | sort -u | while read -r ns; do
      [ -n "$ns" ] || continue
      if printf '%s\n' "$harness" | grep -qx "$ns"; then echo "harness: $ns (cleared by multi.sh's clean slate)"; else echo "FOREIGN: $ns"; fi
    done
    echo "dp2 member namespaces checked"
Expect: zero or more `harness:` lines, then `dp2 member namespaces checked`
Success: no `FOREIGN:` line — `multi.sh`'s shared-evacuation act deletes dp2's Dataplane, which evacuates EVERY member on dp2
On failure: escalate: `dp2 hosts members of foreign quorums (<namespaces>) — the multi act would evacuate them; skip it`
Idempotent: yes (read-only)

### Step 16 (OPTIONAL act — multi): prove independent quorums coexist through the shared NLB pool
Command:
    harness/aws/e2e/multi.sh
Expect: the clean slate, `[multi.sh] AWS multi-quorum suite: K=3 3-member quorums, load-aware spread across <planes>, through <fleet>-vip`, one `[multi.sh] awsq<i> healthy; endpoint https://<nlb-dns>:<port> ready and targets healthy` per quorum, `act 2: killing ...`, `act 3: deleting Dataplane dp2 — ...`, `act 4: holding ...`, and `PASS  <row>` lines (each quorum's pool slot and TG targets, placement, no NodePort collisions on any plane, one tagged listener and one distinct endpoint per quorum, the load spread, zero failed writes and zero data gaps on the undisturbed quorums, dp2 released and re-registered Ready, the failover recovering with three voters) ending `== multi.sh: <n> passed, 0 failed`. Budgeted 75–120 min at the default `QUORUM_COUNT=3` — longer than the control runner's 60-min single-call maximum, so a control run cannot complete it in one call: run it by hand (or through `mco-suite-run`'s detached chain) when the act is wanted
Success: Step 17 reads the fleet back whole — dp2 Ready on `spec.sts`, no `awsq*` quorum left, the writer namespace gone. Distinct operator-assigned slots on the shared pool (no `PortConflict`) and every member port distinct on every plane are the suite's asserts
On failure: re-run this step: the suite starts over from its clean slate (and its per-quorum leftover branch). A run that died after deleting dp2's Dataplane leaves it missing — re-register it with `scripts/aws/deploy.sh dataplanes` (`mco-launch-eks` Step 11) first; a `PortConflict` EndpointReady reason is a product defect — escalate it with both endpoints
Idempotent: yes (re-runnable from its clean slate; see On failure)

### Step 17 (OPTIONAL act — multi): read back the fleet whole after the multi act
Command:
    qns="$(sed -n 's/^QUORUM_NAMESPACE="\(\${QUORUM_NAMESPACE:-\)\?\([^"}]*\)}\?".*$/\2/p' scripts/lib.sh)"
    echo "dp2: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get dataplane dp2 \
      -o jsonpath='Ready={.status.conditions[?(@.type=="Ready")].status} sts={.spec.sts.clusterName} claims={.spec.volumeClaimTemplates[*].spec.storageClassName}' 2>&1)"
    echo "multi quorums left: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" -n "$qns" get etcdclusters \
      -o name 2>/dev/null | grep -E '/awsq[0-9]+$' | paste -sd' ' - || true)"
    for dp in "${DATA_PLANES[@]}"; do
      echo "$dp awsq pods: [$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" get pods -A \
        -l 'etcd-multicluster.managed.openshift.io/cluster in (awsq1,awsq2,awsq3)' -o name 2>/dev/null | paste -sd' ' - || true)]"
    done
    echo "dp4 eqo-multi-client: $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-dp4" get namespace eqo-multi-client \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo gone)"
Expect: `dp2: Ready=True sts=<fleet>-dp2 claims=<class>`, `multi quorums left:` with nothing after it, one `<dp> awsq pods: []` line per data plane, and `dp4 eqo-multi-client: gone` (or `Terminating`)
Success: dp2 is re-registered `Ready=True` in the fleet's AWS shape, every suite quorum is deleted, no member pod of one is left on any plane, and the writer namespace is gone or terminating. The suite's per-plane namespace wait keys on the quorum name, not its fleet id, so this read-back is the proof
On failure: retry once (the finalizer's namespace cleanup can trail the suite's exit), then stop — a missing dp2: see Step 16's On failure
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step:

- Build mode (Steps 4–7, 9): the quorum is labelled, `QuorumHealthy`
  and `EndpointReady` True, `status.endpoint`'s port lies in
  `ENDPOINT_PORT_RANGE`, placement counts `spec.members` with target
  equal to current and `PlacementVerified=True`, every member pod is
  Running/Ready behind a Local Service publishing its status NodePorts
  with its claim Bound on `$MEMBER_STORAGE_CLASS` and its advertisement
  equal to its node IP, etcdctl answers member list/health/status from
  inside a member, and after the consumer run (Step 8) the quorum is
  still healthy with the client namespace gone.
- Teardown mode (Step 11, and Steps 14/17 when the acts ran): no
  EtcdCluster of the profile's name, no Secret/Certificate/Issuer of
  it on the control plane, no member pod, claim or volume of it on any
  data plane; every Dataplane Ready in the fleet's AWS shape; no
  `eqo-move` or `awsq*` quorum and no suite client namespace left.

## Failure taxonomy

- **product defect** — the system under test misbehaved: a quorum that
  never turns healthy with members Pending on a launchable plane, a
  `PortConflict` on a coexisting quorum, a member advertising an
  address that is not its pod's node IP, an `EndpointReady` reason
  naming a provider failure (`NoTargets`, `TargetsUnhealthy`,
  `ProviderNotConfigured`), a moved `status.endpoint`. Escalate with
  the EtcdCluster's conditions and the operator's logs; never work
  around it in the fleet.
- **harness-shape defect** — a read-back disagreeing with the suite's
  own row, a missing `images.env` line, a profile or policy value the
  suites reject (`usage: ... one|three`). Stop; report the step and
  the mismatch.
- **flake** — an endpoint-tier registration lagging a member churn, a
  fresh NLB provisioning (2–5 min, budgeted in the suites' waits).
  Retry the step once, then stop.
- **environment blip** — credentials; and **every context timing out
  at once is the workstation's egress IP falling off the clusters'
  publicAccessCidrs**, not the fleet: compare `curl -s
  https://checkip.amazonaws.com` with the allowlist read-back in
  `mco-aws-eks-cluster` and let the owner update `EKS_ADMIN_CIDRS` in
  the binding (the old and new addresses together, so a move back
  does not lock you out again).

## Blast radius

- Creates (build mode, through the suites): one EtcdCluster labelled
  `harness-quorum: "true"` in the quorum namespace on the control plane
  (and, through the operators, its Members, pods, Services, claims and
  fleet namespaces on the chosen planes, its client Secret and
  certificates, its NLB listener/target-group slot on the operator's
  pool); short-lived hostPath inspection pods in `default` on the
  planes (the suites' data-dir checks); and the `eqo-e2e-client`
  namespace with a client pod on dp4, removed when `operate.sh` exits.
- Deletes in build mode, by design: `launch.sh`'s clean slate deletes
  every harness-labelled quorum (Step 2 makes that visible first).
- Teardown mode: `stop.sh` deletes exactly the profile's quorum; the
  optional move deletes and re-registers `Dataplane/dp1` (and `dp4`
  when Act B runs — the suite skips Act B when dp4 hosts another
  quorum) around its own `eqo-move` quorum; the optional multi act
  creates and removes its own `awsq*` quorums and deletes and
  re-registers `Dataplane/dp2`. The pool NLB is the operator's to
  delete (with its last listener) — never deleted here.
- Never touches: AWS resources (every AWS-facing decision is the
  operators'), foreign quorums (never deleted; the optional acts refuse
  a plane hosting their members), any Dataplane other than dp1/dp4
  (move) and dp2 (multi), and any resource outside the fleet's names.

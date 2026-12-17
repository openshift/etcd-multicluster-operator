---
name: mco-suite-run
description: "Run the AWS e2e chain — the #39 chain runner as ONE step per mode (smoke, merge-batch, or an explicit suite list), detached with step markers and a PASS/FAIL tally, then read back its exit file, CHAIN_RESULT line and the fleet's zero state. Carries references/suites.md: per suite what it proves, its preconditions and producer, its args, its duration budget and its per-act judgment boundary; the fix-forward classification (harness vs product vs environment) and the never-edit-a-running-suite rule; the #49 suite-selection table (which kind and AWS suites each change class requires) and the witness re-run scoping (L0 is a kind-only witness per #52). Covers the L4 runner-role switch. CI equivalent: the chain runner itself, driven end to end (gates, registry, deploy, verify-fleet, e2e, with the chain result certified from its own exit file) by scripts/sop-control/aws-verify-chain.sh."
---

# Run the e2e chain (smoke / merge-batch / explicit suites)

The AWS e2e suites exist to run as ONE chain, stop-on-fail, with the
lifecycle owned by the runner (#39): its EXIT trap clears every harness
quorum and asserts the fleet's zero state even when the chain dies
mid-run, restores the control operator's flags if the pool bracket
changed them, and writes an exit file the read-back steps parse. This
skill launches that chain, watches it, and reads the verdict — it never
re-implements a suite's assertions: a suite's own
`== <suite>: N passed, M failed` line and exit code are its verdict
(the `verify` steps run `scripts/aws/verify.sh`, whose verdict is its
final log line and exit code).

What each suite proves, its duration budget and its judgment boundaries
live in [`references/suites.md`](references/suites.md) — read it before
classifying any failure. The #49 suite-selection table (which suites a change class requires),
measured wall-time baselines and witness re-run scoping are there too
(ADR-0051); hosted CI migration is tracked in #64.

CI equivalent: the chain runner itself (the skill's Step 2 launches
it); the suites it runs are the `harness/aws/e2e/*.sh` scripts. On a CI
or host runner, `scripts/sop-control/aws-verify-chain.sh --mode
merge-batch` is the chain equivalent of the whole skill and of the steps
before it (Tier 3 of the #49 cadence — once per merge batch): it runs
this skill's launch under the control runner, then **certifies the
chain's own exit file** (`CHAIN_RESULT: PASS <n> FAIL 0 rc=0`,
`stopped_at=-`) so a model that printed `SOP-DONE` over a red chain
still fails the batch.

The runner stamps every step marker: `CHAIN_STEP: <n>/<total> <name>
start=<UTC ISO-8601>` and `CHAIN_STEP_DONE: <name> elapsed=<n>s
end=<UTC ISO-8601>` (the original prefixes are unchanged), and the exit
file records the chain's total `elapsed=<n>s` beside its
`CHAIN_RESULT:` line — the measured wall-clock baselines in
references/suites.md come from these.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). Shape values it relies on: `DATA_PLANES`.
- **Mode parameter** — `MCO_CHAIN_MODE` in the environment of the shell
  that runs the steps (the control runner forwards it, and
  `FAILURE_DOMAIN`/`TEARDOWN`, through CLAUDE_ENV_FILE): `merge-batch`
  (default; the full gate — launch one, verify, operate one, stop one,
  launch three, operate three, failover, stop three, move, multi,
  readvertise, **samename**, the pool bracket, update, assert-fleet-zero,
  verify: 18 steps),
  `smoke` (launch one → operate one → stop one), or an explicit suite
  list (space-separated, e.g. `launch:one operate:one stop:one`;
  `launch`/`operate`/`stop` need the `:one|:three` argument, the rest
  take none — see references/suites.md's arg table). `FAILURE_DOMAIN`
  (default `cluster`) and `TEARDOWN=0` (skip the chain's own teardown —
  debugging only) pass through the environment to the runner.
- **The L4 runner-role switch.** For the final acceptance runs the
  binding's `AWS_PROFILE` becomes the harness-runner profile that
  `scripts/aws/sts.sh runner-up` prints (the stanza goes into
  `~/.aws/config`, the profile name into `scripts/aws/site.env`). Under
  it, an `AccessDenied` on a chain step is a runner-policy defect — fix
  `aws/roles/harness-runner.policy.json.tpl` and re-run — never a
  product finding. Step 1 reads the caller identity so the run records
  which identity drove it.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts) and
  `$AWS_STATE_DIR/images.env` (the operand and operator digests, from
  `mco-aws-registry`). The chain writes
  `$AWS_STATE_DIR/chain-<ts>.log` and `chain-<ts>.exit`.

## Preconditions

The fleet must be built and launched (`mco-launch-eks`) with the images
current for the branch under test (`mco-aws-registry`): the chain
validates the image built when it started, so rebuild and redeploy
first when operator code moved after the last `registry.sh all`. No
foreign EtcdCluster may host members on the fleet: the chain's zero
state is fleet-wide (a foreign quorum legitimately holds a pool NLB and
member claims), so a shared-fleet tenant means the merge-batch cannot
end green — report and stop before launching. Step 1 is these checks.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env); for the L4 runs the profile is the harness-runner profile, not the binding's build profile
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: prove the fleet is ready for the chain
Command:
    aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Arn --output text
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager \
      -o jsonpath='control operator: {.status.readyReplicas}/{.status.replicas} (image {.spec.template.spec.containers[0].image}){"\n"}'
    for dp in "${DATA_PLANES[@]}"; do
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$dp" \
        -n etcd-multicluster-member-operator get deployment etcd-multicluster-member-operator-controller-manager \
        -o jsonpath="{.status.readyReplicas}/{.status.replicas} (image {.spec.template.spec.containers[0].image})" | sed "s/^/$dp member operator: /"
      kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get dataplane "$dp" \
        -o jsonpath="{.status.conditions[?(@.type==\"Ready\")].status}" | sed "s/^/$dp dataplane: /"
    done
    for v in IMAGE_CONTROL_OPERATOR IMAGE_MEMBER_OPERATOR ECR_ETCD_IMAGE_V2; do
      val="$(sed -n "s/^$v=//p" "$AWS_STATE_DIR/images.env" 2>/dev/null || true)"
      case "$val" in *@sha256:*) echo "ok $v ${val##*@}" ;; *) echo "MISSING $v" ;; esac
    done
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      get etcdclusters -A -o json 2>/dev/null \
      | jq -r '[.items[] | select(.metadata.labels["harness-quorum"] != "true")] | length' \
      | sed 's/^/foreign EtcdClusters on the fleet: /'
Expect: the caller ARN, the control operator's ready/image line, one ready/image line per data plane's member operator, one Ready line per data plane, three digest `ok` lines, and the foreign-quorum count
Success: the caller identity is the expected profile (the runner profile for L4), both operators are ready on the digests `images.env` records (the printed images end in the same digests as the three `ok` lines), every Dataplane is `Ready=True`, and the foreign-quorum count is `0` — the chain validates exactly the images and fleet state read here
On failure: stop — run `mco-aws-registry` and `mco-launch-eks` first; a non-zero foreign-quorum count means the merge-batch cannot end green (its zero state is fleet-wide) — report the tenant and stop
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/verify.sh` (its operator rows) + the chain runner's sourced preflight

### Step 2: launch the chain (ONE step, detached with its own log)
Command:
    mode="${MCO_CHAIN_MODE:-merge-batch}"
    # smoke / merge-batch alone, or a space-separated suite list where
    # EVERY word is a suite (the runner validates arguments again)
    case "$mode" in
      smoke|merge-batch) ;;
      *) for word in $mode; do
           case "$word" in
             launch:*|operate:*|stop:*|failover|move|multi|readvertise|samename|pool|update|mixed-arch|verify) ;;
             *) echo "MCO_CHAIN_MODE must be smoke, merge-batch, or a suite list (got '$mode')"; exit 1 ;;
           esac
         done ;;
    esac
    # The runner sets every range and flag a suite needs itself: never
    # export ENDPOINT_PORT_RANGE (or any suite knob) around it.
    # The runner names and tees its own log (chain-<ts>.log) and creates
    # its exit file (chain-<ts>.exit) at start; the step must not pick a
    # second log path of its own.
    # shellcheck disable=SC2086 # an explicit-suite mode is a word list
    nohup harness/aws/e2e/run.sh $mode >/dev/null 2>&1 &
    pid=$!
    sleep 15
    exit_file="$(printf '%s\n' "$AWS_STATE_DIR"/chain-*.exit | sort | tail -1)"
    echo "chain pid $pid mode $mode log ${exit_file%.exit}.log"
    head -2 "${exit_file%.exit}.log"
Expect: `chain pid <n> mode <mode> log .../chain-<ts>.log`, then the runner's own first lines: `[chain] mode=<mode> steps=<n> log=state/aws/<fleet>.<region>/chain-<ts>.log` and `CHAIN_STEP: 1/<n> <first step>`
Success: the runner process started with its own log — the chain prints `CHAIN_STEP: <n>/<total> <name>` before each step, `CHAIN_STOPPED_AT: <name> rc=<rc>` on failure, and its EXIT trap clears the harness quorums, asserts the zero state and writes `chain-<ts>.exit` (rc, stopped-at, PASS/FAIL tallies, elapsed, the CHAIN_RESULT line) however it ends; the mode's step list and duration budget are references/suites.md's mode table
On failure: stop — the runner refused to start (check the printed usage against the arg table: launch/operate/stop need `:one|:three`, the rest take none)
Idempotent: no (a second chain on the same fleet races the first — one chain at a time)
CI equivalent: the chain runner is the CI equivalent; this step is its invocation

### Step 3: poll for the chain's exit file (bounded; repeat while it runs)
Command:
    exit_file="$(printf '%s\n' "$AWS_STATE_DIR"/chain-*.exit | sort | tail -1)"
    log="${exit_file%.exit}.log"
    deadline=$(( $(date +%s) + 1500 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
      if [ -s "$exit_file" ]; then break; fi
      sleep 10
    done
    if [ -s "$exit_file" ]; then
      echo "chain finished:"
      cat "$exit_file"
    else
      echo "chain still running; last markers:"
      grep -E '^CHAIN_STEP' "$log" | tail -3
    fi
Expect: either the exit-file lines (`rc=`, `stopped_at=`, `pass=`, `fail=`, `elapsed=<n>s`, `CHAIN_RESULT: PASS <n> FAIL <n> rc=<rc>`) or the still-running tail with the newest CHAIN_STEP lines
Success: the exit file is non-empty (proceed to Step 4) — or, while it is not, the tail's newest `CHAIN_STEP` line keeps advancing between invocations of this step (a merge-batch runs for hours; references/suites.md's duration budgets say how long each step may take): RE-RUN THIS STEP until the exit file appears
On failure: stop — a log whose newest `CHAIN_STEP` line is unchanged AND whose suite output is not advancing across two invocations of this step (~25 minutes apart) is stalled: report the step name, the log path and the suite's last output lines (`tail -40 "$log"`); never kill a suite mid-flight to "unstick" it. A suite-list mode emits no `CHAIN_STEP` markers until each suite completes — for a single long suite (e.g. `update` alone, ~45–55 min per references/suites.md's duration budgets) the marker legitimately cannot advance between invocations; the witness is whether the log itself is advancing (its newest lines change between invocations), not the marker
Idempotent: yes (a bounded read-only poll)
CI equivalent: the chain's own runtime (the skill's poll is the operator's)

### Step 4: read back the chain's verdict
Command:
    exit_file="$(printf '%s\n' "$AWS_STATE_DIR"/chain-*.exit | sort | tail -1)"
    log="${exit_file%.exit}.log"
    cat "$exit_file"
    grep -E '^CHAIN_(RESULT|STOPPED_AT)' "$log" | tail -2
    echo "PASS lines: $(grep -c '^PASS' "$log" || true)  FAIL lines: $(grep -c '^FAIL' "$log" || true)"
    grep -E '^== ' "$log" | tail -20
Expect: the exit file's lines (rc, stopped_at, pass, fail, elapsed and the CHAIN_RESULT line), the `CHAIN_RESULT: PASS <n> FAIL <n> rc=<rc>` final line (and, additionally on a failure, `CHAIN_STOPPED_AT: <step> rc=<rc>` mid-log), the whole-log PASS/FAIL counts, and the `== <suite>: N passed, M failed` summary line of every suite that prints one (the `verify` steps are `scripts/aws/verify.sh` runs — their verdict is their exit line `all fleet connectivity checks passed`, no `==` line)
Success: `rc=0`, `stopped_at=-`, `CHAIN_RESULT: PASS <n> FAIL 0 rc=0`, no `CHAIN_STOPPED_AT` line, and every suite summary line reports `0 failed` — the chain is green by its own assertion lines, never by the exit code alone
On failure: stop — report `stopped_at`, the failing suite's summary line and its last FAIL lines; classify the failure per references/suites.md's fix-forward section (product defect / harness-shape defect / flake / environment) BEFORE fixing anything, and never edit a suite while an instance of it is running
Idempotent: yes (read-only)
CI equivalent: the exit file is the CI artifact

### Step 5: read back the zero state and the operator's restored flags
Command:
    n="$(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      get etcdclusters -A -l harness-quorum=true -o name 2>/dev/null | grep -c . || true)"
    echo "harness EtcdClusters left: $n"
    nlbs="$(aws elbv2 describe-load-balancers --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --query "LoadBalancers[?starts_with(LoadBalancerName, '$FLEET-vip-')].LoadBalancerName" --output text 2>/dev/null \
      | tr '\t' '\n' | grep -cE "^$FLEET-vip-[0-9]+$" || true)"
    echo "pool NLBs left: $nlbs"
    vols="$(aws ec2 describe-volumes --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
      --query 'length(Volumes[?State==`available`])' --output text 2>/dev/null || echo 0)"
    echo "available member EBS volumes left: $vols"
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" \
      -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager \
      -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' 2>/dev/null \
      | grep -F -- '--endpoint-port-range=' || echo "no --endpoint-port-range flag"
Expect: four lines: the harness-quorum count, the pool-NLB count, the available-volume count, and the control operator's endpoint-port-range flag
Success: all three counts are `0` (the chain's EXIT trap already cleared and asserted this — a disagreement between the trap's verdict and these raw queries is a harness-shape defect), and the operator carries the binding's default range (`${ENDPOINT_PORT_RANGE:-2379-2428}` — the pool bracket's narrowed range was restored, by the restore step or the trap)
On failure: stop — residue with a green chain contradicts the trap's own zero-state assert: report both the trap's `[chain] teardown` lines and these counts; a narrowed port range left behind means the trap's restore failed (re-run `scripts/aws/deploy.sh operators` by hand and report)
Idempotent: yes (read-only)
CI equivalent: the chain's `assert_fleet_zero` (its EXIT trap)

## Verification

The converged end state, re-queried after the last step:

- Step 4: the exit file reads `rc=0`, `stopped_at=-`; the log's final
  line is `CHAIN_RESULT: PASS <n> FAIL 0 rc=0`; every suite's own
  summary line reports `0 failed`; `CHAIN_STOPPED_AT` is absent.
- Step 5: zero harness EtcdClusters, zero pool NLBs, zero available
  member EBS volumes, and the control operator back on its default
  `--endpoint-port-range`.
- For the #39 acceptance (L4): two merge-batch chains back to back,
  no manual kubectl between runs, both green with the zero state
  holding after each — under the harness-runner profile.

## Failure taxonomy

Classify BEFORE fixing anything; the full decision tree is
references/suites.md's fix-forward section.

- **product defect** — the system under test misbehaved (a quorum that
  never turns healthy, a mis-classified update mechanic, a target group
  not tracking pods). Escalate with the suite's FAIL lines and the
  operators' logs; never work around it in the fleet, never weaken an
  assertion to get green.
- **harness-shape defect** — a suite or the runner disagreeing with the
  fleet's shape (a removed spec field still asserted, a stale wait).
  Stop the chain first; fix the suite; a fix is only proven by the
  rerun. Never edit a suite while an instance of it is running.
- **flake** — a transient AWS/API error, an allowlist flap, an LBC
  registration lag. The chain stops on it; resume by re-running the
  chain (its creator suites clean the slate) or the explicit suite
  list from the failed suite onward.
- **environment blip** — credentials, egress IP off the endpoint
  allowlist (every context timing out at once), VPN. Report with the
  evidence query; resume from the failed step after the owner re-auths.

## Blast radius

- Runs (and owns the teardown of) every harness quorum the suites
  create, fleet-wide, plus their client namespaces and probe pods; the
  pool bracket redeploys the control operator with a three-port
  `--endpoint-port-range` and restores it (the EXIT trap restores it
  too, however the chain ends).
- Never touches: AWS resources outside the operators' own
  reconciliation (the suites never mutate AWS), foreign quorums (a
  foreign tenant hosting members fails the preconditions, not the
  chain), the fleet's clusters, VPCs, TGW, IAM or ECR.
- One chain at a time on a fleet: a second chain races the first's
  clean slate and its zero-state trap.

---
name: mco-aws-fleet-cycle
description: "Whole-fleet create/teardown cycles. Build mode is read-only: fleet.sh status (the fifteen-class footprint table) and fleet.sh sanity — the light 'clusters up and can communicate' check (every cluster ACTIVE and answering /readyz, the deploy landed, mgmt to every data-plane API privately over the TGW, a data-plane node-to-node ring), reusable as the cheap post-rebuild check. The Teardown section runs the end-of-item passes: fleet.sh down to empty, then fleet.sh cycle <n> (default 2) — up --sanity -> down -> status --expect-empty, n times — each long phase ONE step reading the scripts' own markers (=== STEP EXIT rc=0, == sanity tallies, CYCLE_RESULT), never re-implementing assertions. CI equivalent: scripts/aws/fleet.sh."
---

# Whole-fleet create/teardown cycles

The fleet's repeated create/teardown verification: prove that a whole
`up` and a whole `down` leave exactly nothing behind, `<n>` times over
(default 2), with only a light "the clusters are up and can
communicate" check in between — no in-cluster suites. The scripts own
every assertion; this
skill reads their own markers (`=== STEP EXIT … rc=0`, the `== sanity:
N passed, M failed` tallies, `CYCLE_RESULT`) and never re-implements
one. Build mode is read-only (the footprint table and the sanity
check); everything destructive is the Teardown section.

CI equivalent: `scripts/aws/fleet.sh` (`status`, `sanity`, `up
--sanity`, `down`, `cycle`).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`.
- **Which identity**: the Teardown steps need the BUILD profile (the
  binding's login profile) — `fleet.sh up|park|down|cycle` refuse the
  harness-runner identity (down ends by deleting the runner role it
  would be using, and up creates IAM/OIDC beyond the runner policy);
  only the e2e chain runs under the runner. `status` and `sanity` run
  under either identity.
- **Cycle count `<n>`**: the number of `up --sanity -> down -> status
  --expect-empty` passes in Teardown Steps 4–6. Default `2`; the operator
  may name another positive integer in the task (e.g. `1` when a cycle
  already ran under the same code). Every count marker below is written
  with this `<n>`.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts, for sanity), the
  binding's `fleet.log` (the scripts' own step markers) and
  `$AWS_STATE_DIR/cycle.log` (written by this skill's Step 4).

## Preconditions

Build mode: a standing fleet for Step 2 — sanity also runs mid-build
(its deploy checks skip with a note when the operators are not
deployed); Step 1 works on any binding. Teardown mode: the build
profile identity, and nothing else — every phase is idempotent, and the
cycle itself refuses a non-empty starting footprint (that refusal is
the point: anything left after a cycle is provably the cycle's own).

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env); for the Teardown steps the profile must be the BUILD profile — the lifecycle verbs refuse the harness runner by themselves, but catching it here saves a phase
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

### Step 1: read the fleet's footprint (read-only)
Command:
    scripts/aws/fleet.sh status
Expect: fifteen lines, one per resource class, in `down`'s teardown order: `nlbs (pool)`, `iam-roles`, `ec2-instances`, `ebs-volumes`, `enis`, `eks-clusters`, `cloudwatch-log-groups`, `oidc-providers`, `tgw + attachments`, `security-groups`, `target-groups`, `cfn-stacks`, `elastic-ips`, `kms-aliases`, `ecr-repositories`
Success: every line answers a count (or `0`), each scoped to the fleet's names or tags — this is the before-picture the cycle's empty phases are compared against; the `oidc-providers` count is the union of the live clusters' issuers, the ARNs recorded in state and the providers eksctl tagged for the fleet, so a fleet that never parked still counts its providers honestly
On failure: stop — credentials or egress (see the failure taxonomy); never debug by deleting
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/fleet.sh status`

### Step 2: the light up-and-communicating check (read-only; <= 10 min)
Command:
    scripts/aws/fleet.sh sanity
Expect: PASS lines in verify.sh's style — per cluster `cluster <name> ACTIVE` and `API answers /readyz`; when the operators are deployed, the control/member operator Availability and Dataplane Ready rows; per data plane `mgmt -> <dp> API private endpoint over TGW`; the data-plane node-to-node ring rows — then the final `== sanity: N passed, M failed`
Success: the tally line reports `0 failed` — every cluster is ACTIVE and answers /readyz through the binding's kubeconfig (the caller's identity, so this works under the runner too), the deploy landed (or its skip note printed), mgmt reaches every data-plane API privately over the TGW (all in-use EKS API ENIs probed, any one answering passes), and every data plane's node reaches the next plane's node over the TGW in a ring; the check finishes within about ten minutes (probe pods on zero-scale planes make Karpenter launch nodes, budgeted in parallel)
On failure: stop — report the FAIL lines; a fresh fleet failing these is a real defect (see the failure taxonomy), never a reason to rebuild to green
Idempotent: yes (its one throwaway namespace per cluster is deleted on exit, even on failure)
CI equivalent: `scripts/aws/fleet.sh sanity` (this IS the CI form)

### Teardown (run ONLY with --mode teardown): the end-of-item passes

The plan: `down` once to a provably empty footprint, then `cycle <n>` —
`<n>` (default two) full passes of `up --sanity -> down -> status --expect-empty`. Each
long phase is ONE step with an honest duration: a `down` runs 30–45
minutes, and a `cycle <n>` runs for hours (each `up` ≈ 60–90 min, each
`down` ≈ 30–45 min), which is why the cycle is launched detached and
polled, never run in the foreground. On any failure the scripts stop at
the failing phase and KEEP the fleet as the failure left it — no
auto-cleanup that could hide a leftover.

### Step 3: full destroy (ONE step, 30–45 min)
Command:
    scripts/aws/fleet.sh down
Expect: park's step markers (`quorums-zero`, `lbc-down`, `sts-down`, `oidc-record`, `clusters-destroy`, `oidc-delete`, `park-asserts`), then `tgw-down`, `network-destroy`, `registry-down`, `runner-down`, `mgmt-role-down`, `status-expect-empty` — each with `=== STEP EXIT <step> rc=0` — ending `down: complete — <fleet> is gone from <region>`
Success: the `=== STEP EXIT status-expect-empty rc=0` marker and the final `down: complete` line — the script's own empty-footprint assertion, read from its markers, never re-implemented; the phase may take 30–45 minutes, so let the command run with the full timeout budget rather than interrupting it
On failure: stop — the output names the failing step; every step is idempotent, so fix and re-run `scripts/aws/fleet.sh down`
Idempotent: yes (each step is re-runnable)
CI equivalent: this IS the CI form

### Step 4: launch the cycle (ONE detached step; runs for hours)
Command:
    nohup scripts/aws/fleet.sh cycle <n> > "$AWS_STATE_DIR/cycle.log" 2>&1 &
    echo "cycle pid $! log $AWS_STATE_DIR/cycle.log"
    sleep 15
    tail -5 "$AWS_STATE_DIR/cycle.log"
Expect: the pid line, then the cycle log's first lines: the empty-footprint precondition's status table (every class `0`; the oidc union reads every account provider's tags, so the table can take a minute — the first `=== CYCLE 1/<n> up` marker may not be visible yet at 15 s)
Success: the log exists and grows and carries the precondition's status table with every class `0` — the first `=== CYCLE 1/<n> up` marker can lag the 15 s read by minutes (the oidc union reads every account provider's tags; Step 5 confirms it) — a non-empty footprint refuses loudly instead (no `CYCLE_RESULT` ever appears and the log names the non-empty class): stop and re-run Step 3 first
On failure: stop — the cycle refused to start; read the refusal line before touching anything
Idempotent: no (one cycle at a time on a fleet — a second would race the first's teardown)
CI equivalent: `scripts/aws/fleet.sh cycle <n>` (this step is its detached invocation)

### Step 5: poll for the cycle's result (repeat while it runs)
Command:
    if grep -q '^CYCLE_RESULT' "$AWS_STATE_DIR/cycle.log"; then
      echo "cycle finished:"
      grep -E '^(=== CYCLE|CYCLE_RESULT)' "$AWS_STATE_DIR/cycle.log" | tail -8
    else
      echo "cycle still running; newest markers:"
      grep -E '^=== CYCLE' "$AWS_STATE_DIR/cycle.log" | tail -3
      tail -3 "$AWS_STATE_DIR/fleet.log"
    fi
Expect: either the finish block (the last `=== CYCLE` markers and the `CYCLE_RESULT` line), or the still-running tail with the newest phase markers
Success: while the cycle runs, the newest `=== CYCLE` marker advances between invocations of this step — RE-RUN THIS STEP until `CYCLE_RESULT` appears (each `up` phase ≈ 60–90 min and each `down` ≈ 30–45 min; every phase's wall-clock is recorded in its `=== CYCLE EXIT … (Ns)` line); once `CYCLE_RESULT` is present, proceed to Step 6
On failure: stop — markers unchanged across two invocations of this step (spaced by the operator's own re-run cadence) is stalled: report the phase, the newest markers and `tail -40 "$AWS_STATE_DIR/fleet.log"`; never kill a phase mid-flight to unstick it (every phase is idempotent; that call is the supervisor's)
Idempotent: yes (a read-only poll; the phase's own runtime is what is bounded, not this step)
CI equivalent: the cycle's own runtime (this poll is the operator's)

### Step 6: read back the cycle's verdict (the scripts' own markers)
Command:
    grep -E '^CYCLE_RESULT' "$AWS_STATE_DIR/cycle.log"
    echo "cycle phase markers: $(grep -c '^=== CYCLE EXIT' "$AWS_STATE_DIR/cycle.log" || true)"
    grep '^=== CYCLE EXIT' "$AWS_STATE_DIR/cycle.log" | grep -v ' rc=0 ' || echo "every cycle phase exited rc=0"
    grep '^== sanity:' "$AWS_STATE_DIR/cycle.log"
    grep -E '^=== STEP EXIT .* rc=[1-9]' "$AWS_STATE_DIR/cycle.log" || echo "every step exited rc=0"
Expect: the `CYCLE_RESULT` line, the phase-marker count (six on the default two cycles), the every-phase-rc=0 line, one `== sanity: N passed, 0 failed` tally per `up` phase, and the every-step-rc=0 line
Success: `CYCLE_RESULT: <n> cycles, rc=0`, every `=== CYCLE EXIT` marker carries `rc=0`, every `up` phase's `== sanity:` tally reports `0 failed`, and no `=== STEP EXIT` marker carries a non-zero rc — the cycles are green by the scripts' own markers, never by the exit code alone
On failure: stop — the `CYCLE_RESULT` line names the cycle and the phase; the fleet is INTENTIONALLY left as the failure left it (no auto-cleanup): report the phase, the failing `=== STEP EXIT` marker in `$AWS_STATE_DIR/fleet.log`, and the `scripts/aws/fleet.sh status` table, and classify before touching anything (the failed verb is re-runnable — every step is idempotent — and the cycle re-runs after it)
Idempotent: yes (read-only)
CI equivalent: the `CYCLE_RESULT` line is the CI artifact

## Verification

The converged end state, re-queried after the last step:

- Build mode: Step 2's `== sanity: N passed, 0 failed`, and Step 1's
  table matching the live fleet.
- Teardown mode: `CYCLE_RESULT: <n> cycles, rc=0` with every
  `=== CYCLE EXIT` marker at `rc=0` and every `== sanity:` tally (one
  per `up` phase) at `0 failed`; re-reading `scripts/aws/fleet.sh status` answers `0` for
  every class (the cycle's empty phases already asserted this — a
  disagreement between them and this re-read is a harness-shape
  defect).

## Failure taxonomy

- **product defect** — a sanity check FAILing on a freshly built fleet
  (planes that cannot communicate, an operator that never turns
  Available, a Dataplane not Ready). Escalate with the FAIL lines;
  never rebuild to green.
- **harness-shape defect** — `status` counting a resource the fleet
  does not own (report the class and the raw query), a sanity step
  disagreeing with `verify.sh`'s equivalent, a marker this skill
  expects that the script does not print. Stop; fix the step; re-run.
- **flake** — an EKS API-ENI rotation or API blip (sanity retries each
  check three times), a CFN/eksctl transient inside a phase. The cycle
  stops at the phase; re-run the failed verb (idempotent), then re-run
  the cycle.
- **environment blip** — the login session expiring mid-cycle (a cycle
  2 outlives an aws login session; the supervisor re-auths), the
  workstation egress falling off the endpoint allowlist. Report with
  the evidence; after the owner re-auths, re-run the failed verb and
  the cycle.

## Blast radius

- Runs (teardown mode only): everything `fleet.sh up` creates and
  `fleet.sh down` destroys — the whole fleet: the harness quorums
  zeroed with the operators live, the LBC/STS/mgmt/runner IAM roles,
  exactly the OIDC providers recorded in state, the clusters, the TGW
  (after its attachments drain), the VPC and bastion stacks, the ECR
  repositories.
- Creates (build mode): one throwaway namespace per cluster
  (`eqo-sanity`), deleted on exit even on failure; on a zero-scale data
  plane a probe pod makes Karpenter launch a node, which consolidates
  away once the plane is empty again.
- Never touches: anything outside the fleet's names or tags — the
  keep-set `mco-aws-teardown`'s Step 2 enumerates (other fleets' VPCs,
  stacks, roles and repositories, the account's foreign OIDC providers,
  the account-standard Auto Mode roles, ECR Public). OIDC providers are
  never pattern-deleted.
- The lifecycle verbs refuse the harness-runner identity by themselves;
  `status` and `sanity` run under either identity.

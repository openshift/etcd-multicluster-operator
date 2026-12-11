---
name: mco-local-gates
description: "Run the repository's local gates: make test, make lint and make api-lint per submodule (control-operator, member-operator — BOTH on every branch and merge batch, whichever submodule visibly changed, the #61 standing rule), then the superproject's make lint (lint-pipelines, path-gate, iam-neutrality, portability-gate, zero-state-gate, skills-gate with its control-guard replay, guard-test), make meta-test, make image-gate and make fips-check — each as a step with a read-back of its own summary line, plus the lint delta rule (zero NEW findings vs main; pre-existing findings are recorded, never fixed in passing) and the host-vs-devcontainer split (which target runs where). CI equivalent: make gates (the same steps as one target)."
---

# Run the local gates (test, lint, api-lint, meta-test, image-gate, fips)

Every gate a change must pass before any cluster sees it, in
cheapest-first order, each step reading the gate's own summary line —
never a bare exit code. Both submodules' gates (Steps 1–6) always run,
whatever the branch touched (the #61 standing rule — **both submodules'
gates run on every branch and every merge batch, regardless of which
submodule visibly changed**; CI equivalent: `make gates`): the sibling operator consumes naming
schemes as admission invariants (`spec.<x> == metadata.namespace`)
without naming them in code, so "the other repo needs no change" is a
plan claim these gates TEST — a branch that renames a key the sibling
validates goes green in its own repo and then refuses every create on
the cluster. The gates are the floor for every change class
(the #49 selection table in `mco-suite-run`'s references builds on
them): a commit that cannot run a gate ends by RECOMMENDING it, and
that gate is still open until someone runs it.

CI equivalent: `make gates` — Tier 1 of the #49 cadence, one target
running Steps 1–9 (both submodules' `test lint api-lint`, then the
superproject's `lint meta-test image-gate`); Step 10 needs deployed
operators and is not part of it. The superproject targets wrap the
devcontainer; the submodule targets run wherever Go is.

## Inputs

- No AWS binding: these gates never touch AWS. Step 0 confirms the
  devcontainer instead (the one contract extension — see
  `skills/README.md`).
- The repository checkout under test, with both submodules initialized
  (`control-operator/`, `member-operator/` — `git submodule update
  --init` when missing).
- The **lint delta rule**: the bar is zero NEW findings against
  `main`, not zero findings. Pre-existing findings on `main` are
  recorded (in the report or the pull request), never fixed in passing — a
  drive-by fix hides the delta the rule exists to show. Establish the
  baseline once per branch: `git -C <submodule> stash --include-untracked
  2>/dev/null || true; git -C <submodule> checkout --detach main &&
  make -C <submodule> lint; git -C <submodule> checkout -` — then the
  branch's run must not exceed it.

## Preconditions

The devcontainer (`eqo-dev`) exists and runs the checkout you are
looking at (Step 0 proves it — a container created from another
checkout keeps executing THAT tree while `make` reads the current one).
The submodule gates additionally need a Go toolchain (host or
devcontainer both carry one).

## Procedure

### Step 0: confirm the devcontainer runs THIS checkout
Command:
    podman container inspect eqo-dev --format '{{.State.Status}} {{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' | head -2
Expect: `running` on the first line, then the host path the container bind-mounts at /workspaces/etcd-multicluster-operator
Success: the devcontainer is running AND its bind-mount source is this checkout's path (the superproject gates run inside it via the Makefile, so they must execute this tree — a stale mount is the classic false green)
On failure: stop — run `make dev-down dev-up` from THIS checkout and re-run this step (the CAUTION block in the Makefile's `in-dev` define describes both failure shapes: the stale mount and the unattached kind network)
Idempotent: yes (read-only)
CI equivalent: the Makefile's `dev-up` dependency on every target

### Step 1: control-operator unit/envtest suite
Command:
    make -C control-operator test
Expect: the generate/fmt/vet steps, then the Go test output ending in `ok` lines per package (and `PASS`/`ok` from the envtest packages)
Success: every package reports `ok` with no `FAIL` line — the IAM template coverage tests (the reflect-coverage over the AWS client methods and the neutrality fixtures) are among them and run offline
On failure: stop — a failing test is the finding; run `go test -run <name> ./...` inside the submodule to iterate, then re-run this step whole
Idempotent: yes (tests are hermetic)
CI equivalent: `make test` (control-operator CI)

### Step 2: control-operator lint
Command:
    make -C control-operator lint
Expect: the golangci-lint run, ending with no findings printed (`0 issues.` or no output)
Success: zero findings — the lint delta rule holds (zero NEW findings against the `main` baseline recorded in Inputs; pre-existing findings are recorded, never fixed in passing)
On failure: stop — fix the finding in the branch, or record it as pre-existing with the main-baseline evidence; never edit `.golangci.yml` to dodge it
Idempotent: yes
CI equivalent: `make lint` (control-operator CI)

### Step 3: control-operator API lint
Command:
    make -C control-operator api-lint
Expect: the kube-api-linter run, no findings printed
Success: zero findings — OpenShift API conventions (ADR-0020) hold on the CRD shapes; if `main` already carries findings, the bar is zero NEW ones (the Inputs' delta rule)
On failure: stop — fix the finding in the API types or record it as pre-existing with the main-baseline evidence
Idempotent: yes
CI equivalent: `make api-lint` (control-operator CI)

### Step 4: member-operator unit/envtest suite
Command:
    make -C member-operator test
Expect: as Step 1, for the member-operator's packages
Success: every package reports `ok` with no `FAIL` line — the access-entry/zero-IAM contract test is among them
On failure: stop — as Step 1
Idempotent: yes (tests are hermetic)
CI equivalent: `make test` (member-operator CI)

### Step 5: member-operator lint
Command:
    make -C member-operator lint
Expect: as Step 2, for the member-operator
Success: zero findings (or zero NEW vs the main baseline) — run even when only control-operator visibly changed: the standing rule has no per-submodule exemption
On failure: stop — as Step 2
Idempotent: yes
CI equivalent: `make lint` (member-operator CI)

### Step 6: member-operator API lint
Command:
    make -C member-operator api-lint
Expect: as Step 3
Success: zero findings (or zero NEW vs the main baseline)
On failure: stop — as Step 3
Idempotent: yes
CI equivalent: `make api-lint` (member-operator CI)

### Step 7: the superproject lint gates (one make target, eight gates)
Command:
    make lint
Expect: one final line per gate: `lint-pipelines: no unguarded pipeline captures`, `path-gate: all path literals resolve`, `iam-neutrality: all 7 documents match the dd3caa1 baselines; no IAM heredocs under scripts/aws`, `portability-gate: no site identifiers in the portable surface; member SAs stay IAM-free`, `zero-state-gate: the zero-state queries and helpers live only in harness/aws/e2e/lib.sh`, `skills-gate: every skill keeps the contract; catalog wired and portable`, `guard-test: <n>/<n> cases pass`, `select-suites-test: <n>/<n> cases pass`
Success: every gate's final line reports clean — the run includes the skills gate's replay of every skill Command block through the control guard in its section's mode, the guard's own table test and the suite selector's table test, so a step a control run could never complete fails here
On failure: stop — each gate's output names the file and line; a gate that flags a legitimate new shape gets an exception arm naming the reason and owning item, never an edit that dodges the pattern
Idempotent: yes
CI equivalent: `make lint`

### Step 8: the meta-test (a failing suite cannot report green)
Command:
    make meta-test
Expect: three PASS lines (4a, 4b, 4c) and `meta-test: all checks passed`
Success: the Makefile's pipefail flags still mask no failing script, and a failing `assert()` still exits non-zero through `finish()` — the guarantee that a red suite cannot look green
On failure: stop — a regression here means a suite's failure can be silently swallowed
Idempotent: yes
CI equivalent: `make meta-test`

### Step 9: the image gate
Command:
    make image-gate
Expect: `image-gate: no gcr.io/docker.io/upstream etcd references (<n> files scanned, <k> documented exception(s))`
Success: nothing the system runs references a non-Red-Hat registry or upstream etcd image — the scanned set covers the superproject's first-party surface and both submodules
On failure: stop — a new image reference must be a documented exception (naming the owning item) or a Red Hat source
Idempotent: yes
CI equivalent: `make image-gate`

### Step 10: the FIPS runtime check (needs deployed operators)
Command:
    make fips-check
Expect: one `PASS` line per operator deployment (the kind fleet's four member operators and the control operator), then `fips-check: every operator reports FIPS 140-3 mode active`
Success: every operator's own startup log reports `FIPS 140-3 mode` with `"enabled": true` — the runtime half a Dockerfile cannot guarantee; on the AWS fleet instead, run `harness/fips-check.sh` with explicit `<context>:<namespace>:<deployment>` targets against the binding's kubeconfig (the control runner's `mco-launch-eks` covers it inline)
On failure: stop — an operator without the startup line may simply have rotated its log past it: `make deploy` restarts it; a line reporting `"enabled": false` is a product defect
Idempotent: yes (reads logs; retries the read for a minute)
CI equivalent: `make fips-check` (kind) / `scripts/aws/deploy.sh operators` (the AWS fleet, which runs it inline)

## Verification

The converged end state, re-read from the gates' own output:

- Steps 1–6: BOTH submodules' suites green (`ok` per package) and
  their lint and api-lint at zero findings — or zero NEW findings
  against the recorded `main` baseline — whichever submodule the branch
  visibly changed (#61).
- Steps 7–9: every superproject gate's final line clean, including the
  skills-gate guard replay, the guard table test and the selector test.
- Step 10 (when operators are deployed): every operator reports FIPS
  140-3 mode active.

Report which gates ran and name any skipped (Step 10 without a deployed
fleet is open, not green).

## Failure taxonomy

- **harness-shape defect** — a gate flagging a legitimate new shape
  (a new script tripping the pipeline lint, a new skill step the guard
  replays red). Fix the shape or add the documented exception; never
  edit the gate's pattern to dodge.
- **product defect** — a failing unit/envtest or api-lint finding in a
  submodule. Fix the operator code; the rerun is the proof.
- **environment blip** — the devcontainer stale-mounted to another
  checkout (Step 0's read-back), a missing Go toolchain, an envtest
  binary download timing out (`setup-envtest` re-fetches). Re-run after
  fixing the environment; a gate that cannot run is reported as open,
  never skipped silently.

## Blast radius

- Creates: nothing outside build artifacts (test binaries, generated
  manifests, the devcontainer's image when absent) — every gate is
  read-only against the tree and the clusters.
- Never touches: AWS (no binding is needed or used), the live fleet,
  and any file it does not itself generate.

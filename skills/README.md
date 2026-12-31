# skills/ — the fleet SOP catalog (#45)

Every harness operation that launches, verifies, exercises or tears
down the fleet has a skill here: a step-by-step SOP a careful junior
operator (human, CI runner, or agent) can follow literally. A step that
changes the fleet runs one repository verb (`scripts/aws/*.sh`,
`scripts/openshift/*.sh`, `harness/aws/e2e/*.sh`, `make`); the skill
holds the judgment — preconditions, the expected output, an independent
read-only Success check, and what to do on failure (ADR-0058). Skills
are versioned with the code they describe: a change to a verb's
behavior, output or arguments updates its skill in the same pull
request.

Authoring conventions live in
`skills/_template/SKILL.md`; the gate that enforces them is
`harness/skills-gate.sh` (in `make lint`). How agents discover the
catalog (Claude Code symlinks, Hermes `external_dirs`) is documented in
the repository README's "Skills" section.

## The catalog

One row per skill, in fleet-layer order (the order a cold operator
builds in). "Verbs" names the repository scripts the skill drives.

| Skill | Owns | Verbs |
|---|---|---|
| `mco-aws-vpc` | the network layer: one VPC + bastion/NAT per member plus the VIP VPC | `scripts/aws/network.sh` |
| `mco-aws-tgw` | the Transit Gateway: attachments, routes, the ICMP proof | `scripts/aws/tgw.sh` |
| `mco-aws-eks-cluster` | the EKS Auto Mode clusters and the member NodePools | `scripts/aws/clusters.sh` |
| `mco-aws-registry` | the ECR image set: operators, the composed operand index, respins, digests | `scripts/aws/registry.sh` |
| `mco-aws-identity` | the fleet's AWS identities: IRSA, dp-admin, access entries, LBCs | `scripts/aws/sts.sh` + `scripts/aws/lbc.sh` |
| `mco-launch-eks` | the operators and Dataplanes on the fleet (deploy) | `scripts/aws/deploy.sh` |
| `mco-verify-fleet` | the fleet's paths and policies, as raw read-only queries | `scripts/aws/verify.sh` |
| `mco-rosa-create` | Phase 2 cluster creation: preflight (CLI, login, headroom, live version pin, quota, CIDR freedom, keep-set), account roles, managed OIDC + operator roles, then per role (mgmt\|dp) the VPC + bastion stacks and `rosa create cluster --hosted-cp` (amd64 pool, D7), polled to ready with the cluster-admin login and the run-state record (delete = teardown) | `scripts/openshift/create.sh` |
| `mco-rosa-hydrate` | a created cluster through the SAME layers with the state-derived binding (`ROSA_CLUSTER_ID` empty → `lib.sh`'s seam reads run state): network, images, identity (the control side's, issuer-scoped to the control record — a dp-role hydration skips it), launch (part A against the control-plane target when the hydrated cluster is a member side, part B when it is the control side) — the layer skills' own sequencing | the `scripts/openshift` layer verbs |
| `mco-rosa-preflight` | the OpenShift layers' read-only pre-flight: bindings, oc session, TGW routing, OIDC, images, cert-manager | `scripts/openshift/preflight.sh` |
| `mco-rosa-network` | the ROSA VPC on the fleet TGW, the node-SG ingress, the API allowlist append (detach/revert in teardown) | `scripts/openshift/network.sh` |
| `mco-rosa-images` | the fleet ECR images copied into the ROSA internal registry + the puller identity | `scripts/openshift/images.sh` |
| `mco-rosa-identity` | the control operator's web-identity role + the dp-admin trust append (revert in teardown) | `scripts/openshift/iam.sh` |
| `mco-rosa-launch` | both directions on the ROSA cluster(s): member operator + VIP on the member side, the kubeconfigSecret Dataplane on the control-plane target (part A — the EKS control member, `CONTROL_PLANE_CTX`, or the control record), control operator + sts Dataplanes on the control side (part B) | `scripts/openshift/deploy.sh` |
| `mco-rosa-verify` | the three pilot quorums (part A on the member plane, part B clusterZone on the EKS planes, the cross-plane quorum, a filed residual unless `CROSS_PLANE_OPERAND` names a ref pullable on both plane types; pilot A asserts both arches, nothing is cordoned), the assertion battery and the consumer etcdctl probes | `scripts/openshift/verify.sh` |
| `mco-rosa-teardown` | label-scoped reversal of the OpenShift layers per record (the created clusters' TGW detach included), leaving the ROSA clusters standing | `scripts/openshift/teardown.sh` |
| `mco-quorum-lifecycle` | one EtcdCluster's lifecycle with raw kubectl (the pilot) | `launch/operate/stop` suites |
| `mco-suite-run` | the e2e chain (smoke / merge-batch / explicit suites) | `harness/aws/e2e/run.sh` |
| `mco-local-gates` | the local gates: test, lint, api-lint per submodule (both, always), superproject lint, meta-test, image-gate, fips-check | `make` targets |
| `mco-launch-kind` | the kind fleet in the devcontainer (lab bring-up and reset) | `make` kind targets |
| `mco-aws-teardown` | parking and tearing the fleet down (scripted and raw) | `scripts/aws/fleet.sh` |
| `mco-aws-fleet-cycle` | whole-fleet create/teardown cycles: the footprint table, the light sanity check, down + cycle | `scripts/aws/fleet.sh` |

The `mco-rosa-*` rows (#9) sit on a standing fleet: they attach an
EXISTING ROSA HCP cluster whose identifiers live in the OpenShift
site binding (`scripts/openshift/site.env`, gitignored, on top of
the AWS fleet binding), keep their run state at
`$AWS_STATE_DIR/rosa`, and scope every object they create to the
`eqo.io/openshift=<plane>` label (AWS objects additionally carry the tag `eqo:openshift=<plane>` and
`eqo:fleet`). Their Step 0 confirms BOTH bindings — the four-field
printf above PLUS `oc --kubeconfig ~/.kube/config --context
"$ROSA_CONTEXT" whoami` (OpenShift has no separate binding file:
the context IS the binding, the way `scripts/openshift/lib.sh`
pins oc to it). The Phase 2 rows differ only in the field source:
`mco-rosa-create` runs BEFORE any cluster exists (its Step 0 confirms
the AWS binding plus the rosa login), and `mco-rosa-hydrate` runs the
same layers with the binding in HYDRATE MODE — `ROSA_CLUSTER_ID`
empty, so `lib.sh`'s seam sources the created cluster's fields from
`$AWS_STATE_DIR/rosa/cluster.env` instead of the site binding.

## Lifecycle ordering (the catalog's implicit edges, stated once)

The layer skills carry their own dependencies as Preconditions; the
orderings below are the only sequences the verification cadence
certifies. A driver script may sequence COMMANDS ONLY — pointer
flips, per-record iteration and retry judgment live HERE and in the
skills, never in a wrapper.

**AWS fleet build** (when the fleet does not stand):

    mco-aws-vpc -> mco-aws-tgw -> mco-aws-eks-cluster -> mco-aws-identity

Each layer's Step 1 proves the previous layer complete; identity
wires against the clusters' OIDC providers and so runs LAST. The
merge-batch chain (`scripts/sop-control/aws-verify-chain.sh --mode
merge-batch --full-sop`) then owns registry -> deploy -> verify-fleet
-> e2e: it assumes the fleet stands and certifies the rest.

**ROSA hydrate-mode lifecycle** (#9 C3c):

    mco-rosa-create (ROLE=mgmt)
    mco-rosa-create (ROLE=dp)
    mco-rosa-hydrate   (seam pointer -> dp record)
    mco-rosa-hydrate   (seam pointer -> mgmt record)
    mco-rosa-verify
    mco-rosa-teardown                (the layer; leaves the clusters)
    mco-rosa-create --mode teardown  (per role; the second run cleans
                                      the shared account roles and the
                                      managed OIDC config)

`mco-rosa-hydrate` IS the per-record orchestrator: network ->
images -> identity (the control record's alone) -> cert-manager ->
its launch part, against whichever record the seam pointer names —
set it with `cp "$AWS_STATE_DIR/rosa"/cluster-<role>.env
"$AWS_STATE_DIR/rosa/cluster.env"` before the run (`mco-rosa-launch`
re-pins it around its own parts). The standalone layer skills exist
for focused single-layer repair and for the standing-cluster shape;
a full hydrate-mode lifecycle never sequences them by hand.

## The contract (six sections, every skill)

| Section | Holds |
|---|---|
| **Inputs** | What the skill runs against — always the site binding + shape, sourced (Step 0), never a named profile/region/fleet |
| **Preconditions** | Checks the executor can run and judge itself before anything mutating happens |
| **Procedure** | Numbered `### Step N` blocks in the mandatory format below |
| **Verification** | The converged end state, as read-back queries against live APIs |
| **Failure taxonomy** | product defect / harness-shape defect / flake / environment blip, and what the executor may fix vs. must raise |
| **Blast radius** | Exactly which resources the skill may create or destroy, and what it must never touch |

## The step format (mandatory, gate-checked)

```
### Step N: <one purpose>
Command:
    <one repository verb for a change (scripts/aws|openshift/<x>.sh <verb>,
     harness/aws/e2e/<suite>.sh, make <target>), or one read-only query; every
     aws call carries --profile "$AWS_PROFILE" --region "$AWS_REGION"; every
     kubectl names --kubeconfig "$KCFG" --context "$FLEET-<c>">
Expect: <output shape — for a verb, the log lines it prints>
Success: <converged end-state check, a read-back query; never an exit code alone>
On failure: retry once | stop | escalate: <exact report line>
Idempotent: yes|no (<why>)
```

Rules the gate enforces and reviewers expect:

- **A change runs a repository verb** (ADR-0058). No raw
  `aws`/`kubectl`/`oc`/`eksctl`/`helm`/`rosa`/`skopeo` call that creates,
  changes or deletes something: `skills-gate.sh` replays every block
  through the control guard's raw-mutation lint and fails it, and fails a
  `scripts/...sh <verb>` whose verb the script does not dispatch. The raw
  CLI is for preconditions and read-backs.
- **No here-documents.** A control model transcribes each indented block;
  an indented terminator never closes.
- **One command, one purpose.** No compound chains a weaker executor
  must decompose; a bounded `until`/`for` loop around one read-only
  query is one command.
- **Success is a read-back**, never the command's exit code or the
  verb's own log alone — an independent live query proves the state the
  verb claims.
- **Read-only raw CLI calls pass on the exit code.** For a read-only
  `aws`/`rosa`/`kubectl`/`oc`/`skopeo` precondition or read-back, the
  stoppers are exactly two: a failing exit code, or a failure-kind
  message on rc=0 (`FAIL`, `error`, `denied`, …). Expect must not
  demand an affirmative text line the CLI may not print — silence,
  empty output, `OK`/`Success`, informational and warning lines all
  pass; only a step's own Success can demand a named non-empty
  read-back.
- **Steps are self-contained.** Shell state does NOT persist between
  a control run's commands, so a Command block never sources the
  binding and never `export`s; any value an earlier step produced (a
  VPC id, a TGW id, a security-group rule id) is re-derived in the
  later step by a read-only query against name or tag — never carried
  in a shell variable. `skills-gate.sh` fails a Command block that
  sources the binding or exports.
- **Every `On failure:` is `retry once`, `stop`, or `escalate:`** with
  the exact line to report. Never "continue and see".
- **Idempotency is stated**, because the supervisor re-runs a failed
  skill from Step 1.

## Portability (acceptance 4)

Skills are account-agnostic: every identifier comes from the sourced
binding and shape — `AWS_PROFILE`, `AWS_REGION`, `FLEET`,
`EKS_ADMIN_CIDRS`, `AWS_CLUSTERS`, `VPC_CIDR`, … — and examples use
`<placeholders>`. No account ids, region names, profile names, fleet
names or physical zone ids in the text. `harness/portability-gate.sh`
(in `make lint`, via `skills-gate.sh`) fails the build on any of them.

## Step 0, in every skill: confirm the binding is loaded

```
printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
```

All four fields non-empty and the member count matching the shape, or
the skill stops. Because shell state does not persist between a
control run's commands, no step can source the binding for later
steps: the control runner (`scripts/sop-control/run.sh`) loads it once
via `CLAUDE_ENV_FILE` (sourced before every command, with the repo
root as the working directory), and a human operator loads it once in
their own shell — `set -a; source scripts/aws/site.env; source
scripts/aws/params.env; set +a; export
AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` from the repository
root — before starting. That one-liner is the only place sourcing is
described. The state directory `$AWS_STATE_DIR` is
`state/aws/$FLEET.$AWS_REGION` under the repository root (created by
`scripts/aws/lib.sh`; the one-liner and the control runner's env file
both export it, so steps may name `$AWS_STATE_DIR/kubeconfig` and
`$AWS_STATE_DIR/images.env` directly).

A skill whose steps never touch AWS (the kind lab, the local gates)
has no binding to confirm: its Step 0 confirms the devcontainer
instead — `podman container inspect eqo-dev` reporting `running` with
its bind-mount source equal to the checkout being worked — because
that is the state its steps actually depend on.

## Reading AWS CLI text output (found live, three stops)

`--output text` is a table, not a string. Three live runs stopped on
checks that read it as one:

- A nested list (`kubernetesGroups`, `Statement[].Action`) prints on
  its **own line**; fold tabs *and* newlines (`tr '\t\n' '  '`) before
  matching.
- A membership match of the form `*" item "*` needs the haystack padded
  on both ends (`" $(...) "`) — the first and last items have no
  neighbours.
- CloudFormation list outputs (`PrivateSubnetIds`) are **comma-joined**;
  split them (`${subnets//,/ }`, unquoted) before passing to a
  multi-value flag such as `--subnet-ids`. The skills gate rejects the
  quoted form.

Prefer one `--query` per scalar field (as `scripts/aws/verify.sh` does)
over parsing a multi-field text row.

## Control runs (how these are proven)

`scripts/sop-control/run.sh <skill>` launches a headless control-model
session that follows one skill exactly, stopping on the first failed
`Success:` check (`SOP-STOP: <step> <reason>`; `SOP-DONE: <skill>` only
when every step held). `scripts/sop-control/steps.sh <log>` renders the
run's steps for per-step judging against `scripts/sop-control/judge.md`.
A teardown run executes **Step 0 and then only the steps under the
Teardown heading**: every other build step is skipped, so each
Teardown step must stand alone (re-derive what it needs, as every step
does) and must not rely on a build-only precondition such as "no
quorum of this name stands". Destructive steps run only with `--mode teardown` — the guard blocks
delete/destroy/detach verbs otherwise.

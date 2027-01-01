# etcd-multicluster-operator

<img align="right" width="112" alt="etcd-multicluster-operator icon" src="docs/assets/etcd-multicluster-operator-icon.png">

Design repository for a multi-cluster etcd quorum operator: a Kubernetes
operator that provisions and operates an etcd quorum spanning multiple
independent OpenShift/Kubernetes clusters — a control-plane cluster running
the primary operator, member clusters on cloud (zone-aware) and bare metal
(no zone awareness) hosting one etcd member each.

**Status:** working vertical slice — M1–M11 complete. A 3-member mTLS
etcd quorum forms across kind clusters, rolls images without losing
writes, scales 1↔3, and replaces members (healthy retirement and
dead-plane recovery). Data planes are a shared fleet: members are
pod-network pods whose client/peer NodePorts are allocated by each
plane's API server, and one shared VIP fronts many quorums (ADR-0030,
#5). ADR-0001 through ADR-0035 are accepted; the single-quorum harness
chain is `create → scale → consumer → replace → destroy` (110
assertions), `make e2e-multi` proves three quorums coexisting on the
same planes (86 assertions), and `make e2e-pvc` proves a quorum on real
persistent volumes (83 assertions).

## Contents

- [`DESIGN.md`](DESIGN.md) — high-level design (architecture, components,
  CRD model, security model, deployment profiles, risks, build sequence).
- [`AGENTS.md`](AGENTS.md), [`CONTRIBUTING.md`](CONTRIBUTING.md),
  [`TESTING.md`](TESTING.md), [`REVIEW.md`](REVIEW.md) — the agent-first
  SDLC: the agent guide, the contributor loop, the three verification
  tiers and the review passes (ADR-0051). Contributor skills and agent
  roles live in [`.agents/`](.agents/).
- [`docs/adr/`](docs/adr/) — architecture decision records. Index:
  [`docs/adr/README.md`](docs/adr/README.md).
- [`docs/INSTALL-ROSA.md`](docs/INSTALL-ROSA.md) & [`docs/RELEASE.md`](docs/RELEASE.md) —
  ROSA HCP OLM installation (unified File-Based Catalog) and multi-arch release packaging (ADR-0061).
- [`scripts/`](scripts/) — the harness lifecycle scripts: `kind/`
  (clusters, registry, deploy, images, VIP), `aws/` (the EKS fleet),
  `sop-control/` (the control-run tooling).
- [`skills/`](skills/) — the fleet SOP catalog (#45): one
  `skills/<name>/SKILL.md` per harness operation, repository verbs and
  read-back checks, account-agnostic (see "Skills" below).
- [`harness/`](harness/) + `Makefile` — the dev/test suites and gates
  (ADR-0013): 5 kind clusters on rootless podman, driven from a
  devcontainer.
- Submodules: [`control-operator/`](control-operator) (management-cluster operator,
  `EtcdCluster`), [`member-operator/`](member-operator) (data-plane operator,
  `Member`). Clone with `--recursive`. Members run the
  digest-pinned official OCP release-payload etcd (a composed amd64+arm64
  index, #16, #71) directly — there is no operand submodule; the X.Y
  channel registry and its last-resolved cache live in `scripts/lib.sh`,
  resolved by `scripts/operand-pin.sh`.

## Skills

The fleet's runbooks are versioned SOP skills in
[`skills/`](skills/) — one `skills/<name>/SKILL.md` per operation,
six sections, every step carrying its command, expected output,
read-back success check and on-failure action, so a careful junior
operator, a CI runner or an agent can follow them literally. A step
that changes the fleet runs one repository verb; the raw CLI appears
only in read-only checks (ADR-0058). The
authoring contract and the catalog index live in
[`skills/README.md`](skills/README.md); `harness/skills-gate.sh`
(`make lint`) enforces the format. The same files are consumed by
two harnesses:

- **Claude Code** discovers them as project skills through one
  relative symlink per skill: `.claude/skills/<name> ->
  ../../skills/<name>` (checked in; `make lint` fails on any missing
  or dangling entry). The unattended control runs that prove the
  catalog live are launched with `scripts/sop-control/run.sh <skill>`
  — the invocation guard, the per-step log renderer and the judging
  rubric live under `scripts/sop-control/`.
- **Hermes** resolves them by adding this repository's `skills/`
  root to `skills.external_dirs` (its walker recurses; read-only
  semantics match a checkout).

Both wirings follow the checkout: switching branches switches the
skills with the branch — intended (the branch's SOPs match the
branch's harness), not drift, so it is not reported as such. Skills
are account-agnostic (`harness/portability-gate.sh` in `make lint`):
they read the site binding from the operator's shell, never a named
profile, region or fleet (`scripts/aws/site.env.example` documents
the binding).

## MVP vertical slice — quickstart

Everything runs from the devcontainer against five kind clusters
(`mgmt` + `dp1`–`dp4`) on rootless podman, with a local registry and
cert-manager-issued mTLS (ADR-0013/0015). Host prerequisites: rootless
podman with the user socket active
(`systemctl --user enable --now podman.socket`) and
`fs.inotify.max_user_instances >= 1024` (five systemd-running kind nodes
exhaust the default 128 — kind's rootless docs call for the same raise).

    make verify-env     # tool + podman-socket checks inside the devcontainer
    make clusters-up    # mgmt + dp1-4 on one podman network, + registry
    make images         # both operator images, VIP and oracle; the operand is the composed OpenShift payload etcd index (scripts/operand-pin.sh publish, needs the pull secret file)
    make deploy         # cert-manager on mgmt, dp identities, operators
    make e2e            # create -> scale -> consumer -> replace -> destroy (update deferred to #33)
    make e2e-multi      # three quorums on the same planes, shared VIP (ADR-0030)
    make e2e-pvc        # cluster1 on real PVCs (kind local-path, ADR-0032)
    make clusters-down  # remove clusters, registry, network

The e2e suites prove the MVP gates: a 3-member mTLS quorum forms across
the data planes (`create`); a controlled rolling update up the operand
ladder (4.20/3.5.x → 4.22/3.6.x → 5.0/3.6.x, the top rung — #27, #71; the
update suite resolves its replace / patch / delivered-only pairs from the
update graphs at run start, `make update-pairs`) under a continuous writer
loses no writes and never mutates membership (`update`); a single-member quorum grows to three via learner joins and
shrinks back to the survivor with data durable and writes flowing
throughout (`scale`, ADR-0019); a healthy member is retired onto the
fourth data plane and a dead plane's member is replaced while the
quorum keeps serving, with the join-first ordering proven from events
(`replace`, ADR-0021); deleting the `EtcdCluster` removes everything it
created (`destroy`). `make e2e-pvc` proves the PVC-backed path instead of
the hostPath default (#13, ADR-0032): it patches the Dataplanes with a
claim template on kind's local-path provisioner, asserts every member's
Bound claim, provisioned PV, mount, unpinned pod and Local traffic
policy (peer SAN check on) plus the projected template, replaces a member to prove
create-time stamping, and asserts the claims are deleted with their
members. `make dev-exec` opens a shell in the devcontainer;
suite artifacts land in `e2e-artifacts/` on failure.

## Operational notes (the harness's known sharp edges)

- **Node restarts reassign IPs.** A kind node container that is stopped
  and started again (the replace suite's outage act does this on
  purpose) comes back with a *new* IP on the podman bridge, while the
  harness kubeconfig and the `<dp>-kubeconfig` Secrets on mgmt still
  point at the old address — the control operator's finalizer and
  janitor then fail with "no route to host" until the wiring is
  refreshed. Refresh with `scripts/kind/clusters.sh create` (rewrites
  kubeconfigs; idempotent) followed by `scripts/kind/deploy.sh rbac`
  (refreshes the Secrets on mgmt). The replace suite does this itself
  after reviving a node — that refresh models the external operator or
  human who would update a rebuilt plane's kubeconfig, and is part of
  the tested behavior, not a workaround.
- **Control operator error backoff.** After a stretch of failed
  reconciles, controller-runtime retries with exponential backoff (up
  to ~16 minutes), which looks like a hang. Once the underlying
  problem is fixed, `kubectl -n etcd-multicluster-operator rollout
  restart deployment/etcd-multicluster-operator-controller-manager` clears
  it for an immediate retry — but needing to do this is a finding
  about *why* the reconciles were failing, not a step to automate.
- **Interrupted chains leave state.** If a suite is killed mid-flight,
  the next run's clean-slate handles it (CR deletion, namespace waits,
  member data wipe), but a stopped node must be restarted first
  (`podman start <dp>-control-plane`) — the replace suite's revival
  step expects to do the stopping and starting itself.

### Watchdog (opt-in, and interventions are failures)

`scripts/watchdog.sh` exists solely to keep **unattended** runs from
hanging: it detects stuck wiring (a running-but-unreachable plane, the
control operator dialing stale kubeconfig Secrets) and remediates so
the run continues. It is **not** started by anything — start it
explicitly (`podman exec eqo-dev scripts/watchdog.sh 60 &`) for long
automated sessions only.

Every intervention is appended to `state/watchdog.log` and is a
**genuine issue to fix in the project codebase**, never acceptable
steady state. After a watchdog-assisted run, `scripts/watchdog.sh
--report` prints the log and **exits nonzero if any interventions
occurred** — a suite that leaned on the watchdog fails loudly rather
than passing silently. `--clear` empties the log after triage. A
watchdog-clean run is the only kind that counts as green.

## Prior art (verified 2026-11-05)

- k8ssandra-operator — control-plane/data-plane multi-cluster operator
  template.
- gardener/etcd-druid — operand lifecycle patterns (wrapper +
  backup-restore sidecar).
- OCM klusterlet / Konnectivity (HyperShift) — outbound-agent security
  model.
- Rook/Ceph stretch clusters — failure-domain topology thinking (arbiter
  pattern NOT portable to etcd: witness is an unimplemented proposal,
  etcd-io/etcd#20696).

## Where work is tracked

Priorities, open questions, and planned work live as **GitHub issues** on
[`openshift/etcd-multicluster-operator`](https://github.com/openshift/etcd-multicluster-operator/issues), not in repository documents. ADRs record decisions and
the limitations they carry; the issues carry what to do next.

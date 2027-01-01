# Contributing to etcd-multicluster-operator

This is the human guide to the repository's agent-first SDLC (ADR-0051). Agents
read the terse version in [`AGENTS.md`](AGENTS.md); this document explains the
loop behind it. Companion documents: [`TESTING.md`](TESTING.md) (verification
tiers), [`REVIEW.md`](REVIEW.md) (review passes), [`DESIGN.md`](DESIGN.md) and
[`docs/adr/README.md`](docs/adr/README.md) (the decisions).

## The critical rule

**Agent-first, not agent-only.** Coding agents are first-class contributors
here, and the repository is built so they can work safely: skills, guards,
mechanical verification. But a human maintainer owns every merged line and
every architectural judgment.

- Understand every line you submit. If you cannot explain a diff, do not send it.
- Agents propose; gates and humans dispose. A green gate is evidence, not a
  verdict on design.
- No AI attribution noise: no `Co-Authored-By:` trailers, no "generated with"
  footers in commits, issues, or pull requests.
- Local commits may be unsigned. Nothing is pushed by an agent; the human
  pushes at closeout.

## Repository layout

| Path | Purpose |
|---|---|
| `member-operator/`, `control-operator/` | the two submodules (each has its own `AGENTS.md` and `CONTRIBUTING.md`) |
| `docs/adr/`, `DESIGN.md` | decisions and the architecture they add up to |
| `harness/` | e2e suites (`harness/e2e` for `kind`, `harness/aws/e2e` for AWS) and the lint gates |
| `scripts/` | `kind/`, `aws/`, `openshift/` machinery, `sop-control/`, `select-suites.sh` |
| `skills/mco-*` | operational SOPs for fleets (see `skills/README.md`) |
| `.agents/` | contributor skills (`skills/`) and packaged agent roles (`agents/`) |
| `.claude/` | Claude Code wiring: skill symlinks, the `principal-reviewer` adapter, repo hooks |

`control-operator` compiles against `member-operator/api/v1alpha1` through
`replace => ../member-operator` and a committed `vendor/`. A change to the
sibling API is not visible to `control-operator` until `go mod vendor` and
`make manifests generate` run there.

## The stage-by-stage artifact loop

Each stage leaves one durable artifact. A stage is done when its artifact
exists, not when it was discussed.

### 1. Intent — an accepted work item

The issue tracker is the only home for plans and priorities. A work item states:

- **NEEDS** — what must be true when it closes, in checkable terms.
- **WHAT IT RETIRES** — the limitation, gap, or manual step that disappears.
- **Priority** — one `priority/*` label: `priority/important-soon` = Now,
  `priority/important-longterm` = Next, `priority/backlog` = Later. A new issue
  carries `needs-triage` until it has one.

Issue templates live in `.github/ISSUE_TEMPLATE/` (`feature`, `bug`, `spike`).
Do not start building an item that has no NEEDS.

### 2. Design — an ADR when the decision is architectural

`docs/adr/NNNN-*.md`, `Proposed` until its witnesses exist, then `Accepted`
with the evidence recorded. API-shaped changes also pass
[`docs/api-review-checklist.md`](docs/api-review-checklist.md) and `make api-lint`.
Skill: `.agents/skills/create-adr`. ADRs record decisions and current
limitations, never plans (see `docs/adr/README.md`).

### 3. Plan — local, gitignored

`plans/<iid>-<slug>.md` is local scratch (gitignored): the chunk breakdown, the
premises you verified, the suites you expect to owe. Post a short pre-code
**scope note** on the work item so reviewers can see intent before the diff.
Skill: `.agents/skills/plan-work-item`.

### 4. Build — parallel chunks, guarded

Work splits into chunks along repository lines: `member-operator`,
`control-operator`, superproject. Chunks that share no files run in parallel;
anything that crosses the `vendor/` boundary is ordered (member first).

- Delegated coding chunks run under
  `.agents/agents/code-chunk/guard.sh`: no push, no remotes, no live cloud or
  cluster CLIs, no reading or editing of `site.env` or `.env*`.
- Interactive sessions get the repo hook in `.claude/settings.json`
  (`scripts/claude-repo-guard.sh`): no hand-edits of generated or vendored files
  or site bindings, no `git push`, no shell reads of `site.env`.

Skill: `.agents/skills/implement-from-plan`.

### 5. Test — choose verification for the change

Do not pick suites from memory. Run `make verify-plan`
(`scripts/select-suites.sh`): it reads the diff in all three repositories and
prints the tiers owed.

| Tier | When | What |
|---|---|---|
| 1 | every commit and chunk | `make gates` |
| 2 | each work-item branch | the targeted `kind` suites the selector names |
| 3 | each merge batch | `scripts/sop-control/aws-verify-chain.sh` |

Details, and where a new test belongs, are in [`TESTING.md`](TESTING.md).
Skill: `.agents/skills/verify-change`.

### 6. Review and closeout

1. Review the branch delta against [`REVIEW.md`](REVIEW.md): three passes, in
   all three repositories (`.agents/agents/principal-reviewer` for an
   independent read; skill `.agents/skills/review-branch-delta`).
2. Run the `sync-agent-infra` check: any changed command, script verb, API or
   workflow moves its docs and skills in the same change.
3. File approved NEW-scope residuals as their own work items (each with NEEDS
   and WHAT IT RETIRES), then post the closeout note on the work item
   **before** merging.
4. Merge in dependency order: `member-operator` → `control-operator` → pointer
   bump to the merged `main` SHAs → superproject pull request with `Closes #N`.

Skill: `.agents/skills/closeout-work-item`. The pull request template is
`.github/PULL_REQUEST_TEMPLATE.md`.

## Development environment

The devcontainer (`eqo-dev`) is the canonical environment for the `kind` lab
and the superproject gates. It runs on **rootless Podman**; the host has tool
parity for quick iteration.

    make dev-up        # build and start eqo-dev
    make verify-env    # tool and socket parity checks

The container runs the tree it was created from. After moving or re-checking-out
the repository, confirm the mount before trusting a result:

    podman container inspect eqo-dev --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}'

If it is not this checkout, `make dev-down dev-up`. More sharp edges (the kind
network, inotify limits) are in `TESTING.md`.

### Site bindings (AWS and OpenShift runs)

Fleet runs read a gitignored per-site binding; shape lives in checked-in
`params.env`.

    cp scripts/aws/site.env.example scripts/aws/site.env          # then fill in
    cp scripts/openshift/site.env.example scripts/openshift/site.env   # ROSA runs

Never commit a binding, never paste its values into portable files
(`harness/portability-gate.sh` fails the build). Use placeholders such as
`<region>`, `<profile>`, `<fleet>` in docs and skills.

**Fresh worktrees.** Bindings are gitignored, so a new `git worktree` has none:
copy or create `scripts/aws/site.env` and `scripts/openshift/site.env` from
their `.example` files, and set `OCP_PULL_SECRET_FILE` in both (the private
OpenShift pull secret; default `~/.docker/openshift.json`, never copied into
the tree). Run `make verify-plan` (suite selection) from a HOST shell: the
worktree's `.git` is a gitfile pointing outside the tree, which does not
resolve inside the devcontainer. The publish steps that need the pull secret
(`make update-pairs`, the ladder) also run host-side. Create the devcontainer
from the worktree (`make dev-down dev-up`) so its mount is this tree.

## Catalog of skills

### Operational skills (`skills/mco-*`)

Fleet SOPs, written for a careful operator who follows them literally. Each
change step runs a `scripts/` or `harness/aws/e2e/` verb and the skill keeps the
checks around it (ADR-0058). Full table:
[`skills/README.md`](skills/README.md).

| Family | Skills | Use |
|---|---|---|
| Kind lab | `mco-launch-kind`, `mco-local-gates` | bring up the lab; run the local gates |
| AWS fleet | `mco-aws-vpc`, `-tgw`, `-eks-cluster`, `-registry`, `-identity`, `mco-launch-eks`, `mco-verify-fleet`, `mco-aws-teardown`, `mco-aws-fleet-cycle` | build, verify, park, tear down |
| ROSA | `mco-rosa-create`, `-hydrate`, `-preflight`, `-network`, `-images`, `-identity`, `-launch`, `-verify`, `-teardown` | create or attach clusters; launch and verify |
| Suites | `mco-suite-run`, `mco-quorum-lifecycle` | the AWS e2e chain; one quorum's lifecycle |

Run one deterministically with `scripts/sop-control/run.sh <skill>`; its exit
code is the verdict (`0` done, `2` stop, `3` no marker).

### Contributor skills (`.agents/skills/*`)

Internal workflow guides for the loop above (`metadata.internal: true`).

| Skill | Stage | Does |
|---|---|---|
| `plan-work-item` | Plan | survey the three checkouts, verify premises, reserve the ADR number, write the plan and scope note |
| `implement-from-plan` | Build | execute one chunk under the guards, regenerate in order, commit cleanly |
| `verify-change` | Test | select and run the tiers, format the pull request evidence block |
| `create-adr` | Design | number, write, index and sweep an ADR |
| `review-branch-delta` | Review | the three `REVIEW.md` passes over the branch delta |
| `closeout-work-item` | Closeout | residuals, closeout note, ordered merge, checkout sync |
| `sync-agent-infra` | Review | keep docs, skills and selectors in step with a change |

Both catalogs are discoverable as Claude Code project skills through relative
symlinks in `.claude/skills/`; `harness/skills-gate.sh` keeps them wired.

## Commit and pull request hygiene

- One concern per commit; imperative subject with a scope (`docs(sdlc): ...`);
  cite work items as `(#N)`.
- No `TODO`/`FIXME` in code, docs, or comments. A known limitation is stated as
  current fact and cites its issue number.
- The pull request description carries `Closes #<iid>`, the submodule merge SHAs, the
  `scripts/select-suites.sh` output, per-suite assertion tallies, and the
  `sync-agent-infra` result.
- Do not edit generated files by hand; regenerate (`make manifests generate`).
- Hosted CI (GitHub Actions) is not in place; it is tracked in #64. Until then
  the gates in `TESTING.md` are run locally and their output goes in the pull request.

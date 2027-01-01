# etcd-multicluster-operator — Agent Guide

This file is the canonical instruction set for coding and operational agents in `etcd-multicluster-operator`. It is injected into context on every turn — keep edits terse and link out to deeper documents.

## Project Identity & Stance

A multi-cluster etcd operator: a management-plane `control-operator` places quorums and a data-plane `member-operator` runs one etcd pod per `Member`. Validated on a multi-cluster `kind` lab, AWS EKS Auto Mode + Transit Gateway + NLB fleets, and OpenShift (ROSA HCP).

Built **agent-first, not agent-only**: human maintainers own architectural judgment and every merged line. Understand what you change; the gates below prove it.

## Repository Topology & Compile Coupling

| Repo | Holds |
|---|---|
| `.` (superproject) | ADRs (`docs/adr/`), `DESIGN.md`, `harness/` (suites, gates), `scripts/`, `skills/`, `.agents/`, `Makefile` |
| `member-operator/` (submodule) | data-plane operator, the `Member` API |
| `control-operator/` (submodule) | management-plane operator, `EtcdCluster`, `Dataplane` |

Each submodule has its own `AGENTS.md`; read it before editing there.

`control-operator` consumes `member-operator/api/v1alpha1` through `replace => ../member-operator` **and** a committed `vendor/`. `go test`/`go build` read `vendor/`, so a sibling API change needs `go mod vendor` then `make manifests generate` in `control-operator`.

Merge order is strict: `member-operator` → `control-operator` → superproject pointer bump to the merged `main` SHAs.

## Skills (two tiers)

- `skills/mco-*` — account-agnostic operational SOPs: build, operate, verify, tear down `kind`, AWS EKS and ROSA fleets. Run them by hand or deterministically with `scripts/sop-control/run.sh <skill>`. Catalog: `skills/README.md`.
- `.agents/skills/*` — internal contributor SDLC skills: `plan-work-item`, `implement-from-plan`, `verify-change`, `create-adr`, `review-branch-delta`, `closeout-work-item`, `sync-agent-infra`.

Both tiers are symlinked into `.claude/skills/` (`harness/skills-gate.sh` enforces it). Packaged roles live in `.agents/agents/` (`sop-runner`, `code-chunk`, `principal-reviewer`).

## Canonical Commands

| Command | Does |
|---|---|
| `make gates` | Tier 1, owed on every commit: `test lint api-lint` in BOTH submodules, then superproject `lint meta-test image-gate` |
| `make verify-plan` | Prints kind suites, witnesses, `AWS_TOUCHING` and targeted `AWS_SUITES` for the `branch` profile by default. Use `make verify-plan PROFILE=routine` for smoke plus matching suites or `make verify-plan PROFILE=release` for all suites and witnesses |
| `make lint` | superproject gates (pipelines, paths, portability, zero-state, skills, guard tests) |
| `make update-pairs` → `make respin` → `make warm-ladder` | resolve the update suite's act pairs from the graphs (host-side), publish the respin references for the RESOLVED rungs, pre-pull the rungs; in this order, before `e2e-update` |
| `make e2e` | the kind suite chain (`e2e-*` targets run singly) |
| `make e2e-smoke` / `make e2e-functional` / `make e2e-release` | kind smoke / consumer functional pass / all 15 kind suites. Each runs `fips-check` before live suites |
| `scripts/sop-control/run.sh <skill>` | headless control run; exit 0 `SOP-DONE`, 2 `SOP-STOP`, 3 no marker |
| `scripts/sop-control/aws-verify-chain.sh` | Tier 3 AWS chain, once per merge batch; certifies the chain's own exit file |

The devcontainer `eqo-dev` runs the make targets via `podman exec`; its bind mount must be THIS checkout (`TESTING.md`). In a fresh worktree, create the gitignored site bindings and run `make verify-plan` host-side (`CONTRIBUTING.md`, "Fresh worktrees").

## Architectural Invariants (things agents get wrong)

- **Spec = decisions, Status = observations.** Never write an operator-chosen value into `spec`. Persist rollout intent before any destructive action (ADR-0050).
- `Member.spec` is immutable after projection (ADR-0037). The version floor is the trailing-edge **measured** etcd version (ADR-0040, ADR-0042), never an image tag.
- Fleet identity is `(clusterID, namespace, name)` (ADR-0049); derived names obey the 63-character budget (#60).
- Zero cloud IAM and zero `nodes` RBAC on member planes; member pods set no `securityContext` so OpenShift `restricted-v2` admits them (ADR-0046, ADR-0050).
- Red Hat images are pinned by digest only (`harness/image-gate.sh`, ADR-0033). The operand is the composed amd64+arm64 index of official OCP-payload etcd digests, resolved by `scripts/operand-pin.sh` (ADR-0053).
- Shell state does NOT persist across your Bash calls: re-derive values by read-only query; never `source` a binding in a skill step.
- A skill step that changes the fleet runs a repository verb (`scripts/aws|openshift/*.sh`, `harness/aws/e2e/*.sh`, `make`); raw `aws`/`kubectl`/`oc` calls in a skill are read-only checks, never here-docs (ADR-0058).
- Site bindings (`scripts/aws/site.env`, `scripts/openshift/site.env`) are gitignored. Never read them, never hardcode their values (region, zone id, account id, fleet, profile) into portable files (`harness/portability-gate.sh`). Shape lives in `params.env`; binding in `site.env`.
- Generated and vendored files (`zz_generated.*`, `config/crd/bases/*`, `config/rbac/role.yaml`, `PROJECT`, `control-operator/vendor/`) are regenerated, never hand-edited. `scripts/claude-repo-guard.sh` (`.claude/settings.json`) blocks it.
- A command piped into a filter masks the exit code; `harness/lint-pipelines.sh` fails it. Capture with `|| true` or `PIPESTATUS`.

## Work Tracking & Commits (binding)

- Plans, priorities, open questions and follow-ups live **only** as issue-tracker work items. `plans/` is gitignored local scratch. Docs describe current state; a known limitation cites its issue number, never a plan.
- Commits are local and unsigned-OK. **No** `Co-Authored-By:` and no AI attribution in commits, issues or pull requests. Never push; the human closes out.
- Changed a command, API, script verb or workflow? Run `.agents/skills/sync-agent-infra` — docs and skills move in the same change.
- Hosted CI is not wired yet; it is tracked in #64.

## Pointers

`CONTRIBUTING.md` (the SDLC loop) · `TESTING.md` (tiers, where a test belongs) · `REVIEW.md` (review passes) · `DESIGN.md` · `docs/adr/README.md` · `docs/api-review-checklist.md` · `skills/README.md` · ADR-0051 (this layer's decision record) · ADR-0060 (verification profiles).

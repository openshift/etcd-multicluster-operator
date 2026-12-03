---
name: implement-from-plan
description: "Execute one scoped chunk of plans/<iid>-<slug>.md in member-operator, control-operator or the superproject under the repo guards: regenerate in order, run gates, commit unsigned with no AI footer."
metadata:
  internal: true
---

# implement-from-plan

Execute exactly one chunk of an existing plan (`plan-work-item`). A chunk is
one repository, one commit series, one verifiable outcome.

## Before editing

1. Read the plan's chunk, the repository's `AGENTS.md` (each submodule has
   one), and the ADR the change implements.
2. Confirm the checkout: `git status --short` is clean and the branch is the
   work item's. Edit only the repository the chunk names. A change that needs
   another repository is a different chunk.
3. Know the guards you run under:
   - Interactive sessions: `.claude/settings.json` →
     `scripts/claude-repo-guard.sh` blocks hand-edits of generated files
     (`zz_generated.*`, `config/crd/bases/*`, `config/rbac/role.yaml`, `PROJECT`,
     `control-operator/vendor/**`), of `*site.env` and `.env*`, `git push`, and
     shell reads of `site.env`.
   - Delegated chunks: `.agents/agents/code-chunk/guard.sh` additionally blocks
     `git remote`, live `aws`/`rosa`/`eksctl`/`kubectl`/`oc`/`helm` and nested
     `claude`. Use make targets; ask the human for anything live.
   A blocked call is information. Do not route around it; fix the approach.

## Build order

1. Hand-written source first (types, controllers, scripts, docs).
2. **API edit in `member-operator/api/v1alpha1`:** in `member-operator`, run
   `make manifests generate`; once it is merged to `main` (or for a local
   build, with the sibling checkout present), then in `control-operator` run
   `go mod vendor`, **then** `make manifests generate`. In this order: vendor
   first, or the control types generate against stale API.
3. API edit in `control-operator` only: `make manifests generate` there.
4. Never edit generated or vendored output by hand; if it is wrong, the
   source or the generator input is wrong.
5. API-shaped changes pass `docs/api-review-checklist.md` and `make api-lint`.

## Local gates

Run the chunk's own gates as you go, and Tier 1 before the commit:

- Submodule chunk: `make test lint api-lint` in that submodule.
- Superproject chunk: `make lint`, and the specific gate for what you touched
  (`bash harness/skills-gate.sh`, `bash harness/portability-gate.sh`, the guard
  tests).
- `make gates` is the full Tier 1 floor (both submodules, always). Suite
  selection is `verify-change`'s job, not this skill's.

Fix failures at the cause. Pre-existing findings are recorded, not fixed in
passing (lint delta rule: zero NEW findings against `main`).

## Commit

- Commit locally: `git -c commit.gpgsign=false commit -m "<type>(<scope>): <subject> (#N)"`.
- **No** `Co-Authored-By:` line and no AI attribution of any kind in the message.
- One concern per commit; stage by path, never `git add -A` over a dirty tree
  you did not intend. Never push; never touch remotes.
- Docs and skills that describe the change ride in the same commit
  (`sync-agent-infra` names them).
- No `TODO`/`FIXME` in code or docs: state current limitations and cite the
  issue number.

## Done when

The chunk's NEEDS lines hold, its gates exit 0, `git status` is clean, and the
commit message is footer-free. Hand back the commit SHA and the gate output.

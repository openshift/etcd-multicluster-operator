---
name: sync-agent-infra
description: "Keep agent infrastructure in step with a change: Maintenance Map from changed paths to the docs, skills, selector rules and guides that must move with them, plus a grep checklist before closeout."
metadata:
  internal: true
---

# sync-agent-infra

Docs, skills, selectors and guides describe the code; they drift unless they move
in the same change. Run this after any change to a command, script verb, API,
suite or workflow, and again before closeout.

## Maintenance Map

Find each changed path's row; every named target is checked and updated or
confirmed unchanged.

| Changed | Update |
|---|---|
| `scripts/aws/*`, `aws/*` | `skills/mco-aws-*` (the steps that run the verb: Expect, Success read-back, arguments), `skills/README.md` |
| `scripts/openshift/*` | `skills/mco-rosa-*` (the steps that run the verb), `scripts/openshift/README.md`, `skills/README.md` |
| `harness/e2e/*`, `harness/aws/e2e/*` | `scripts/select-suites.sh` (and `harness/select-suites-test.sh`), `skills/mco-suite-run/` (`SKILL.md`, `references/suites.md`), `TESTING.md` |
| `api/v1alpha1/*` (either operator) | `control-operator/vendor/` (`go mod vendor`), `docs/api-review-checklist.md`, `DESIGN.md`, the submodule `AGENTS.md` files |
| `Makefile`, `scripts/sop-control/*` | `AGENTS.md`, `CONTRIBUTING.md`, `TESTING.md`, `.agents/skills/verify-change/`, `.agents/agents/sop-runner/` |
| `.agents/*`, `.claude/*`, `scripts/claude-repo-guard.sh` | `AGENTS.md`, `CONTRIBUTING.md` catalog tables, `.claude/skills/` symlinks, `harness/skills-gate.sh` expectations |
| `docs/adr/*` | `docs/adr/README.md` row, `DESIGN.md`, supersession sweep (`create-adr`) |
| gates in `harness/*-gate.sh` | `TESTING.md` "What Tier 1 runs", `skills/mco-local-gates/`, `Makefile` `lint` target |

## Grep checklist

Run from the superproject root; each hit is either updated or consciously kept
(an ADR's own history is exempt). Capture without masking real failures
(`|| true` on a grep that may match nothing).

    # a renamed or removed command / script / target / flag
    grep -rn '<old-name>' AGENTS.md CONTRIBUTING.md TESTING.md REVIEW.md README.md DESIGN.md skills/ .agents/ docs/

    # every skill cites a real script and every script verb it names exists
    grep -rhoE 'scripts/[a-z/_-]+\.sh' skills/ .agents/ | sort -u

    # new suite or harness file: selector, suites reference, TESTING.md all know it
    grep -n '<suite>' scripts/select-suites.sh skills/mco-suite-run/references/suites.md TESTING.md

    # API field added or removed: docs and guides mention it consistently
    grep -rn '<field>' DESIGN.md docs/api-review-checklist.md member-operator/AGENTS.md control-operator/AGENTS.md

    # catalog counts and names
    ls skills/ .agents/skills/ | sort; ls -l .claude/skills/

    # forbidden text in docs and comments
    grep -rnE 'TODO|FIXME|Co-Authored-By' AGENTS.md CONTRIBUTING.md TESTING.md REVIEW.md .agents/ skills/ docs/ || true

## Gates that prove it

`bash harness/skills-gate.sh` (catalog wiring, contracts, portability),
`bash harness/portability-gate.sh`, `bash harness/path-gate.sh`,
`bash harness/select-suites-test.sh`, then `make gates` for the floor. Every
gate must exit 0.

## Done when

Each Map row triggered by the diff has a recorded outcome (updated, or
"unchanged because ..."), the grep checklist has no unexplained hit, and the
pull request's `sync-agent-infra` checkbox can be ticked honestly.

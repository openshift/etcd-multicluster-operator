---
name: plan-work-item
description: "Plan an accepted work item before code: survey 3 checkouts and open pull requests, verify premises, audit key scope, reserve the ADR number, test chunk parallelism, write plans/<iid>-<slug>.md and a tracker scope note."
metadata:
  internal: true
---

# plan-work-item

Turn an accepted work item (NEEDS + WHAT IT RETIRES) into a plan a chunk can
execute without re-deriving anything. Output: `plans/<iid>-<slug>.md` (local,
gitignored) and one scope note on the work item. No code in this skill.

## 1. Survey the three checkouts

- Superproject, `member-operator/`, `control-operator/`: `git status --short`,
  `git log -n 5 --oneline`, current branch. Each must be clean and at the
  merged `main` you intend to base on (`git fetch origin` is fine; nothing else
  touches remotes).
- Open pull requests and branches in the tracker that touch the same files or ADR numbers.
  Overlap changes chunk order, or the plan.
- The submodule pointers recorded by the superproject versus each submodule's
  `main`: a stale pointer is a finding to resolve first.

## 2. Verify the premises

A work item's description can predate the code. For each claim the plan rests on:

1. **Type** — read the Go type or manifest that defines the field/behaviour.
2. **Writer** — find who sets it (grep for assignments, the reconcile step, the
   script). A field nobody writes, or two writers, change the design.
3. **Live CR check** — where a fleet or `kind` lab exists, read the live object
   (read-only query) rather than trusting memory. No lab: say so in the plan.

If a premise is false, stop and amend the work item before planning further.

## 3. Audit the surface's key scope

For every surface the change touches, list the keys that identify an object and
check they still identify it after the change: fleet identity
`(clusterID, namespace, name)` (ADR-0049), the 63-character name budget (#60),
plane namespaces, target-group and listener tags, claim names. A new derived
name states its budget; a new tag states what it is keyed on.

## 4. Reserve the ADR number

If the change is architectural (see `create-adr`): take the next number from
`ls docs/adr/` **and** the numbers named by other branches' `plans/` and open
pull requests. Record `ADR-NNNN reserved` in the plan. Never reuse a number.

## 5. Chunk and test parallelism

Split along repositories: `member-operator`, `control-operator`, superproject.
Two chunks may run in parallel only if they share no file **and** neither
depends on the other's generated output. The `vendor/` rule: any
`member-operator/api/v1alpha1` change forces `member-operator` first, then
`go mod vendor` and `make manifests generate` in `control-operator`; those two
are sequential, never parallel. Superproject docs and skills can run alongside
either once the command and API names they cite are fixed in the plan.

## 6. Write the plan and the scope note

`plans/<iid>-<slug>.md` (directory is gitignored; create it if absent):

- NEEDS and WHAT IT RETIRES, copied from the work item.
- Verified premises (type, writer, live check) with file paths.
- Key-scope audit result; ADR number if reserved.
- Chunks: repo, files, dependency order, what each commits.
- Expected verification: the output of `scripts/select-suites.sh` for the
  intended change class, and any witness it will trigger.
- Out of scope, each item with the issue that owns it (or "file new").

Post a short **scope note** on the work item: the chunks, the ADR number, the
suites expected. Plans live in the tracker; the local file is scratch. Do not
write `TODO`/`FIXME` anywhere; known limitations cite their issue number.

## Done when

The plan file exists, the scope note is posted, every premise has a source
line, and the first chunk can start without a question.

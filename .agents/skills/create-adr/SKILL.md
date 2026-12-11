---
name: create-adr
description: "Write an architectural decision record: next number in docs/adr/, Proposed to Accepted with witness evidence, update the README index and DESIGN.md, sweep superseded vocabulary, state residual boundaries."
metadata:
  internal: true
---

# create-adr

An ADR records a decision and the context that produced it. It may state current
limitations, never plans (`docs/adr/README.md`, "Writing conventions").

## When

The change fixes an architectural choice others will build on: an API shape, an
identity or naming scheme, a trust or IAM boundary, a verification policy, a
lifecycle step order. A bug fix or a feature inside an existing decision does
not need one (amend the ADR it touches, or leave it).

## Steps

1. **Number.** Next free integer from `ls docs/adr/` and the numbers reserved in
   `plans/` and open pull requests (`plan-work-item`). Filename
   `docs/adr/NNNN-kebab-title.md`. Copy `docs/adr/0000-template.md`.
2. **Header** in house style (see ADR-0049, ADR-0050): title, `Status:`
   (`Proposed` while witnesses are missing), `Date:`, `Work items:`, and
   `Supersedes` / `Amends` lines naming the ADRs and decisions affected.
3. **Context.** What was true, what forces applied, what the premise check found.
   Facts with file paths; no history lessons.
4. **Decision.** Numbered `D1..Dn`, present tense, each independently checkable.
5. **Consequences.** What gets easier, harder, accepted. Limitations are stated
   as current fact with the owning issue (`#N`).
6. **Verification.** Where the witnesses are: suites, unit tests, measurements,
   with their numbers once measured. `Proposed` becomes `Accepted (<date>)` only
   when that evidence is recorded in the ADR. Measured, site-specific numbers
   belong here and only here (the portability gate excludes `docs/adr/`).
7. **Residual / unwitnessed boundaries.** List what is NOT proven and why, so
   the ADR cannot be read as claiming it.
8. **Index.** Add the row to `docs/adr/README.md` (title, status with date and
   work items, notes on what it supersedes).
9. **DESIGN.md.** Update the sections the decision changes (Security model,
   fleet model, decisions table, implementation history) and cite the ADR number.
10. **Supersession sweep.** For every term, name or behaviour the ADR retires:
    `grep -rn '<old term>' docs/ DESIGN.md README.md AGENTS.md skills/ .agents/`
    plus the submodules' docs and comments. Active text is updated; the
    superseded ADR gets `Superseded by` / a pointer; historical records stay.
11. **Sync.** Run `sync-agent-infra` (commands, selector rules, skills that cite
    the decision).

## Done when

The ADR, its index row and DESIGN.md agree; the sweep finds no active use of
the retired vocabulary; the status matches the evidence present; every
unwitnessed claim says so.

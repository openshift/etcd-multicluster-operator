<!-- Priorities and plans live here, in the work item. No AI attribution. -->

## Problem

What is missing or wrong today, and who feels it. State current behaviour as fact.

## NEEDS

What must be true when this closes, in checkable terms (one per line).

- [ ]

## WHAT IT RETIRES

The limitation, gap or manual step that disappears. Cite the issue or ADR that records it.

## Verification Tier

What `scripts/select-suites.sh` is expected to owe (see `TESTING.md`).

- [ ] Tier 1 — `make gates`
- [ ] Tier 2 — targeted `kind` suites: <list>
- [ ] Tier 3 — `scripts/sop-control/aws-verify-chain.sh` (merge batch)

Weight: 1 = Now / 2 = Next / 3 = Later → <!-- set the `Weight` field -->

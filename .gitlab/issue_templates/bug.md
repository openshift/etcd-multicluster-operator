<!-- State what happens, not a theory. No AI attribution. -->

## Problem

What happens, what was expected, and the smallest reproduction (commands, fleet or `kind`, versions).
Verify the premise first: the type, its writer, and a live CR check.

## NEEDS

What must be true when this closes, in checkable terms. Include the regression test's layer
(unit, `envtest`, `kind` suite, AWS suite — see `TESTING.md`).

- [ ]

## WHAT IT RETIRES

The wrong behaviour, workaround or documented limitation that goes away.

## Verification Tier

- [ ] Tier 1 — `make gates`
- [ ] Tier 2 — targeted `kind` suites: <list>
- [ ] Tier 3 — `scripts/sop-control/aws-verify-chain.sh` (merge batch)

Weight: 1 = Now / 2 = Next / 3 = Later

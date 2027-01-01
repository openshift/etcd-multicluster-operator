# ADR-0059: Risk-tiered suite selection and verification lanes

- **Status:** Proposed
- **Date:** 2027-01-01
- **Work items:** #82
- **Amends:** [ADR-0051](0051-agent-first-repository-architecture-and-tiered-verification.md) D3

## Context

The selector's full kind fallback costs time during local iteration and omits
specialized drills. Several AWS endpoint, identity, and admission-canary paths
missed their suite rules. A selected update left `cluster1` running when the
tuning drill required a verified-empty fleet.

## Decision

1. **D1 — Verification profiles.** `--profile routine` runs kind smoke plus
   suites explicitly matched by the diff. `--profile branch` is the default
   diff-driven floor and retains the nine-suite hostPath and PVC fallback.
   Both profiles emit zero kind suites for a diff with no live coverage rule.
   `--profile release` selects all 15 kind suites and all selector witnesses
   independent of the diff. Tier 1 remains due on every commit.
2. **D2 — Fixture order.** Suites run in producer order. If a selected suite
   leaves `cluster1` running and tuning is also selected, `e2e-destroy` runs
   after the last producer and before `e2e-tuning`. The tuning preflight
   verifies that the fleet is empty. The smoke, functional and release Make
   targets run serially and check FIPS before their first live suite.
3. **D3 — Live AWS coverage.** `AWS_TOUCHING` flags changes to live AWS/ROSA
   behavior. `AWS_SUITES` lists the targeted AWS checks. The certified
   `merge-batch` chain remains due per merge batch. Release qualification
   calls for `merge-batch`, `tuning`, and `mixed-arch` as separate chains, plus
   a real S3/KMS backup and restore witness and the ROSA pilots.

## Consequences

Routine runs preserve coverage for explicitly matched contracts. Branch runs
retain the conservative fallback for shared and unclassified code. AWS and
kind coverage for each change class is recorded in the suite reference.

## Verification

`harness/select-suites-test.sh` covers profiles, path routing, producer order,
the tuning fixture boundary, and AWS output. Live witnesses for this change
remain pending for kind smoke, functional and release qualification, the
same-name multi-quorum act, and the AWS move act on a single-quorum fleet.

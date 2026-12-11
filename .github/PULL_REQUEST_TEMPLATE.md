<!-- No AI attribution in this description. Evidence below is pasted output, not prose. -->

Closes #<number>

## What and why

Two or three sentences against the work item's NEEDS.

## Submodule Merge SHAs

Merge order: `member-operator` → `control-operator` → this pointer bump.

| Repo | Merged `main` SHA |
|---|---|
| `member-operator` | |
| `control-operator` | |

## Verification

### `scripts/select-suites.sh` output

```
<paste `make verify-plan`>
```

### Tier 1 — `make gates`

```
<paste each gate's summary line, both submodules>
```

### Tier 2 / Tier 3 — Per-Suite Assertion Tallies

| Suite | Result | Tally | Notes |
|---|---|---|---|
| | | | |

Tier 3 (merge batch only): paste the `VERIFY_CHAIN_RESULT:` block from `scripts/sop-control/aws-verify-chain.sh`.

## Review and closeout

- [ ] `REVIEW.md` passes run over the whole three-repo delta
- [ ] `sync-agent-infra` check: docs, skills, selector rules and agent guides moved with the change
- [ ] Approved residuals filed as separate work items (NEEDS + WHAT IT RETIRES)
- [ ] Closeout note posted on the work item before merge

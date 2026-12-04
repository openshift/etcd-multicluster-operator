# principal-reviewer — read-only branch reviewer

An independent reviewer for a branch's delta across the three repositories,
grounded in [`REVIEW.md`](../../../REVIEW.md) and
[`docs/api-review-checklist.md`](../../../docs/api-review-checklist.md).

- `prompt.md` — the canonical prompt (tool-agnostic). Single source of truth.
- `.claude/agents/principal-reviewer.md` — Claude Code subagent adapter: frontmatter
  plus a pointer to `prompt.md`. Tools: `Read, Grep, Glob, Bash`.

## Use

Give it the branch (or the three `git diff origin/main...HEAD` outputs) and the
work item's NEEDS. It returns findings ranked **Blocking / Important / Nit**
(Nit capped at two), each with file:line, a failing scenario and the smallest
fix, plus what it verified and did not run.

It is read-only by construction: it reads files and runs read-only git and
grep. It does not edit, commit, push, or run live cloud or cluster commands.
Run it when you want a read not anchored on your own; the human-driven
equivalent is `.agents/skills/review-branch-delta`.

Changing the standard means changing `REVIEW.md`; the prompt only points at it.

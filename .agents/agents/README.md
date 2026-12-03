# .agents/agents — packaged agent roles

Roles are reusable, tool-agnostic definitions of work an agent does here. The
canonical text lives under `.agents/`; tool adapters (for Claude Code,
`.claude/agents/<role>.md`) are thin wrappers that point at it. Decision record:
ADR-0051.

| Role | Directory | Pattern | Purpose |
|---|---|---|---|
| `sop-runner` | `sop-runner/` | deterministic orchestration | execute and judge a `skills/mco-*` SOP headlessly |
| `code-chunk` | `code-chunk/` | guarded harness execution | a delegated coding chunk in one repository |
| `principal-reviewer` | `principal-reviewer/` | read-only review | the `REVIEW.md` passes over a branch delta |

## Two patterns

**Deterministic orchestration.** A script, not a model, owns control flow. The
model follows a fixed skill step by step; a PreToolUse guard shapes what it can
run; a mechanical verdict (exit codes, a certified result file) decides the
outcome. The model's claim of success is never the evidence. `sop-runner` is
this pattern (`scripts/sop-control/`).

**Guarded harness execution.** A model does open-ended work (writing code), so
the harness constrains the blast radius instead of the steps: a hook blocks
publishing, live cloud and cluster CLIs, remotes, and site bindings. The human
reviews the diff and closes out. `code-chunk` is this pattern
(`code-chunk/guard.sh`, proven by `code-chunk/guard-test.sh` in `make lint`).
Interactive sessions get the same posture from `.claude/settings.json` through
`scripts/claude-repo-guard.sh`.

## Layout

```
.agents/
  skills/<name>/SKILL.md            contributor skills (metadata.internal: true)
  agents/
    README.md                       this file
    sop-runner/README.md            the SOP execution and eval harness
    code-chunk/{README.md,guard.sh,guard-test.sh}
    principal-reviewer/{README.md,prompt.md}
.claude/
  skills/<name> -> ../../.agents/skills/<name>  (and ../../skills/mco-*)
  agents/principal-reviewer.md      Claude Code adapter for the reviewer prompt
  settings.json                     repo PreToolUse hook
```

Adding a role: write `<role>/README.md` (purpose, inputs, guard, exit or
verdict contract), keep any guard under test in `make lint`, add the adapter if
a tool needs one, and run `.agents/skills/sync-agent-infra`.

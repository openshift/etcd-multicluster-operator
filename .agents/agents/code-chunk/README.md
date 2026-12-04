# code-chunk — delegated coding chunk

A bounded coding task in one repository (`member-operator`, `control-operator`
or the superproject), delegated to a coding agent. Pattern: guarded harness
execution (`.agents/agents/README.md`). The workflow is the skill
`.agents/skills/implement-from-plan`; this directory is the guard that bounds it.

## Contract

Input: one chunk from `plans/<iid>-<slug>.md` (files, dependency order, gates).
Output: local, unsigned commits with no AI footer, plus gate output. The chunk
never publishes and never touches a live system.

## `guard.sh` — PreToolUse hook

Reads the hook JSON on stdin; exit `2` blocks the call.

| Blocked | Detail |
|---|---|
| publishing | `git push`, also behind `-C <dir>`, `-c k=v`, `--flags` |
| remotes | `git remote` |
| live cloud / cluster | `aws`, `rosa`, `eksctl`, `kubectl`, `oc`, `helm` as a command, and nested `claude` |
| bindings and secrets | any argument naming `*site.env`, `.env`, `.env.*`; the Read, Edit, Write, MultiEdit, NotebookEdit tools on those paths. The `*.example` templates are allowed. |

"As a command" means command position: after `;` `&` `|` `(` `)` or a backtick,
after env assignments, `env`/`sudo`/`nohup`/`time` and shell keywords. Quoted
strings are single tokens, so a commit message that mentions `kubectl` is text.
Malformed input fails closed. This is a guardrail against accidents, not a
security boundary: a quoted `bash -c` payload is not unwrapped.

Wire it for a delegated session as a PreToolUse hook on
`Bash|Read|Edit|Write|MultiEdit|NotebookEdit`:

    bash ".agents/agents/code-chunk/guard.sh"

Interactive sessions in this repository already get
`scripts/claude-repo-guard.sh` from `.claude/settings.json` (generated and
vendored files, bindings, push, shell reads of `site.env`). The two overlap
deliberately; the chunk guard is the stricter one.

## `guard-test.sh`

Table-driven (45 cases: allowed chunk loop, each blocked class, fail-closed
inputs). Wired into `make lint`; run directly with

    bash .agents/agents/code-chunk/guard-test.sh

Case values are synthetic, so the file itself passes `harness/portability-gate.sh`.
Change the guard and its table together.

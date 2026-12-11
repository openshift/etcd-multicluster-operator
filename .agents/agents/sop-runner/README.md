# sop-runner — SOP execution and eval harness

The `sop-runner` role is implemented by `scripts/sop-control/`. A headless
control model follows one `skills/mco-*/SKILL.md` exactly, under a guard, and a
mechanical verdict decides the result. Pattern: deterministic orchestration
(`.agents/agents/README.md`). Decision record: ADR-0046 (SOPs and control runs),
ADR-0051 (verdict codes and the in-repo Tier-3 chain).

## Components

| File | Role |
|---|---|
| `run.sh <skill> [--mode build\|teardown] [--task "<extra>"]` | launches the run: loads the site binding through `CLAUDE_ENV_FILE`, forwards skill parameters (`MCO_CHAIN_MODE`, `FAILURE_DOMAIN`, `TEARDOWN`, `MCO_QUORUM_PROFILE`, `ROLE`), installs the guard, logs stream-json to `$AWS_STATE_DIR/control/`, exits with the verdict. `mco-local-gates` and `mco-launch-kind` run without an AWS binding. |
| `guard.sh` | PreToolUse guard: blocks file edits, repo-state git commands, tracker access, nested `claude`, wrong or empty `--region`/`--profile`, cluster CLIs without explicit kubeconfig and context, and (build mode) every destructive verb |
| `verdict.sh <log> [skill]` | reads only the assistant's line-anchored `SOP-STOP:` / `SOP-DONE:` markers; prints `SOP_VERDICT=done\|stop\|missing marker="..."` |
| `steps.sh <log>` | renders the log to `<log>.steps.md`: every Bash call, its step claim, result and the markers |
| `judge.md` | the per-step rubric a human or judge model applies to `<log>.steps.md` |
| `aws-verify-chain.sh` | the Tier-3 chain: gates, registry, deploy, verify-fleet, e2e; certifies the chain's own exit file |
| `guard-test.sh` | table tests for the guard, the verdict, the chain certification and `scripts/claude-repo-guard.sh` (in `make lint`) |

## Default model

Claude Code's configured default model. A site sets `MCO_CONTROL_MODEL` in
`scripts/aws/site.env`, or per run with
`MCO_CONTROL_MODEL=<model> scripts/sop-control/run.sh <skill>`; the chain script
passes it through.

## Exit-code contract

`run.sh` and `verdict.sh`:

| rc | Meaning |
|---|---|
| 0 | `SOP-DONE: <skill>` printed (skill token matches when given), no `SOP-STOP:` |
| 2 | `SOP-STOP:` printed — wins even when a `SOP-DONE:` was also printed; `2` is also usage error |
| 3 | no marker: empty or missing log, silent context exhaustion, or a `DONE` naming another skill |

`aws-verify-chain.sh` adds:

| rc | Meaning |
|---|---|
| 0 | every step green and the chain certified |
| 2 | usage error |
| 4 | certification failed: the newest `chain-*.exit` written during the e2e step lacks `CHAIN_RESULT: PASS <n≥1> FAIL 0 rc=0` or `stopped_at=-` — a model's `SOP-DONE` over a red chain still fails |
| other | the failing step's own code (a `verdict.sh` 2 or 3, or a script's) |

## Typical use

    scripts/sop-control/run.sh mco-verify-fleet          # one skill, build mode
    scripts/sop-control/run.sh mco-aws-tgw --mode teardown
    scripts/sop-control/steps.sh "$AWS_STATE_DIR/control/<ts>-<skill>.jsonl"
    scripts/sop-control/aws-verify-chain.sh --dry-run    # print the plan first
    scripts/sop-control/aws-verify-chain.sh --mode merge-batch

Runs happen on the host against the site binding, which the harness loads; do
not read or print it. Never edit a skill mid-run; a failed step is classified
(product, harness, environment) with `judge.md` before anything is fixed.

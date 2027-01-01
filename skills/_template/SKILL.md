---
name: _template
description: "Template for fleet SOP skills: copy this dir, fill every section, keep the step format."
---

# <skill title>

One sentence: what this skill builds or operates, and which fleet
layer it owns. Name the repository verbs it drives (ADR-0058: the
scripts are the one home of the procedure; the skill holds the
judgment).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Any state this skill consumes from
  `state/aws/$FLEET.$AWS_REGION/` (name the file and who writes it),
  or "none".

## Preconditions

Checks the executor runs and judges before anything mutating happens.
Each is a read-only command with its expected output, e.g. quota
arithmetic, "the layer below exists", "zero owned objects". A failed
precondition stops the skill before the first verb runs.

## Procedure

Step 0 is always the binding confirmation, verbatim. Shell state does
NOT persist between steps, so every later step is self-contained: no
sourcing, no `export`, and any value an earlier step produced is
re-derived by a read-only query.

A step that changes cloud or cluster state runs ONE repository verb
(`scripts/aws/<x>.sh <verb>`, `scripts/openshift/<x>.sh <verb>`,
`harness/aws/e2e/<suite>.sh`, a `make` target) — never a raw
`aws`/`kubectl`/`oc`/`eksctl`/`helm`/`rosa`/`skopeo` call that creates,
changes or deletes something (`harness/skills-gate.sh` fails it). Raw
CLI calls are for READ-ONLY checks: preconditions and the Success
read-backs, which query the live API independently of the verb's own
log. No here-documents.

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: <one purpose — a change>
Command:
    scripts/aws/<x>.sh <verb>
Expect: <the verb's own log lines that mark progress and its last line>
Success: <a read-only query against the live API that proves the converged end state — never the verb's exit code or its log alone>
On failure: retry once | stop | escalate: <exact report line>
Idempotent: yes|no (<why>; most verbs are re-runnable and resume)

### Step 2: <one purpose — a read-back>
Command:
    <one read-only query; every aws call carries --profile "$AWS_PROFILE" --region "$AWS_REGION";
     every kubectl names --kubeconfig "$KCFG" --context "$FLEET-<c>">
Expect: <output shape>
Success: <the checkable fact>
On failure: stop | escalate: <exact report line>
Idempotent: yes (read-only)

Repeat `### Step N` blocks in execution order. One command, one
purpose; state the expected output, the read-back success check, the
on-failure action and idempotency for every step. Mark teardown-only
steps: they run under `--mode teardown` only (the control guard blocks
destructive verbs otherwise).

## Verification

The converged end state as read-back queries against live APIs —
counts, states and tags the executor re-queries after the last step.
Never "the log looked fine". This is the section the judge checks
against live AWS state, so every line here must be a checkable fact.

## Failure taxonomy

Classify every failure before fixing anything:

- **product defect** — the system under test misbehaved; escalate,
  never work around in the fleet.
- **harness-shape defect** — the skill or its scripts disagree with
  the fleet's shape; stop and report the step and the mismatch.
- **flake** — a transient AWS/API error; retry once, then stop.
- **environment blip** — credentials, egress IP, allowlist; report
  with the evidence query.

The executor may fix nothing outside this skill's blast radius;
everything else is `escalate:` with the exact report line.

## Blast radius

- Creates/destroys: exactly the resources this skill's verbs name,
  tagged `eqo:fleet=$FLEET`.
- Never touches: resources outside the fleet's names or the
  `eqo:fleet` tag; the account is shared (other fleets, unrelated
  clusters, OIDC providers, IAM roles). No delete by pattern or
  prefix-match listing — only exact, named resources the verbs
  created.
- Teardown steps run only in teardown mode.

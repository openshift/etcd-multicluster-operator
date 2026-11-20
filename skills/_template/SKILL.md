---
name: _template
description: "Template for fleet SOP skills: copy this dir, fill every section, keep the step format."
---

# <skill title>

One sentence: what this skill builds or operates, and which fleet
layer it owns. State the CI equivalent script up front.

## Inputs

- The site binding and fleet shape, sourced as Step 0 (below). This
  skill takes no other arguments.
- Any state this skill consumes from
  `state/aws/$FLEET.$AWS_REGION/` (name the file and who writes it),
  or "none".

## Preconditions

Checks the executor runs and judges before anything mutating happens.
Each is a read-only command with its expected output, e.g. quota
arithmetic, "the layer below exists", "zero owned objects". A failed
precondition stops the skill before the first create.

## Procedure

Step 0 is always the binding source, verbatim:

### Step 0: source the site binding and fleet shape
Command:
    set -a
    source "${MCO_SITE_ENV:-scripts/aws/site.env}"
    source scripts/aws/params.env
    set +a
Expect: no output (a missing or empty binding prints the copy-and-fill-in error and exits)
Success: `echo "$FLEET"` prints the fleet name and `echo "$AWS_REGION"` prints the region
On failure: stop
Idempotent: yes (pure shell state)
CI equivalent: `scripts/aws/lib.sh` sourcing both files

### Step 1: <one purpose>
Command:
    <one command; every aws call carries --profile "$AWS_PROFILE" --region "$AWS_REGION";
     every kubectl names --kubeconfig "$KCFG" --context "$FLEET-<c>">
Expect: <output shape>
Success: <converged end-state check, a read-back query; never an exit code alone>
On failure: retry once | stop | escalate: <exact report line>
Idempotent: yes|no (<why>)
CI equivalent: <harness verb> (when one exists)

Repeat `### Step N` blocks in execution order. One command, one
purpose; state expected output, the read-back success check, the
on-failure action, idempotency and the CI equivalent for every step.
Mark teardown-only steps: they run under `--mode teardown` only (the
control guard blocks their verbs otherwise).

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

- Creates/destroys: exactly the resources this skill names, tagged
  `eqo:fleet=$FLEET`.
- Never touches: resources outside the fleet's names or the
  `eqo:fleet` tag; the account is shared (other fleets, unrelated
  clusters, OIDC providers, IAM roles). No delete by pattern or
  prefix-match listing — only exact, named resources this skill
  created.
- Teardown steps run only in teardown mode.

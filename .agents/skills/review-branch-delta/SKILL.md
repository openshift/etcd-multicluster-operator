---
name: review-branch-delta
description: "Review a branch's full delta across all 3 repos with the 3 REVIEW.md passes: churn concentration, Spec vs Status audit, ADR and evidence match; tighten docs and skills with omit-needless-words."
metadata:
  internal: true
---

# review-branch-delta

Review before closeout, over the whole delta, with [`REVIEW.md`](../../../REVIEW.md)
as the standard. For an independent read, hand the same inputs to
`.agents/agents/principal-reviewer` and compare.

## 1. Collect the delta

    git diff origin/main...HEAD --stat
    git -C member-operator  diff origin/main...HEAD --stat
    git -C control-operator diff origin/main...HEAD --stat

Then the full diffs. Skip `vendor/`, `zz_generated.*`, `config/crd/bases/*`,
`config/rbac/role.yaml` and `PROJECT`; check that their source changed and
regeneration ran.

## 2. Churn concentration

`git log --name-only --format= origin/main..HEAD | sort | uniq -c | sort -rn | head`
in each repository (capture with `|| true`; do not mask a failing command with a
filter). A file edited **more than twice** is a design smell: either the first
cut was wrong or an abstraction is missing. Name the file and what it suggests.

## 3. The three passes

1. **Correctness, idempotency, crash windows.** Re-run-from-any-state, intent
   persisted before destruction (ADR-0050), partial projection across an
   unreachable plane, measured-version classification (ADR-0040/0042), exit-code
   masking, zero-state cleanup.
2. **API, RBAC, IAM, security.** `docs/api-review-checklist.md`, `make api-lint`,
   no `nodes` RBAC and no cloud IAM on member planes, `restricted-v2` posture,
   control IAM template parity, site neutrality.
3. **ADR, scope, companion infra.** Diff against the work item's NEEDS; ADR says
   what the code does; superseded vocabulary swept; evidence matches
   `scripts/select-suites.sh` for this diff; docs and skills moved with the
   change (`sync-agent-infra`).

## 4. Spec versus Status audit

For every field the diff writes: is it a user/control decision (`spec`) or an
observation (`status`)? Operator-chosen state written into `spec`, a `status`
value read back as intent, or a `spec` mutation on a projected `Member`
(ADR-0037) is a **Blocking** or **Important** finding with the failing scenario.

## 5. Tighten the prose

Docs and skills the branch adds or edits get an omit-needless-words pass: cut
filler, hedges and restatements; keep commands, paths, exit codes and
numbers exact. AGENTS.md is injected every turn, so every line in it must earn
its place.

## 6. Report

Findings ranked **Blocking**, **Important**, **Nit** (at most two). Each: file
and line, the failing scenario, the smallest fix. State what you verified and
what you did not run. Do not edit while reviewing.

## Done when

All three repositories were read, every pass produced findings or an explicit
"none", and each finding is actionable by someone who has not seen the diff.

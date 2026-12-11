---
name: closeout-work-item
description: "Close out a work item: file approved NEW-scope residuals, post the verified closeout note before merge, merge member-operator then control-operator, bump pointers to merged main SHAs, merge superproject, sync checkouts."
metadata:
  internal: true
---

# closeout-work-item

The last stage. Preconditions: Tier 1 green on every repository, the owed Tier 2
and Tier 3 evidence in hand (`verify-change`), the three `REVIEW.md` passes done
(`review-branch-delta`), `sync-agent-infra` clean. The agent prepares; the human
pushes and merges. Nothing here runs a push on the agent's behalf.

## 1. File residuals first

For each residual the human **approved** as NEW scope (not an in-scope gap, not
a rejected idea), file a work item with `NEEDS` and `WHAT IT RETIRES`
(`.github/ISSUE_TEMPLATE/`), a `priority/*` label, and a link back. Do this before the
closeout note so the note can cite the numbers. In-scope gaps are fixed, not filed.

## 2. Post the closeout note — before merge

On the work item, verified against the branch, not recalled:

- What shipped, per NEEDS line, with the commit SHAs per repository.
- Evidence: the `scripts/select-suites.sh` output, Tier 1 summary lines, per-suite
  tallies, Tier 3 `VERIFY_CHAIN_RESULT:` or the reason it is not owed.
- Unwitnessed boundaries stated plainly; residual work items by number.
- No AI attribution; site values as placeholders.

Posting before the merge keeps the record intact if a merge goes wrong.

## 3. Merge in dependency order

1. `member-operator` pull request → merge to its `main`.
2. `control-operator` pull request (rebased on the merged member API; `go mod vendor` and
   `make manifests generate` already committed) → merge to its `main`.
3. In the superproject branch: check out each submodule at its **merged `main`
   SHA** (`git -C member-operator fetch origin && git -C member-operator checkout <sha>`,
   same for control) and commit the pointer bump. A pointer at a pre-merge SHA is
   wrong.
4. Superproject pull request, description from the template with `Closes #<N>` and the
   submodule SHAs → merge.

Skip a repository the work item did not touch only if its pointer already equals
its `main`; say so in the pull request.

## 4. Sync checkouts

After merges: superproject and both submodules on `main`
(`git checkout main && git pull --ff-only`), `git submodule status` shows no
`+`/`-` prefix, and `git status` is clean. Delete local work branches that merged.
Remove the local `plans/<iid>-<slug>.md` scratch.

## 5. Confirm

The work item is closed by the superproject pull request's `Closes #N`; residuals exist
and are linked; hosted CI is tracked in #64 and is not part of this closeout.

## Done when

Notes precede merges, SHAs in the pointer commit equal each submodule's merged
`main`, checkouts are clean on `main`, and nothing was left only in a local plan.

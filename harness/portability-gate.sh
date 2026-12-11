#!/usr/bin/env bash
# Portability gate (#45, Task 0.3, acceptance 4): nothing in the portable
# surface may name a site. Fails on region literals (us-east-1, us-west-2),
# physical zone ids (use2-az1, usw2-az2), 12-digit account ids, the
# owner's identity, or the CURRENT binding's fleet/profile values — the
# last read from scripts/aws/site.env when it exists, so a skill that
# hardcoded this fleet's name fails even though no literal does.
#
# Scope: the portable surface — harness suites and gates, the
# environment IAM templates (aws/roles), skills/, the contributor layer
# (.agents/, .claude/*.md|*.json, .github/) and the root agent/contributor
# docs (AGENTS.md, CLAUDE.md, CONTRIBUTING.md, TESTING.md, REVIEW.md;
# #65). The tests under .agents use synthetic names (gate-region-1), so
# even they are scanned. scripts/ is the
# machinery that is ALLOWED to compose fleet names (from the binding);
# it is covered by the member-ServiceAccount rule below instead.
#
# Excluded: site.env* examples' comment lines (they document the binding
# contract in prose), docs/adr/** (historical measurements — not scanned
# at all), aws/roles/testdata/ (the dd3caa1 neutrality fixtures carry
# the synthetic baseline account/region by design), and this gate and
# iam-neutrality.sh themselves (their pattern literals and synthetic
# baseline inputs are the checks, not leaks).
#
# Also enforces the member IAM-free boundary (#45, note 25321100): no
# script under scripts/ may annotate a member ServiceAccount with the
# IRSA role-arn (kubectl annotate, or a helm serviceAccount.annotations
# set, naming a member SA on the same logical line). verify.sh READS the
# annotation to prove its absence — reads are not annotation writes.
#
# Runs inside the devcontainer (make lint).
#
# SC2016: the escaping sed's regex is a literal. SC2094: scan_file only
# prints; the read-and-"write"-same-file pairing with the scan loop's
# redirection is a false positive (path-gate.sh carries the same shape).
# shellcheck disable=SC2016,SC2094
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

findings=0

# --- the identifier patterns -----------------------------------------------
# Order matters only for the report; each is extended regex.
PATTERNS=(
  'us-(east|west)-[0-9]'
  'use[12]-az'
  'usw2-az'
  '[0-9]{12}'
  'scuppett'
)
PATTERN_NAMES=(
  'region literal'
  'physical zone id'
  'account id'
  'owner identity'
)

# The current binding's fleet and profile: a skill naming THIS fleet is
# as non-portable as one naming a region. Read only when site.env
# exists (it is gitignored; the gate stays green on a fresh checkout).
declare -a EXTRA_PATTERNS=()
if [ -f "$ROOT/scripts/aws/site.env" ]; then
  _fleet="$(awk -F= '$1 == "FLEET" {v = $2} END {print v}' "$ROOT/scripts/aws/site.env")"
  _profile="$(awk -F= '$1 == "AWS_PROFILE" {v = $2} END {print v}' "$ROOT/scripts/aws/site.env")"
  for _v in "$_fleet" "$_profile"; do
    if [ -n "$_v" ]; then
      EXTRA_PATTERNS+=("$(printf '%s' "$_v" | sed 's/[.[\*^$()+?{}|]/\\&/g')")
    fi
  done
  unset _fleet _profile _v
fi

# scan_file <file> — one finding per matching line, comment lines of
# site.env examples skipped (they carry the contract prose).
scan_file() {
  # One grep per pattern per file (was one grep per line per pattern:
  # ~100k forks per run). Same findings: one per line for the identifier
  # patterns (the first pattern that matches wins), one per line for the
  # binding values; site.env.example comment lines are exempt.
  local file="$1" rel i pattern hits skipc=0
  rel="${file#"$ROOT"/}"
  [ "$(basename "$file")" = site.env.example ] && skipc=1
  hits="$(for i in "${!PATTERNS[@]}"; do
            grep -nE -- "${PATTERNS[$i]}" "$file" | sed "s/^/$i:/" || true
          done | sort -t: -k2,2n -k1,1n | awk -F: -v skipc="$skipc" '
            { line = $0; sub(/^[0-9]+:[0-9]+:/, "", line) }
            skipc && line ~ /^#/ { next }
            !seen[$2]++')"
  if [ -n "$hits" ]; then
    while IFS=: read -r i lineno line; do
      printf 'portability-gate: %s:%s: %s: %s\n' "$rel" "$lineno" "${PATTERN_NAMES[$i]}" "$line"
      findings=$((findings + 1))
    done <<<"$hits"
  fi
  hits="$(for pattern in "${EXTRA_PATTERNS[@]:-}"; do
            [ -n "$pattern" ] || continue
            grep -nE -- "$pattern" "$file" || true
          done | sort -t: -k1,1n | awk -F: -v skipc="$skipc" '
            { line = $0; sub(/^[0-9]+:/, "", line) }
            skipc && line ~ /^#/ { next }
            !seen[$1]++')"
  if [ -n "$hits" ]; then
    while IFS=: read -r lineno line; do
      printf 'portability-gate: %s:%s: current binding value: %s\n' "$rel" "$lineno" "$line"
      findings=$((findings + 1))
    done <<<"$hits"
  fi
}

# --- the portable surface ----------------------------------------------------
# skills/ arrives with C1; probe it without a statically resolvable
# $ROOT/skills literal (path-gate skips forms it cannot resolve, and a
# broken-ref check must not fire on a directory that does not exist yet).
SKILLS_DIR="$ROOT"/skills
FILES=()
while IFS= read -r f; do
  FILES+=("$f")
done < <(find "$ROOT/harness" \( -name '*.sh' -o -name 'params.env' -o -name '*.tpl' \) \
           -type f ! -name portability-gate.sh ! -name iam-neutrality.sh \
         && find "$ROOT/aws/roles" -type f ! -path '*/testdata/*' \
         && { [ -d "$SKILLS_DIR" ] && find "$SKILLS_DIR" -type f || true; } \
         && { [ -d "$ROOT/.agents" ] && find "$ROOT/.agents" -type f || true; } \
         && { [ -d "$ROOT/.claude" ] \
              && find "$ROOT/.claude" \( -name '*.md' -o -name '*.json' \) -type f || true; } \
         && { [ -d "$ROOT/.github" ] && find "$ROOT/.github" -type f || true; } \
         && for _doc in AGENTS.md CLAUDE.md CONTRIBUTING.md TESTING.md REVIEW.md; do \
              [ -f "$ROOT/$_doc" ] && printf '%s\n' "$ROOT/$_doc"; \
            done || true)

for f in "${FILES[@]}"; do
  scan_file "$f"
done

# --- the member ServiceAccount must stay IAM-free (#45, note 25321100) -------
# A logical line (backslash continuations joined) that sets the IRSA
# annotation AND names a member ServiceAccount. `annotate([^a-z]|$)`
# matches the kubectl verb without matching the word "annotations";
# `annotations\.` matches the helm set path. verify.sh reads the
# annotation through jq, which never matches either shape.
member_hits=0
scan_member() {
  local file="$1" raw line=""
  while IFS= read -r raw || [ -n "$raw" ]; do
    if [[ "$raw" == *\\ && "$raw" != *\\\\ ]]; then
      line+="${raw%\\}"
      continue
    fi
    line+="$raw"
    if printf '%s' "$line" | grep -Fq 'eks.amazonaws.com/role-arn' \
       && printf '%s' "$line" | grep -Eqi 'member' \
       && printf '%s' "$line" | grep -Eq 'annotate([^a-z]|$)|annotations\.'; then
      printf 'portability-gate: %s: annotates a member ServiceAccount with an IRSA role: %s\n' \
        "${file#"$ROOT"/}" "$line"
      member_hits=$((member_hits + 1))
    fi
    line=""
  done < "$file"
}
while IFS= read -r f; do
  scan_member "$f"
done < <(find "$ROOT/scripts" -name '*.sh' -type f | sort)
findings=$((findings + member_hits))

if [ "$findings" -gt 0 ]; then
  printf 'portability-gate: %d site identifier(s) in the portable surface\n' "$findings" >&2
  exit 1
fi
echo "portability-gate: no site identifiers in the portable surface; member SAs stay IAM-free"

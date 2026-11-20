#!/usr/bin/env bash
# Skills gate (#45, Task 1.2, acceptance 7): every skills/*/SKILL.md
# keeps the authoring contract, and the catalog stays wired for
# discovery. Checks, per skill:
#   - frontmatter keys are a subset of {name, description};
#   - name equals the directory name; description <= 1024 chars;
#   - all six sections (Inputs / Preconditions / Procedure /
#     Verification / Failure taxonomy / Blast radius) are present;
#   - every "### Step" block carries Command:, Expect:, Success: and
#     "On failure:" lines;
#   - no Success: line is only an exit-code-0 claim (a read-back is
#     required — raw steps bypass the wrappers' waits);
#   - no Command block sources the binding (site.env/params.env) or
#     exports a variable: shell state does NOT persist between a
#     control run's commands, so steps must be self-contained and
#     re-derive earlier values by read-only query;
#   - .claude/skills/<name> is a relative symlink to
#     ../../skills/<name> for every skills/mco-*, and nothing in
#     .claude/skills dangles or points elsewhere.
# Then runs portability-gate.sh, whose scan covers skills/ (no site
# identifiers in the catalog — acceptance 4).
#
# Runs inside the devcontainer (make lint), bash + awk only.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILLS="$ROOT/skills"
DOTCLAUDE="$ROOT/.claude/skills"

failures=0
bad() { printf 'skills-gate: %s\n' "$1" >&2; failures=$((failures + 1)); }

[ -d "$SKILLS" ] || bad "no skills/ directory — the catalog is missing"

# check_skill <dir> — one skills/<name>/SKILL.md against the contract
# guard_check <skill-file> — every Command block must pass the control
# guard (scripts/sop-control/guard.sh) in the mode its section declares:
# build for the procedure, teardown for a "### Teardown" section. A step
# the guard would block is a step the control model can never complete
# (#45 L1: an `aws ssm wait` without --region/--profile). Synthetic
# binding values: the blocks reference $AWS_REGION/$AWS_PROFILE literally.
guard_check() {
  local f="$1" blk step mode cmd out hook
  while IFS= read -r -d '' blk; do
    mode="${blk%%$'\n'*}"; blk="${blk#*$'\n'}"
    step="${blk%%$'\n'*}"; cmd="${blk#*$'\n'}"
    hook="$(jq -n --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')"
    if ! out="$(AWS_REGION=gate-region-1 AWS_PROFILE=gate-profile MCO_CONTROL_MODE="$mode" \
          bash "$ROOT/scripts/sop-control/guard.sh" <<<"$hook" 2>&1 >/dev/null)"; then
      bad "${f#"$ROOT"/}: ${step#'### '} would be blocked by the control guard ($mode mode): ${out%%$'\n'*}"
    fi
  done < <(awk '
    /^### Teardown/ { mode = "teardown" }
    /^## / && !/^## Procedure/ { if (mode != "") mode = "build-done" }
    /^### Step/ { step = $0 }
    /^Command:$/ { inb = 1; buf = ""; next }
    inb && /^    / { sub(/^    /, ""); buf = buf $0 "\n"; next }
    inb { m = (mode == "teardown") ? "teardown" : "build"
          if (mode != "build-done") printf "%s\n%s\n%s%c", m, step, buf, 0
          inb = 0 }
  ' "$f")
}

check_skill() {
  local dir="$1" name skill section line tmp
  name="$(basename "$dir")"
  skill="$dir/SKILL.md"
  [ -f "$skill" ] || { bad "$name: no SKILL.md"; return 0; }

  # --- frontmatter: keys subset of {name, description} --------------------
  tmp="$(mktemp)"
  awk '
    NR == 1 { if ($0 != "---") exit 1; infm = 1; next }
    infm && $0 == "---" { exit 0 }
    infm && /^[A-Za-z][A-Za-z0-9_-]*:/ { print substr($0, 1, index($0, ":") - 1) }
  ' "$skill" > "$tmp" || bad "$name: malformed frontmatter (must open with a --- block)"
  while IFS= read -r line; do
    case "$line" in
      name|description) ;;
      *) bad "$name: frontmatter key '$line' not in {name, description}" ;;
    esac
  done < "$tmp"

  local fm_name fm_desc
  fm_name="$(awk '/^---$/{n++; next} n==1 && /^name:/{sub(/^name:[[:space:]]*/,""); print; exit}' "$skill")"
  fm_desc="$(awk '/^---$/{n++; next} n==1 && /^description:/{sub(/^description:[[:space:]]*/,""); print; exit}' "$skill")"
  [ "$fm_name" = "$name" ] || bad "$name: frontmatter name is '${fm_name:-<missing>}' (must equal the directory name)"
  [ -n "$fm_desc" ] || bad "$name: frontmatter description is missing"
  if [ -n "$fm_desc" ] && [ "${#fm_desc}" -gt 1024 ]; then
    bad "$name: description is ${#fm_desc} chars (> 1024)"
  fi
  rm -f "$tmp"

  # --- the six sections ----------------------------------------------------
  for section in Inputs Preconditions Procedure Verification "Failure taxonomy" "Blast radius"; do
    grep -qE "^## ${section}\$" "$skill" \
      || bad "$name: missing '## ${section}' section"
  done

  # --- every ### Step block has the four mandatory lines --------------------
  # A Step block runs from its "### Step" heading to the next ## or #
  # heading; the walk flushes the collected labels at each boundary.
  while IFS= read -r line; do
    bad "$name: $line"
  done < <(awk '
    function flush() {
      if (step != "") {
        if (!have["Command"])    print stepname ": Step block lacks Command:"
        if (!have["Expect"])     print stepname ": Step block lacks Expect:"
        if (!have["Success"])    print stepname ": Step block lacks Success:"
        if (!have["On failure"]) print stepname ": Step block lacks On failure:"
      }
    }
    /^### Step/ { flush(); step = $0; stepname = FILENAME ":" FNR; split("", have); next }
    /^(## |# )/  { flush(); step = ""; next }
    step != "" && match($0, /^(Command|Expect|Success|On failure):/) {
      label = substr($0, 1, RLENGTH - 1); have[label] = 1
    }
    END { flush() }
  ' "$skill")

  # --- Command blocks are self-contained (no binding source, no export) ----
  # Shell state does not persist between a control run's commands;
  # a step that sources the binding or exports a variable for a later
  # step is depending on state that will be empty when the next
  # command runs. The human operator's one-time source (documented in
  # the On failure line of Step 0) is prose, not a Command block.
  while IFS= read -r line; do
    bad "$name: $line"
  done < <(awk '
    /^Command:$/ { inb = 1; next }
    inb && /^[[:space:]]/ {
      if ($0 ~ /(source|\.)[[:space:]]+[^[:space:]]*(site\.env|params\.env)/)
        print FILENAME ":" FNR ": Command block sources the binding (shell state does not persist between steps): " $0
      else if ($0 ~ /^[[:space:]]*export[[:space:]]+[A-Za-z_]/)
        print FILENAME ":" FNR ": Command block exports a variable (shell state does not persist between steps): " $0
      next
    }
    { inb = 0 }
  ' "$skill")

  # --- Success: is never only an exit-code claim ---------------------------
  while IFS= read -r line; do
    bad "$name: $line"
  done < <(awk '
    /^Success:/ {
      s = tolower($0); sub(/^success:[[:space:]]*/, "", s)
      if (s ~ /^(the )?(command )?(exits?|exit)( with| code)? 0\.?$/)
        print FILENAME ":" FNR ": Success is only an exit code: " $0
    }
  ' "$skill")
}

# --- CLI shapes the tools reject (found live) -------------------------------
# eksctl refuses --region together with -f/--config-file (the config's
# metadata.region is the region); #45 L2 stopped on it at the dry run.
while IFS= read -r hit; do
  bad "${hit#"$ROOT"/}: eksctl with -f/--config-file must not pass --region (the config carries metadata.region)"
done < <(grep -rnE 'eksctl [a-z ]*(-f|--config-file)[ =][^#]*--region|eksctl [a-z ]*--region[^#]*(-f|--config-file)[ =]' "$SKILLS" 2>/dev/null || true)

# CloudFormation list outputs are comma-joined; a quoted scalar handed to
# --subnet-ids is one invalid id (#45 L2 verify Step 14). Split first.
while IFS= read -r hit; do
  bad "${hit#"$ROOT"/}: --subnet-ids takes space-separated ids; split a comma-joined output with \${var//,/ } (unquoted)"
done < <(grep -rnE -- '--subnet-ids "\$[A-Za-z_]+"' "$SKILLS" 2>/dev/null || true)

# --- every skills/<dir> is a skill under contract --------------------------
for dir in "$SKILLS"/*/; do
  [ -d "$dir" ] || continue
  check_skill "${dir%/}"
  case "$(basename "$dir")" in
    mco-*) guard_check "${dir%/}/SKILL.md" ;;
  esac
done

# --- discovery wiring: .claude/skills symlinks ------------------------------
# One relative symlink per skills/mco-*; every entry in .claude/skills
# must be one of them (nothing dangles, nothing extra).
for dir in "$SKILLS"/mco-*/; do
  [ -d "$dir" ] || continue
  name="$(basename "$dir")"
  link="$DOTCLAUDE/$name"
  if [ ! -L "$link" ]; then
    bad "$name: no .claude/skills/$name symlink (Claude Code cannot discover the skill)"
  elif [ "$(readlink "$link")" != "../../skills/$name" ]; then
    bad "$name: .claude/skills/$name -> $(readlink "$link") (must be ../../skills/$name)"
  elif [ ! -e "$link" ]; then
    bad "$name: .claude/skills/$name dangles"
  fi
done
if [ -d "$DOTCLAUDE" ]; then
  for link in "$DOTCLAUDE"/*; do
    # Only wired entries are governed: symlinks and subdirectories. A
    # regular file (e.g. the README anchoring the directory) is not a
    # skill wiring and is left to Claude Code to ignore.
    [ -L "$link" ] || [ -d "$link" ] || continue
    name="$(basename "$link")"
    if [ ! -d "$SKILLS/$name" ]; then
      bad "$name: .claude/skills/$name has no skills/$name directory"
    fi
  done
fi

# --- portability: no site identifiers in skills/ ----------------------------
"$ROOT/harness/portability-gate.sh" >&2 || bad "portability-gate failed on the portable surface (includes skills/)"

if [ "$failures" -gt 0 ]; then
  printf 'skills-gate: %d contract violation(s)\n' "$failures" >&2
  exit 1
fi
echo "skills-gate: every skill keeps the contract; catalog wired and portable"

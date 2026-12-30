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
#   - every Command block passes the control guard in its section's mode,
#     carries no raw state-changing CLI call (the guard's raw-mutation
#     lint: a mutation is a repository verb — scripts/aws|openshift/*.sh,
#     harness/aws/e2e/run.sh, make — ADR-0058), carries no here-document,
#     and names only verbs its wrapper dispatches;
#   - .claude/skills/<name> is a relative symlink to
#     ../../skills/<name> for every skills/mco-*, and nothing in
#     .claude/skills dangles or points elsewhere;
#   - the internal contributor skills (#65, ADR-0051) under
#     .agents/skills/<name>/ keep a lighter contract (check_internal_skill:
#     SKILL.md, frontmatter keys within {name, description, metadata},
#     name == directory, description 1..1024 chars, metadata.internal:
#     true) and are wired as .claude/skills/<name> ->
#     ../../.agents/skills/<name>. Every .claude/skills symlink resolves
#     to exactly one of the two roots.
# Then runs portability-gate.sh, whose scan covers skills/ (no site
# identifiers in the catalog — acceptance 4).
#
# Runs inside the devcontainer (make lint), bash + awk only.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILLS="$ROOT/skills"
AGENT_SKILLS="$ROOT/.agents/skills"
DOTCLAUDE="$ROOT/.claude/skills"

failures=0
bad() { printf 'skills-gate: %s\n' "$1" >&2; failures=$((failures + 1)); }

[ -d "$SKILLS" ] || bad "no skills/ directory — the catalog is missing"

# script_verbs <script> — the verbs a repository wrapper dispatches: every
# alternative in the case labels of its top-level `case "$cmd|$CMD|$1"`
# dispatch blocks (a usage pre-check counts too; `*` is dropped).
script_verbs() {
  awk '
    /^case "\$\{?(1|cmd|CMD|mode|VERB|verb)\}?" in/ { inside = 1; next }
    inside && /^esac/ { inside = 0; next }
    inside && /^  [a-z][a-z0-9|-]*\)/ {
      lab = $1; sub(/\).*/, "", lab); n = split(lab, alt, "|")
      for (i = 1; i <= n; i++) print alt[i]
    }
  ' "$1" | sort -u
}

# verb_check <skill-file> <step> <cmd> — a Command block that invokes a
# repository wrapper with a verb (scripts/aws|openshift/<x>.sh <verb>,
# harness/aws/e2e/run.sh <mode>) names a verb the wrapper dispatches. A
# wrapper with no dispatch block (verify.sh, preflight.sh, teardown.sh)
# takes no verb check. Variable verbs ("$ROLE", $mode) are left to Expect.
verb_check() {
  local f="$1" step="$2" cmd="$3" hit script verb verbs
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    script="${hit%% *}"; verb="${hit#* }"
    [ -f "$ROOT/$script" ] || { bad "${f#"$ROOT"/}: ${step#'### '} invokes $script, which does not exist"; continue; }
    case "$verb" in ''|-*|'$'*|'"'*) continue ;; esac
    verbs="$(script_verbs "$ROOT/$script")"
    [ -n "$verbs" ] || continue
    grep -qxF -- "$verb" <<<"$verbs" \
      || bad "${f#"$ROOT"/}: ${step#'### '} invokes '$script $verb', but $script dispatches only: $(tr '\n' ' ' <<<"$verbs")"
  done < <(grep -oE '(scripts/(aws|openshift)/[a-z-]+\.sh|harness/aws/e2e/run\.sh)( +[^ ;&|)]+)?' <<<"$cmd" | sed -E 's/ +/ /' || true)
}

# check_skill <dir> — one skills/<name>/SKILL.md against the contract
# guard_check <skill-file> — every Command block must pass the control
# guard (scripts/sop-control/guard.sh) in the mode its section declares:
# build for the procedure, teardown for a "### Teardown" section. A step
# the guard would block is a step the control model can never complete
# (#45 L1: an `aws ssm wait` without --region/--profile). Synthetic
# binding values: the blocks reference $AWS_REGION/$AWS_PROFILE literally.
guard_check() {
  local f="$1" blk step mode cmd out hook hd
  while IFS= read -r -d '' blk; do
    mode="${blk%%$'\n'*}"; blk="${blk#*$'\n'}"
    step="${blk%%$'\n'*}"; cmd="${blk#*$'\n'}"
    hook="$(jq -n --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')"
    # MCO_GUARD_LINT=raw-mutation (#80, ADR-0058): the guard also reports
    # a raw state-changing CLI call. Skills invoke the repository verb that
    # owns a change and keep only the judgment (Expect, Success read-back,
    # On failure); the scripts are the one home of the procedure.
    if ! out="$(MCO_GUARD_LINT=raw-mutation AWS_REGION=gate-region-1 AWS_PROFILE=gate-profile MCO_CONTROL_MODE="$mode" \
          bash "$ROOT/scripts/sop-control/guard.sh" <<<"$hook" 2>&1 >/dev/null)"; then
      while IFS= read -r line; do
        case "$line" in
          *"raw mutation:"*) bad "${f#"$ROOT"/}: ${step#'### '} ${line#control guard: }" ;;
          *) bad "${f#"$ROOT"/}: ${step#'### '} would be blocked by the control guard ($mode mode): ${line#control guard: }" ;;
        esac
      done <<<"$out"
    fi
    # The control model transcribes each indented block; an indented
    # here-doc terminator never closes (b90fb99), so no skill carries one.
    hd="$(grep -Ec '(^|[^<])<<([^<]|$)' <<<"$cmd" || true)"
    [ "$hd" = 0 ] || bad "${f#"$ROOT"/}: ${step#'### '} carries $hd here-document(s) (an indented terminator never closes; call the repository verb, or build input with jq -n)"
    verb_check "$f" "$step" "$cmd"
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

# check_internal_skill <dir> — one .agents/skills/<name>/SKILL.md against the
# internal contributor-skill contract (#65): these are workflow guides for
# human and agent contributors, not fleet SOPs, so the six-section / Step
# block contract of skills/mco-* does not apply.
check_internal_skill() {
  local dir="$1" name skill key fm_name fm_desc
  name="$(basename "$dir")"
  skill="$dir/SKILL.md"
  [ -f "$skill" ] || { bad ".agents/skills/$name: no SKILL.md"; return 0; }

  if ! awk 'NR == 1 { exit ($0 == "---" ? 0 : 1) }' "$skill"; then
    bad ".agents/skills/$name: malformed frontmatter (must open with a --- block)"
    return 0
  fi
  # Top-level frontmatter keys only (indented lines belong to metadata:).
  while IFS= read -r key; do
    case "$key" in
      name|description|metadata) ;;
      *) bad ".agents/skills/$name: frontmatter key '$key' not in {name, description, metadata}" ;;
    esac
  done < <(awk '
    NR == 1 { next }
    $0 == "---" { exit 0 }
    /^[A-Za-z][A-Za-z0-9_-]*:/ { print substr($0, 1, index($0, ":") - 1) }
  ' "$skill")

  fm_name="$(awk '/^---$/{n++; next} n==1 && /^name:/{sub(/^name:[[:space:]]*/,""); print; exit}' "$skill")"
  fm_desc="$(awk '/^---$/{n++; next} n==1 && /^description:/{sub(/^description:[[:space:]]*/,""); print; exit}' "$skill")"
  fm_desc="${fm_desc#\"}"; fm_desc="${fm_desc%\"}"
  [ "$fm_name" = "$name" ] \
    || bad ".agents/skills/$name: frontmatter name is '${fm_name:-<missing>}' (must equal the directory name)"
  [ -n "$fm_desc" ] || bad ".agents/skills/$name: frontmatter description is missing"
  if [ "${#fm_desc}" -gt 1024 ]; then
    bad ".agents/skills/$name: description is ${#fm_desc} chars (> 1024)"
  fi
  # metadata: with an indented `internal: true` beneath it
  awk '
    NR == 1 { next }
    $0 == "---" { exit }
    /^metadata:/ { inmeta = 1; next }
    /^[^[:space:]]/ { inmeta = 0 }
    inmeta && /^[[:space:]]+internal:[[:space:]]*true[[:space:]]*$/ { found = 1 }
    END { exit (found ? 0 : 1) }
  ' "$skill" || bad ".agents/skills/$name: frontmatter must carry 'metadata:' with 'internal: true'"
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

# sed extractions against scripts/lib.sh must yield a concrete value, never
# empty or an unexpanded ${VAR:-default} expression (#65 live finding: #54
# made QUORUM_NAMESPACE overridable and broke 41 literal sed extractions).
while IFS= read -r hit; do
  [ -n "$hit" ] || continue
  loc="${hit%%:*}"; rest="${hit#*:}"
  lineno="${rest%%:*}"; expr="${rest#*:}"
  probe="${expr//\$\{n\}/V0}"
  val="$(cd "$ROOT" && eval "$probe" 2>/dev/null || true)"
  if [ -z "$val" ] || [[ "$val" == *'$'* ]] || [[ "$val" == *'{'* ]] || [[ "$val" == *'}'* ]]; then
    bad "${loc#"$ROOT"/}:$lineno: scripts/lib.sh sed extraction yields '${val:-empty}' (unexpanded or empty): $expr"
  fi
done < <(grep -rnEo "sed -n ('[^']*'|\"(\\\\\"|[^\"])*\") scripts/lib\\.sh" "$SKILLS" || true)

# --- every skills/<dir> is a skill under contract --------------------------
# Optional arguments name the skills to check (a chunk converting a subset
# reads only its own findings); the wiring and portability checks below
# always cover the whole catalog.
for dir in "$SKILLS"/*/; do
  [ -d "$dir" ] || continue
  if [ $# -gt 0 ]; then
    case " $* " in *" $(basename "$dir") "*) ;; *) continue ;; esac
  fi
  check_skill "${dir%/}"
  case "$(basename "$dir")" in
    mco-*) guard_check "${dir%/}/SKILL.md" ;;
  esac
done

# --- every .agents/skills/<dir> is an internal skill under contract ----------
if [ -d "$AGENT_SKILLS" ]; then
  for dir in "$AGENT_SKILLS"/*/; do
    [ -d "$dir" ] || continue
    check_internal_skill "${dir%/}"
  done
fi

# --- discovery wiring: .claude/skills symlinks ------------------------------
# One relative symlink per skills/mco-* (-> ../../skills/<name>) and per
# .agents/skills/* (-> ../../.agents/skills/<name>); every entry in
# .claude/skills must be one of them (nothing dangles, nothing extra).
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
if [ -d "$AGENT_SKILLS" ]; then
  for dir in "$AGENT_SKILLS"/*/; do
    [ -d "$dir" ] || continue
    name="$(basename "$dir")"
    link="$DOTCLAUDE/$name"
    if [ ! -L "$link" ]; then
      bad "$name: no .claude/skills/$name symlink (Claude Code cannot discover the internal skill)"
    elif [ "$(readlink "$link")" != "../../.agents/skills/$name" ]; then
      bad "$name: .claude/skills/$name -> $(readlink "$link") (must be ../../.agents/skills/$name)"
    elif [ ! -e "$link" ]; then
      bad "$name: .claude/skills/$name dangles"
    fi
  done
fi
if [ -d "$DOTCLAUDE" ]; then
  for link in "$DOTCLAUDE"/*; do
    # Only wired entries are governed: symlinks and subdirectories. A
    # regular file (e.g. the README anchoring the directory) is not a
    # skill wiring and is left to Claude Code to ignore.
    [ -L "$link" ] || [ -d "$link" ] || continue
    name="$(basename "$link")"
    if [ -L "$link" ]; then
      case "$(readlink "$link")" in
        "../../skills/$name")
          case "$name" in
            mco-*) [ -d "$SKILLS/$name" ] \
                     || bad "$name: .claude/skills/$name has no skills/$name directory" ;;
            *) bad "$name: .claude/skills/$name points into skills/ but is not an mco-* skill" ;;
          esac ;;
        "../../.agents/skills/$name")
          [ -d "$AGENT_SKILLS/$name" ] \
            || bad "$name: .claude/skills/$name has no .agents/skills/$name directory" ;;
        *) bad "$name: .claude/skills/$name -> $(readlink "$link") (must be ../../skills/$name or ../../.agents/skills/$name)" ;;
      esac
    else
      bad "$name: .claude/skills/$name is a directory, not a symlink"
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

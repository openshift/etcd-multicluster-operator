#!/usr/bin/env bash
# Claude Code PreToolUse guard for interactive work in the superproject
# (wired by .claude/settings.json). Reads the hook JSON on stdin and exits 2
# (message on stderr) when a tool call would
#   - hand-edit a site binding (*site.env) or a .env / .env.* file — the
#     *.example templates stay editable,
#   - hand-edit a generated file under member-operator/ (zz_generated.*,
#     config/crd/bases/*, config/rbac/role.yaml, PROJECT) or control-operator/
#     (the same, plus vendor/**) — regenerate with `make manifests generate`
#     (and `go mod vendor` in control-operator) instead,
#   - run `git push` (publishing is the human's closeout step), or
#   - read a *site.env file through the shell (cat/head/tail/less/source/.
#     or a redirect; site.env.example is fine).
# Everything else — make, bash, git status/diff/add/commit, grep — is allowed.
#
# scripts/sop-control/guard.sh owns `sop-control` runs: when
# MCO_CONTROL_MODE is set this guard stands down immediately.
#
# A guardrail against accidents, not a security boundary: it matches the
# common spellings of each action. Malformed input fails closed.
#
# Self-test: scripts/sop-control/guard-test.sh (the claude-repo-guard section).
set -uo pipefail

if [ -n "${MCO_CONTROL_MODE:-}" ]; then
  exit 0
fi

block() { echo "claude-repo-guard: $*" >&2; exit 2; }

command -v jq >/dev/null 2>&1 || block "jq is required to evaluate hook input (failing closed)"
input="$(cat)" || block "could not read hook input (failing closed)"
printf '%s' "$input" | jq -e 'type == "object"' >/dev/null 2>&1 \
  || block "hook input is not a JSON object (failing closed)"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty')" \
  || block "could not read tool_name (failing closed)"

# rel_path <path> — path relative to the repo root, "." and ".." resolved
# lexically; outside paths come back starting with "../".
rel_path() {
  local p="$1"
  [[ "$p" == /* ]] || p="$root/$p"
  realpath -m --relative-to="$root" -- "$p"
}

check_file() {
  local raw="$1" rel base sub
  [ -n "$raw" ] || return 0
  rel="$(rel_path "$raw")" || block "could not normalize path: $raw (failing closed)"
  base="${rel##*/}"

  case "$base" in
    *.example) ;;
    *site.env|.env|.env.*)
      block "refusing to modify an environment/site binding file: $rel" ;;
  esac

  case "$rel" in
    member-operator/*) sub="${rel#member-operator/}" ;;
    control-operator/*) sub="${rel#control-operator/}" ;;
    *) return 0 ;;
  esac

  # api/*/ and api/*/*/ are both listed deliberately: they document intent.
  # shellcheck disable=SC2221,SC2222
  case "$sub" in
    api/*/zz_generated.*.go|api/*/*/zz_generated.*.go|zz_generated.*|*/zz_generated.*|\
    config/crd/bases/*|config/rbac/role.yaml|PROJECT)
      block "generated file $rel — run 'make manifests generate' in ${rel%%/*} instead of hand-editing" ;;
  esac
  case "$rel" in
    control-operator/vendor/*)
      block "vendored file $rel — run 'go mod vendor' in control-operator instead of hand-editing" ;;
  esac
}

case "$tool" in
  Edit|Write|MultiEdit|NotebookEdit)
    path="$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty')" \
      || block "could not read tool_input path (failing closed)"
    check_file "$path"
    ;;
  Bash)
    cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty')" \
      || block "could not read tool_input.command (failing closed)"

    # git [-C dir] [-c k=v] [--opt] push
    git_push='(^|[;&|(`[:space:]])git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|--[^[:space:]]+))*[[:space:]]+push([[:space:]]|$|[;&|)])'
    # Quoted bodies are blanked first, so a commit message that names the
    # command is text, not an invocation — unless a shell -c string is in
    # play (its quoted body IS the command), when the raw text is tested.
    blanked="$(printf '%s' "$cmd" | sed -E "s/\"[^\"]*\"/\"\"/g; s/'[^']*'/''/g")" \
      || block "could not parse the command (failing closed)"
    shell_c='(^|[;&|(`[:space:]])(ba|z|da)?sh[[:space:]]+(-[A-Za-z]+[[:space:]]+)*-[A-Za-z]*c([[:space:]]|$)'
    push_view="$blanked"
    if [[ "$cmd" =~ $shell_c ]]; then push_view="${cmd//[\"\']/ }"; fi
    if [[ "$push_view" =~ $git_push ]]; then
      block "git push is reserved for the human closeout; commit locally and stop"
    fi

    # A reader verb (same simple command) before a site.env path, or a shell
    # redirect from one. The *.example template is not a binding: drop it first.
    stripped="${cmd//site.env.example/}"
    read_verbs='(cat|head|tail|less|source|\.)'
    site_read="(^|[;&|(\`[:space:]])${read_verbs}[[:space:]]+[^;&|]*site\\.env|<[[:space:]]*[^[:space:];&|]*site\\.env"
    if [[ "$stripped" =~ $site_read ]]; then
      block "reading a site.env file is not allowed; ask the human for the values you need"
    fi
    ;;
esac

exit 0

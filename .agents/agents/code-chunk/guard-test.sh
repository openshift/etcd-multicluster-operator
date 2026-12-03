#!/usr/bin/env bash
# Table test for .agents/agents/code-chunk/guard.sh: every case is fed to the
# guard as hook JSON and the exit code is asserted (0 allow, 2 block).
#   bash .agents/agents/code-chunk/guard-test.sh
# Runs in `make lint`; bash + jq only. Site-like names here are synthetic.
set -uo pipefail

GUARD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/guard.sh"
pass=0; fail=0

# check <allow|block> <label> <hook-json>
check() {
  local want="$1" label="$2" payload="$3" rc
  bash "$GUARD" <<<"$payload" >/dev/null 2>&1
  rc=$?
  if { [ "$want" = allow ] && [ "$rc" -eq 0 ]; } || { [ "$want" = block ] && [ "$rc" -eq 2 ]; }; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'code-chunk guard-test: FAIL want %s, got rc=%s: %s\n' "$want" "$rc" "$label" >&2
  fi
}
cmd()  { check "$1" "Bash: $2" "$(jq -nc --arg c "$2" '{tool_name:"Bash",tool_input:{command:$c}}')"; }
file() { check "$1" "$2 $3" "$(jq -nc --arg t "$2" --arg p "$3" '{tool_name:$t,tool_input:{file_path:$p}}')"; }

# --- allowed: the normal chunk loop
cmd allow 'make gates'
cmd allow 'make -C control-operator manifests generate'
cmd allow 'go mod vendor'
cmd allow 'git status --short && git diff --stat'
cmd allow 'git add -A && git -c commit.gpgsign=false commit -m "feat: x"'
cmd allow 'grep -rn "kubectl" docs/ | head -5'
cmd allow 'bash harness/skills-gate.sh'
cmd allow 'cat scripts/aws/site.env.example'
cmd allow 'git commit -m "docs: kubectl and git push; site.env notes"'
cmd allow 'echo aws; ls'
file allow Edit 'scripts/aws/site.env.example'
file allow Write 'docs/adr/0051-example.md'
file allow Read 'AGENTS.md'

# --- blocked: publishing and remotes
cmd block 'git push'
cmd block 'git push origin HEAD'
cmd block 'git -C member-operator push'
cmd block 'git -c core.x=1 push --force'
cmd block 'git status && git push'
cmd block 'git remote add x y'
cmd block 'git remote -v'

# --- blocked: live cloud / cluster CLIs and nested claude
cmd block 'aws sts get-caller-identity'
cmd block 'rosa list clusters'
cmd block 'eksctl get cluster'
cmd block 'kubectl get pods'
cmd block 'oc whoami'
cmd block 'helm list'
cmd block 'make gates; kubectl get nodes'
cmd block 'FOO=1 sudo aws s3 ls'
cmd block 'echo hi | claude -p hi'
cmd block 'if true; then oc get nodes; fi'

# --- blocked: site bindings and .env files, read or write
cmd block 'cat scripts/aws/site.env'
cmd block 'source scripts/openshift/site.env'
cmd block 'head -3 "scripts/aws/site.env"'
cmd block 'grep FLEET scripts/aws/site.env'
cmd block 'cp scripts/aws/site.env.example scripts/aws/site.env'
cmd block 'cat < scripts/aws/site.env'
cmd block 'cat .env'
cmd block 'cat .env.local'
cmd block 'echo X=1 >> .env'
file block Edit 'scripts/aws/site.env'
file block Write '.env'
file block Read 'scripts/openshift/site.env'
file block MultiEdit 'config/.env.production'

# --- fail closed
check block 'malformed input' 'not json'
check block 'non-object input' '[1,2]'

printf 'code-chunk guard-test: %d/%d cases pass\n' "$pass" "$((pass + fail))"
[ "$fail" -eq 0 ] || exit 1

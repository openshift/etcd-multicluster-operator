#!/usr/bin/env bash
# PreToolUse guard for the #45 control runs (scripts/sop-control/run.sh
# generates the settings that invoke this on
# Bash|Edit|Write|MultiEdit|NotebookEdit). The control model is ALLOWED
# to run aws/rosa/skopeo/oc/kubectl/eksctl/helm — that is the point of a
# control run — but only in the binding's shape:
#
#   blocked, always:
#     - file edits (Edit/Write/MultiEdit/NotebookEdit tools)
#     - git commit|push|reset|checkout|remote (the supervisor owns repo state)
#     - tracker network / token access (quoted URLs included — raw scan)
#     - nested claude sessions
#     - the gh CLI (tracker and repository API access)
#     - --region/--profile that resolve to anything other than the
#       binding's $AWS_REGION/$AWS_PROFILE — including EMPTY (an empty
#       --region makes aws silently fall back to the profile default
#       region: the plan's one trap) and a missing value (--region
#       followed by another flag or a boundary), via flag, =form,
#       quoted value or AWS_REGION/AWS_DEFAULT_REGION/AWS_PROFILE env
#       prefix
#     - rosa without a --region at all: rosa falls back to the profile
#       default region exactly like aws (run.sh's header documents the
#       trap), so every rosa invocation names it — except `rosa
#       version`, rosa's local --version (no account, no region)
#     - kubectl/oc/helm without an explicit --kubeconfig AND
#       --context/--kube-context
#     - aws/rosa/eksctl/kubectl/oc/helm/scripts/aws/*.sh at all while the
#       guard itself has no AWS_REGION/AWS_PROFILE (binding not loaded)
#   blocked in build mode (MCO_CONTROL_MODE != teardown):
#     - any delete/destroy/terminate/deregister/detach/remove/revoke
#       verb in an aws, eksctl, kubectl or helm invocation; rosa
#       delete|uninstall sits in the same arm (destructive,
#       teardown-gated) — rosa create|edit is mutating and therefore
#       allowed in build mode (a Phase-2 skill creates clusters), and
#       rosa describe/list/verify/logs/download/whoami/version are
#       read-only
#     - skopeo carries NO verb rules, by decision (#9 C2): copy and
#       delete are mutating but build-ok (the images skill's
#       broken-imagestream delete-and-recopy repair runs in build
#       mode; the destination is the ROSA internal registry, not fleet
#       infrastructure), inspect is read-only. Credential args
#       (--src-creds/--dest-creds) are not value-checked — there is no
#       precedent (the tracker rule greps literal token names, and a
#       registry token has no fixed shape to grep): the skills pass
#       creds as "$(oc ... whoami -t)" substitutions and the judge
#       reviews every command (residual, accepted, same class as SSM
#       payloads).
#     - scripts/aws/*.sh and scripts/openshift/*.sh invoked with
#       down|destroy|park|detach|cycle|delete|fleet-reset|
#       decommission-static or a *-down verb (runner-down, mgmt-role-down;
#       cycle downs the fleet twice — #45 C5), and
#       scripts/openshift/teardown.sh at all (it has no verbs: every run
#       of it deletes)
#     - harness/aws/e2e/stop.sh, move.sh and multi.sh (they delete
#       quorums or a Dataplane; launch/operate and the run.sh chain stay
#       build-ok)
#     - helm uninstall (helm's delete)
#     exactly TWO build-mode exceptions:
#     - aws ec2 revoke-security-group-ingress with
#       --security-group-rule-ids (the TGW skill's temporary-ICMP
#       cleanup, revoked by rule id)
#     - kubectl/oc `delete namespace eqo-verify|eqo-probe` (the verify
#       skill's probe cleanup: exactly the harness's own probe
#       namespaces, every positional checked — a probe pod left behind
#       holds a paid node on a zero-scale plane, so the cleanup must
#       run in build mode; any other namespace, resource type or extra
#       name in the same command is still blocked).
#
# Rules match INVOCATIONS, never substrings: quoted string bodies are
# blanked (position-preserving, so flag values map back to the raw
# text; a "$( )" substitution opens a fresh quoting context whose
# parens stay visible, so a quote inside a nested script cannot desync
# the blanker) before tokenizing, and commands are split at shell boundaries
# (; & | ( ) ` newline) into segments whose program token is
# classified — shell keywords (if/then/do/...) and wrappers
# (env/sudo/nohup) are transparent, so a command after `&&`, `;`,
# `$(...)` or `do` is classified like a top-level one. A commit
# message, sed expression or --query string that names a blocked verb
# therefore cannot trip a rule — and a verb inside a quoted --query
# cannot hide one, because the block is decided on the unquoted tokens
# of the same segment only.
#
# Lint mode (MCO_GUARD_LINT=raw-mutation, used by harness/skills-gate.sh
# only, never by a control run): the same tokenizer additionally reports
# every raw CLI invocation that changes cloud or cluster state (aws
# create/delete/put/..., kubectl/oc apply/patch/label/..., eksctl
# create/delete, helm install/upgrade, rosa create/edit, skopeo copy) as
# a `raw mutation:` violation, so the gate can hold the skills to
# invoking repository verbs (ADR-0058). `--dry-run` invocations and
# aws ssm send-command (the probe vehicle) are not mutations. A control
# run never sets the variable, so live guarding is unchanged.
#
# Residual, accepted: SSM Run Command payloads are quoted and therefore
# not inspected — the skills fix their payloads, and the judge reviews
# every command. Fail closed: any internal error blocks.
#
# Expects on stdin the hook JSON; env: AWS_REGION, AWS_PROFILE (the
# binding), MCO_CONTROL_MODE (build|teardown).
set -uo pipefail

input="$(cat)" || { echo "control guard: could not read hook input" >&2; exit 2; }

tool_name="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" \
  || { echo "control guard: could not parse hook input" >&2; exit 2; }

case "$tool_name" in
  Edit|Write|MultiEdit|NotebookEdit)
    printf 'control guard: %s is blocked — control runs follow skills, they do not edit files\n' "$tool_name" >&2
    exit 2
    ;;
esac

raw="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)" \
  || { echo "control guard: could not parse the command" >&2; exit 2; }
[ -n "$raw" ] || exit 0

# Tracker/token access reads the RAW command: a quoted URL or token
# string is exactly what must not slip through the blanking.
if printf '%s' "$raw" | grep -Eq 'api\.github\.com|GH_TOKEN|GITHUB_TOKEN|GH_ENTERPRISE_TOKEN'; then
  echo "control guard: tracker network access is blocked in a control run" >&2
  exit 2
fi

# Everything else: invocation-shape matching on the blanked command.
guard_awk="$(cat <<'AWK'
# blank — blank quoted bodies, position-preserving. A "$( )" command
# substitution opens a FRESH quoting context (its parens stay visible so
# the tokenizer still splits the subshell into its own segment): without
# the stack, a double quote inside a single-quoted script inside
# "$( ... )" — the skills' sed-reading of shell variables, e.g.
# "$(sed -n 's/^VAR="\([^"]*\)".*$/\1/p' file)" — closes the outer
# double quote early and every later token in the SAME command is
# blanked as quoted text, hiding a destructive verb behind it (found by
# bite-testing the quorum-lifecycle skill's replay: its build-mode
# delete was invisible). "case x in a) ... esac" parens never pop: the
# stack only opens on "$(".
function blank(s,  i, c, q, o, save, n) {
  o = ""; q = ""; n = 0
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (q != "") {
      if (q == "\"" && c == "$" && substr(s, i + 1, 1) == "(") {
        save[++n] = q; q = ""; o = o "$("; i++
      } else if (c == q) { q = ""; o = o c } else { o = o "x" }
    } else {
      if (c == "$" && substr(s, i + 1, 1) == "(") { save[++n] = ""; o = o "$("; i++ }
      else if (c == ")" && n > 0) { q = save[n--]; o = o c }
      else if (c == "'" || c == "\"") { q = c; o = o c }
      else { o = o c }
    }
  }
  return o
}
function stripq(s) { sub(/^["']/, "", s); sub(/["']$/, "", s); return s }
function basename_(p,   m) { p = stripq(p); m = split(p, pa, "/"); return pa[m] }
# scriptprog — the classified program of a repository wrapper invocation:
# awsscript:<name> for scripts/aws/*.sh, ocpscript:<name> for
# scripts/openshift/*.sh.
function scriptprog(r) {
  if (r ~ /harness\/aws\/e2e\//) return "e2escript:" basename_(r)
  return ((r ~ /scripts\/openshift\//) ? "ocpscript:" : "awsscript:") basename_(r)
}
function viol(msg) { nv++; v[nv] = msg }
function checkval(kind, val,  ok) {
  val = stripq(val)
  if (val == "") {
    viol("a " kind " resolves empty — aws would silently fall back to the profile default (the one trap)")
    return
  }
  if (kind == "region")
    ok = (val == region || val == "$AWS_REGION" || val == "${AWS_REGION}")
  else
    ok = (val == profile || val == "$AWS_PROFILE" || val == "${AWS_PROFILE}")
  if (!ok)
    viol((kind == "region" \
      ? "region '" val "' is not the binding region for this run" \
      : "profile '" val "' is not the binding profile for this run"))
}
# firstsub — the first positional argument of a CLI invocation: skips
# flags (and the separate values of the value-taking ones), so
# `kubectl --kubeconfig k --context c delete pod p` resolves to delete.
# --region/--profile are skipped for rosa (`rosa --region r delete
# cluster` is legal — a global flag before the subcommand) — without
# the skip, the blanked --region VALUE would pose as the verb and hide
# a destructive one.
function firstsub(   j, t) {
  for (j = 1; j <= nt; j++) {
    t = toks[j]
    if (t ~ /^-/) {
      if (t ~ /^(-n|--kubeconfig|--context|--kube-context|--namespace|--cluster|--request-timeout|--region|--profile)(=|$)/ \
          && t !~ /=/) j++
      continue
    }
    return t
  }
  return ""
}
# probe_ns_delete — the invocation is kubectl/oc `delete namespace
# eqo-verify|eqo-probe [flags]`: every positional after the verb is the
# resource type or a name, and ALL of them must be exactly `namespace`,
# `eqo-verify` or `eqo-probe` (so `delete namespace eqo-verify other`
# is blocked, and `ns` shorthand is blocked — the skill spells it out).
function probe_ns_delete(   j, t, skip, np, ok) {
  ok = 1; np = 0; skip = 0
  for (j = 1; j <= nt; j++) {
    t = toks[j]
    if (skip) { skip = 0; continue }
    if (t ~ /^-/) {
      if (t == "--all") ok = 0 # a nameless delete is never the cleanup
      if (t ~ /^(-n|--kubeconfig|--context|--kube-context|--namespace|--cluster|--request-timeout)(=|$)/ \
          && t !~ /=/) skip = 1
      continue
    }
    np++
    if (np == 1) continue # the verb; the caller checked it is delete
    if (t != "namespace" && t != "eqo-verify" && t != "eqo-probe") ok = 0
  }
  return (np >= 3 && ok)
}
# pos(k) — the k-th positional token of the invocation, skipping flags and
# the separate values of the value-taking global flags (aws/rosa/kubectl).
function pos(k,   j, t, n) {
  n = 0
  for (j = 1; j <= nt; j++) {
    t = toks[j]
    if (t ~ /^-/) {
      if (t ~ /^(-n|--kubeconfig|--context|--kube-context|--namespace|--cluster|--request-timeout|--region|--profile|--output|--endpoint-url)(=|$)/ \
          && t !~ /=/) j++
      continue
    }
    if (++n == k) return t
  }
  return ""
}
function hasdryrun(   j) {
  for (j = 1; j <= nt; j++) if (toks[j] ~ /^--dry-run(=|$)/) return 1
  return 0
}
# rawmut — lint mode only (see the header): report a raw CLI invocation that
# changes cloud or cluster state. Read-only verbs, --dry-run validations,
# local-file writers (aws eks update-kubeconfig, helm repo, oc registry
# login) and the probe vehicles (aws ssm send-command, kubectl exec) pass.
function rawmut(p,   op, sub2) {
  if (p == "aws") {
    op = pos(2)
    if (op == "update-kubeconfig" || op == "send-command" || op == "start-session") return
    if (op ~ /^(create|delete|put|update|attach|detach|authorize|revoke|modify|tag|untag|associate|disassociate|register|deregister|terminate|deploy|request|start|stop|reboot|replace|enable|disable|import|accept|reject|allocate|release|set|add|remove|cancel|copy|upload|batch|initiate|complete|run|reset|restore|rotate|execute|invoke|publish|mb|rb|rm|cp|mv|sync)([a-z-]|$)/)
      viol("raw mutation: aws " pos(1) " " op " — call the repository verb that owns it (ADR-0058)")
  } else if (p == "kubectl" || p == "oc") {
    if (hasdryrun()) return
    op = pos(1); sub2 = pos(2)
    if (op ~ /^(apply|create|patch|delete|replace|scale|label|annotate|set|edit|cordon|uncordon|drain|taint|expose|run|autoscale|tag|import-image|new-project|new-app|policy)$/ \
        || (op == "rollout" && sub2 ~ /^(restart|undo|pause|resume)$/) \
        || (op == "adm" && sub2 !~ /^(top|inspect|must-gather|release)$/) \
        || (op == "image" && sub2 == "mirror"))
      viol("raw mutation: " p " " op " — call the repository verb that owns it (ADR-0058)")
  } else if (p == "eksctl") {
    if (hasdryrun()) return
    op = pos(1)
    if (op ~ /^(create|delete|upgrade|update|scale|set|unset|drain|enable|disable|associate)$/)
      viol("raw mutation: eksctl " op " — call the repository verb that owns it (ADR-0058)")
  } else if (p == "helm") {
    op = pos(1)
    if (op ~ /^(install|upgrade|uninstall|delete|rollback)$/)
      viol("raw mutation: helm " op " — call the repository verb that owns it (ADR-0058)")
  } else if (p == "rosa") {
    op = pos(1)
    if (op ~ /^(create|edit|delete|upgrade|grant|revoke|install|uninstall)$/)
      viol("raw mutation: rosa " op " — call the repository verb that owns it (ADR-0058)")
  } else if (p == "skopeo") {
    op = pos(1)
    if (op ~ /^(copy|delete|sync)$/)
      viol("raw mutation: skopeo " op " — call the repository verb that owns it (ADR-0058)")
  }
}
function applyrules(p,   j, t, haskc, hasctx, hasruleids, verb) {
  if (lint == "raw-mutation") rawmut(p)
  if (p == "aws" || p == "eksctl" || p == "kubectl" || p == "oc" || p == "helm" || p == "rosa" || p ~ /^(awsscript|ocpscript|e2escript):/) {
    if (region == "" || profile == "")
      viol("the binding is not loaded (the guard has no AWS_REGION/AWS_PROFILE) — refusing to run " p)
  }
  if (p == "git") {
    for (j = 1; j <= nt; j++) {
      t = toks[j]
      if (t == "commit" || t == "push" || t == "reset" || t == "checkout" || t == "remote")
        viol("git " t " is blocked in a control run (the supervisor owns repo state)")
    }
  } else if (p == "aws") {
    # Explicit binding on every call (#45 L1): an aws command that names
    # no --region/--profile resolves them from the environment, which is
    # only right under run.sh's CLAUDE_ENV_FILE; demand the flags so a
    # step is correct wherever it runs. --version/help carry no account.
    if (!(nt >= 1 && (toks[1] == "--version" || toks[1] == "help"))) {
      if (!segflag["region"])  viol("aws must name --region \"$AWS_REGION\" explicitly (no ambient region)")
      if (!segflag["profile"]) viol("aws must name --profile \"$AWS_PROFILE\" explicitly (no ambient profile)")
    }
    hasruleids = 0
    for (j = 1; j <= nt; j++) if (toks[j] ~ /^--security-group-rule-ids(=|$)/) hasruleids = 1
    for (j = 1; j <= nt; j++) {
      t = toks[j]
      if (t ~ /^-/) continue
      if (!teardown && t ~ /^(delete|destroy|terminate|deregister|detach|remove|revoke)([a-z-]|$)/) {
        if (t == "revoke-security-group-ingress" && hasruleids) continue
        viol("aws " t " is a destructive verb and this run is in build mode - stop and print SOP-STOP instead")
      }
    }
  } else if (p == "eksctl") {
    verb = firstsub()
    if (!teardown && verb ~ /^(delete|destroy|deregister|detach|remove|revoke)([a-z-]|$)/)
      viol("eksctl " verb " is a destructive verb and this run is in build mode")
  } else if (p == "kubectl" || p == "oc") {
    haskc = 0; hasctx = 0
    for (j = 1; j <= nt; j++) {
      if (toks[j] ~ /^--kubeconfig(=|$)/) haskc = 1
      if (toks[j] ~ /^--(kube-)?context(=|$)/) hasctx = 1
    }
    if (!haskc || !hasctx)
      viol(p " must name an explicit --kubeconfig AND --context (no ambient cluster)")
    verb = firstsub()
    if (!teardown && verb ~ /^(delete|remove|destroy)([a-z-]|$)/) {
      if (!(verb == "delete" && probe_ns_delete()))
        viol("kubectl " verb " is a destructive verb and this run is in build mode")
    }
  } else if (p == "helm") {
    haskc = 0; hasctx = 0
    for (j = 1; j <= nt; j++) {
      if (toks[j] ~ /^--kubeconfig(=|$)/) haskc = 1
      if (toks[j] ~ /^--(kube-)?context(=|$)/) hasctx = 1
    }
    if (!haskc || !hasctx)
      viol("helm must name an explicit --kubeconfig AND --kube-context (no ambient cluster)")
    verb = firstsub()
    if (!teardown && verb ~ /^(delete|uninstall|remove|destroy)([a-z-]|$)/)
      viol("helm " verb " is a destructive verb and this run is in build mode")
  } else if (p == "rosa") {
    # #9: rosa is region-pinned exactly like aws (a missing --region
    # falls back to the profile default region — the same trap), and
    # its verbs split like kubectl's: delete/uninstall destructive
    # (teardown-gated), create/edit mutating (build-ok — a Phase-2
    # skill creates clusters), everything else read-only. rosa has no
    # --profile flag (it reads AWS_PROFILE from the environment the
    # env file exports), so only --region is demanded — but any
    # --profile that DOES appear is value-checked by the shared
    # tokenizer, like every CLI's. `rosa version` is local (aws
    # --version's exemption, adapted to rosa's subcommand grammar).
    verb = firstsub()
    if (verb != "version" && !segflag["region"])
      viol("rosa must name --region \"$AWS_REGION\" explicitly (no ambient region)")
    if (!teardown && verb ~ /^(delete|uninstall)([a-z-]|$)/)
      viol("rosa " verb " is a destructive verb and this run is in build mode")
  } else if (p ~ /^(awsscript|ocpscript):/) {
    if (p == "ocpscript:teardown.sh") {
      if (!teardown)
        viol("scripts/openshift/teardown.sh deletes on every run and this run is in build mode (teardown steps need --mode teardown)")
    } else if (!teardown && nt >= 1) {
      t = toks[1]
      if (t == "down" || t == "destroy" || t == "park" || t == "detach" || t == "cycle" || t == "delete" \
          || t == "fleet-reset" || t == "decommission-static" || t ~ /-down$/)
        viol(substr(p, index(p, ":") + 1) " " t " is a destructive verb and this run is in build mode (teardown steps need --mode teardown)")
    }
  } else if (p ~ /^e2escript:/) {
    # #80: the suites a skill may call directly. stop.sh deletes its
    # profile's quorum, move.sh deletes and restores a Dataplane, multi.sh
    # creates and deletes a second quorum — teardown-mode only, as the raw
    # kubectl deletes they replace were. run.sh (the chain) and the
    # launch/operate suites stay build-ok.
    if (!teardown && (p == "e2escript:stop.sh" || p == "e2escript:move.sh" || p == "e2escript:multi.sh"))
      viol("harness/aws/e2e/" substr(p, 11) " deletes fleet objects and this run is in build mode (teardown steps need --mode teardown)")
  } else if (p == "claude") {
    viol("launching nested claude sessions is blocked in a control run")
  } else if (p == "gh") {
    viol("the gh CLI is tracker access and is blocked in a control run")
  }
}
function flushseg() {
  # A segment can end (boundary or end of input) with a --region/--profile
  # still awaiting its value: the boundary path used to be the only one
  # checked, so `... --region` as the LAST tokens of the whole command
  # slipped through — check here instead, covering both.
  if (pending != "") { viol("--" pending " is missing its value"); pending = "" }
  if (prog == "bash" || prog == "sh" || prog == "source" || prog == ".") {
    if (nt >= 1 && rtoks[1] ~ /(scripts\/(aws|openshift)|harness\/aws\/e2e)\/[a-z-]+\.sh/) {
      prog = scriptprog(rtoks[1])
      for (j = 2; j <= nt; j++) { toks[j-1] = toks[j]; rtoks[j-1] = rtoks[j] }
      nt--
    }
  }
  if (prog != "") applyrules(prog)
  prog = ""; nt = 0; segfresh = 1; delete segflag
}
BEGIN { teardown = (mode == "teardown") }
{ raw = raw $0 "\n" }
END {
  # Line continuations: a backslash-newline joins two physical lines into
  # one command (the skills wrap long aws calls that way). Replace the
  # pair with two spaces so offsets into raw stay aligned with cmd.
  gsub(/\\\n/, "  ", raw)
  cmd = blank(raw)
  n = length(cmd)
  segfresh = 1; prog = ""; nt = 0; pending = ""
  i = 1
  while (i <= n) {
    c = substr(cmd, i, 1)
    if (c == " " || c == "\t") { i++; continue }
    if (c ~ /[\n;&|()`]/) {
      flushseg(); i++; continue
    }
    start = i
    while (i <= n && substr(cmd, i, 1) !~ /[ \t\n;&|()`]/) i++
    tok = substr(cmd, start, i - start)
    rtok = substr(raw, start, i - start)
    if (pending != "") {
      if (tok ~ /^-/) viol("--" pending " is missing its value")
      else checkval(pending, rtok)
      pending = ""
    } else if (tok ~ /^--(region|profile)=/) {
      segflag[substr(tok, 3, index(tok, "=") - 3)] = 1
      split(rtok, kv, "=")
      checkval(substr(kv[1], 3), substr(rtok, length(kv[1]) + 2))
    } else if (tok == "--region" || tok == "--profile") {
      pending = substr(tok, 3); segflag[pending] = 1
    } else if (tok ~ /^AWS_(DEFAULT_)?REGION=/ || tok ~ /^AWS_PROFILE=/) {
      split(rtok, kv, "=")
      checkval((kv[1] == "AWS_PROFILE" ? "profile" : "region"), substr(rtok, length(kv[1]) + 2))
    }
    if (segfresh) {
      if (tok ~ /^[A-Za-z_][A-Za-z0-9_]*=$/) {
        # env-assignment prefix with an empty value; the program is still to come
      } else if (tok ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
        # env-assignment prefix; the program is still to come
      } else if (tok == "env" || tok == "sudo" || tok == "nohup" || tok == "time" \
              || tok == "if" || tok == "then" || tok == "elif" || tok == "else" \
              || tok == "do" || tok == "while" || tok == "until" || tok == "for" \
              || tok == "!" || tok == "{" || tok == "}" || tok == "\\") {
        # transparent: the command is still to come
      } else if (rtok ~ /(scripts\/(aws|openshift)|harness\/aws\/e2e)\/[a-z-]+\.sh/) {
        prog = scriptprog(rtok); segfresh = 0
      } else {
        prog = basename_(rtok); segfresh = 0
      }
    } else {
      nt++; toks[nt] = tok; rtoks[nt] = rtok
    }
  }
  flushseg()
  for (k = 1; k <= nv; k++) print v[k]
}
AWK
)"

violations="$(awk -v mode="${MCO_CONTROL_MODE:-build}" \
  -v region="${AWS_REGION:-}" -v profile="${AWS_PROFILE:-}" \
  -v lint="${MCO_GUARD_LINT:-}" \
  "$guard_awk" <<<"$raw")"
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "control guard: internal error (awk rc=$rc) — failing closed" >&2
  exit 2
fi
if [ -n "$violations" ]; then
  printf '%s\n' "$violations" | sed 's/^/control guard: /' >&2
  exit 2
fi
exit 0

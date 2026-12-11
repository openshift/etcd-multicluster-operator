#!/usr/bin/env bash
# Meta-test (#1): prove that a failing suite cannot report green, by
# making one fail on purpose and asserting on make's exit code — never
# on grepped output. Tier A is synthetic and needs no clusters:
#   4a  a script exiting non-zero fails a make target
#   4b  the same script piped into tail -1 in a recipe STILL fails the
#       target — the M10 masking shape, closed by the Makefile's
#       SHELL/.SHELLFLAGS. The throwaway makefile carries the repo
#       Makefile's actual flag lines, so this test fails if those lines
#       disappear from the repo.
#   4c  a failing assert() inside a real suite lib exits non-zero
#       through finish()
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

failures=0

# expect_fail <description> <command...> — the command must exit
# non-zero; anything else is a masking regression
expect_fail() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'FAIL  %s (command unexpectedly succeeded)\n' "$desc"
    failures=$((failures + 1))
  else
    printf 'PASS  %s\n' "$desc"
  fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

printf 'fails() { return 7; }\nfails\n' > "$WORK/fail.sh"

# --- 4a: a script exiting non-zero fails the make target ---------------
printf 'bad:\n\t@bash %s/fail.sh\n' "$WORK" > "$WORK/Makefile"
expect_fail "4a: a script exiting non-zero fails the make target" \
  make -C "$WORK" bad

# --- 4b: the same script piped into tail -1 still fails the target ------
{
  grep -E '^(SHELL|\.SHELLFLAGS)[[:space:]]*:?=' "$ROOT/Makefile" || true
  printf 'bad:\n\t@bash %s/fail.sh | tail -1\n' "$WORK"
} > "$WORK/Makefile"
expect_fail "4b: the same script piped into tail -1 still fails the target" \
  make -C "$WORK" bad

# --- 4c: a failing assert() exits non-zero through finish() -------------
expect_fail "4c: a failing assert() exits non-zero through finish()" \
  bash -c '
    cd "$1"
    source "$1/harness/e2e/lib.sh"
    dump_artifacts() { :; } # Tier A is cluster-free: keep the exit
                            # attributable to the assertion count alone
    assert "deliberately failing assertion (meta-test 4c)" false
    finish
  ' _ "$ROOT"

# --- 4d: both control-identity RBAC surfaces carry the same probe grants ------
# #59, ADR-0052: operational availability probing reads one member-operator
# Deployment and lists the webhook Service's EndpointSlices. AWS EKS binds
# member-operator/config/rbac/control_role.yaml (scripts/aws/sts.sh); kind
# and ROSA bind kind/manifests/dp-rbac.yaml (scripts/kind/deploy.sh,
# scripts/openshift/deploy.sh). The two surfaces must carry the exact same
# narrow grants, or the probe works on one fleet shape and is forbidden on
# another. Tier A needs no clusters: it compares the committed YAML.
probe_grants() { # <rbac-file> — the apps + discovery.k8s.io rules, one
  # "<group>|<resource>|<resourceName-or-*>|<verb>" line each, sorted: the
  # canonical form compared across the two files
  awk '
    function flush() {
      if (grp != "apps" && grp != "discovery.k8s.io") { grp = ""; return }
      gsub(/[\[\]" ]/, "", res); gsub(/[\[\]" ]/, "", nam); gsub(/[\[\]" ]/, "", ver)
      ns = split(res, sr, /[ ]*,[ ]*/)
      nv = split(ver, vv, /[ ]*,[ ]*/)
      nn = split(nam, nr, /[ ]*,[ ]*/)
      for (i = 1; i <= ns; i++)
        for (j = 1; j <= nv; j++)
          if (nn == 0) printf "%s|%s|-|%s\n", grp, sr[i], vv[j]
          else for (k = 1; k <= nn; k++) printf "%s|%s|%s|%s\n", grp, sr[i], nr[k], vv[j]
      grp = ""
    }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*- apiGroups:/ {
      flush()
      grp = $0; sub(/.*apiGroups:[[:space:]]*/, "", grp); gsub(/[\[\]"]/, "", grp)
      res = nam = ver = ""
      next
    }
    grp != "" && /[[:space:]]resources:/ { res = $0; sub(/.*resources:[[:space:]]*/, "", res); next }
    grp != "" && /[[:space:]]resourceNames:/ { nam = $0; sub(/.*resourceNames:[[:space:]]*/, "", nam); next }
    grp != "" && /[[:space:]]verbs:/ { ver = $0; sub(/.*verbs:[[:space:]]*/, "", ver); next }
    END { flush() }
  ' "$1" | sort -u
}
_member_grants="$(probe_grants "$ROOT/member-operator/config/rbac/control_role.yaml")"
_kind_grants="$(probe_grants "$ROOT/kind/manifests/dp-rbac.yaml")"
if [ -n "$_kind_grants" ] && [ "$_member_grants" = "$_kind_grants" ]; then
  printf 'PASS  4d: the kind and AWS control-identity RBAC carry the same #59 probe grants\n'
else
  printf 'FAIL  4d: the control-identity RBAC surfaces diverge on the #59 probe grants\n' >&2
  printf '      member-operator/control_role.yaml:\n%s\n' "$_member_grants" >&2
  printf '      kind/manifests/dp-rbac.yaml:\n%s\n' "$_kind_grants" >&2
  failures=$((failures + 1))
fi
unset _member_grants _kind_grants

if [ "$failures" -gt 0 ]; then
  printf 'meta-test: %d check(s) failed\n' "$failures" >&2
  exit 1
fi
echo "meta-test: all checks passed"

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
# shellcheck disable=SC2016 # the 4e/4f child-shell snippets are single-quoted on purpose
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

# --- 4d: both control-identity RBAC surfaces carry the same rule set ---------
# #59, ADR-0052: operational availability probing reads one member-operator
# Deployment and lists the webhook Service's EndpointSlices. #15 adds the
# pre-flight reads a tuning roll gates on: the bound data claim whose
# capacity a quota raise must prove, and the PriorityClass a roll is about
# to depend on. AWS EKS binds member-operator/config/rbac/control_role.yaml
# (scripts/aws/sts.sh); kind and ROSA bind kind/manifests/dp-rbac.yaml
# (scripts/kind/deploy.sh, scripts/openshift/deploy.sh). The two surfaces
# must carry the exact same narrow grants — every rule, not only the probe
# pairs — or a roll gates on one fleet shape and is forbidden on another.
# Tier A needs no clusters: it compares the committed YAML, so a grant
# added to one copy without the other fails the gate.
control_grants() { # <rbac-file> — every rule, one
  # "<group>|<resource>|<resourceName-or-*>|<verb>" line each, sorted: the
  # canonical form compared across the two files
  awk '
    function flush() {
      if (!inrule) return
      inrule = 0
      gsub(/[\[\]" ]/, "", res); gsub(/[\[\]" ]/, "", nam); gsub(/[\[\]" ]/, "", ver)
      ns = split(res, sr, /[ ]*,[ ]*/)
      nv = split(ver, vv, /[ ]*,[ ]*/)
      nn = split(nam, nr, /[ ]*,[ ]*/)
      for (i = 1; i <= ns; i++)
        for (j = 1; j <= nv; j++)
          if (nn == 0) printf "%s|%s|-|%s\n", grp, sr[i], vv[j]
          else for (k = 1; k <= nn; k++) printf "%s|%s|%s|%s\n", grp, sr[i], nr[k], vv[j]
    }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*- apiGroups:/ {
      flush()
      grp = $0; sub(/.*apiGroups:[[:space:]]*/, "", grp); gsub(/[\[\]"]/, "", grp)
      inrule = 1
      res = nam = ver = ""
      next
    }
    inrule && /[[:space:]]resources:/ { res = $0; sub(/.*resources:[[:space:]]*/, "", res); next }
    inrule && /[[:space:]]resourceNames:/ { nam = $0; sub(/.*resourceNames:[[:space:]]*/, "", nam); next }
    inrule && /[[:space:]]verbs:/ { ver = $0; sub(/.*verbs:[[:space:]]*/, "", ver); next }
    END { flush() }
  ' "$1" | sort -u
}
_member_grants="$(control_grants "$ROOT/member-operator/config/rbac/control_role.yaml")"
_kind_grants="$(control_grants "$ROOT/kind/manifests/dp-rbac.yaml")"
if [ -n "$_kind_grants" ] && [ "$_member_grants" = "$_kind_grants" ]; then
  printf 'PASS  4d: the kind and AWS control-identity RBAC carry the same rule set (probes, #15 pre-flights)\n'
else
  printf 'FAIL  4d: the control-identity RBAC surfaces diverge\n' >&2
  printf '      member-operator/control_role.yaml:\n%s\n' "$_member_grants" >&2
  printf '      kind/manifests/dp-rbac.yaml:\n%s\n' "$_kind_grants" >&2
  failures=$((failures + 1))
fi
unset _member_grants _kind_grants

# --- 4e: per-plane member instance types (#71 Chunk 5) ------------------------
# scripts/aws/lib.sh resolves each data plane's member NodePool instance type
# from MEMBER_INSTANCE_TYPES (aligned with DATA_PLANES) and falls back to the
# single MEMBER_INSTANCE_TYPE when the list is unset — #63's single-var leg
# flips must keep working. Tier A, no cloud call: a synthetic site binding,
# the library's own render_member_nodepool and resolvers.
_e_site="$WORK/aws-site.env"
printf 'AWS_PROFILE=meta\nAWS_REGION=meta-region-1\nFLEET=metatest71\nEKS_ADMIN_CIDRS=192.0.2.0/24\n' > "$_e_site"
_e_run() { # <bash-snippet> — run it with the AWS library loaded, synthetic binding
  MCO_SITE_ENV="$_e_site" bash -c 'source "$1/scripts/aws/lib.sh"; eval "$2"' _ "$ROOT" "$1"
}
_e_values() { # every plane's rendered instance-type values line, "dp=value"
  _e_run 'for dp in "${DATA_PLANES[@]}"; do
    printf "%s=%s\n" "$dp" "$(render_member_nodepool "$dp" | grep -A2 "instance-type" | tail -n1 | tr -d " ")"
  done' 2>/dev/null || true
}
_e_expect() { # <desc> <got> <want>
  if [ "$2" = "$3" ]; then printf 'PASS  %s\n' "$1"
  else printf 'FAIL  %s\n      got:  %s\n      want: %s\n' "$1" "$2" "$3" >&2; failures=$((failures + 1)); fi
}
_e_expect "4e: list unset — every data plane takes the single MEMBER_INSTANCE_TYPE" \
  "$(_e_values | tr '\n' ' ')" \
  "dp1=values:[\"i4i.large\"] dp2=values:[\"i4i.large\"] dp3=values:[\"i4i.large\"] dp4=values:[\"i4i.large\"] "
_e_expect "4e: unset list — a flipped single var reaches every plane (the #63 leg shape)" \
  "$(_e_run 'MEMBER_INSTANCE_TYPE=i7i.large; member_instance_shape' 2>/dev/null || true)" \
  "dp1=i7i.large dp2=i7i.large dp3=i7i.large dp4=i7i.large"
_e_expect "4e: mixed-arch shape — each plane renders its own type (dp1-3 i4i, dp4 i8g)" \
  "$(_e_run 'MEMBER_INSTANCE_TYPES=(i4i.large i4i.large i4i.large i8g.large); for dp in "${DATA_PLANES[@]}"; do printf "%s=%s " "$dp" "$(render_member_nodepool "$dp" | grep -A2 "instance-type" | tail -n1 | tr -d " ")"; done' 2>/dev/null || true)" \
  "dp1=values:[\"i4i.large\"] dp2=values:[\"i4i.large\"] dp3=values:[\"i4i.large\"] dp4=values:[\"i8g.large\"] "
_e_expect "4e: the environment's whitespace-string form is the same shape" \
  "$(_e_run 'MEMBER_INSTANCE_TYPES="i4i.large i4i.large i4i.large i8g.large"; member_instance_shape' 2>/dev/null || true)" \
  "dp1=i4i.large dp2=i4i.large dp3=i4i.large dp4=i8g.large"
_e_expect "4e: preflight's distinct set is the effective shape's types, first-seen order" \
  "$(_e_run 'MEMBER_INSTANCE_TYPES=(i4i.large i4i.large i4i.large i8g.large); member_instance_types_distinct | tr "\n" " "' 2>/dev/null || true)" \
  "i4i.large i8g.large "
_e_expect "4e: every plane's pool is on-demand only, never spot" \
  "$(_e_run 'MEMBER_INSTANCE_TYPES=(i4i.large i4i.large i4i.large i8g.large); for dp in "${DATA_PLANES[@]}"; do render_member_nodepool "$dp"; done | grep -c "values: \[\"on-demand\"\]"' 2>/dev/null || true)" \
  "4"
expect_fail "4e: a list shorter than DATA_PLANES fails closed" \
  _e_run 'MEMBER_INSTANCE_TYPES=(i4i.large i8g.large); member_instance_shape'
expect_fail "4e: an entry that is not an instance type fails closed" \
  _e_run 'MEMBER_INSTANCE_TYPES=(i4i.large i4i.large i4i.large "i8g.large\"]"); member_instance_shape'
expect_fail "4e: a name that is not a data plane is refused" \
  _e_run 'member_instance_type mgmt'
# 4f: the verb's own assembly. apply_member_pool is extracted from the
# cluster verbs as written; only the cloud/kubectl reads are stubbed (kc
# records every call, and what it is asked to apply, into files).
sed -n '/^apply_member_pool() {/,/^}/p' "$ROOT/scripts/aws/clusters.sh" > "$WORK/apply-pool-fn.sh"
_e_apply() { # <plane> <bash-snippet run first> — fills $WORK/kc.log and kc.applied
  : > "$WORK/kc.log"; : > "$WORK/kc.applied"
  MCO_SITE_ENV="$_e_site" bash -c '
    source "$1/scripts/aws/lib.sh"; source "$2/apply-pool-fn.sh"
    cluster_sg() { echo sg-stub; }
    stack_output() { echo subnet-a,subnet-b,subnet-c; }
    kc() { shift; echo "$*" >> "$WORK_DIR/kc.log"; if [ "$1" = apply ]; then cat >> "$WORK_DIR/kc.applied"; fi; }
    eval "$4"; apply_member_pool "$3"' _ "$ROOT" "$WORK" "$1" "$2"
}
export WORK_DIR="$WORK"
_e_apply dp4 'MEMBER_INSTANCE_TYPES=(i4i.large i4i.large i4i.large i8g.large)' >/dev/null 2>&1 || true
_e_expect "4f: the applied stream is NodeClass then the plane's own NodePool (dp4 -> i8g.large, once)" \
  "$(grep -c '^kind: NodeClass$' "$WORK/kc.applied") $(grep -c '^kind: NodePool$' "$WORK/kc.applied") $(grep -c 'values: \["i8g.large"\]' "$WORK/kc.applied") $(grep -c 'i4i.large' "$WORK/kc.applied" || true)" \
  "1 1 1 0"
_e_apply dp1 'MEMBER_INSTANCE_TYPES=(i4i.large i4i.large i4i.large i8g.large)' >/dev/null 2>&1 || true
_e_expect "4f: the same verb on dp1 applies i4i.large (the split holds across planes)" \
  "$(grep -c 'values: \["i4i.large"\]' "$WORK/kc.applied") $(grep -c 'i8g.large' "$WORK/kc.applied" || true)" \
  "1 0"
_e_apply dp2 'MEMBER_INSTANCE_TYPES=(i4i.large i8g.large)' >/dev/null 2>&1 || true
_e_expect "4f: a bad shape stops before ANY kubectl call (nothing retired, nothing applied)" \
  "$(wc -l < "$WORK/kc.log") $(wc -c < "$WORK/kc.applied")" "0 0"
rm -rf "$ROOT/state/aws/metatest71.meta-region-1"
unset _e_site WORK_DIR

if [ "$failures" -gt 0 ]; then
  printf 'meta-test: %d check(s) failed\n' "$failures" >&2
  exit 1
fi
echo "meta-test: all checks passed"

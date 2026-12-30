#!/usr/bin/env bash
# Offline regression tests for the EKS tuning suite's safety machinery and
# predicates (#15, ADR-0057): harness/aws/e2e/tuning.sh, the opt-in
# `tuning` chain word. Its sibling harness/aws-tuning-chain-test.sh runs
# the REAL chain runner end to end; this battery tests the suite's parts.
#
# The functions under test are extracted VERBATIM from the shipped suite
# (the meta-test 4f sed pattern; a one-line function is taken as its one
# line), so the code that runs live is the code tested. The fleet's `kc`
# is a stub backed by a FILE store of synthetic JSON objects (the shipped
# helpers capture write responses in $(...) subshells), with a call log
# and error injection. The stub:
#   - REFUSES a name-keyed delete: every delete must be a raw DELETE whose
#     DeleteOptions carry the object's UID (a mismatch is a Conflict, as
#     the API server answers);
#   - refuses a main-resource merge patch whose metadata.uid differs from
#     the stored object's (metadata.uid is immutable) and DROPS a pinned
#     uid on a status-subresource patch (the CRD status strategy), where
#     only a stale metadata.resourceVersion is refused (Conflict);
#   - hands out FRESH UIDs from every create response, and can REPLACE an
#     object under the same name (a new UID) to stand in for another actor;
#   - prints a write's post-write object only for -o json, as kubectl does
#     (otherwise its human "<resource>/<name> patched|created" line);
#   - fails LOUDLY (exit 3, "unsupported ... (stub)") on a verb, output
#     format or jsonpath it does not model — never a silent empty answer.
# A `kubectl` stub stands in for the one direct call (act D's quorum watch,
# kc's own argv): it prints a synthetic `get --watch -o json` stream, can
# drop the connection, or hold it open.
#
# How a case is judged (no case can pass on a broken setup):
#   - Every case runs in a fresh `env -i` bash: nothing from the caller's
#     environment leaks in, and the harness itself passes everything the
#     preamble needs (FNS included) — no caller ever sets anything.
#   - The preamble writes a per-run READINESS TOKEN only after `set -euo
#     pipefail`, the stubs and the extracted functions loaded and every
#     extracted function is proven defined (declare -F). A case whose token
#     is missing FAILS, whatever its exit code.
#   - Output carrying a shell/jq/stub setup error (unbound variable, command
#     not found, syntax/compile error, unsupported stub call) FAILS the case.
#   - A refusal case passes only on a non-zero exit AND its SPECIFIC reason:
#     the shipped function's own refusal text, or — for a pure predicate —
#     `refuses`, which reports "REFUSED: <fn>" only when the predicate
#     returned exactly 1 (a clean false), never on 2+ (an error).
#   - Log/output inspections of a case require that case to have been ready.
#   - Broken-setup CONTROLS run first through the same verdict: FNS
#     withheld, an undefined shipped function, an unbound variable, an
#     undefined predicate, a jq compile error, an unmodelled stub call and
#     the wrong refusal reason must each be judged FAIL; a correct refusal
#     and a correct pass must be judged PASS. Any control misjudged fails
#     the battery.
#
# Every refused preflight asserts ZERO destructive calls (no create, patch
# or delete reached the stub). The quota-gauge fixtures are the real etcd
# 3.6 `endpoint status -w json` shape (Status.dbSizeQuota), with the 3.5
# client's field-absent shape as a refusal. Also checked: the
# effective-identity, leader-last, quota-gauge and PriorityClass-shape
# helpers are byte-identical to the kind drill's, the chain
# wiring keeps tuning a standalone mode OUTSIDE merge-batch (whose step
# count is unchanged) and never a suite-list word, and the run-alone rule
# (harness/aws/e2e/chain-modes.sh) accepts `tuning` alone and every mode
# without tuning, and refuses every other mode naming tuning with its
# reason. Static checks over the shipped files read a FULLY captured,
# failure-checked stream (never a live pipe into an early-exiting reader),
# with controls for a large output and a missing or reworded NOTE. Act D is
# driven as shipped through its threshold wait against a stub etcdctl that
# models the backend (etcd 3.6.16: dbSizeInUse keeps a compaction's freed
# pages until a later write commits): one small write of its own must land
# after the compaction and before the threshold read. Act D's leader-last
# proof is driven through its watch: every pending-list write (and every
# ambiguous outcome) of a watch stream recorded in order, a dropped watch
# recording nothing and failing the assertion, a held one stopped and reaped
# (by maint_watch_stop and by cleanup), the leader held only when the same
# voter leads in the same Raft term. Act D's recorded DefragStarted counts
# are driven as shipped against a time-stepped event store (kevents): only
# this quorum object's events (by UID) count, a failed count is recorded as
# unreadable, and an unreadable or foreign UID fails the act. Act C's
# fieldValidation=Ignore witness is driven as shipped against a stub that
# answers as the live API server did (no resourceVersion: 422; a stale one:
# 409 Conflict; the current one: admission): every PUT carries this object's
# uid and resourceVersion from a fresh read, a Conflict alone is retried (at
# most 5 attempts), a 422 or any other answer is judged at once, and a
# Conflict on every attempt fails. Bash only, no clusters, no network;
# runs inside the devcontainer (make lint).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUITE="$ROOT/harness/aws/e2e/tuning.sh"
KIND_SUITE="$ROOT/harness/e2e/tuning.sh"
RUNNER="$ROOT/harness/aws/e2e/run.sh"
AWSLIB="$ROOT/harness/aws/e2e/lib.sh"
MODES="$ROOT/harness/aws/e2e/chain-modes.sh"
CHAIN="$ROOT/scripts/sop-control/aws-verify-chain.sh"
SKILL="$ROOT/skills/mco-suite-run/SKILL.md"
for f in "$SUITE" "$KIND_SUITE" "$RUNNER" "$AWSLIB" "$MODES" "$CHAIN" "$SKILL" "$ROOT/Makefile"; do
  [ -f "$f" ] || { printf 'aws-tuning-safety-test: %s missing\n' "$f" >&2; exit 1; }
done

pass=0; failed=0
ok()  { pass=$((pass + 1)); }
bad() { failed=$((failed + 1)); printf 'aws-tuning-safety-test: FAIL %s\n' "$1" >&2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
KLOG="$WORK/calls.log"
KSTORE="$WORK/store"
KSEQ="$WORK/kseq"
FNS="$WORK/fns.sh"
FN_LIST="$WORK/fn-list"
KREADY="$WORK/ready"
OUT_FILE="$WORK/case.out"
READY_TOKEN="ready-$$-$RANDOM$RANDOM$RANDOM"

# --- extract the shipped functions ---------------------------------------------
# fn_body <file> <name> — the function's text: its one line when it is a
# one-liner, else from its header to the first top-level "}". Fails closed
# when the function is absent.
fn_body() {
  local file="$1" fn="$2" line
  line="$(grep -m1 "^${fn}() {" "$file" || true)"
  [ -n "$line" ] || return 1
  if [[ "$line" =~ \;[[:space:]]*\}[[:space:]]*(#.*)?$ ]]; then
    printf '%s\n' "$line"
  else
    sed -n "/^${fn}() {/,/^}/p" "$file"
  fi
}
extract() {
  local body
  body="$(fn_body "$SUITE" "$1")" || {
    printf 'aws-tuning-safety-test: %s() not found in %s\n' "$1" "$SUITE" >&2
    exit 1
  }
  printf '%s\n' "$body" >> "$FNS"
  printf '%s\n' "$1" >> "$FN_LIST"
}
: > "$FNS"
: > "$FN_LIST"
for fn in effective_identity leader_last_samples_ok pod_ready_json voters_match_json \
          quota_all_json thresholds_json claim_proven_json template_gi_json \
          dp_ready_json priority_class_ok_json storage_class_ok_json \
          maintenance_verdict_json maintenance_settled_json maintenance_ambiguous_json \
          maintenance_cooling_json last_check_after_json \
          health_serial_ok assert_serial same_identity claims_retained merge_uid_json \
          q_json q_field q_field_empty quorum_gone ns_gone_everywhere \
          maintenance_settled wait_maintenance_recovered rejected not_on_eks \
          owned_register raw_delete_target owned_get_name owned_wait_gone owned_delete \
          owned_patch retire_quorum cleanup \
          preflight_refuse_standing_quorums preflight_refuse_fixture_collisions \
          preflight_shared_shape preflight_api_surface preflight_images shared_snapshot; do
  extract "$fn"
done
# Act D's per-voter readers and its leader join are extracted SOFTLY into
# FNS (never into FN_LIST): one the suite does not ship fails its own cases
# as a setup error (command not found), never the readiness of every other
# case.
for fn in voter_rows_json voter_sizes_json voters_reclaimed_ok leader_term_json; do
  body="$(fn_body "$SUITE" "$fn" || true)"
  if [ -n "$body" ]; then printf '%s\n' "$body" >> "$FNS"; fi
done

# --- the per-case preamble: globals, stubs, the shipped functions, readiness ----
PRE="$WORK/preamble.sh"
cat > "$PRE" <<'PRE_EOF'
set -euo pipefail
# The suite's own globals, as the live suite and its sourced libs define them.
QUORUM_NAMESPACE="etcd-multicluster"
DATA_PLANES=(dp1 dp2 dp3 dp4)
CLIENT_DP=dp4
MAIN=eqo-tuning-main; LEGACY=eqo-tuning-legacy; CAP=eqo-tuning-cap
TUNING_CLIENT_NS=eqo-tuning-client
PROBE=eqo-tuning-uid-probe-test
MEMBER_CLASS=etcd-multicluster-member
MISSING_CLASS=eqo-tuning-missing-class
MEMBER_STORAGE_CLASS=etcd-gp3
MEMBER_COUNT=3
GATE_BUDGET_S=240
MAINT_CYCLE_BUDGET_S=900
TEMPLATE_GI=""
ETCD_IMAGE_V1_DIGEST="sha256:feedfacev1"
ETCD_IMAGE_V2_DIGEST="sha256:feedfacev2"
ETCD_DELIVERED_V1="synthetic-v1"
ETCD_DELIVERED_V2="synthetic-v2"
IMG_V1="registry.example/etcd@$ETCD_IMAGE_V1_DIGEST"
IMG_V2="registry.example/etcd@$ETCD_IMAGE_V2_DIGEST"
declare -A OWNED=()
CLEANUP_ERRORS=0
E2E_PASSES=0; E2E_FAILURES=0; E2E_NOTES=0
UNRUN=()
MAINT_PID=""; HEALTH_PID=""; HEALTH_LOG=""; WRITER_ACTIVE=0; TMP=""; MAINT_WATCH_PID=""; MAINT_FIFO_DIR=""; MAINT_WATCH_STATE=""
KCFG=/synthetic/kubeconfig; FLEET=eqo-synthetic
log()  { printf '[tuning] %s\n' "$*" >&2; }
fail() { printf '[tuning] FAIL: %s\n' "$*" >&2; exit 1; }
note() { printf 'NOTE  %s\n' "$1"; E2E_NOTES=$((E2E_NOTES + 1)); }
assert() { # the lib's counting assert
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf 'PASS  %s\n' "$desc"; E2E_PASSES=$((E2E_PASSES + 1))
  else
    printf 'FAIL  %s\n' "$desc"; E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}
# wait_for: ONE try (the live helper retries until a budget; a case that
# needs the condition sets it up front). The budget is logged.
wait_for() {
  local d="$1" t="$2"; shift 2
  printf 'WAIT %s %s\n' "$t" "$d" >> "$KLOG"
  if "$@" >/dev/null 2>&1; then return 0; fi
  fail "timed out after ${t}s waiting for: $d"
}
awsx() { printf 'synthetic-token\n'; }
index_verify() { # <repo> <digest> ... — KINDEX_FAIL names a digest ECR does not serve
  printf 'INDEX-VERIFY %s@%s\n' "$1" "$2" >> "$KLOG"
  [ "${KINDEX_FAIL:-}" != "$2" ]
}
stop_writer() { printf 'STOP-WRITER %s\n' "$1" >> "$KLOG"; }
# Not under test here (needs live etcd): the voter check is a switch.
ready_voters_ok() { [ -z "${KVOTERS_BAD:-}" ]; }

# refuses <cmd...> — the verdict of a predicate expected to say NO: prints
# "REFUSED: <cmd>" and returns 1 only when it returned exactly 1 (a clean
# false); "ACCEPTED: <cmd>" (exit 0) or "ERROR rc=<n>: <cmd>" otherwise, so
# an error (127 command not found, jq's 2/3/5, test's 2) is never a refusal.
refuses() {
  local rc=0
  "$@" || rc=$?
  case "$rc" in
    0) printf 'ACCEPTED: %s\n' "$1"; return 0 ;;
    1) printf 'REFUSED: %s\n' "$1"; return 1 ;;
    *) printf 'ERROR rc=%s: %s\n' "$rc" "$1"; return "$rc" ;;
  esac
}
# must_refuse <cmd...> — mid-case: the command MUST refuse (exactly rc 1);
# anything else aborts the case (an unexpected acceptance or an error is
# never swallowed the way a bare "! cmd" line is under set -e).
must_refuse() {
  local rc=0
  "$@" || rc=$?
  case "$rc" in
    1) return 0 ;;
    0) printf 'MUST-REFUSE VIOLATED: %s was accepted\n' "$1"; exit 1 ;;
    *) printf 'ERROR rc=%s: %s\n' "$rc" "$1"; exit "$rc" ;;
  esac
}
# same_bytes <a> <b> — cmp -s without diffutils (the dev image ships
# neither cmp nor diff): coreutils od dumps every byte as hex (-v: no run
# folding), so a NUL, a trailing newline or a length difference all differ.
# 0 when both files hold the same bytes, 1 when they differ, 2 when either
# is unreadable (two unreadable files are never "the same").
same_bytes() {
  local a b
  a="$(od -An -v -tx1 -- "$1")" || return 2
  b="$(od -An -v -tx1 -- "$2")" || return 2
  [ "$a" = "$b" ]
}

# --- the synthetic API: a FILE-backed JSON object store ------------------------
# $KSTORE/<cluster>/<kind>/<name>.json, kind lower-case singular. Every kc
# call is appended to $KLOG as "CALL <cluster> <args>". Error injection:
#   KERR                  every call fails (an API/RBAC error)
#   KPATCH_FAIL=<name>    a patch to <name> fails
#   KDELETE_FAIL=<k/n>    the raw delete of <kind>/<name> fails
#   $KSTORE/.replace      "<cluster>/<kind>/<name>": just before the NEXT
#                         patch to it, another actor replaces the object
#                         (new UID, bumped resourceVersion); consumed once
#   $KSTORE/.conflict     the NEXT status patch meets a concurrent status
#                         write (rv bumps, Conflict); consumed once
KERR=""; KPATCH_FAIL=""; KDELETE_FAIL=""; KINDEX_FAIL=""; KVOTERS_BAD=""

kpath() { printf '%s/%s/%s/%s.json' "$KSTORE" "$1" "$2" "$3"; }
kset_json() { # <cluster> <kind> <name> <json>
  mkdir -p "$KSTORE/$1/$2"
  printf '%s\n' "$4" | jq -c . > "$(kpath "$1" "$2" "$3")"
}
kget_json() { cat "$(kpath "$1" "$2" "$3")"; }
kmod() { # <cluster> <kind> <name> <jq-filter>
  local p; p="$(kpath "$1" "$2" "$3")"
  jq -c "$4" "$p" > "$p.tmp" && mv "$p.tmp" "$p"
}
kexists() { [ -f "$(kpath "$1" "$2" "$3")" ]; }
kuid() { jq -r '.metadata.uid // ""' "$(kpath "$1" "$2" "$3")"; }
knext() { # a FRESH sequence number, file-backed so a $(...)-captured create persists it
  local n=0
  if [ -f "$KSEQ" ]; then n="$(cat "$KSEQ" 2>/dev/null)"; fi
  if [ -z "$n" ]; then n=0; fi
  n=$((n + 1))
  printf '%s' "$n" > "$KSEQ"
  printf '%s' "$n"
}
kput() { # <cluster> <kind> <name> <uid> [extra-json] — a synthetic object
  local extra="${5:-}"
  if [ -z "$extra" ]; then extra='{}'; fi
  kset_json "$1" "$2" "$3" "$(jq -nc --arg k "$2" --arg n "$3" --arg u "$4" --argjson x "$extra" \
    '{kind: $k, metadata: {name: $n, uid: $u, resourceVersion: "1"}} * $x')"
}
kreplace() { # <cluster> <kind> <name> — another actor recreated it under the same name
  local n; n="$(knext)"
  kmod "$1" "$2" "$3" ".metadata.uid = \"uid-replaced-$n\" | .metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)"
}
mkowned() { # <cluster> <kind> <Kind> <name> — create through the stub, register from the response
  local resp
  resp="$(printf 'apiVersion: v1\nkind: %s\nmetadata:\n  name: %s\n' "$3" "$4" | kc "$1" create -f - -o json)"
  owned_register "$2" "$4" "$resp"
}

# kfleet_ok [template-size] — a ready fleet of the suite's shape
kfleet_ok() {
  local size="${1:-8Gi}" dp
  for dp in "${DATA_PLANES[@]}"; do
    kput mgmt dataplane "$dp" "dp-uid-$dp" "$(jq -nc --arg s "$size" '{
      spec: {volumeClaimTemplates: [{name: "data", spec: {accessModes: ["ReadWriteOnce"],
        storageClassName: "etcd-gp3", resources: {requests: {storage: $s}}}}]},
      status: {conditions: [{type: "Ready", status: "True"}]}}')"
    kput "$dp" storageclass etcd-gp3 "sc-uid-$dp" \
      '{"provisioner":"ebs.csi.example","volumeBindingMode":"WaitForFirstConsumer"}'
    # The live shape: the API OMITS a false globalDefault (never "false").
    kput "$dp" priorityclass etcd-multicluster-member "pc-uid-$dp" \
      '{"value":100002000,"preemptionPolicy":"Never"}'
    kput "$dp" crd members.etcd-multicluster.managed.openshift.io "crd-m-$dp" \
      '{"spec":{"versions":[{"name":"v1alpha1","schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{"effectiveConfig":{"type":"object"}}}}}}}]}}'
    kput "$dp" deployment etcd-multicluster-member-operator-controller-manager "dep-m-$dp" \
      '{"spec":{"replicas":1},"status":{"readyReplicas":1}}'
  done
  kput mgmt crd etcdclusters.etcd-multicluster.managed.openshift.io crd-ec \
    '{"spec":{"versions":[{"name":"v1alpha1","schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{"tuning":{"properties":{"tls":{"properties":{"curvePreferences":{"type":"array"}}}}}}}}}}}]}}'
  kput mgmt deployment etcd-multicluster-operator-controller-manager dep-c \
    '{"spec":{"replicas":1},"status":{"readyReplicas":1}}'
}
iso_at() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; } # <epoch>

kc() {
  local cluster="$1"; shift
  printf 'CALL %s %s\n' "$cluster" "$*" >> "$KLOG"
  if [ -n "$KERR" ]; then echo "error: $KERR" >&2; return 1; fi
  local args=("$@") i=0 verb="" fmt="" patch="" raw="" ffile="" ign=0 sub="" all=0 sel=""
  local pos=()
  while [ "$i" -lt "${#args[@]}" ]; do
    local a="${args[$i]}"
    case "$a" in
      -n) i=$((i+2));;
      -o) fmt="${args[$((i+1))]}"; i=$((i+2));;
      --field-selector) sel="${args[$((i+1))]}"; i=$((i+2));;
      -p) patch="${args[$((i+1))]}"; i=$((i+2));;
      -f) ffile="${args[$((i+1))]}"; i=$((i+2));;
      --raw) raw="${args[$((i+1))]}"; i=$((i+2));;
      --ignore-not-found) ign=1; i=$((i+1));;
      --subresource=*) sub="${a#--subresource=}"; i=$((i+1));;
      -A) all=1; i=$((i+1));;
      --type=*|--wait=*) i=$((i+1));;
      get|patch|delete|create) verb="$a"; i=$((i+1));;
      *) pos+=("$a"); i=$((i+1));;
    esac
  done
  case "$verb" in
    get)
      if [ "${pos[0]:-}" = events ] && [ "${#pos[@]}" = 1 ]; then
        kevents "$fmt" "$sel"
        return $?
      fi
      if [ "${pos[0]:-}" = "etcdclusters" ] && [ "$all" = 1 ]; then
        local f
        for f in "$KSTORE/mgmt/etcdcluster/"*.json; do
          [ -f "$f" ] || continue
          f="${f##*/}"; printf 'etcdcluster/%s\n' "${f%.json}"
        done
        return 0
      fi
      local kind="${pos[0]:-}" name="${pos[1]:-}"
      if ! kexists "$cluster" "$kind" "$name"; then
        if [ "$ign" = 1 ]; then return 0; fi
        echo "Error from server (NotFound): $kind \"$name\" not found" >&2
        return 1
      fi
      case "$fmt" in
        json) kget_json "$cluster" "$kind" "$name";;
        name) printf '%s/%s\n' "$kind" "$name";;
        jsonpath=*)
          local jp="${fmt#jsonpath=}"
          if [[ "$jp" =~ ^\{((\.[A-Za-z0-9_]+)+)\}$ ]]; then
            jq -r "${BASH_REMATCH[1]} // empty | if type == \"string\" then . else tojson end" "$(kpath "$cluster" "$kind" "$name")"
          else
            echo "error: unsupported jsonpath (stub): $jp" >&2; return 3
          fi;;
        *) echo "error: unsupported output format (stub): '$fmt'" >&2; return 3;;
      esac
      return 0;;
    patch)
      local kind="${pos[0]:-}" name="${pos[1]:-}" p cur uid rv p_uid p_rv want
      if [ -n "$KPATCH_FAIL" ] && [ "$name" = "$KPATCH_FAIL" ]; then
        echo "error: patch denied (injected)" >&2; return 1
      fi
      if ! kexists "$cluster" "$kind" "$name"; then
        echo "Error from server (NotFound): $kind \"$name\" not found" >&2; return 1
      fi
      if [ -f "$KSTORE/.replace" ] && [ "$(cat "$KSTORE/.replace")" = "$cluster/$kind/$name" ]; then
        rm -f "$KSTORE/.replace"
        kreplace "$cluster" "$kind" "$name"
      fi
      printf '%s' "$patch" | jq -e 'type == "object"' >/dev/null 2>&1 \
        || { echo "error: not a merge patch object (injected)" >&2; return 1; }
      p="$(kpath "$cluster" "$kind" "$name")"
      uid="$(jq -r '.metadata.uid' "$p")"; rv="$(jq -r '.metadata.resourceVersion' "$p")"
      p_uid="$(printf '%s' "$patch" | jq -r '.metadata.uid // ""')"
      p_rv="$(printf '%s' "$patch" | jq -r '.metadata.resourceVersion // ""')"
      if [ "$sub" = status ]; then
        # The status strategy copies the stored metadata over the incoming
        # object: a pinned uid is DROPPED; a stale resourceVersion conflicts.
        if [ -f "$KSTORE/.conflict" ]; then
          rm -f "$KSTORE/.conflict"
          kmod "$cluster" "$kind" "$name" '.metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)'
          echo "Error from server (Conflict): Operation cannot be fulfilled on $kind \"$name\": the object has been modified (injected)" >&2
          return 1
        fi
        if [ -z "$p_rv" ]; then printf 'UNPINNED-STATUS-PATCH %s\n' "$name" >> "$KLOG"; fi
        if [ -n "$p_rv" ] && [ "$p_rv" != "$rv" ]; then
          echo "Error from server (Conflict): Operation cannot be fulfilled on $kind \"$name\": the object has been modified" >&2
          return 1
        fi
        kmod "$cluster" "$kind" "$name" ".status = ((.status // {}) * ($patch | .status // {})) | .metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)"
      else
        if [ -z "$p_uid" ]; then printf 'UNPINNED-PATCH %s\n' "$name" >> "$KLOG"; fi
        if [ -n "$p_uid" ] && [ "$p_uid" != "$uid" ]; then
          echo "The $kind \"$name\" is invalid: metadata.uid: Invalid value: \"$p_uid\": field is immutable" >&2
          return 1
        fi
        kmod "$cluster" "$kind" "$name" ". * ($patch | del(.metadata)) | .metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)"
      fi
      printf 'PATCHED %s/%s\n' "$kind" "$name" >> "$KLOG"
      # kubectl prints the post-write object only when asked (-o json);
      # otherwise its human line, which carries no object at all.
      case "$fmt" in
        "") printf '%s/%s patched\n' "$(kres "$kind")" "$name";;
        json) kget_json "$cluster" "$kind" "$name";;
        *) echo "error: unsupported output format (stub): '$fmt'" >&2; return 3;;
      esac
      return 0;;
    delete)
      if [ -z "$raw" ]; then
        echo "error: unpreconditioned delete (injected) — the suite deletes only through owned_delete" >&2
        return 1
      fi
      local kind name body want_uid
      case "$raw" in
        */etcdclusters/*) kind=etcdcluster; name="${raw##*/}";;
        */configmaps/*)   kind=configmap;   name="${raw##*/}";;
        /api/v1/namespaces/*)
          name="${raw#/api/v1/namespaces/}"
          case "$name" in */*) echo "error: unknown raw path (injected): $raw" >&2; return 1;; esac
          kind=namespace;;
        *) echo "error: unknown raw path (injected): $raw" >&2; return 1;;
      esac
      if [ "${ffile:-}" != "-" ]; then
        echo "error: raw delete without a DeleteOptions body on stdin (injected)" >&2; return 1
      fi
      body="$(cat)"
      printf 'DELETE-OPTIONS %s %s\n' "$raw" "$body" >> "$KLOG"
      want_uid="$(printf '%s' "$body" | jq -r '.preconditions.uid // ""')"
      if ! kexists "$cluster" "$kind" "$name"; then
        echo "Error from server (NotFound): $kind \"$name\" not found" >&2; return 1
      fi
      if [ -n "$KDELETE_FAIL" ] && [ "$kind/$name" = "$KDELETE_FAIL" ]; then
        echo "error: delete denied (injected)" >&2; return 1
      fi
      if [ -z "$want_uid" ] || [ "$want_uid" != "$(kuid "$cluster" "$kind" "$name")" ]; then
        echo "Error from server (Conflict): Operation cannot be fulfilled on $kind \"$name\": Precondition failed: UID in precondition: ${want_uid:-none}, UID in object meta: $(kuid "$cluster" "$kind" "$name")" >&2
        return 1
      fi
      rm -f "$(kpath "$cluster" "$kind" "$name")"
      printf 'DELETED %s %s/%s %s\n' "$cluster" "$kind" "$name" "$want_uid" >> "$KLOG"
      printf '{"kind":"Status","apiVersion":"v1","status":"Success"}\n'
      return 0;;
    create)
      local body ykind kind name uid
      body="$(cat)"
      ykind="$(printf '%s\n' "$body" | sed -n 's/^kind:[[:space:]]*//p')"
      name="$(printf '%s\n' "$body" | sed -n 's/^  name:[[:space:]]*//p')"
      if [ -z "$ykind" ] || [ -z "$name" ]; then
        echo "error: cannot parse the create body (injected)" >&2; return 1
      fi
      kind="$(printf '%s' "$ykind" | tr '[:upper:]' '[:lower:]')"
      if kexists "$cluster" "$kind" "$name"; then
        echo "Error from server (AlreadyExists): $kind \"$name\" already exists" >&2; return 1
      fi
      uid="uid-created-$(knext)"
      kset_json "$cluster" "$kind" "$name" "$(jq -nc --arg k "$ykind" --arg n "$name" --arg u "$uid" \
        '{kind: $k, metadata: {name: $n, uid: $u, resourceVersion: "1"}}')"
      case "$fmt" in
        json) kget_json "$cluster" "$kind" "$name";;
        "") printf '%s/%s created\n' "$(kres "$kind")" "$name";;
        *) echo "error: unsupported output format (stub): '$fmt'" >&2; return 3;;
      esac
      return 0;;
    *) echo "error: unsupported verb (stub): '$verb'" >&2; return 3;;
  esac
}
# kevents <fmt> <field-selector> — `get events --field-selector <sel> -o name`
# as the API answers it, from a TIME-STEPPED store: the Nth list reads
# $KSTORE/.events.<N> (the last phase repeats), so a case lays out what each
# successive read sees (an event expiring, a new one arriving). Lines are
# "<event> <involvedObject.name> <involvedObject.uid> <reason>"; a phase
# holding ERR fails that read; no phase files means no events. -o name
# prints event/<event>; an empty answer is "No resources found" on STDERR,
# exit 0. Any other output format, or a field other than
# involvedObject.name, involvedObject.uid or reason, fails loudly.
kevents() {
  local fmt="$1" sel="$2" n=0 f ev iname iuid reason t match hits=0 terms=()
  if [ "$fmt" != name ] || [ -z "$sel" ]; then
    echo "error: unsupported output format (stub): events -o '$fmt' --field-selector '$sel'" >&2; return 3
  fi
  if [ -f "$KSTORE/.evphase" ]; then n="$(cat "$KSTORE/.evphase")"; fi
  printf '%s\n' "$((n + 1))" > "$KSTORE/.evphase"
  while [ ! -e "$KSTORE/.events.$n" ] && [ "$n" -gt 0 ]; do n=$((n - 1)); done
  f="$KSTORE/.events.$n"
  if [ -e "$f" ] && [ "$(cat "$f")" = ERR ]; then
    echo "Error from server (InternalError): the events list failed (injected)" >&2; return 1
  fi
  IFS=, read -ra terms <<< "$sel"
  if [ -e "$f" ]; then
    while read -r ev iname iuid reason; do
      [ -n "$ev" ] || continue
      match=1
      for t in "${terms[@]}"; do
        case "$t" in
          involvedObject.name=*) [ "${t#*=}" = "$iname" ] || match=0;;
          involvedObject.uid=*) [ "${t#*=}" = "$iuid" ] || match=0;;
          reason=*) [ "${t#*=}" = "$reason" ] || match=0;;
          *) echo "error: unsupported output format (stub): field selector $t" >&2; return 3;;
        esac
      done
      if [ "$match" = 1 ]; then printf 'event/%s\n' "$ev"; hits=$((hits + 1)); fi
    done < "$f"
  fi
  if [ "$hits" = 0 ]; then echo "No resources found in $QUORUM_NAMESPACE namespace." >&2; fi
  return 0
}
kres() { # <kind> — the resource as kubectl's human output names it
  case "$1" in
    dataplane|etcdcluster|member) printf '%s.etcd-multicluster.managed.openshift.io' "$1";;
    deployment) printf 'deployment.apps';;
    *) printf '%s' "$1";;
  esac
}
# kubectl: the suite's ONE direct call, act D's quorum watch (kc's own argv,
# so the recorded PID is kubectl's). `get etcdcluster <name> --watch -o json`
# prints $KWATCH_STREAM (the object, then one object per change);
# KWATCH_ERR drops the connection with an error first; KWATCH_HOLD keeps it
# open afterwards (the process becomes a sleep, so a kill of the watch PID
# ends it). Anything else fails loudly.
KWATCH_STREAM=""; KWATCH_ERR=""; KWATCH_HOLD=""
kubectl() {
  printf 'KUBECTL %s\n' "$*" >> "$KLOG"
  case " $* " in
    *" get etcdcluster "*" --watch -o json "*) ;;
    *) echo "error: unsupported verb (stub): kubectl $*" >&2; return 3;;
  esac
  if [ -n "$KERR" ]; then echo "error: $KERR" >&2; return 1; fi
  if [ -n "$KWATCH_ERR" ]; then echo "error: $KWATCH_ERR" >&2; return 1; fi
  if [ -n "$KWATCH_STREAM" ]; then cat "$KWATCH_STREAM"; fi
  if [ -n "$KWATCH_HOLD" ]; then exec sleep 30; fi
  return 0
}

# The shipped functions (FNS is passed by run_case; set -u makes a missing
# one fatal here, before the readiness token exists).
source "$FNS"
# Readiness: every extracted function and every stub a case relies on is
# defined; only then is the per-run token written.
for __fn in $(cat "$FN_LIST") kc kevents kubectl kres kput kfleet_ok mkowned kreplace kmod kexists kuid \
            assert wait_for log fail note refuses must_refuse same_bytes iso_at; do
  declare -F "$__fn" >/dev/null || { printf 'PREAMBLE-NOT-READY: %s is not defined\n' "$__fn" >&2; exit 97; }
done
unset __fn
printf '%s\n' "$READY_TOKEN" > "$KREADY"
PRE_EOF

# --- case runner ----------------------------------------------------------------
# run_case <snippet> — one case in a clean `env -i` bash (the harness passes
# everything the preamble needs; nothing leaks in from the caller). Sets
# LAST_RC and LAST_READY; the output is in $OUT_FILE. RC_DROP / RC_FN_LIST
# exist ONLY for the broken-setup controls below.
RC_DROP=""
RC_FN_LIST=""
LAST_RC=0
LAST_READY=0
run_case() {
  local rc=0
  local envs=("PATH=$PATH" "LC_ALL=C" "TZ=UTC" "KLOG=$KLOG" "KSTORE=$KSTORE" "KSEQ=$KSEQ"
              "FN_LIST=${RC_FN_LIST:-$FN_LIST}" "READY_TOKEN=$READY_TOKEN" "KREADY=$KREADY")
  if [ "$RC_DROP" != FNS ]; then envs+=("FNS=$FNS"); fi
  : > "$KLOG"
  rm -rf "$KSTORE"; mkdir -p "$KSTORE"
  printf '0\n' > "$KSEQ"
  rm -f "$KREADY"
  env -i "${envs[@]}" bash -c 'source "$1"; eval "$2"' _ "$PRE" "$1" > "$OUT_FILE" 2>&1 || rc=$?
  LAST_RC="$rc"
  LAST_READY=0
  if [ -f "$KREADY" ] && [ "$(cat "$KREADY")" = "$READY_TOKEN" ]; then LAST_READY=1; fi
  return 0
}

# A case's setup broke (never a verdict): shell, jq or stub errors.
SETUP_ERR='unbound variable|command not found|syntax error|bad substitution|unexpected EOF|PREAMBLE-NOT-READY|integer expression expected|compile error|unsupported (verb|output format|jsonpath) \(stub\)'

# case_verdict <ok|fail> [reason-ERE] — exit 0 iff the last case is a PASS
# for the wanted outcome; otherwise prints why.
case_verdict() {
  local want="$1" reason="${2:-}" hit
  if [ "$LAST_READY" != 1 ]; then
    printf 'not ready — the preamble or a shipped function did not load (rc=%s): %s' \
      "$LAST_RC" "$(tail -2 "$OUT_FILE" | tr '\n' ' ')"
    return 1
  fi
  hit="$(grep -m1 -E -- "$SETUP_ERR" "$OUT_FILE" || true)"
  if [ -n "$hit" ]; then
    printf 'a setup error, never a verdict: %s' "$hit"
    return 1
  fi
  if [ "$want" = ok ]; then
    if [ "$LAST_RC" -eq 0 ]; then return 0; fi
    printf 'expected exit 0, got %s — %s' "$LAST_RC" "$(tail -3 "$OUT_FILE" | tr '\n' ' ')"
    return 1
  fi
  if [ "$LAST_RC" -eq 0 ]; then
    printf 'expected a refusal, got exit 0'
    return 1
  fi
  if [ -z "$reason" ]; then
    printf 'a refusal case must name its specific reason'
    return 1
  fi
  if grep -qE -- "$reason" "$OUT_FILE"; then return 0; fi
  printf 'refused (rc=%s) WITHOUT the expected reason [%s] — output: %s' \
    "$LAST_RC" "$reason" "$(tail -3 "$OUT_FILE" | tr '\n' ' ')"
  return 1
}
expect_ok() { # <desc> <snippet>
  local why
  run_case "$2"
  if why="$(case_verdict ok)"; then ok; else bad "$1: $why"; fi
}
expect_fail() { # <desc> <reason-ERE> <snippet>
  local why
  run_case "$3"
  if why="$(case_verdict fail "$2")"; then ok; else bad "$1: $why"; fi
}
# expect_refused <desc> <fn> <snippet> — a pure predicate's clean NO: the
# snippet ends in `refuses <fn> ...`
expect_refused() { expect_fail "$1" "^REFUSED: $2\$" "$3"; }
# ere <literal> — the literal as an anchored-safe extended regex
ere() { printf '%s' "$1" | sed 's/[][\.*^$(){}?+|]/\\&/g'; }

# Inspections of the LAST case: valid only when that case was ready.
prev_ready() {
  if [ "$LAST_READY" = 1 ]; then return 0; fi
  bad "$1: the case it inspects never became ready"
  return 1
}
# A call line is "CALL <cluster> [flags ...] <verb> ...": the verb may
# follow the cluster directly, hence the optional "(.* )?".
destructive_count() { grep -cE '^CALL [^ ]+ (.* )?(delete|patch|create) ' "$KLOG" || true; }
log_has() { grep -qE -- "$1" "$KLOG"; }
expect_zero_destructive() {
  local n
  prev_ready "$1" || return 0
  n="$(destructive_count)"
  if [ "$n" = 0 ]; then ok; else bad "$1: $n destructive call(s) reached the stub"; fi
}
expect_log() { prev_ready "$1" || return 0; if log_has "$2"; then ok; else bad "$1: no log line matches [$2]"; fi; }
expect_no_log() { prev_ready "$1" || return 0; if log_has "$2"; then bad "$1: a log line matches [$2]"; else ok; fi; }
expect_out() { prev_ready "$1" || return 0; if grep -qE -- "$2" "$OUT_FILE"; then ok; else bad "$1: the case output has no line matching [$2]"; fi; }
# expect_deletes_preconditioned — EVERY delete call in the last case carried
# a DeleteOptions UID precondition
expect_deletes_preconditioned() {
  prev_ready "$1" || return 0
  if [ "$(grep -cE '^CALL [^ ]+ (.* )?delete ' "$KLOG" || true)" = "$(grep -c '^DELETE-OPTIONS .*"preconditions":{"uid":"' "$KLOG" || true)" ]; then
    ok
  else
    bad "$1: a delete without a UID precondition reached the stub"
  fi
}
# expect_patches_pinned — EVERY patch call carried the owner's identity
# (metadata.uid on the main resource, metadata.resourceVersion on status)
expect_patches_pinned() {
  prev_ready "$1" || return 0
  if [ "$(grep -cE '^CALL [^ ]+ (.* )?patch ' "$KLOG" || true)" \
       = "$(grep -cE '^CALL [^ ]+ (.* )?patch .*"(uid|resourceVersion)":"' "$KLOG" || true)" ] \
     && ! log_has '^UNPINNED-'; then
    ok
  else
    bad "$1: a patch without the owner's UID/resourceVersion reached the stub"
  fi
}

# === 0. broken-setup controls: the verdict itself is tested first ===============
# control <desc> <PASS|FAIL wanted from the verdict> <ok|fail> <reason> <snippet>
ctl_pass=0; ctl_fail=0
control() {
  local desc="$1" want="$2" got=PASS
  run_case "$5"
  case_verdict "$3" "$4" >/dev/null || got=FAIL
  if [ "$got" = "$want" ]; then
    ctl_pass=$((ctl_pass + 1))
  else
    ctl_fail=$((ctl_fail + 1))
    printf 'aws-tuning-safety-test: CONTROL MISJUDGED %s: the verdict said %s, want %s\n' "$desc" "$got" "$want" >&2
  fi
}
RC_DROP=FNS
control "FNS withheld: a permissive refusal cannot pass" FAIL fail '.' 'refuses quorum_gone "$MAIN"'
RC_DROP=""
printf '%s\n' no_such_shipped_function > "$WORK/fn-list-broken"
cat "$FN_LIST" >> "$WORK/fn-list-broken"
RC_FN_LIST="$WORK/fn-list-broken"
control "a shipped function missing: never ready" FAIL fail '.' 'false'
RC_FN_LIST=""
control "an unbound variable in the case is a setup error, not a refusal" FAIL fail '.' \
  'printf "%s\n" "$NOT_DEFINED_IN_THIS_CASE"'
control "an undefined predicate under refuses is an error, not a refusal" FAIL fail \
  '^REFUSED: no_such_predicate$' 'refuses no_such_predicate x'
control "a jq compile error is an error, not a refusal" FAIL fail '^REFUSED: jq$' \
  'refuses jq -e "if then" <<< "{}"'
control "an unmodelled stub call is a setup error" FAIL fail '.' \
  'kput mgmt etcdcluster "$MAIN" u; kc mgmt get etcdcluster "$MAIN" -o "jsonpath={.status.conditions[?(@.type==\"A\")].status}"'
control "a refusal for ANOTHER reason fails" FAIL fail 'refusing to run beside standing EtcdCluster' \
  'KERR="apiserver down"; preflight_refuse_standing_quorums'
control "an exit 0 never counts as a refusal" FAIL fail '.' 'true'
control "a must_refuse that is accepted aborts the case" FAIL ok '' \
  'mkowned mgmt etcdcluster EtcdCluster "$MAIN"; must_refuse owned_delete etcdcluster "$MAIN"'
control "a correct refusal with its reason passes" PASS fail \
  'refusing to run beside standing EtcdCluster\(s\): etcdcluster/eqo-three' \
  'kput mgmt etcdcluster eqo-three u; preflight_refuse_standing_quorums'
control "a correct pass passes" PASS ok '' 'kfleet_ok; preflight_shared_shape; [ "$TEMPLATE_GI" = 8 ]'
if [ "$ctl_fail" -ne 0 ] || [ "$ctl_pass" -ne 11 ]; then
  printf 'aws-tuning-safety-test: %d control(s) misjudged (%d judged right, want 11) — the verdict is not trustworthy; refusing to report cases\n' \
    "$ctl_fail" "$ctl_pass" >&2
  exit 1
fi

# Offline cases cover only the machinery a mistake in which could touch
# shared or foreign state, plus the predicates whose verdicts the live
# acts gate on.

# === 1. preflight: a ready fleet passes, reading only ==============================
expect_ok "the preflight passes on a ready, empty fleet and reads the template size" '
  kfleet_ok
  preflight_images
  preflight_api_surface
  preflight_shared_shape
  preflight_refuse_standing_quorums
  preflight_refuse_fixture_collisions
  [ "$TEMPLATE_GI" = 8 ]
'
expect_zero_destructive "the passing preflight mutates nothing"
expect_log "the preflight read both rungs back from the registry" '^INDEX-VERIFY registry.example/etcd@sha256:feedfacev2$'
expect_ok "a 4Gi template (the floor) passes" 'kfleet_ok 4Gi; preflight_shared_shape; [ "$TEMPLATE_GI" = 4 ]'
expect_ok "a 13Gi template (the ceiling) passes" 'kfleet_ok 13Gi; preflight_shared_shape; [ "$TEMPLATE_GI" = 13 ]'

# === 2. standing quorums and fixture collisions: refuse, never sweep or adopt ======
expect_fail "a standing harness quorum refuses the run" \
  'refusing to run beside standing EtcdCluster\(s\): etcdcluster/eqo-three' '
  kfleet_ok; kput mgmt etcdcluster eqo-three uid-standing
  preflight_refuse_standing_quorums'
expect_zero_destructive "the standing-quorum refusal sweeps nothing"
expect_fail "a standing foreign quorum (any name) refuses the run" \
  'refusing to run beside standing EtcdCluster\(s\): etcdcluster/tenant-db' '
  kfleet_ok; kput mgmt etcdcluster tenant-db uid-foreign
  preflight_refuse_standing_quorums'
expect_zero_destructive "the foreign-quorum refusal sweeps nothing"
expect_fail "a failing fleet-wide list refuses the run (never an empty fleet)" \
  'cannot list EtcdClusters across the management cluster — a read failure is not an empty fleet' '
  KERR="apiserver down"; preflight_refuse_standing_quorums'
expect_zero_destructive "the list-error refusal mutates nothing"
for fixture in eqo-tuning-main eqo-tuning-legacy eqo-tuning-cap; do
  expect_fail "a pre-existing EtcdCluster named like a fixture ($fixture) refuses the run" \
    "refusing to run: EtcdCluster $fixture already exists — this suite never adopts or deletes a foreign object" "
    kfleet_ok; kput mgmt etcdcluster $fixture uid-foreign
    preflight_refuse_fixture_collisions"
  expect_zero_destructive "the $fixture collision adopts nothing"
done
expect_fail "a pre-existing probe ConfigMap refuses the run" \
  'refusing to run: ConfigMap eqo-tuning-uid-probe-test already exists' '
  kfleet_ok; kput mgmt configmap "$PROBE" uid-foreign
  preflight_refuse_fixture_collisions'
expect_zero_destructive "the probe collision adopts nothing"
expect_fail "a pre-existing client namespace on CLIENT_DP refuses the run" \
  'refusing to run: namespace eqo-tuning-client already exists on dp4' '
  kfleet_ok; kput "$CLIENT_DP" namespace "$TUNING_CLIENT_NS" uid-foreign
  preflight_refuse_fixture_collisions'
expect_zero_destructive "the client-namespace collision adopts nothing"
expect_fail "a failing fixture read refuses the run (never absence)" \
  'cannot read EtcdCluster eqo-tuning-main — a read failure is not an absence' '
  KERR="apiserver down"; preflight_refuse_fixture_collisions'
expect_zero_destructive "the fixture read-error refusal mutates nothing"

# === 3. the shared fleet shape: proven, never assumed, never written ================
shape_refusal() { # <desc> <reason-ERE> <setup>
  expect_fail "$1" "$2" "kfleet_ok; $3; preflight_shared_shape"
  expect_zero_destructive "$1 — nothing written"
}
shape_refusal "a Dataplane that is not Ready refuses the run" 'Dataplane dp3 is not Ready=True' \
  'kmod mgmt dataplane dp3 ".status.conditions[0].status = \"False\""'
shape_refusal "a Dataplane with two claim templates refuses the run" \
  "Dataplane dp2 does not carry the fleet's one data claim template" \
  'kmod mgmt dataplane dp2 ".spec.volumeClaimTemplates += [.spec.volumeClaimTemplates[0] | .name = \"wal\"]"'
shape_refusal "a Dataplane with no claim template refuses the run" \
  "Dataplane dp1 does not carry the fleet's one data claim template" \
  'kmod mgmt dataplane dp1 "del(.spec.volumeClaimTemplates)"'
shape_refusal "a template on another StorageClass refuses the run" \
  "Dataplane dp4 does not carry the fleet's one data claim template" \
  'kmod mgmt dataplane dp4 ".spec.volumeClaimTemplates[0].spec.storageClassName = \"gp2\""'
shape_refusal "a template size not in whole Gi refuses the run" \
  "Dataplane dp2 does not carry the fleet's one data claim template" \
  'kmod mgmt dataplane dp2 ".spec.volumeClaimTemplates[0].spec.resources.requests.storage = \"8192Mi\""'
shape_refusal "planes disagreeing on the template size refuse the run" \
  "Dataplanes disagree on the data claim template size \\(8Gi vs dp3's 10Gi\\)" \
  'kmod mgmt dataplane dp3 ".spec.volumeClaimTemplates[0].spec.resources.requests.storage = \"10Gi\""'
expect_fail "a 3Gi template (below the act-E floor) refuses the run" \
  "the fleet's data claim template is 3Gi; the EKS acts need 4-13Gi" 'kfleet_ok 3Gi; preflight_shared_shape'
expect_fail "a 14Gi template (F floor would reach the 16Gi raise) refuses the run" \
  "the fleet's data claim template is 14Gi; the EKS acts need 4-13Gi" 'kfleet_ok 14Gi; preflight_shared_shape'
shape_refusal "an Immediate-binding StorageClass refuses the run" \
  'StorageClass etcd-gp3 on dp2 is not the WaitForFirstConsumer claim shape' \
  'kmod dp2 storageclass etcd-gp3 ".volumeBindingMode = \"Immediate\""'
shape_refusal "a plane without the member StorageClass refuses the run" \
  'StorageClass etcd-gp3 is not readable on dp3' \
  'rm -f "$(kpath dp3 storageclass etcd-gp3)"'
shape_refusal "a global-default member PriorityClass refuses the run" \
  'PriorityClass etcd-multicluster-member on dp1 is a global default or preempting' \
  'kmod dp1 priorityclass etcd-multicluster-member ".globalDefault = true"'
shape_refusal "a preempting member PriorityClass refuses the run" \
  'PriorityClass etcd-multicluster-member on dp4 is a global default or preempting' \
  'kmod dp4 priorityclass etcd-multicluster-member ".preemptionPolicy = \"PreemptLowerPriority\""'
shape_refusal "a plane without the member PriorityClass refuses the run" \
  'PriorityClass etcd-multicluster-member is not readable on dp2' \
  'rm -f "$(kpath dp2 priorityclass etcd-multicluster-member)"'
shape_refusal "the C4 class PRESENT on a plane refuses the run (never deleted by the suite)" \
  'PriorityClass eqo-tuning-missing-class exists on dp3 — act C4 needs it ABSENT on every plane' \
  'kput dp3 priorityclass "$MISSING_CLASS" pc-foreign "{\"value\":1,\"preemptionPolicy\":\"Never\"}"'
shape_refusal "a CLIENT_DP outside the data planes refuses the run" \
  "CLIENT_DP dp9 is not one of the fleet's data planes" 'CLIENT_DP=dp9'
shape_refusal "a fleet with fewer planes than members refuses the run" \
  "the fleet has 2 data plane\\(s\\); the drill's quorums need 3 distinct planes" 'DATA_PLANES=(dp1 dp2); CLIENT_DP=dp2'
expect_fail "a failing shared-object read refuses the run (never a ready plane)" \
  'cannot read Dataplane dp1 — a read failure is never a ready plane' '
  KERR="apiserver down"; preflight_shared_shape'
expect_zero_destructive "the shared read-error refusal mutates nothing"

# === 4. the API surface and the operand pins ======================================
api_refusal() { # <desc> <reason-ERE> <setup> <fn>
  expect_fail "$1" "$2" "kfleet_ok; $3; $4"
  expect_zero_destructive "$1 — nothing written"
}
api_refusal "a served EtcdCluster CRD without spec.tuning refuses the run" \
  'the served EtcdCluster CRD carries no spec.tuning' \
  'kmod mgmt crd etcdclusters.etcd-multicluster.managed.openshift.io "del(.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.tuning)"' \
  preflight_api_surface
api_refusal "a Member CRD without spec.effectiveConfig on one plane refuses the run" \
  'the Member CRD on dp3 carries no spec.effectiveConfig' \
  'kmod dp3 crd members.etcd-multicluster.managed.openshift.io "del(.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.effectiveConfig)"' \
  preflight_api_surface
api_refusal "a control operator that is not ready refuses the run" \
  'the control operator is not ready on mgmt' \
  'kmod mgmt deployment etcd-multicluster-operator-controller-manager ".status.readyReplicas = 0"' \
  preflight_api_surface
api_refusal "a member operator not ready on one plane refuses the run" \
  'the member operator is not ready on dp2' \
  'kmod dp2 deployment etcd-multicluster-member-operator-controller-manager "del(.status.readyReplicas)"' \
  preflight_api_surface
api_refusal "a tag-only V1 operand ref refuses the run" \
  "ECR_ETCD_IMAGE_V1 \\('registry\\.example/etcd:4\\.22'\\) is not digest-pinned" \
  'IMG_V1="registry.example/etcd:4.22"' preflight_images
api_refusal "a V2 digest that is not the committed cache's refuses the run" \
  "images.env's V2 digest sha256:otherdigest is not the committed cache's sha256:feedfacev2" \
  'IMG_V2="registry.example/etcd@sha256:otherdigest"' preflight_images
api_refusal "a rung the registry does not serve with both arches refuses the run" \
  'ECR does not serve the V1 composed index sha256:feedfacev1 with both arches' \
  'KINDEX_FAIL="$ETCD_IMAGE_V1_DIGEST"' preflight_images

# === 5. ownership: create-response UIDs, preconditioned deletes ====================
expect_ok "a create response proving kind, name and UID registers" '
  owned_register etcdcluster "$MAIN" "{\"kind\":\"EtcdCluster\",\"metadata\":{\"name\":\"$MAIN\",\"uid\":\"u-1\"}}"
  [ "${OWNED[etcdcluster/$MAIN]}" = u-1 ] && [ "$CLEANUP_ERRORS" = 0 ]'
expect_ok "a response naming another object is NOT registered (and counted)" '
  must_refuse owned_register etcdcluster "$MAIN" "{\"kind\":\"EtcdCluster\",\"metadata\":{\"name\":\"other\",\"uid\":\"u-1\"}}"
  [ -z "${OWNED[etcdcluster/$MAIN]:-}" ] && [ "$CLEANUP_ERRORS" = 1 ]'
expect_out "the refused registration says why" "does not prove this run's ownership \\(kind=etcdcluster name=other uid=u-1\\)"
expect_ok "a response without a UID is NOT registered" '
  must_refuse owned_register configmap "$PROBE" "{\"kind\":\"ConfigMap\",\"metadata\":{\"name\":\"$PROBE\"}}"
  [ -z "${OWNED[configmap/$PROBE]:-}" ]'
expect_ok "a response of another kind is NOT registered" '
  must_refuse owned_register namespace "$TUNING_CLIENT_NS" "{\"kind\":\"ConfigMap\",\"metadata\":{\"name\":\"$TUNING_CLIENT_NS\",\"uid\":\"u-2\"}}"
  [ -z "${OWNED[namespace/$TUNING_CLIENT_NS]:-}" ]'
expect_ok "an unregistered object is never deleted (no call, counted)" '
  kput mgmt etcdcluster "$MAIN" uid-foreign
  must_refuse owned_delete etcdcluster "$MAIN"
  kexists mgmt etcdcluster "$MAIN" && [ "$CLEANUP_ERRORS" = 1 ]'
expect_zero_destructive "the unregistered delete reached no API call"
expect_out "the unregistered delete says why" 'was never registered from a create response — NOT deleted \(never a name-only delete\)'
expect_ok "a registered quorum is removed by a UID-preconditioned raw DELETE" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  owned_delete etcdcluster "$MAIN"
  ! kexists mgmt etcdcluster "$MAIN" && [ "$CLEANUP_ERRORS" = 0 ]'
expect_log "the delete named the create-response UID" \
  '^DELETE-OPTIONS /apis/etcd-multicluster.managed.openshift.io/v1alpha1/namespaces/etcd-multicluster/etcdclusters/eqo-tuning-main .*"uid":"uid-created-1"'
expect_deletes_preconditioned "the registered delete"
expect_ok "an object REPLACED under the same name is refused by the API, kept, and counted" '
  mkowned mgmt etcdcluster EtcdCluster "$LEGACY"
  kreplace mgmt etcdcluster "$LEGACY"
  must_refuse owned_delete etcdcluster "$LEGACY"
  kexists mgmt etcdcluster "$LEGACY" && [ "$(kuid mgmt etcdcluster "$LEGACY")" != uid-created-1 ] && [ "$CLEANUP_ERRORS" = 1 ]'
expect_no_log "the replaced object was never deleted" '^DELETED '
expect_out "the replaced object's refusal cites the UID precondition" "exists but is NOT this run's \\(the API refused the UID precondition\\) — NOT deleted"
expect_ok "an already-gone registered object counts as removed (NotFound)" '
  mkowned mgmt configmap ConfigMap "$PROBE"
  rm -f "$(kpath mgmt configmap "$PROBE")"
  owned_delete configmap "$PROBE" && [ "$CLEANUP_ERRORS" = 0 ]'
expect_ok "an API error on delete is reported unverified (counted, not passed)" '
  mkowned mgmt etcdcluster EtcdCluster "$CAP"
  KDELETE_FAIL="etcdcluster/$CAP"
  must_refuse owned_delete etcdcluster "$CAP"
  kexists mgmt etcdcluster "$CAP" && [ "$CLEANUP_ERRORS" = 1 ]'
expect_out "the API-error delete is reported as unverified" 'deleting etcdcluster eqo-tuning-cap failed \(API/RBAC error\) — removal unverified'
expect_ok "the client namespace is deleted on CLIENT_DP through its own preconditioned path" '
  mkowned "$CLIENT_DP" namespace Namespace "$TUNING_CLIENT_NS"
  owned_delete namespace "$TUNING_CLIENT_NS"
  ! kexists "$CLIENT_DP" namespace "$TUNING_CLIENT_NS"'
expect_log "the namespace delete went to CLIENT_DP's raw namespace path" '^CALL dp4 delete --raw /api/v1/namespaces/eqo-tuning-client -f -$'
expect_deletes_preconditioned "the namespace delete"
expect_fail "raw_delete_target refuses a kind the suite never owns" \
  '^raw_delete_target: unknown kind dataplane$' 'raw_delete_target dataplane dp1'
expect_refused "owned_wait_gone does not read a failed read as gone" owned_wait_gone '
  OWNED[etcdcluster/$MAIN]=u; KERR="apiserver down"; refuses owned_wait_gone etcdcluster "$MAIN" 5'
expect_refused "quorum_gone does not read a failed read as absence" quorum_gone \
  'KERR="apiserver down"; refuses quorum_gone "$MAIN"'
expect_refused "quorum_gone is false while the quorum stands" quorum_gone \
  'kput mgmt etcdcluster "$MAIN" u; refuses quorum_gone "$MAIN"'
expect_ok "quorum_gone is true once the quorum is absent" 'quorum_gone "$MAIN"'
expect_refused "ns_gone_everywhere does not read a failed read as absence" ns_gone_everywhere \
  'KERR="apiserver down"; refuses ns_gone_everywhere some-ns'
expect_refused "ns_gone_everywhere is false while any plane keeps the namespace" ns_gone_everywhere \
  'kput dp3 namespace some-ns u; refuses ns_gone_everywhere some-ns'
expect_refused "ns_gone_everywhere refuses an empty namespace name" ns_gone_everywhere \
  'refuses ns_gone_everywhere ""'
expect_ok "ns_gone_everywhere is true when no plane has it" 'ns_gone_everywhere some-ns'

# === 6. owned writes: the UID rides every patch ======================================
expect_fail "an unregistered fixture is never patched (refused before any call)" \
  '^owned_patch: etcdcluster eqo-tuning-main was never registered from a create response — refusing to write it$' '
  kput mgmt etcdcluster "$MAIN" uid-foreign
  owned_patch etcdcluster "$MAIN" "{\"spec\":{\"tuning\":{\"logLevel\":\"Debug\"}}}"'
expect_zero_destructive "the unregistered patch reached no API call"
expect_ok "a registered fixture's merge patch carries its UID and lands" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  owned_patch etcdcluster "$MAIN" "{\"spec\":{\"tuning\":{\"logLevel\":\"Debug\"}}}" >/dev/null
  [ "$(kget_json mgmt etcdcluster "$MAIN" | jq -r .spec.tuning.logLevel)" = Debug ]'
expect_log "the patch pinned metadata.uid to the create-response UID" '^CALL mgmt .* patch etcdcluster eqo-tuning-main --type=merge -p .*"uid":"uid-created-1"'
expect_patches_pinned "the registered merge patch"
expect_ok "a patch to an object REPLACED under the name is refused by the API and changes nothing" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  kreplace mgmt etcdcluster "$MAIN"
  must_refuse owned_patch etcdcluster "$MAIN" "{\"spec\":{\"tuning\":{\"logLevel\":\"Debug\"}}}"
  [ "$(kget_json mgmt etcdcluster "$MAIN" | jq -r ".spec.tuning.logLevel // \"unset\"")" = unset ]'
expect_no_log "the replaced object was never patched" '^PATCHED '
expect_out "the API refused the pinned UID as immutable" 'metadata\.uid: Invalid value: "uid-created-1": field is immutable'
expect_fail "a patch that is not a JSON object is refused before any call" \
  '^owned_patch: the patch for etcdcluster eqo-tuning-main is not a JSON object — refusing$' '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  owned_patch etcdcluster "$MAIN" "[{\"op\":\"remove\",\"path\":\"/spec\"}]"'
expect_no_log "the non-object patch reached no API call" '^CALL [^ ]+ (.* )?patch '
expect_fail "a non-fixture kind is never patched" '^owned_patch: dataplane is not a patchable fixture kind$' '
  OWNED[dataplane/dp1]=dp-uid-dp1
  owned_patch dataplane dp1 "{\"spec\":{}}"'
expect_no_log "the non-fixture patch reached no API call" '^CALL [^ ]+ (.* )?patch '
expect_fail "an unsupported patch option is refused" '^owned_patch: unsupported option --subresource=scale$' '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  owned_patch etcdcluster "$MAIN" "{\"spec\":{}}" --subresource=scale'
expect_ok "a status write re-reads the UID and pins the resourceVersion it read" '
  mkowned mgmt etcdcluster EtcdCluster "$LEGACY"
  owned_patch etcdcluster "$LEGACY" "{\"status\":{\"knownMembers\":[{\"memberName\":\"x\",\"dataPlane\":\"dp1\"}]}}" --subresource=status >/dev/null
  [ "$(kget_json mgmt etcdcluster "$LEGACY" | jq -r ".status.knownMembers[0].memberName")" = x ]'
expect_log "the status patch carried the read resourceVersion" '^CALL mgmt .* patch etcdcluster eqo-tuning-legacy --type=merge --subresource=status -p .*"resourceVersion":"1"'
expect_patches_pinned "the status patch"
expect_fail "a status write to a REPLACED object is refused before the write (the drop-prone path)" \
  "is not this run's object \\(uid uid-replaced-2, registered uid-created-1\\) — refusing its status write" '
  mkowned mgmt etcdcluster EtcdCluster "$LEGACY"
  kreplace mgmt etcdcluster "$LEGACY"
  owned_patch etcdcluster "$LEGACY" "{\"status\":{\"knownMembers\":[]}}" --subresource=status'
expect_no_log "the replaced object's status was never written" '^CALL [^ ]+ (.* )?patch '
expect_ok "a replacement landing between the status read and write is refused (RV), and the retry refuses the new UID" '
  mkowned mgmt etcdcluster EtcdCluster "$LEGACY"
  printf "mgmt/etcdcluster/%s" "$LEGACY" > "$KSTORE/.replace"
  must_refuse owned_patch etcdcluster "$LEGACY" "{\"status\":{\"knownMembers\":[]}}" --subresource=status
  [ "$(kget_json mgmt etcdcluster "$LEGACY" | jq -r ".status.knownMembers // \"unset\"")" = unset ]'
expect_no_log "the raced status write never landed" '^PATCHED '
expect_out "the retry read the replacement and refused it by UID" "is not this run's object \\(uid uid-replaced-2, registered uid-created-1\\)"
expect_ok "a concurrent status write by the operator is retried on our own object" '
  mkowned mgmt etcdcluster EtcdCluster "$LEGACY"
  : > "$KSTORE/.conflict"
  owned_patch etcdcluster "$LEGACY" "{\"status\":{\"knownMembers\":[{\"memberName\":\"y\",\"dataPlane\":\"dp1\"}]}}" --subresource=status >/dev/null
  [ "$(kget_json mgmt etcdcluster "$LEGACY" | jq -r ".status.knownMembers[0].memberName")" = y ]'
expect_log "the retry pinned the fresh resourceVersion" '^CALL mgmt .* --subresource=status -p .*"resourceVersion":"2"'
expect_fail "a status write whose read fails is refused" \
  '^owned_patch: cannot read etcdcluster eqo-tuning-legacy before its status write — refusing$' '
  OWNED[etcdcluster/$LEGACY]=u; KERR="apiserver down"
  owned_patch etcdcluster "$LEGACY" "{\"status\":{}}" --subresource=status'

# === 7. cleanup and retirement: only what this run registered =======================
expect_ok "cleanup removes only registered fixtures, preconditioned, and leaves foreign objects" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  mkowned mgmt configmap ConfigMap "$PROBE"
  mkowned "$CLIENT_DP" namespace Namespace "$TUNING_CLIENT_NS"
  kput mgmt etcdcluster tenant-db uid-foreign
  cleanup
  ! kexists mgmt etcdcluster "$MAIN" && ! kexists mgmt configmap "$PROBE" \
    && ! kexists "$CLIENT_DP" namespace "$TUNING_CLIENT_NS" && kexists mgmt etcdcluster tenant-db \
    && [ "$CLEANUP_ERRORS" = 0 ]'
expect_deletes_preconditioned "cleanup's deletes"
expect_no_log "cleanup never touched the foreign quorum" 'tenant-db'
expect_ok "cleanup continues past a failing delete and reports it" '
  mkowned mgmt etcdcluster EtcdCluster "$CAP"
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  KDELETE_FAIL="etcdcluster/$CAP"
  cleanup
  kexists mgmt etcdcluster "$CAP" && ! kexists mgmt etcdcluster "$MAIN" && [ "$CLEANUP_ERRORS" = 1 ]'
expect_out "the incomplete cleanup is reported for manual removal" 'cleanup: 1 step\(s\) incomplete or unverified — manual removal needed'
expect_ok "cleanup leaves a replaced fixture in place and reports it" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  kreplace mgmt etcdcluster "$MAIN"
  cleanup
  kexists mgmt etcdcluster "$MAIN" && [ "$CLEANUP_ERRORS" = 1 ]'
expect_ok "cleanup stops a running writer before removing anything" '
  WRITER_ACTIVE=1; cleanup'
expect_log "cleanup stopped the writer" '^STOP-WRITER eqo-tuning-main$'
expect_ok "cleanup with nothing registered issues no delete" 'cleanup'
expect_zero_destructive "the empty cleanup"
expect_ok "cleanup is idempotent and bounded: a second pass issues nothing for removed fixtures" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  mkowned "$CLIENT_DP" namespace Namespace "$TUNING_CLIENT_NS"
  cleanup
  n1="$(grep -c "^DELETED " "$KLOG" || true)"
  cleanup
  n2="$(grep -c "^DELETED " "$KLOG" || true)"
  calls="$(grep -cE "^CALL [^ ]+ (.* )?delete " "$KLOG" || true)"
  [ "$n1" = 2 ] && [ "$n2" = 2 ] && [ "$calls" = 2 ] && [ "${#OWNED[@]}" = 0 ] && [ "$CLEANUP_ERRORS" = 0 ]'
expect_deletes_preconditioned "the idempotent cleanup's deletes"
expect_ok "a refused fixture stays registered: each pass is ONE preconditioned delete, never by name" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  kreplace mgmt etcdcluster "$MAIN"
  cleanup
  cleanup
  calls="$(grep -cE "^CALL [^ ]+ (.* )?delete " "$KLOG" || true)"
  kexists mgmt etcdcluster "$MAIN" && [ "$calls" = 2 ] && [ "$CLEANUP_ERRORS" = 2 ] \
    && [ "${OWNED[etcdcluster/$MAIN]}" = uid-created-1 ]'
expect_no_log "the refused fixture was never deleted" '^DELETED '
expect_deletes_preconditioned "the refused fixture's delete attempts"
expect_ok "retire_quorum removes this run's quorum, proves its namespaces gone and forgets it" '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  retire_quorum "$MAIN" fleet-ns-main
  ! kexists mgmt etcdcluster "$MAIN" && [ -z "${OWNED[etcdcluster/$MAIN]:-}" ]'
expect_log "retirement waited on the plane namespace" '^WAIT 900 plane namespace fleet-ns-main gone'
expect_fail "retire_quorum fails while a plane keeps the quorum's namespace" \
  'timed out after 900s waiting for: plane namespace fleet-ns-main gone from every plane' '
  mkowned mgmt etcdcluster EtcdCluster "$MAIN"
  kput dp2 namespace fleet-ns-main u
  retire_quorum "$MAIN" fleet-ns-main'
expect_fail "retire_quorum refuses a quorum this run never registered" \
  'cannot retire eqo-tuning-main — see the cleanup warning above' '
  kput mgmt etcdcluster "$MAIN" uid-foreign
  retire_quorum "$MAIN" fleet-ns-main'
expect_no_log "the unregistered retirement deleted nothing" '^DELETED '
expect_out "the unregistered retirement names the missing registration" 'etcdcluster eqo-tuning-main was never registered from a create response — NOT deleted'

# === 8. shared state: compared by identity, never written ===========================
expect_ok "the shared snapshot is stable on an unchanged fleet" '
  kfleet_ok; a="$(shared_snapshot)"; b="$(shared_snapshot)"
  [ -n "$a" ] && [ "$a" = "$b" ] && [ "$(printf "%s\n" "$a" | grep -c .)" = 12 ]'
expect_zero_destructive "the shared snapshot reads only"
expect_ok "a template rewritten with reordered keys is the same template" '
  kfleet_ok; a="$(shared_snapshot)"
  kmod mgmt dataplane dp1 ".spec.volumeClaimTemplates[0].spec |= (to_entries | reverse | from_entries)"
  [ "$a" = "$(shared_snapshot)" ]'
snapshot_drift() { # <desc> <mutation>
  expect_ok "$1" "kfleet_ok; a=\"\$(shared_snapshot)\"; $2; [ \"\$a\" != \"\$(shared_snapshot)\" ]"
}
snapshot_drift "a Dataplane REPLACED under its name (new UID) is caught" 'kreplace mgmt dataplane dp2'
snapshot_drift "a changed claim template is caught" \
  'kmod mgmt dataplane dp3 ".spec.volumeClaimTemplates[0].spec.resources.requests.storage = \"16Gi\""'
snapshot_drift "a replaced StorageClass is caught" 'kreplace dp1 storageclass etcd-gp3'
snapshot_drift "a replaced member PriorityClass is caught" 'kreplace dp4 priorityclass etcd-multicluster-member'
snapshot_drift "a changed member PriorityClass value is caught" 'kmod dp2 priorityclass etcd-multicluster-member ".value = 5"'
expect_refused "a failed shared read is never a baseline" shared_snapshot \
  'kfleet_ok; KERR="apiserver down"; refuses shared_snapshot'
expect_refused "a missing shared object is never a baseline" shared_snapshot \
  'kfleet_ok; rm -f "$(kpath dp3 priorityclass etcd-multicluster-member)"; refuses shared_snapshot'

# === 9. maintenance: the gate holds until ACTUAL recovery ===========================
# The status shapes (ADR-0057 D7, the combined API): status.maintenance.
# recovery is a POINTER (omitted/null = absent, any object = a durable
# ambiguous claim), status.maintenance.action is omitzero (omitted = none;
# present = configured with a non-empty memberID, else malformed).
SETTLED='{"status":{"maintenance":{"pendingMembers":[]},"conditions":[{"type":"MaintenanceDefrag","status":"False","reason":"Idle"},{"type":"QuorumHealthy","status":"True"}]}}'
mut_snippet() { # <jq-mutation of SETTLED> — sets $j and $now in the case
  printf '%s' "now=\$(date +%s); j=\"\$(printf '%s' '$SETTLED' | jq -c --arg fut \"\$(iso_at \$((now + 600)))\" --arg past \"\$(iso_at \$((now - 600)))\" '$1')\""
}
maint_case() { # <ok|refused> <desc> <jq-mutation of SETTLED> <fn: settled|cooling|ambiguous>
  local snippet
  if [ "$1" = ok ]; then
    snippet="$(mut_snippet "$3"); maintenance_$4_json \"\$j\" \"\$now\""
    expect_ok "$2" "$snippet"
  else
    snippet="$(mut_snippet "$3"); refuses maintenance_$4_json \"\$j\" \"\$now\""
    expect_refused "$2" "maintenance_$4_json" "$snippet"
  fi
}
# verdict_case <desc> <exact verdict line> <jq-mutation of SETTLED>
verdict_case() {
  local snippet
  snippet="$(mut_snippet "$3"); maintenance_verdict_json \"\$j\" \"\$now\""
  if [ "$2" = settled ]; then
    expect_ok "$1" "$snippet"
    expect_out "$1 — prints the verdict" '^settled$'
  else
    expect_fail "$1" "^$(ere "$2")\$" "$snippet"
  fi
}
maint_case ok      "settled: no pending, no cool-down, verdict not active, healthy" '.' settled
maint_case ok      "settled: a cool-down already in the past" '.status.maintenance.cooldownUntil = $past' settled
maint_case refused "not settled: a pending cycle" '.status.maintenance.pendingMembers = [{"name":"m1"}]' settled
maint_case refused "not settled: a running cool-down (an ambiguous outcome)" '.status.maintenance.cooldownUntil = $fut' settled
maint_case refused "not settled: an unparsable cool-down holds" '.status.maintenance.cooldownUntil = "soon"' settled
maint_case refused "not settled: the defrag verdict active" '.status.conditions[0].status = "True"' settled
maint_case refused "not settled: no defrag verdict at all" '.status.conditions = [.status.conditions[1]]' settled
maint_case refused "not settled: the quorum unhealthy" '.status.conditions[1].status = "False"' settled
maint_case refused "not settled: a durable recovery claim, even with the cool-down expired, nothing pending and healthy" \
  '.status.maintenance += {recovery: {memberID: "m2"}, cooldownUntil: $past, pendingMembers: []}' settled
maint_case refused "not settled: a configured action intent" '.status.maintenance.action = {memberID: "m1"}' settled
maint_case ok      "cooling: a cool-down in the future" '.status.maintenance.cooldownUntil = $fut' cooling
maint_case ok      "cooling: an unparsable cool-down counts as cooling (fail closed)" '.status.maintenance.cooldownUntil = "soon"' cooling
maint_case refused "not cooling: a past cool-down" '.status.maintenance.cooldownUntil = $past' cooling
maint_case refused "not cooling: no cool-down" '.' cooling
maint_case ok      "ambiguous: a durable recovery claim is on record" '.status.maintenance.recovery = {memberID: "m2"}' ambiguous
maint_case ok      "ambiguous: a recovery claim with the cool-down already expired" \
  '.status.maintenance += {recovery: {memberID: "m2"}, cooldownUntil: $past}' ambiguous
maint_case ok      "ambiguous: an empty recovery object is still a non-null claim" '.status.maintenance.recovery = {}' ambiguous
maint_case ok      "ambiguous: a running cool-down" '.status.maintenance.cooldownUntil = $fut' ambiguous
maint_case ok      "ambiguous: an unparsable cool-down (fail closed)" '.status.maintenance.cooldownUntil = "soon"' ambiguous
maint_case refused "not ambiguous: a settled record" '.' ambiguous
maint_case refused "not ambiguous: recovery explicitly null and the cool-down past (recovered)" \
  '.status.maintenance += {recovery: null, cooldownUntil: $past}' ambiguous

# The verdict itself: settled only on ACTUAL recovery, each refusal naming
# its exact reason.
verdict_case "verdict settled: the clean record" settled '.'
verdict_case "verdict settled: recovery null is the absent pointer" settled '.status.maintenance.recovery = null'
verdict_case "verdict settled: recovery and action omitted, cool-down past (the recovered control)" settled \
  '.status.maintenance += {cooldownUntil: $past, lastCheckTime: $past}'
verdict_case "verdict settled: a claim CLEARED (recovery null) after its cool-down, Idle, healthy" settled \
  '.status.maintenance += {recovery: null, cooldownUntil: $past, lastCheckTime: $past, pendingMembers: []}'
verdict_case "verdict settled: no maintenance record at all (never ran), verdict condition Idle" settled 'del(.status.maintenance)'
verdict_case "verdict settled: pendingMembers null and cooldownUntil empty" settled \
  '.status.maintenance += {pendingMembers: null, cooldownUntil: ""}'
verdict_case "verdict: a durable recovery claim refuses" \
  'unsettled: durable ambiguous claim (status.maintenance.recovery present)' '.status.maintenance.recovery = {memberID: "m2"}'
verdict_case "verdict: a recovery claim refuses although the cool-down expired, nothing is pending and the quorum is healthy" \
  'unsettled: durable ambiguous claim (status.maintenance.recovery present)' \
  '.status.maintenance += {recovery: {memberID: "m2"}, cooldownUntil: $past, pendingMembers: [], lastCheckTime: $past}'
verdict_case "verdict: an empty recovery object is still a claim" \
  'unsettled: durable ambiguous claim (status.maintenance.recovery present)' '.status.maintenance.recovery = {}'
verdict_case "verdict: a recovery claim outranks an action intent" \
  'unsettled: durable ambiguous claim (status.maintenance.recovery present)' \
  '.status.maintenance += {recovery: {memberID: "m2"}, action: {memberID: "m1"}}'
verdict_case "verdict: a string recovery is malformed" \
  'unsettled: malformed status.maintenance.recovery' '.status.maintenance.recovery = "m2"'
verdict_case "verdict: an array recovery is malformed" \
  'unsettled: malformed status.maintenance.recovery' '.status.maintenance.recovery = ["m2"]'
verdict_case "verdict: a configured action is an in-flight intent" \
  'unsettled: in-flight intent (status.maintenance.action configured for m1)' '.status.maintenance.action = {memberID: "m1"}'
verdict_case "verdict: an empty action object is malformed (present, not configured)" \
  'unsettled: malformed status.maintenance.action (present but not configured)' '.status.maintenance.action = {}'
verdict_case "verdict: an action with an empty memberID is malformed" \
  'unsettled: malformed status.maintenance.action (present but not configured)' '.status.maintenance.action = {memberID: ""}'
verdict_case "verdict: a null action is malformed (omitzero never writes null)" \
  'unsettled: malformed status.maintenance.action (present but not configured)' '.status.maintenance.action = null'
verdict_case "verdict: a non-string memberID is malformed" \
  'unsettled: malformed status.maintenance.action (present but not configured)' '.status.maintenance.action = {memberID: 7}'
verdict_case "verdict: a non-object maintenance record is malformed" \
  'unsettled: malformed status.maintenance (not an object)' '.status.maintenance = "done"'
verdict_case "verdict: an array maintenance record is malformed" \
  'unsettled: malformed status.maintenance (not an object)' '.status.maintenance = []'
verdict_case "verdict: a non-array pendingMembers is malformed" \
  'unsettled: malformed status.maintenance.pendingMembers' '.status.maintenance.pendingMembers = {"m1": true}'
verdict_case "verdict: a pending cycle" 'unsettled: pending cycle' '.status.maintenance.pendingMembers = [{"name":"m1"}]'
verdict_case "verdict: a non-string cooldownUntil is malformed" \
  'unsettled: malformed status.maintenance.cooldownUntil' '.status.maintenance.cooldownUntil = 5'
verdict_case "verdict: an unparsable cooldownUntil" \
  'unsettled: unparsable status.maintenance.cooldownUntil' '.status.maintenance.cooldownUntil = "soon"'
verdict_case "verdict: a running cool-down" 'unsettled: cool-down running' '.status.maintenance.cooldownUntil = $fut'
verdict_case "verdict: no MaintenanceDefrag condition" \
  'unsettled: MaintenanceDefrag condition missing or duplicated' '.status.conditions = [.status.conditions[1]]'
verdict_case "verdict: a duplicated MaintenanceDefrag condition" \
  'unsettled: MaintenanceDefrag condition missing or duplicated' '.status.conditions += [.status.conditions[0]]'
verdict_case "verdict: the defrag verdict active" 'unsettled: MaintenanceDefrag active' '.status.conditions[0].status = "True"'
verdict_case "verdict: the quorum unhealthy" 'unsettled: quorum not healthy' '.status.conditions[1].status = "False"'
verdict_case "verdict: no QuorumHealthy condition" 'unsettled: quorum not healthy' '.status.conditions = [.status.conditions[0]]'
verdict_case "verdict: no status at all" 'unsettled: no readable status' 'del(.status)'
expect_fail "verdict: unparsable JSON is an unreadable record, never settled" \
  '^unsettled: unreadable maintenance record$' 'maintenance_verdict_json "{not json" "$(date +%s)"'

expect_ok "the recovery gate opens on a settled, ready quorum" "
  kput mgmt etcdcluster \"\$MAIN\" u '$SETTLED'
  wait_maintenance_recovered \"\$MAIN\" test"
expect_zero_destructive "the recovery gate reads only"
expect_fail "the recovery gate holds on a running cool-down" \
  'timed out after [0-9]+s waiting for: \[test\] eqo-tuning-main maintenance settled' "
  now=\$(date +%s)
  kput mgmt etcdcluster \"\$MAIN\" u \"\$(printf '%s' '$SETTLED' | jq -c --arg c \"\$(iso_at \$((now + 600)))\" '.status.maintenance.cooldownUntil = \$c')\"
  wait_maintenance_recovered \"\$MAIN\" test"
# Read from the cooling case's own log (the next case resets it): the
# held gate's budget is the cool-down's remainder plus a cycle.
b="$(sed -n '/^WAIT [0-9]* .*maintenance settled/{s/^WAIT \([0-9]*\) .*/\1/p;q;}' "$KLOG" || true)"
if [ "$LAST_READY" = 1 ] && [ -n "$b" ] && [ "$b" -ge 1400 ]; then ok; else bad "a cool-down's gate budget does not cover the cool-down plus a cycle (got '${b:-none}')"; fi
expect_out "the held gate names the cool-down" 'is cooling down after an ambiguous defrag \(unsettled: cool-down running\)'
expect_fail "the recovery gate holds on a durable recovery claim although the cool-down expired, nothing is pending and the quorum is healthy" \
  'timed out after 1140s waiting for: \[test\] eqo-tuning-main maintenance settled' "
  now=\$(date +%s)
  kput mgmt etcdcluster \"\$MAIN\" u \"\$(printf '%s' '$SETTLED' | jq -c --arg c \"\$(iso_at \$((now - 600)))\" '.status.maintenance += {recovery: {memberID: \"m2\"}, cooldownUntil: \$c}')\"
  wait_maintenance_recovered \"\$MAIN\" test"
expect_out "the held gate names the durable claim" 'is not settled \(unsettled: durable ambiguous claim \(status\.maintenance\.recovery present\)\)'
expect_zero_destructive "the held gate wrote nothing"
expect_fail "the recovery gate holds on an in-flight action intent" \
  'timed out after 1140s waiting for: \[test\] eqo-tuning-main maintenance settled' "
  kput mgmt etcdcluster \"\$MAIN\" u \"\$(printf '%s' '$SETTLED' | jq -c '.status.maintenance.action = {memberID: \"m1\"}')\"
  wait_maintenance_recovered \"\$MAIN\" test"
expect_out "the held gate names the intent" 'is not settled \(unsettled: in-flight intent \(status\.maintenance\.action configured for m1\)\)'
expect_fail "the recovery gate holds on a malformed action" \
  'timed out after 1140s waiting for: \[test\] eqo-tuning-main maintenance settled' "
  kput mgmt etcdcluster \"\$MAIN\" u \"\$(printf '%s' '$SETTLED' | jq -c '.status.maintenance.action = {}')\"
  wait_maintenance_recovered \"\$MAIN\" test"
expect_out "the held gate names the malformed action" 'malformed status\.maintenance\.action \(present but not configured\)'
expect_ok "the recovery gate opens once the claim is CLEARED (recovered), and not before" "
  now=\$(date +%s)
  kput mgmt etcdcluster \"\$MAIN\" u \"\$(printf '%s' '$SETTLED' | jq -c --arg c \"\$(iso_at \$((now - 600)))\" '.status.maintenance += {recovery: {memberID: \"m2\"}, cooldownUntil: \$c}')\"
  must_refuse maintenance_settled \"\$MAIN\"
  kmod mgmt etcdcluster \"\$MAIN\" '.status.maintenance.recovery = null'
  wait_maintenance_recovered \"\$MAIN\" test"
expect_fail "the recovery gate holds while a cycle is pending" \
  'timed out after 1140s waiting for: \[test\] eqo-tuning-main maintenance settled' "
  kput mgmt etcdcluster \"\$MAIN\" u \"\$(printf '%s' '$SETTLED' | jq -c '.status.maintenance.pendingMembers = [{\"name\":\"m2\"}]')\"
  wait_maintenance_recovered \"\$MAIN\" test"
expect_out "the held gate names the pending cycle" 'is not settled \(unsettled: pending cycle\)'
expect_fail "the recovery gate holds when voters are not ready" \
  'timed out after 180s waiting for: \[test\] eqo-tuning-main ready voters after maintenance' "
  kput mgmt etcdcluster \"\$MAIN\" u '$SETTLED'; KVOTERS_BAD=1
  wait_maintenance_recovered \"\$MAIN\" test"
expect_fail "the recovery gate never opens on a failed read" \
  'cannot read eqo-tuning-main — a read failure is never a recovered quorum' '
  KERR="apiserver down"; wait_maintenance_recovered "$MAIN" test'
expect_refused "the live settled check never reads a failed read as settled" maintenance_settled \
  'KERR="apiserver down"; refuses maintenance_settled "$MAIN"'
expect_ok "lastCheckTime after the fragmentation passes" '
  now=$(date +%s); last_check_after_json "{\"status\":{\"maintenance\":{\"lastCheckTime\":\"$(iso_at $((now + 5)))\"}}}" "$now"'
expect_refused "lastCheckTime before the fragmentation fails" last_check_after_json '
  now=$(date +%s); refuses last_check_after_json "{\"status\":{\"maintenance\":{\"lastCheckTime\":\"$(iso_at $((now - 5)))\"}}}" "$now"'
expect_refused "no lastCheckTime fails" last_check_after_json 'refuses last_check_after_json "{}" "$(date +%s)"'
expect_ok "leader-last samples pass when the leader is always last" '
  f="$KSTORE/samples"; printf "m3;m1,m2,m3\nm3;m2,m3\nm3;m3\n" > "$f"; leader_last_samples_ok "$f"'
expect_refused "a sample with the leader ahead of a follower fails" leader_last_samples_ok '
  f="$KSTORE/samples"; printf "m3;m1,m2,m3\nm3;m3,m1\n" > "$f"; refuses leader_last_samples_ok "$f"'
expect_refused "no usable sample (vacuous) fails" leader_last_samples_ok '
  f="$KSTORE/samples"; printf "unknown;m1,m2\nm3;m3\n" > "$f"; refuses leader_last_samples_ok "$f"'

# === 10. per-voter, serial, retention and gauge predicates ===========================
expect_ok "a Running, Ready, live pod is ready" \
  'pod_ready_json "{\"status\":{\"phase\":\"Running\",\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]},\"metadata\":{}}"'
expect_refused "a pod not Ready is not ready" pod_ready_json \
  'refuses pod_ready_json "{\"status\":{\"phase\":\"Running\",\"conditions\":[{\"type\":\"Ready\",\"status\":\"False\"}]},\"metadata\":{}}"'
expect_refused "a terminating pod is not ready" pod_ready_json \
  'refuses pod_ready_json "{\"status\":{\"phase\":\"Running\",\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]},\"metadata\":{\"deletionTimestamp\":\"x\"}}"'
expect_refused "a Pending pod is not ready" pod_ready_json 'refuses pod_ready_json "{\"status\":{\"phase\":\"Pending\"},\"metadata\":{}}"'
ML='{"members":[{"name":"a","isLearner":false},{"name":"b"},{"name":"c"}]}'
expect_ok "etcd lists exactly the ready members as voters" "voters_match_json '$ML' \"\$(printf 'c\nb\na\n')\""
expect_refused "a learner is not a voter" voters_match_json \
  "refuses voters_match_json '{\"members\":[{\"name\":\"a\"},{\"name\":\"b\"},{\"name\":\"c\",\"isLearner\":true}]}' \"\$(printf 'a\nb\nc\n')\""
expect_refused "an extra etcd member fails the match" voters_match_json "refuses voters_match_json '$ML' \"\$(printf 'a\nb\n')\""
expect_refused "a missing etcd member fails the match" voters_match_json "refuses voters_match_json '$ML' \"\$(printf 'a\nb\nc\nd\n')\""
expect_refused "no ready members never matches" voters_match_json "refuses voters_match_json '{\"members\":[]}' ''"
# The gauge fixtures are the REAL `etcdctl endpoint status -w json` shapes.
# The earlier fixtures carried an invented Status.quota key — the very key
# the predicate read — so the battery agreed with the bug instead of with
# etcd, and no case fed it the field-absent shape a 3.5 client produces.
# es36 <quota>... — an etcd 3.6 client's array, one endpoint per quota
# (Status.dbSizeQuota); es35 <n> — a 3.5 client's array against the same
# 3.6 server: the same keys, dbSizeQuota absent.
es36() {
  local q out="" i=0
  for q in "$@"; do
    i=$((i + 1))
    out+="${out:+,}{\"Endpoint\":\"https://10.0.0.$i:2379\",\"Status\":{\"header\":{\"cluster_id\":11,\"member_id\":$i,\"revision\":7,\"raft_term\":2},\"version\":\"3.6.16\",\"dbSize\":20480,\"leader\":1,\"raftIndex\":9,\"raftTerm\":2,\"raftAppliedIndex\":9,\"dbSizeInUse\":16384,\"dbSizeQuota\":$q}}"
  done
  printf '[%s]' "$out"
}
es35() {
  local out="" i
  for i in $(seq 1 "$1"); do
    out+="${out:+,}{\"Endpoint\":\"https://10.0.0.$i:2379\",\"Status\":{\"header\":{\"cluster_id\":11,\"member_id\":$i,\"revision\":7,\"raft_term\":2},\"version\":\"3.6.16\",\"dbSize\":20480,\"leader\":1,\"raftIndex\":9,\"raftTerm\":2,\"raftAppliedIndex\":9,\"dbSizeInUse\":16384}}"
  done
  printf '[%s]' "$out"
}
expect_ok "the etcd 3.6 shape (Status.dbSizeQuota) at the quota on every endpoint passes" \
  "quota_all_json '$(es36 8589934592 8589934592 8589934592)' 8589934592"
expect_refused "one endpoint on another quota fails" quota_all_json \
  "refuses quota_all_json '$(es36 8589934592 2147483648 8589934592)' 8589934592"
expect_refused "the etcd 3.5 client shape (dbSizeQuota absent) never passes the gauge" quota_all_json \
  "refuses quota_all_json '$(es35 3)' 8589934592"
expect_refused "one endpoint without dbSizeQuota fails even when the rest match" quota_all_json \
  "refuses quota_all_json \"\$(jq -c '.[1].Status |= del(.dbSizeQuota)' <<<'$(es36 8589934592 8589934592 8589934592)')\" 8589934592"
expect_refused "a non-numeric dbSizeQuota never passes" quota_all_json \
  "refuses quota_all_json \"\$(jq -c '.[0].Status.dbSizeQuota = \"8589934592\"' <<<'$(es36 8589934592)')\" 8589934592"
expect_refused "the invented Status.quota key (the old fixture shape) never passes" quota_all_json \
  'refuses quota_all_json "[{\"Status\":{\"quota\":8589934592}},{\"Status\":{\"quota\":8589934592}}]" 8589934592'
expect_refused "no endpoints never pass the gauge" quota_all_json 'refuses quota_all_json "[]" 8589934592'
expect_ok "a PriorityClass with globalDefault OMITTED (the live shape) is non-default and PreemptNever" \
  'priority_class_ok_json "{\"value\":100002000,\"preemptionPolicy\":\"Never\"}"'
expect_ok "an explicit globalDefault false passes too" \
  'priority_class_ok_json "{\"value\":100002000,\"preemptionPolicy\":\"Never\",\"globalDefault\":false}"'
expect_refused "an explicit globalDefault true fails" priority_class_ok_json \
  'refuses priority_class_ok_json "{\"value\":100002000,\"preemptionPolicy\":\"Never\",\"globalDefault\":true}"'
expect_refused "a preempting class fails" priority_class_ok_json \
  'refuses priority_class_ok_json "{\"value\":100002000,\"preemptionPolicy\":\"PreemptLowerPriority\"}"'
# esv <id:dbSize:dbSizeInUse>... — `endpoint status -w json` rows keyed by
# member ID ("-" for the ID omits it, "-" for dbSizeInUse omits that).
esv() {
  local t out="" id s u hdr inuse
  for t in "$@"; do
    IFS=: read -r id s u <<< "$t"
    hdr="\"revision\":9"; inuse=""
    if [ "$id" != - ]; then hdr="\"member_id\":$id,$hdr"; fi
    if [ "$u" != - ]; then inuse=",\"dbSizeInUse\":$u"; fi
    out+="${out:+,}{\"Endpoint\":\"https://10.0.0.${id/-/9}:2379\",\"Status\":{\"header\":{$hdr},\"version\":\"3.6.16\",\"dbSize\":$s,\"leader\":1,\"raftTerm\":2$inuse}}"
  done
  printf '[%s]' "$out"
}
expect_ok "every voter past both thresholds" \
  "thresholds_json '$(esv 1:157286400:1048576 2:157286400:1048576 3:157286400:1048576)' 3"
expect_ok "exactly 45.00% at 100 MiB passes (rounded to .01)" \
  "thresholds_json '$(esv 1:209715200:115343360 2:209715200:115343360 3:209715200:115343360)' 3"
expect_refused "below 100 MiB on disk fails" thresholds_json \
  "refuses thresholds_json '$(esv 1:157286400:1048576 2:103809024:1048576 3:157286400:1048576)' 3"
expect_refused "44.99% fragmented fails" thresholds_json \
  "refuses thresholds_json '$(esv 1:157286400:1048576 2:157286400:1048576 3:200000000:110020000)' 3"
expect_refused "no endpoints never pass the thresholds" thresholds_json 'refuses thresholds_json "[]" 3'
expect_refused "2 of the 3 voters never pass the thresholds (a lost voter is never \"every voter\")" thresholds_json \
  "refuses thresholds_json '$(esv 1:157286400:1048576 2:157286400:1048576)' 3"
expect_refused "three rows from two voters (a duplicated member ID) never pass the thresholds" thresholds_json \
  "refuses thresholds_json '$(esv 1:157286400:1048576 1:157286400:1048576 2:157286400:1048576)' 3"
expect_refused "a row without a member ID never passes the thresholds" thresholds_json \
  "refuses thresholds_json '$(esv 1:157286400:1048576 2:157286400:1048576 -:157286400:1048576)' 3"
expect_refused "a voter without dbSizeInUse never passes the thresholds (a clean NO, never a jq error)" thresholds_json \
  "refuses thresholds_json '$(esv 1:157286400:1048576 2:157286400:- 3:157286400:1048576)' 3"
expect_ok "voter_sizes_json keys every size by member ID, sorted by ID whatever the row order" \
  "[ \"\$(voter_sizes_json '$(esv 3:300:1 1:100:1 2:200:1)' 3)\" = '1=100 2=200 3=300' ]"
expect_refused "voter_sizes_json fails 2 of the 3 voters" voter_sizes_json \
  "refuses voter_sizes_json '$(esv 1:100:1 2:200:1)' 3"
expect_ok "every voter's dbSize halved against its OWN before is reclaimed" \
  'voters_reclaimed_ok "1=100 2=200 3=300" "1=40 2=90 3=140" 3'
expect_refused "one voter not halved is not reclaimed" voters_reclaimed_ok \
  'refuses voters_reclaimed_ok "1=100 2=200 3=300" "1=40 2=90 3=150" 3'
expect_refused "a voter never reclaimed is caught though the sorted sizes pair up as halved" voters_reclaimed_ok \
  'refuses voters_reclaimed_ok "1=300 2=100 3=100" "1=10 2=100 3=10" 3'
expect_refused "a lost voter is not reclaimed" voters_reclaimed_ok \
  'refuses voters_reclaimed_ok "1=100 2=200 3=300" "1=40 2=90" 3'
expect_refused "a swapped-in voter (another member ID) is not reclaimed" voters_reclaimed_ok \
  'refuses voters_reclaimed_ok "1=100 2=200 3=300" "1=40 2=90 4=140" 3'
expect_refused "a duplicated voter is not reclaimed" voters_reclaimed_ok \
  'refuses voters_reclaimed_ok "1=100 2=200 3=300" "1=40 1=40 2=90" 3'
expect_refused "no sizes are not reclaimed" voters_reclaimed_ok 'refuses voters_reclaimed_ok "" "" 3'
CLAIM='{"status":{"phase":"Bound","capacity":{"storage":"16Gi"}},"spec":{"storageClassName":"etcd-gp3"},"metadata":{"ownerReferences":[{"kind":"Member","name":"m1","controller":true}]}}'
expect_ok "a Bound claim of the class, size and member is proven" "claim_proven_json '$CLAIM' etcd-gp3 16Gi m1"
expect_refused "a Pending claim is not proven" claim_proven_json \
  "refuses claim_proven_json \"\$(printf '%s' '$CLAIM' | jq -c '.status.phase = \"Pending\"')\" etcd-gp3 16Gi m1"
expect_refused "a claim on another class is not proven" claim_proven_json "refuses claim_proven_json '$CLAIM' gp2 16Gi m1"
expect_refused "a claim of another ACTUAL capacity is not proven" claim_proven_json "refuses claim_proven_json '$CLAIM' etcd-gp3 8Gi m1"
expect_refused "a claim controlled by another member is not proven" claim_proven_json "refuses claim_proven_json '$CLAIM' etcd-gp3 16Gi m2"
expect_refused "an owner reference that is not the controller is not proven" claim_proven_json \
  "refuses claim_proven_json \"\$(printf '%s' '$CLAIM' | jq -c '.metadata.ownerReferences[0].controller = false')\" etcd-gp3 16Gi m1"
expect_ok "a serial roll (never more than one unhealthy voter) passes" '
  f="$KSTORE/health"; printf "S 1 0 3\nS 2 1 3\nS 3 ERR\nS 4 1 3\nS 5 0 3\nS 6 0 3\n" > "$f"; health_serial_ok "$f" 5'
expect_refused "two voters unhealthy at once fails the serial witness" health_serial_ok '
  f="$KSTORE/health"; printf "S 1 0 3\nS 2 2 3\nS 3 0 3\nS 4 0 3\nS 5 0 3\n" > "$f"; refuses health_serial_ok "$f" 5'
expect_refused "too few readable samples never pass (unreadable is not healthy)" health_serial_ok '
  f="$KSTORE/health"; printf "S 1 ERR\nS 2 ERR\nS 3 0 3\nS 4 ERR\n" > "$f"; refuses health_serial_ok "$f" 5'
# assert_serial as acts B, C4, D2 and E3 call it (the label is its only
# argument), under the preamble's set -u: a label never assigned is an
# unbound variable that kills the suite at its first serial assertion.
expect_ok "act B: assert_serial names its label in the counted PASS line (never an unbound variable under set -u)" '
  HEALTH_LOG="$KSTORE/health"; printf "S 1 0 3\nS 2 1 3\nS 3 0 3\nS 4 1 3\nS 5 0 3\n" > "$HEALTH_LOG"
  out="$(assert_serial "act B"; printf "passes=%s failures=%s\n" "$E2E_PASSES" "$E2E_FAILURES")"
  grep -qxF "PASS  [act B] serial restart: never more than one unhealthy voter (max 1 over 5 readable sample(s))" <<<"$out" \
    && grep -q "^passes=1 failures=0$" <<<"$out"'
expect_ok "identical complete identity snapshots are unchanged" \
  'same_identity "$(printf "a u1 p1\nb u2 p2\nc u3 p3\n")" "$(printf "a u1 p1\nb u2 p2\nc u3 p3\n")"'
expect_refused "a restarted pod (new pod UID) is a change" same_identity \
  'refuses same_identity "$(printf "a u1 p1\nb u2 p2\nc u3 p3\n")" "$(printf "a u1 p1\nb u2 p9\nc u3 p3\n")"'
expect_refused "a snapshot with a failed read (empty field) is never unchanged" same_identity \
  'refuses same_identity "$(printf "a u1 p1\nb u2\nc u3 p3\n")" "$(printf "a u1 p1\nb u2\nc u3 p3\n")"'
expect_refused "a snapshot short of members is never unchanged" same_identity \
  'refuses same_identity "$(printf "a u1 p1\nb u2 p2\n")" "$(printf "a u1 p1\nb u2 p2\n")"'
B3="$(printf 'a c1 Bound 8Gi a\nb c2 Bound 8Gi b\nc c3 Bound 8Gi c')"
expect_ok "the same claims, Bound and member-controlled, are retained" "claims_retained '$B3' '$B3'"
expect_refused "a replaced claim (new PVC UID) is not retained" claims_retained \
  "refuses claims_retained '$B3' \"\$(printf '%s' '$B3' | sed 's/ c2 / c9 /')\""
expect_refused "a claim no longer Bound is not retained" claims_retained \
  "refuses claims_retained '$B3' \"\$(printf '%s' '$B3' | sed 's/c2 Bound/c2 Lost/')\""
expect_refused "a claim controlled by another member is not retained" claims_retained \
  "refuses claims_retained '$B3' \"\$(printf '%s' '$B3' | sed 's/^b c2 Bound 8Gi b$/b c2 Bound 8Gi z/')\""
expect_refused "an unreadable claim is not retained" claims_retained \
  "refuses claims_retained '$B3' \"\$(printf '%s' '$B3' | sed 's/^c c3 Bound 8Gi c$/c - - - -/')\""
expect_refused "an empty before-snapshot never proves retention" claims_retained "refuses claims_retained '' '$B3'"
expect_ok "merge_uid_json pins the UID and keeps the patch" '
  out="$(merge_uid_json "{\"spec\":{\"a\":1},\"metadata\":{\"annotations\":{\"k\":null}}}" u-9)"
  [ "$(printf "%s" "$out" | jq -r ".metadata.uid")" = u-9 ] && [ "$(printf "%s" "$out" | jq -r ".spec.a")" = 1 ] \
    && [ "$(printf "%s" "$out" | jq -c ".metadata.annotations")" = "{\"k\":null}" ]'
expect_fail "merge_uid_json refuses a non-object patch" 'a merge patch must be a JSON object' 'merge_uid_json "[1]" u-9'
expect_ok "template_gi_json reads the whole-Gi size" \
  '[ "$(template_gi_json "{\"spec\":{\"volumeClaimTemplates\":[{\"name\":\"data\",\"spec\":{\"storageClassName\":\"etcd-gp3\",\"resources\":{\"requests\":{\"storage\":\"12Gi\"}}}}]}}" etcd-gp3)" = 12 ]'
expect_ok "q_field_empty is true for an absent field on a readable quorum" '
  kput mgmt etcdcluster "$MAIN" u; q_field_empty "$MAIN" "{.spec.tuning}"'
expect_refused "q_field_empty is false for a stored field" q_field_empty '
  kput mgmt etcdcluster "$MAIN" u "{\"spec\":{\"tuning\":{\"logLevel\":\"Debug\"}}}"; refuses q_field_empty "$MAIN" "{.spec.tuning}"'
expect_refused "q_field_empty never reads a failed read as empty" q_field_empty \
  'KERR="apiserver down"; refuses q_field_empty "$MAIN" "{.spec.tuning}"'

# === 11. a missing act is a NOTE, a refusal is checked, never a pass ================
expect_ok "an act not run on EKS is a NOTE line and never a PASS" '
  out="$(not_on_eks "G (restore)" "needs S3"; printf "passes=%s unrun=%s\n" "$E2E_PASSES" "${#UNRUN[@]}")"
  grep -q "^NOTE  NOT RUN ON EKS — G (restore): needs S3$" <<<"$out" \
    && grep -q "^passes=0 unrun=1$" <<<"$out"'
expect_ok "rejected counts a refusal naming the reason as a PASS" '
  rejected "r" "curvePreferences" sh -c "echo spec.tuning.tls.curvePreferences: Forbidden >&2; exit 1" >/dev/null
  [ "$E2E_PASSES" = 1 ] && [ "$E2E_FAILURES" = 0 ]'
expect_ok "rejected counts an ACCEPTED write as a FAIL" '
  rejected "r" "curvePreferences" true >/dev/null
  [ "$E2E_PASSES" = 0 ] && [ "$E2E_FAILURES" = 1 ]'
expect_ok "rejected counts a refusal for another reason as a FAIL" '
  rejected "r" "curvePreferences" sh -c "echo connection refused >&2; exit 1" >/dev/null
  [ "$E2E_PASSES" = 0 ] && [ "$E2E_FAILURES" = 1 ]'

# === 12. drift against the kind drill ===============================================
# The live-shape predicates too: the kind drill once read a PriorityClass
# with `.globalDefault == false` (false on the API's omitted key) while
# this suite read it with `// false` — one shared text, judged here.
for fn in effective_identity leader_last_samples_ok leader_held same_identity quota_all_json priority_class_ok_json \
          voter_rows_json voter_sizes_json voters_reclaimed_ok leader_term_json \
          leader_last_trace_ok; do
  a="$(fn_body "$SUITE" "$fn" || true)"
  b="$(fn_body "$KIND_SUITE" "$fn" || true)"
  if [ -n "$a" ] && [ "$a" = "$b" ]; then ok; else bad "$fn() drifted from the kind drill (harness/e2e/tuning.sh)"; fi
done
expect_ok "the baseline identity is the documented 16-hex digest of the canonical baseline" '
  id="$(effective_identity 8589934592 10000 100 1000 300 629145600 etcd-multicluster-member Normal VersionTLS12 -)"
  [[ "$id" =~ ^[0-9a-f]{16}$ ]] \
    && [ "$id" != "$(effective_identity 8589934592 10000 100 1000 300 629145600 etcd-multicluster-member Debug VersionTLS12 -)" ]'

# === 13. the suite's own shape: no shared writes, owned-only deletes, trap order ====
# logical_code <file> — LOGICAL code lines: comment lines dropped,
# backslash continuations joined (a command split over lines is judged
# whole).
logical_code() {
  awk '/^[[:space:]]*#/ && buf == "" { next }
       { if (sub(/\\$/, "")) { buf = buf $0; next }; print buf $0; buf = "" }' "$1"
}
# capture_logical <file> — the file's logical code, FULLY captured, with the
# formatter's own status checked: exit 2 when the formatter failed or
# produced nothing (never an empty "clean" stream). Every static check below
# reads such a capture through a here-string, never a live pipe: under
# pipefail an early-exiting reader (grep -q) can SIGPIPE the producer and
# turn a real match into a false FAIL, and a masked producer failure (the
# old `producer | grep -c || true`) can turn an empty stream into a false
# PASS.
capture_logical() {
  local code
  code="$(logical_code "$1")" || return 2
  [ -n "$code" ] || return 2
  printf '%s\n' "$code"
}
SUITE_LOGICAL="$(capture_logical "$SUITE")" || {
  printf 'aws-tuning-safety-test: cannot format %s into logical code — no static check can be judged\n' "$SUITE" >&2
  exit 1
}
n="$(grep -cE '(^|[^a-z_])(kctx|kubectl --context "?kind-)' <<<"$SUITE_LOGICAL" || true)"
if [ "$n" = 0 ]; then ok; else bad "the EKS suite references a kind context ($n line(s)) — it would repoint the kind setup"; fi
n="$(grep -E '\bkc\b[^#]*[[:space:]]delete[[:space:]]' <<<"$SUITE_LOGICAL" | grep -vc 'delete --raw' || true)"
if [ "$n" = 0 ]; then ok; else bad "the EKS suite issues $n delete(s) that are not UID-preconditioned raw DELETEs"; fi
n="$(grep -E '\bkc\b[^#]*[[:space:]](apply|replace|edit|annotate|label|scale|set)[[:space:]]' <<<"$SUITE_LOGICAL" | grep -vc 'replace --raw.*dryRun=All' || true)"
if [ "$n" = 0 ]; then ok; else bad "the EKS suite issues $n unowned write verb(s) (apply/replace/edit/annotate/label/scale/set)"; fi
n="$(grep -E '\bkc\b[^#]*[[:space:]]patch[[:space:]]' <<<"$SUITE_LOGICAL" | grep -vcE 'merge_uid_json|"\$patch"|resourceVersion' || true)"
if [ "$n" = 0 ]; then ok; else bad "the EKS suite issues $n patch(es) without the owner's UID/resourceVersion"; fi
n="$(grep -cE '\b(patch|create|delete)[[:space:]]+(dataplane|storageclass|priorityclass|crd|deployment)\b' <<<"$SUITE_LOGICAL" || true)"
if [ "$n" = 0 ]; then ok; else bad "the EKS suite writes a shared object kind ($n line(s))"; fi
n="$(grep -cE '(^|[^a-z_])(clear_harness_quorums|teardown_cluster|recreate_client_ns|wipe_data_dir|assert_fleet_zero)([^a-z_]|$)' <<<"$SUITE_LOGICAL" || true)"
if [ "$n" = 0 ]; then ok; else bad "the EKS suite calls a sweeping/wiping helper or the masked zero state ($n line(s)) — it must use only its owned cleanup and assert_fleet_zero_strict"; fi
n="$(grep -cE '(^|[^a-z_])assert_fleet_zero_strict([^a-z_]|$)' <<<"$SUITE_LOGICAL" || true)"
if [ "$n" -ge 2 ]; then ok; else bad "the EKS suite does not verify the fail-closed zero state in its preflight AND tail (found $n call(s))"; fi
# line_of <ERE> <file> — the first matching line's number (grep stops by
# itself at the first match; no early-exiting reader downstream).
line_of() { grep -m1 -nE "$1" "$2" | cut -d: -f1 || true; }
t="$(line_of '^trap cleanup EXIT$' "$SUITE")"
first_create="$(line_of '^[A-Z_]+="\$\(kc [^ ]+ .*create -f -' "$SUITE")"
order_ok=1
for marker in '^preflight_images$' '^preflight_api_surface$' '^preflight_shared_shape$' \
              '^preflight_refuse_standing_quorums$' '^preflight_refuse_fixture_collisions$' \
              '^assert_fleet_zero_strict$' '^SHARED_BEFORE='; do
  m="$(line_of "$marker" "$SUITE")"
  if [ -z "$m" ] || [ -z "$t" ] || [ "$m" -ge "$t" ]; then order_ok=0; fi
done
if [ -n "$first_create" ] && [ -n "$t" ] && [ "$first_create" -gt "$t" ] && [ "$order_ok" = 1 ]; then
  ok
else
  bad "the suite's order is not preflight -> zero state -> shared snapshot -> trap -> first create (trap=${t:-none} first create=${first_create:-none})"
fi
n="$(grep -cE '^not_on_eks "(G|E\*|M\*|R\*) ' "$SUITE" || true)"
if [ "$n" = 4 ]; then ok; else bad "the suite does not name the four NOT-RUN-ON-EKS acts (G, E*, M*, R*) as NOTEs (found $n)"; fi
# The M* NOTE must carry its envtest-vs-live qualification (the evidence is
# claimed in control-operator envtest, not verifiable from this checkout).
# mstar_qualified <file> — 0 iff the qualified M* NOTE is there; 1 when it
# is missing or reworded without the qualification; 2 when the formatter
# failed or produced nothing. The capture is read whole (here-string), so an
# early-exiting grep -q can never SIGPIPE the producer.
MSTAR_QUALIFIED='^not_on_eks "M\* .*claimed there, not verifiable from this checkout'
mstar_qualified() {
  local code
  code="$(capture_logical "$1")" || return 2
  if grep -qE -- "$MSTAR_QUALIFIED" <<<"$code"; then return 0; fi
  return 1
}
mstar_rc() { local rc=0; mstar_qualified "$1" || rc=$?; printf '%s' "$rc"; }
rc="$(mstar_rc "$SUITE")"
if [ "$rc" = 0 ]; then
  ok
else
  bad "the M* NOTE does not say the envtest evidence is claimed, not verified here (matcher rc=$rc: 1 = missing or reworded, 2 = the formatter failed)"
fi
# The matcher's own controls (synthetic files; the real suite is untouched):
#   - a LARGE downstream output (the qualified NOTE first, then megabytes of
#     code — far past a pipe buffer, where a live `producer | grep -q` would
#     stop reading early) still matches;
#   - the NOTE reworded to claim live verification, or missing (with the
#     qualification only on ANOTHER act's NOTE), never matches;
#   - a formatter failure (an unreadable or empty file) is rc 2, never a
#     match and never a clean "missing".
MSTAR_DIR="$WORK/mstar"
mkdir -p "$MSTAR_DIR"
{
  printf 'not_on_eks "M* (forced ambiguity)" \\\n'
  printf '  "needs fault injection (claimed there, not verifiable from this checkout)"\n'
  awk 'BEGIN { for (i = 1; i <= 60000; i++) printf "printf \"%%s\\n\" \"filler line %d of a large downstream output\"\n", i }'
} > "$MSTAR_DIR/large.sh"
printf '%s\n' 'not_on_eks "M* (forced ambiguity)" "verified live on EKS by this run"' > "$MSTAR_DIR/claims-live.sh"
printf '%s\n' 'not_on_eks "G (restore)" "needs S3 (claimed there, not verifiable from this checkout)"' \
  'not_on_eks "E* (8Gi shape)" "needs a re-stamped template"' > "$MSTAR_DIR/missing.sh"
: > "$MSTAR_DIR/empty.sh"
mstar_control() { # <desc> <file> <want-rc>
  local got
  got="$(mstar_rc "$2" 2>/dev/null)" # the unreadable control's awk error is expected
  if [ "$got" = "$3" ]; then ok; else bad "M* matcher control: $1: rc=$got, want $3"; fi
}
mstar_control "a large downstream output with the qualified NOTE first matches" "$MSTAR_DIR/large.sh" 0
mstar_control "the NOTE reworded to claim live verification never matches" "$MSTAR_DIR/claims-live.sh" 1
mstar_control "a missing M* NOTE (qualification on another act) never matches" "$MSTAR_DIR/missing.sh" 1
mstar_control "an unreadable file is a formatter failure, never a verdict" "$MSTAR_DIR/no-such-file.sh" 2
mstar_control "an empty file is a formatter failure, never a verdict" "$MSTAR_DIR/empty.sh" 2

# The fail-closed zero state in lib.sh: reads only, a failed read is a failure.
STRICT="$(for fn in zero_etcdclusters_strict zero_canary_pods_strict zero_pvcs_strict zero_pvs_strict \
                    zero_orphan_volumes_strict zero_pool_nlbs_strict assert_fleet_zero_strict; do
            fn_body "$AWSLIB" "$fn" || printf 'MISSING %s\n' "$fn"
          done)"
if ! grep -q '^MISSING ' <<<"$STRICT"; then ok; else bad "lib.sh lacks a fail-closed zero-state helper: $(grep '^MISSING ' <<<"$STRICT" | tr '\n' ' ')"; fi
STRICT_LOGICAL="$(awk '{ if (sub(/\\$/, "")) { buf = buf $0; next }; print buf $0; buf = "" }' <<<"$STRICT")" \
  && [ -n "$STRICT_LOGICAL" ] || {
  printf 'aws-tuning-safety-test: cannot join the fail-closed zero-state helpers into logical code\n' >&2
  exit 1
}
n="$(grep -cE '[[:space:]](delete|patch|apply|create)[[:space:]]|clear_harness_quorums|2>/dev/null' <<<"$STRICT_LOGICAL" || true)"
if [ "$n" = 0 ]; then ok; else bad "the fail-closed zero state deletes, writes or masks a read ($n line(s))"; fi
# The only tolerated "|| true" is a settle's drain budget (the assert after
# it re-reads and counts); a read never swallows its failure.
n="$(grep -E '\|\| true' <<<"$STRICT_LOGICAL" | grep -vcE '^[[:space:]]+settle [0-9]+ zero_[a-z_]+_strict( "\$dp")? \|\| true$' || true)"
if [ "$n" = 0 ]; then ok; else bad "the fail-closed zero state swallows a read failure ($n line(s) with || true outside a settle)"; fi
n="$(grep -cE '^[[:space:]]+out="\$\(' <<<"$STRICT_LOGICAL" || true)"
m="$(grep -cE '^[[:space:]]+out="\$\(.*\)" \|\| return 1$' <<<"$STRICT_LOGICAL" || true)"
if [ "$n" = 6 ] && [ "$m" = 6 ]; then ok; else bad "a fail-closed zero-state read does not return 1 on a failed read ($n capture(s), $m guarded; want 6/6)"; fi

# === 14. chain wiring: tuning runs alone, merge-batch unchanged =====================
# Every check reads a fully captured, failure-checked stream (here-strings).
RUNNER_CODE="$(capture_logical "$RUNNER")" || {
  printf 'aws-tuning-safety-test: cannot format %s into logical code — no wiring check can be judged\n' "$RUNNER" >&2
  exit 1
}
if grep -qE '^    failover\|move\|multi\|readvertise\|samename\|update\|mixed-arch\|verify\)$' "$RUNNER"; then
  ok; else bad "run.sh add_explicit does not carry the suite-list words WITHOUT tuning (tuning must never be a list word)"; fi
TUNING_BRANCH="$(awk '/^  tuning\)$/ {on = 1; next} on && /^  [^ ]/ {exit} on' "$RUNNER")"
if [ -n "$TUNING_BRANCH" ] \
   && grep -qxE '    \[ \$# -eq 1 \] \|\| usage' <<<"$TUNING_BRANCH" \
   && grep -qxE '    BROAD_TEARDOWN=0' <<<"$TUNING_BRANCH" \
   && grep -qxE '    add_step tuning s_tuning ;;' <<<"$TUNING_BRANCH"; then
  ok
else
  bad "run.sh has no standalone 'tuning)' mode that scopes the teardown and adds the one tuning step"
fi
if grep -qE '^s_tuning\(\)[[:space:]]+\{ bash "\$E2E_DIR/tuning\.sh"; \}$' "$RUNNER"; then
  ok; else bad "run.sh's s_tuning does not run harness/aws/e2e/tuning.sh"; fi
MB="$(awk '/^  merge-batch\)$/ {on = 1; next} on && /^  [^ ]/ {exit} on' "$RUNNER")"
n="$(grep -cE '^    add_step ' <<<"$MB" || true)"
if [ "$n" = 18 ]; then ok; else bad "merge-batch carries $n unconditional steps (want the unchanged 18)"; fi
n="$(grep -cE '^    if .*add_step ' <<<"$MB" || true)"
if [ "$n" = 1 ]; then ok; else bad "merge-batch carries $n conditional steps (want the unchanged 1: mixed-arch)"; fi
if grep -q tuning <<<"$MB"; then bad "merge-batch names tuning (it must stay opt-in)"; else ok; fi
n="$(grep -cE 'BROAD_TEARDOWN=0' <<<"$RUNNER_CODE" || true)"
m="$(grep -cE 'BROAD_TEARDOWN=1' <<<"$RUNNER_CODE" || true)"
if [ "$n" = 1 ] && [ "$m" = 1 ]; then ok; else bad "BROAD_TEARDOWN is set outside the tuning mode / its one initialisation (=0: $n, =1: $m)"; fi
SCOPED="$(awk '/^  if \[ "\$\{BROAD_TEARDOWN:-1\}" = 0 \]; then$/ {on = 1; next}
              on && /^  elif \[ "\$\{TEARDOWN:-1\}" = 1 \]; then$/ {exit} on' "$RUNNER")"
SCOPED_CODE="$(grep -vE '^[[:space:]]*#' <<<"$SCOPED" || true)"
if [ -n "$SCOPED" ] && grep -q 'assert_fleet_zero_strict' <<<"$SCOPED_CODE" \
   && ! grep -qE 'clear_harness_quorums|[[:space:]]delete[[:space:]]|assert_fleet_zero([^_]|$)|kubectl|(^|[^a-z_])kc ' <<<"$SCOPED_CODE"; then
  ok
else
  bad "run.sh's EXIT trap has no scoped (tuning) branch ahead of the TEARDOWN branch, or that branch sweeps/deletes"
fi
# The order that makes a refusal free of side effects: the rule is applied,
# unconditionally at top level, before lib.sh (reads the fleet), the log and
# exit file, and the trap; the tuning mode scopes the teardown before the
# trap exists.
o_set="$(line_of '^set -euo pipefail$' "$RUNNER")"
o_src="$(line_of '^source "\$\(dirname "\$0"\)/chain-modes\.sh"$' "$RUNNER")"
o_gate="$(line_of '^chain_mode_ok "\$@" \|\| \{$' "$RUNNER")"
o_lib="$(line_of '^source "\$\(dirname "\$0"\)/lib\.sh"$' "$RUNNER")"
o_log="$(line_of '^LOG=' "$RUNNER")"
o_tee="$(line_of '^exec > >\(tee' "$RUNNER")"
o_scope="$(line_of '^    BROAD_TEARDOWN=0$' "$RUNNER")"
o_trap="$(line_of '^trap on_exit EXIT$' "$RUNNER")"
if [ -n "$o_set" ] && [ -n "$o_src" ] && [ -n "$o_gate" ] && [ -n "$o_lib" ] && [ -n "$o_log" ] \
   && [ -n "$o_tee" ] && [ -n "$o_scope" ] && [ -n "$o_trap" ] \
   && [ "$o_set" -lt "$o_src" ] && [ "$o_src" -lt "$o_gate" ] && [ "$o_gate" -lt "$o_lib" ] \
   && [ "$o_lib" -lt "$o_log" ] && [ "$o_log" -lt "$o_tee" ] && [ "$o_scope" -lt "$o_trap" ]; then
  ok
else
  bad "run.sh's order is not set -> chain-modes -> unconditional chain_mode_ok -> lib.sh -> log -> tee, with the tuning scope before the trap (set=$o_set src=$o_src gate=$o_gate lib=$o_lib log=$o_log tee=$o_tee scope=$o_scope trap=$o_trap)"
fi
n="$(grep -cE 'chain_mode_ok' <<<"$RUNNER_CODE" || true)"
if [ "$n" = 1 ] && [ -n "$o_lib" ] && ! grep -qE '^case "\$\{1:-\}" in$' <<<"$(sed -n "1,${o_lib}p" "$RUNNER")"; then
  ok; else bad "run.sh applies the tuning rule conditionally ($n call(s), or a mode case ahead of lib.sh could bypass it)"; fi

# The mode rule itself (chain-modes.sh, executed as Step 2 runs it): a mode
# without tuning passes untouched; `tuning` alone passes; every other mode
# naming tuning is refused with exit 1 and the reason naming the exact mode.
modes_accepts() { # <desc> <words...>
  local desc="$1" out rc=0; shift
  out="$(env -i PATH="$PATH" bash "$MODES" "$@" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ] && [ -z "$out" ]; then ok; else bad "chain-modes: $desc: rc=$rc out=$out"; fi
}
modes_refuses() { # <desc> <words...>
  local desc="$1" out rc=0 want; shift
  want="^chain mode: tuning runs alone .*\\(got: $(ere "$*")\\)"
  out="$(env -i PATH="$PATH" bash "$MODES" "$@" 2>&1)" || rc=$?
  if [ "$rc" -eq 1 ] && grep -qE -- "$want" <<<"$out" && ! grep -qE -- "$SETUP_ERR" <<<"$out"; then
    ok
  else
    bad "chain-modes: $desc: rc=$rc (want 1 and [$want]) out=$out"
  fi
}
modes_accepts "tuning alone" tuning
modes_accepts "no words (left to the runner's usage)"
modes_accepts "smoke (no tuning) is untouched" smoke
modes_accepts "merge-batch (no tuning) is untouched" merge-batch
modes_accepts "update verify (no tuning) is untouched" update verify
modes_accepts "a list without tuning is untouched" launch:one operate:one stop:one
modes_refuses "update before tuning (update.sh sweeps)" update tuning
modes_refuses "mixed-arch before tuning (mixed-arch.sh sweeps)" mixed-arch tuning
modes_refuses "verify before tuning" verify tuning
modes_refuses "a longer prefix" verify update tuning
modes_refuses "a quorum-leaving prefix" launch:one tuning
modes_refuses "the pool prefix" pool tuning
modes_refuses "a step after tuning" tuning update
modes_refuses "tuning in the middle" update tuning verify
modes_refuses "smoke beside tuning" smoke tuning
modes_refuses "merge-batch beside tuning" merge-batch tuning
modes_refuses "a help flag beside tuning" --help tuning
modes_refuses "a flag after tuning" tuning --help
modes_refuses "tuning twice" tuning tuning
modes_refuses "tuning with an argument" tuning:one
modes_refuses "tuning with an empty argument" tuning:
modes_refuses "tuning with a separate argument word" tuning one
# The same rule through aws-verify-chain's valid_mode (sourced; readiness
# proven by a marker printed only after the source succeeded).
vm() { # <mode> — prints VM-READY after a successful source, then VM-RC=<valid_mode's rc>
  ( source "$CHAIN" || exit 97
    printf 'VM-READY\n'
    rc=0
    valid_mode "$1" || rc=$?
    printf 'VM-RC=%s\n' "$rc" ) 2>&1
}
vm_accepts() {
  local out; out="$(vm "$1")"
  if grep -qx VM-READY <<<"$out" && grep -qx 'VM-RC=0' <<<"$out"; then ok; else bad "aws-verify-chain valid_mode refuses '$1': $out"; fi
}
vm_refuses() { # <mode> [reason-ERE]
  local out; out="$(vm "$1")"
  if grep -qx VM-READY <<<"$out" && grep -qx 'VM-RC=1' <<<"$out" \
     && { [ -z "${2:-}" ] || grep -qE -- "$2" <<<"$out"; }; then
    ok
  else
    bad "aws-verify-chain valid_mode does not refuse '$1'${2:+ with [$2]}: $out"
  fi
}
vm_accepts tuning
vm_accepts merge-batch
vm_accepts smoke
vm_accepts "update verify"
for tm in "update tuning" "mixed-arch tuning" "verify tuning" "smoke tuning" "merge-batch tuning" \
          "--help tuning" "tuning update" "tuning tuning" "tuning:one" "launch:one tuning"; do
  vm_refuses "$tm" '^chain mode: tuning runs alone'
done
# mco-suite-run Step 2: the rule first, for every mode, before the mode's
# own validation and the launch; tuning only as the whole mode.
s_rule="$(line_of 'bash harness/aws/e2e/chain-modes\.sh \$mode' "$SKILL")"
s_case="$(line_of '^    case "\$mode" in$' "$SKILL")"
s_launch="$(line_of 'nohup harness/aws/e2e/run\.sh \$mode' "$SKILL")"
if [ -n "$s_rule" ] && [ -n "$s_case" ] && [ -n "$s_launch" ] \
   && [ "$s_rule" -lt "$s_case" ] && [ "$s_case" -lt "$s_launch" ]; then
  ok; else bad "mco-suite-run Step 2 does not apply the tuning rule before its mode validation and launch (rule=$s_rule case=$s_case launch=$s_launch)"; fi
if grep -qE '^      smoke\|merge-batch\|tuning\) ;;$' "$SKILL" && grep -qE '\|mixed-arch\|verify\) ;;$' "$SKILL" \
   && ! grep -qE '\|mixed-arch\|tuning\|verify\) ;;' "$SKILL"; then
  ok; else bad "mco-suite-run Step 2 does not accept tuning as the whole mode only (never a suite-list word)"; fi
if grep -qE '^[[:space:]]+@\$\(call in-dev\) bash harness/aws-tuning-safety-test\.sh$' "$ROOT/Makefile"; then
  ok; else bad "make lint does not run this battery"; fi
if grep -qE '^[[:space:]]+@\$\(call in-dev\) bash harness/aws-tuning-chain-test\.sh$' "$ROOT/Makefile" \
   && [ -f "$ROOT/harness/aws-tuning-chain-test.sh" ]; then
  ok; else bad "make lint does not run the outer-chain battery (harness/aws-tuning-chain-test.sh)"; fi

# === 15. act D: the compaction is committed before the threshold wait =============
# etcd 3.6.16: after `compact`, dbSizeInUse still counts the freed pages
# until the backend commits a LATER write transaction; on an idle quorum it
# never does, so the >=45% threshold is never met. The shipped act D is
# driven from its `log "act D: writing` line through the threshold
# `wait_for`, with the suite's own etcdc/etcdc_stdin/q_field/client_pod and
# thresholds_json, in a fresh `env -i` bash, against a stub etcdctl behind a
# `kc` stub that runs it for `exec ... -- /usr/bin/etcdctl` (stdin forwarded
# only for `exec -i`, as kubectl does). The stub refuses an argv string of
# 131072 bytes or more (MAX_ARG_STRLEN) and models the backend: a value of
# a page or more grows the file and the bytes in use; a delete moves the
# live bytes to deleted; a compaction moves them to PENDING — freed, still
# counted in use — and only a later write (a put or a delete) releases them;
# dbSize never shrinks. The driver's wait_for logs its budget and text and
# tries the predicate three times back to back (the model changes only on a
# write); a miss fails as the live helper does. A case passes only after its
# readiness line, and output carrying a setup error fails it.
AD="$WORK/actd"
mkdir -p "$AD/bin"
awk '/^log "act D: writing / { f = 1 }
     f { print }
     f && /^wait_for "act D: every voter past BOTH thresholds/ { w = 1 }
     w && !/\\$/ { exit }' "$SUITE" > "$AD/block.sh"
if ! grep -qF 'compact "$FRAG_REV"' "$AD/block.sh" || ! grep -qF 'all_past_thresholds' "$AD/block.sh"; then
  printf 'aws-tuning-safety-test: act D through its threshold wait not found in %s\n' "$SUITE" >&2
  exit 1
fi
: > "$AD/fns.sh"
for fn in client_pod q_field etcdc etcdc_stdin thresholds_json; do
  body="$(fn_body "$SUITE" "$fn")" || {
    printf 'aws-tuning-safety-test: %s() not found in %s\n' "$fn" "$SUITE" >&2
    exit 1
  }
  printf '%s\n' "$body" >> "$AD/fns.sh"
done
grep -E '^(FRAG_(PREFIX|COUNT|BYTES)|COMPACT_COMMIT_KEY)=' "$SUITE" > "$AD/frag.sh" || true
AD_PREFIX="$(sed -n 's/^FRAG_PREFIX="\(.*\)"$/\1/p' "$AD/frag.sh")"
AD_COUNT="$(sed -n 's/^FRAG_COUNT=//p' "$AD/frag.sh")"
AD_BYTES="$(sed -n 's/^FRAG_BYTES=//p' "$AD/frag.sh")"
AD_STATE0="1 28672 24576 0 0 0" # the probe's fresh single-member backend
cat > "$AD/bin/etcdctl" <<'STUB'
#!/usr/bin/env bash
# The stub etcdctl: one log line per call in $ACTD_LOG; the backend model in
# $ACTD_STATE ("<revision> <dbSize> <dbSizeInUse> <live> <deleted> <pending>").
# The hub's defrag cycle is modelled when $ACTD_CYCLE names WHEN its cadence
# tick lands — only while the backend is eligible (>=100 MiB on disk, >=45%
# of it free), once:
#   commit           in the compaction-commit write itself
#   after-threshold  right after the first status read that saw it eligible
#   cadence          right after the second status read that saw it eligible
# A defragmented voter reports dbSize == dbSizeInUse. $ACTD_SCALE ("<f1>
# <f2> <f3>") scales each voter's sizes, $ACTD_SKIP names a voter the cycle
# never defragments, and $ACTD_ROWS how many voters answer the status read.
export LC_ALL=C
max=0
for a in "$@"; do [ "${#a}" -le "$max" ] || max="${#a}"; done
if [ "$max" -ge 131072 ]; then
  printf 'E2BIG %s\n' "$max" >> "$ACTD_LOG"
  printf 'etcdctl: Argument list too long\n' >&2
  exit 126
fi
flags=(); pos=()
for a in "$@"; do
  case "$a" in --*) flags+=("$a") ;; *) pos+=("$a") ;; esac
done
read -r rev size inuse live deleted pending < "$ACTD_STATE"
save() { printf '%s %s %s %s %s %s\n' "$rev" "$size" "$inuse" "$live" "$deleted" "$pending" > "$ACTD_STATE"; }
commit() { inuse=$((inuse - pending)); pending=0; }
defragged=0
if [ -e "$ACTD_STATE.cycle" ]; then defragged=1; fi
eligible() { [ "$defragged" = 0 ] && [ "$size" -ge 104857600 ] && [ $(( (size - inuse) * 100 )) -ge $(( 45 * size )) ]; }
cycle() { : > "$ACTD_STATE.cycle"; defragged=1; printf 'CYCLE %s\n' "$1" >> "$ACTD_LOG"; }
case "${pos[0]:-}" in
  put)
    was_pending="$pending"
    n=$(( $(grep -c '^PUT ' "$ACTD_LOG" || true) + 1 ))
    if [ -n "${ACTD_FAIL_AT:-}" ] && [ "$n" -eq "$ACTD_FAIL_AT" ]; then
      printf 'FAILED-PUT %s\n' "${pos[1]:-}" >> "$ACTD_LOG"
      printf 'Error: context deadline exceeded (injected)\n' >&2
      exit 7
    fi
    if [ "${#pos[@]}" -gt 2 ]; then
      v="${#pos[2]}"
      printf 'PUT %s ARGV %s -\n' "${pos[1]:-}" "$v" >> "$ACTD_LOG"
    else
      tmp="$(mktemp "$ACTD_DIR/value-XXXXXX")"
      cat > "$tmp"
      v=$(( $(wc -c < "$tmp") ))
      nonx=$(( $(tr -d x < "$tmp" | wc -c) ))
      rm -f "$tmp"
      printf 'PUT %s STDIN %s %s\n' "${pos[1]:-}" "$v" "$nonx" >> "$ACTD_LOG"
    fi
    rev=$((rev + 1))
    commit
    if [ "$v" -ge 4096 ]; then
      size=$((size + v + 4096)); inuse=$((inuse + v + 4096)); live=$((live + v + 4096))
    fi
    save
    if [ "${ACTD_CYCLE:-}" = commit ] && [ "$was_pending" -gt 0 ] && eligible; then cycle commit; fi ;;
  del)
    printf 'DEL %s flags=%s\n' "${pos[1]:-}" "${flags[*]}" >> "$ACTD_LOG"
    rev=$((rev + 1))
    commit
    deleted=$((deleted + live)); live=0
    save ;;
  compact)
    printf 'COMPACT %s current=%s\n' "${pos[1]:-}" "$rev" >> "$ACTD_LOG"
    pending=$((pending + deleted)); deleted=0
    save
    printf 'compacted revision %s\n' "${pos[1]:-}" ;;
  endpoint)
    printf 'STATUS revision=%s dbSize=%s dbSizeInUse=%s\n' "$rev" "$size" "$inuse" >> "$ACTD_LOG"
    out=""
    read -ra scale <<< "${ACTD_SCALE:-1 1 1}"
    for i in $(seq 1 "${ACTD_ROWS:-3}"); do
      f="${scale[$((i - 1))]:-1}"
      if [ "$defragged" = 1 ] && [ "$i" != "${ACTD_SKIP:-0}" ]; then ds=$((inuse * f)); else ds=$((size * f)); fi
      out+="${out:+,}{\"Endpoint\":\"https://10.0.0.$i:2379\",\"Status\":{\"header\":{\"member_id\":$i,\"revision\":$rev},\"version\":\"3.6.16\",\"dbSize\":$ds,\"leader\":1,\"dbSizeInUse\":$((inuse * f))}}"
    done
    printf '[%s]\n' "$out"
    if eligible; then
      case "${ACTD_CYCLE:-}" in
        after-threshold) cycle after-threshold ;;
        cadence)
          t=1
          if [ -e "$ACTD_STATE.ticks" ]; then t=$(( $(cat "$ACTD_STATE.ticks") + 1 )); fi
          printf '%s\n' "$t" > "$ACTD_STATE.ticks"
          if [ "$t" -ge 2 ]; then cycle cadence; fi ;;
      esac
    fi ;;
  *) printf 'CALL %s\n' "${pos[*]}" >> "$ACTD_LOG" ;;
esac
STUB
chmod +x "$AD/bin/etcdctl"
cat > "$AD/stubs.sh" <<'STUBS'
log()  { printf '[tuning] %s\n' "$*" >&2; }
fail() { printf '[tuning] FAIL: %s\n' "$*" >&2; exit 1; }
wait_for() {
  local d="$1" t="$2" try; shift 2
  printf 'WAIT %s %s\n' "$t" "$d" >> "$ACTD_LOG"
  for try in 1 2 3; do
    if "$@" >/dev/null 2>&1; then printf 'WAIT-MET %s\n' "$try" >> "$ACTD_LOG"; return 0; fi
  done
  fail "timed out after ${t}s waiting for: $d"
}
# kc: the quorum's uid read (this run's object), its DefragStarted events
# (none: recorded, never gated on EKS), the endpoint read, and `exec [-i]
# <pod> -- /usr/bin/etcdctl <args>` into the stub etcdctl (stdin forwarded
# only with -i); anything else is an unmodelled call and fails loudly.
kc() {
  local args=("$@") i
  case " $* " in
    *" get etcdcluster "*" -o jsonpath={.metadata.uid} "*) printf 'uid-this-run' ;;
    *" get events "*" -o name "*) : ;;
    *" get etcdcluster "*" -o jsonpath="*) printf 'https://10.0.0.1:2379 https://10.0.0.2:2379 https://10.0.0.3:2379' ;;
    *" exec -i "*" -- /usr/bin/etcdctl "*|*" exec "*" -- /usr/bin/etcdctl "*)
      for i in "${!args[@]}"; do [ "${args[$i]}" = -- ] && break; done
      case " $* " in
        *" exec -i "*) "$ACTD_DIR/bin/etcdctl" "${args[@]:$((i + 2))}" ;;
        *) "$ACTD_DIR/bin/etcdctl" "${args[@]:$((i + 2))}" < /dev/null ;;
      esac ;;
    *) printf 'unsupported kc call (stub): %s\n' "$*" >&2; return 3 ;;
  esac
}
QUORUM_NAMESPACE="etcd-multicluster"
CLIENT_DP=dp4
TUNING_CLIENT_NS=eqo-tuning-client
MAIN=eqo-tuning-main
MEMBER_COUNT=3
declare -A OWNED=([etcdcluster/eqo-tuning-main]=uid-this-run)
STUBS
# The per-voter readers act D's block calls (the suite defines its one-line
# readers before the block, after the UID read), the UID-scoped event
# helpers and the budgets, softly: one the suite does not ship is absent,
# and a block that calls it fails its own case as a setup error.
: > "$AD/voters.sh"
for fn in voter_rows_json voter_sizes_json voters_reclaimed_ok reclaimed_ok quorum_uid defrag_started_count \
          voter_sizes all_reclaimed all_past_thresholds all_past_thresholds_or_reclaimed; do
  body="$(fn_body "$SUITE" "$fn" || true)"
  if [ -n "$body" ]; then printf '%s\n' "$body" >> "$AD/voters.sh"; fi
done
grep -E '^MAINT_(CHECK|CYCLE)_BUDGET_S=' "$SUITE" >> "$AD/voters.sh" || true
AD_RC=0; AD_OUT=""; AD_LOG=""
# run_ad [fail-at] — the shipped act D through its threshold wait; [fail-at]
# fails that put (exit 7, stdin unread).
run_ad() {
  local tag="${1:-none}"
  AD_LOG="$AD/calls-$tag.log"
  : > "$AD_LOG"
  printf '%s\n' "$AD_STATE0" > "$AD/state-$tag"
  {
    printf 'set -euo pipefail\n'
    printf 'export ACTD_LOG=%q ACTD_DIR=%q ACTD_FAIL_AT=%q ACTD_STATE=%q\n' "$AD_LOG" "$AD" "${1:-}" "$AD/state-$tag"
    cat "$AD/stubs.sh" "$AD/fns.sh" "$AD/voters.sh" "$AD/frag.sh"
    printf 'for f in kc wait_for client_pod q_field etcdc etcdc_stdin thresholds_json; do declare -F "$f" >/dev/null || { echo "NOT-READY $f"; exit 90; }; done\n'
    printf 'echo %q\n' "AD-READY-$READY_TOKEN"
    cat "$AD/block.sh"
    printf 'echo ACT-D-THRESHOLDS-MET\n'
  } > "$AD/driver-$tag.sh"
  AD_RC=0
  AD_OUT="$(env -i PATH="$PATH" bash "$AD/driver-$tag.sh" 2>&1)" || AD_RC=$?
}
ad_ready() { # the run loaded everything and carries no setup error
  grep -qx "AD-READY-$READY_TOKEN" <<< "$AD_OUT" &&
    ! grep -qE 'unbound variable|command not found|syntax error|parse error|compile error|unsupported .*\(stub\)' <<< "$AD_OUT"
}
ad_check() { # ad_check <desc> <command...> — judged only on a ready run
  local desc="$1"; shift
  if ad_ready && "$@"; then ok; else bad "$desc (rc $AD_RC; $(tail -n1 <<< "$AD_OUT" || true))"; fi
}
ad_marker_ok() { # <log> — exactly ONE small put of its own key between the compaction and the threshold read
  awk -v fp="$AD_PREFIX" '
    /^COMPACT / { c = NR; next }
    c && !s && /^PUT / { n++; key = $2; size = $4 + 0 }
    c && !s && /^STATUS / { s = NR }
    END {
      if (!c || !s || n != 1) exit 1
      if (index(key, fp) == 1 || key ~ /^tuning-sentinel-/ || key == "tuning-post-defrag" || key == "counter") exit 1
      if (size >= 4096) exit 1
    }' "$1"
}
ad_quiet_until_compact() { # <log> — after the last fragmentation put only the delete until the compaction, of the current revision
  awk -v fp="$AD_PREFIX" '
    /^PUT / && index($2, fp) == 1 { last = NR; between = 0; dels = 0; next }
    last && !c && /^PUT / { between++ }
    last && !c && /^DEL / { dels++ }
    last && !c && /^COMPACT / { c = NR; rev = $2; cur = $3 }
    END { exit (!last || !c || between != 0 || dels != 1 || cur != "current=" rev) }' "$1"
}
ad_model_ok() { # the backend model reproduces the probe
  local st="$AD/state-model" lg="$AD/calls-model.log" rev a b c
  printf '%s\n' "$AD_STATE0" > "$st"
  : > "$lg"
  adstub() { ACTD_LOG="$lg" ACTD_STATE="$st" ACTD_DIR="$AD" ACTD_FAIL_AT="" "$AD/bin/etcdctl" "$@"; }
  adread() { adstub endpoint status --cluster -w json | jq -r '.[0].Status | "\(.dbSize) \(.dbSizeInUse)"'; }
  head -c 8192 /dev/zero | tr '\0' x | adstub put model-1 >/dev/null || return 1
  adstub del --prefix model- >/dev/null || return 1
  rev="$(adstub endpoint status --cluster -w json | jq -r '.[0].Status.header.revision')" || return 1
  adstub compact "$rev" >/dev/null || return 1
  a="$(adread)" || return 1
  b="$(adread)" || return 1
  adstub put model-commit small >/dev/null || return 1
  c="$(adread)" || return 1
  [ "$a" = "$b" ] && [ "${a%% *}" = "${c%% *}" ] && [ "${a#* }" -gt 24576 ] && [ "${c#* }" = 24576 ]
}

run_ad
ad_check "act D: the threshold wait is met after the compaction (on an idle backend dbSizeInUse keeps the freed pages until a later write commits)" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-THRESHOLDS-MET <<< "$2" && grep -q "^WAIT-MET " "$3"' _ "$AD_RC" "$AD_OUT" "$AD_LOG"
ad_check "act D: exactly one small write lands after the compaction and before the threshold read, under its own key (not under FRAG_PREFIX, not a sentinel, not the post-cycle key)" \
  ad_marker_ok "$AD_LOG"
ad_check "act D: nothing is written between the last fragmentation put and the compaction (only the delete and the revision read), and it compacts the current revision" \
  ad_quiet_until_compact "$AD_LOG"
ad_check "act D: the threshold wait keeps its 300 s budget and its text" \
  grep -qxF 'WAIT 300 act D: every voter past BOTH thresholds (>=100MiB on disk, >=45% fragmented)' "$AD_LOG"
ad_check "act D: all $AD_COUNT fragmentation values reach etcdctl on stdin through etcdc_stdin, $AD_BYTES bytes each, all x, no argv string past MAX_ARG_STRLEN" \
  bash -c '[ "$(grep -c "^PUT $3[^ ]* STDIN $2 0$" "$1" || true)" = "$4" ] && ! grep -q "^E2BIG" "$1" && ! grep -q "^PUT $3[^ ]* ARGV " "$1"' \
  _ "$AD_LOG" "$AD_BYTES" "$AD_PREFIX" "$AD_COUNT"

run_ad $((AD_COUNT + 1))
ad_check "act D: a failed compaction-commit write stops the act with its exit 7, before the threshold wait" \
  bash -c '[ "$1" -eq 7 ] && grep -q "^FAILED-PUT " "$2" && ! grep -q "^FAILED-PUT $3" "$2" && ! grep -q "^WAIT " "$2"' \
  _ "$AD_RC" "$AD_LOG" "$AD_PREFIX"

if ad_model_ok; then ok
else bad "control: the stub's backend keeps dbSizeInUse after a compaction until a later write, then frees it (the etcd 3.6.16 probe)"; fi

ad_key="$(sed -n 's/^COMPACT_COMMIT_KEY="\(.*\)"$/\1/p' "$AD/frag.sh")"
l_compact="$(line_of '^etcdc "\$MAIN" compact "\$FRAG_REV"' "$SUITE")"
l_commit="$(line_of '^etcdc "\$MAIN" put "\$COMPACT_COMMIT_KEY" ' "$SUITE")"
l_wait="$(line_of '^wait_for "act D: every voter past BOTH thresholds' "$SUITE")"
l_before="$(line_of '^D_BEFORE_SIZES=' "$SUITE")"
l_del="$(line_of '^etcdc "\$MAIN" del --prefix "\$FRAG_PREFIX"' "$SUITE")"
l_t0="$(line_of '^D_T0="\$\(date \+%s\)"$' "$SUITE")"
# The fragmented dbSize baseline is read after the delete and BEFORE the
# compaction (no voter can be eligible yet), and D_T0 just before the
# compaction-commit write (no check can find the quorum eligible earlier).
if [ -n "$ad_key" ] && [ -n "$AD_PREFIX" ] && [ "${ad_key#"$AD_PREFIX"}" = "$ad_key" ] \
   && [ "${ad_key#tuning-sentinel-}" = "$ad_key" ] \
   && [ "$ad_key" != tuning-post-defrag ] && [ "$ad_key" != counter ] \
   && [ -n "$l_del" ] && [ -n "$l_compact" ] && [ -n "$l_commit" ] && [ -n "$l_wait" ] && [ -n "$l_before" ] && [ -n "$l_t0" ] \
   && [ "$l_del" -lt "$l_before" ] && [ "$l_before" -lt "$l_compact" ] && [ "$l_compact" -lt "$l_t0" ] \
   && [ "$l_t0" -lt "$l_commit" ] && [ "$l_commit" -lt "$l_wait" ]; then ok
else bad "act D: COMPACT_COMMIT_KEY (${ad_key:-unset}) is its own key, written through etcdc after the compaction and before the threshold wait; the fragmented dbSize baseline is read after the delete and before the compaction, D_T0 just before the commit write (del=${l_del:-none} before=${l_before:-none} compact=${l_compact:-none} t0=${l_t0:-none} commit=${l_commit:-none} wait=${l_wait:-none})"; fi

# --- act D through the reclaim wait, wherever the cadence tick lands ----------
# The block from the fragmentation writes through the whole reclaim wait,
# driven as shipped with the same stubs, against the backend model's cycle:
# at the compaction-commit write, right after the threshold poll, or (the
# control) at a later status read.
awk '/^log "act D: writing / { f = 1 }
     f { print }
     f && /^wait_for "act D: every voter reclaimed/ { w = 1 }
     w && !/\\$/ { exit }' "$SUITE" > "$AD/blockr.sh"
if ! grep -qF 'compact "$FRAG_REV"' "$AD/blockr.sh" || ! grep -q '^D_BEFORE_SIZES=' "$AD/blockr.sh" ||
   ! grep -qF 'wait_for "act D: every voter reclaimed' "$AD/blockr.sh"; then
  printf 'aws-tuning-safety-test: act D from its writes through its reclaim wait not found in %s\n' "$SUITE" >&2
  exit 1
fi
# run_ad_cycle <tag> <commit|after-threshold|cadence> [scale] [skip] [rows]
run_ad_cycle() {
  local tag="cyc-$1"
  AD_LOG="$AD/calls-$tag.log"
  : > "$AD_LOG"
  rm -f "$AD/state-$tag.cycle" "$AD/state-$tag.ticks"
  printf '%s\n' "$AD_STATE0" > "$AD/state-$tag"
  {
    printf 'set -euo pipefail\n'
    printf 'export ACTD_LOG=%q ACTD_DIR=%q ACTD_FAIL_AT="" ACTD_STATE=%q ACTD_CYCLE=%q ACTD_SCALE=%q ACTD_SKIP=%q ACTD_ROWS=%q\n' \
      "$AD_LOG" "$AD" "$AD/state-$tag" "$2" "${3:-1 1 1}" "${4:-0}" "${5:-3}"
    cat "$AD/stubs.sh" "$AD/fns.sh" "$AD/voters.sh" "$AD/frag.sh"
    printf 'for f in kc wait_for client_pod q_field etcdc etcdc_stdin thresholds_json; do declare -F "$f" >/dev/null || { echo "NOT-READY $f"; exit 90; }; done\n'
    printf 'echo %q\n' "AD-READY-$READY_TOKEN"
    cat "$AD/blockr.sh"
    printf 'echo ACT-D-RECLAIMED\n'
  } > "$AD/driver-$tag.sh"
  AD_RC=0
  AD_OUT="$(env -i PATH="$PATH" bash "$AD/driver-$tag.sh" 2>&1)" || AD_RC=$?
}
run_ad_cycle cadence cadence
ad_check "control: a cycle the cadence tick lands after the baseline reads is reclaimed on every voter" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-RECLAIMED <<< "$2" && grep -q "^CYCLE cadence" "$3"' _ "$AD_RC" "$AD_OUT" "$AD_LOG"
run_ad_cycle commit commit
ad_check "act D: a cycle the tick lands AT the compaction-commit write (finished before the first threshold poll) still meets the threshold wait and the reclaim wait — never a 300 s timeout" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-RECLAIMED <<< "$2" && grep -q "^CYCLE commit" "$3"' _ "$AD_RC" "$AD_OUT" "$AD_LOG"
run_ad_cycle after-threshold after-threshold
ad_check "act D: a cycle the tick lands right after the threshold poll is judged against the fragmented sizes (never post-reclaim ones that can never halve again)" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-RECLAIMED <<< "$2" && grep -q "^CYCLE after-threshold" "$3"' _ "$AD_RC" "$AD_OUT" "$AD_LOG"
run_ad_cycle skew cadence "3 1 1" 2
ad_check "act D: a voter the cycle never defragmented fails the reclaim wait, even when the sorted sizes pair up as halved (voter 1 was three times larger)" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-RECLAIMED <<< "$2" && grep -qF "waiting for: act D: every voter reclaimed" <<< "$2"' _ "$AD_RC" "$AD_OUT"
run_ad_cycle lost-voter cadence "1 1 1" 0 2
ad_check "act D: a status read answering for 2 of the 3 voters fails the act at the fragmented baseline, before the compaction — never \"every voter\"" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-RECLAIMED <<< "$2" && ! grep -q "^COMPACT " "$3"' _ "$AD_RC" "$AD_OUT" "$AD_LOG"
# Static: every baseline is read before anything can make the quorum
# eligible — the UID and the DefragStarted count at the act's start, the
# leader and the established watch before the first fragmentation write.
b_uid="$(line_of '^D_MAIN_UID="\$\(quorum_uid "\$MAIN"\)"' "$SUITE")"
b_ev="$(line_of '^D_EVENTS_BEFORE="\$\(defrag_started_count ' "$SUITE")"
b_lb="$(line_of '^D_LEADER_BEFORE="\$\(leader_term "\$MAIN"\)"' "$SUITE")"
b_start="$(line_of '^maint_watch_start "\$MAIN" ' "$SUITE")"
b_live="$(line_of '^wait_for "act D: the quorum watch is established \(its first object observed\)" 180 maint_watch_live$' "$SUITE")"
b_writes="$(line_of '^log "act D: writing ' "$SUITE")"
b_order=1
for b_pair in "$b_uid $b_ev" "$b_ev $b_lb" "$b_lb $b_start" "$b_start $b_live" "$b_live $b_writes"; do
  set -- $b_pair
  if [ "$#" != 2 ] || [ "$1" -ge "$2" ]; then b_order=0; fi
done
set --
if [ "$b_order" = 1 ]; then ok
else bad "act D: UID read -> DefragStarted count -> leader read -> watch start -> watch established (180 s) -> fragmentation writes (lines: ${b_uid:-none} ${b_ev:-none} ${b_lb:-none} ${b_start:-none} ${b_live:-none} ${b_writes:-none})"; fi
if grep -qF 'assert "act D: real reclaim on every endpoint (was ${D_BEFORE_SIZES// /,})" all_reclaimed "$D_BEFORE_SIZES"' "$SUITE"; then ok
else bad "act D: the real-reclaim assertion keeps its text"; fi

# === 16. act D's leader-last proof: the quorum watch ============================
# The operator persists the pending list (followers first, the leader last)
# in its own status write at the cycle's start and before each voter's
# defrag; a whole cycle can finish inside a second, so a 5 s poller can
# record no sample at all. The proof is a watch on the quorum object:
# kubectl's `get --watch -o json` prints the object and then one object per
# change, pretty-printed back to back. The watch functions are extracted
# softly into their own file: one the suite does not ship fails its cases
# as a setup error (command not found), never as a verdict.
WFNS="$WORK/watch-fns.sh"
: > "$WFNS"
for fn in leader_term leader_held maint_watch_reader maint_watch_start maint_watch_stop updating_reason_not \
          maint_watch_live leader_last_trace_ok; do
  body="$(fn_body "$SUITE" "$fn" || true)"
  if [ -n "$body" ]; then printf '%s\n' "$body" >> "$WFNS"; fi
done
W_DIR="$WORK/watch"
mkdir -p "$W_DIR"
# wobj <pending-csv|""> [action-member] — one EtcdCluster as kubectl's watch
# prints it (pretty JSON, 4-space indent)
wobj() {
  jq -n --indent 4 --arg p "$1" --arg a "${2:-}" '{
    apiVersion: "etcd-multicluster.managed.openshift.io/v1alpha1", kind: "EtcdCluster",
    metadata: {name: "eqo-tuning-main", namespace: "etcd-multicluster"},
    status: {maintenance: (
      (if $p == "" then {} else {pendingMembers: ($p | split(",") | map({memberID: "abc", name: .}))} end)
      + (if $a == "" then {} else {action: {memberID: "abc", name: $a}} end))}}'
}
# The cycle as the controller writes it (leader m3), then a truncated object.
{
  wobj ""
  wobj "m1,m2,m3"
  wobj "m2,m3" m1
  wobj "m2,m3"
  wobj "m3" m2
  wobj "m3"
  wobj ""
  printf '{\n    "apiVersion": "etcd-multicluster.managed.openshift.io/v1alpha1",\n    "kind": "EtcdCluster",\n'
} > "$W_DIR/cycle.json"
printf 'm3;m1,m2,m3\nm3;m2,m3\nm3;m2,m3\nm3;m3\nm3;m3\n' > "$W_DIR/cycle.want"
{ wobj "m3,m1,m2"; wobj "m1,m2"; } > "$W_DIR/misordered.json"
printf '{"type":"MODIFIED","object":%s}\n' "$(wobj "m1,m2,m3" | jq -c .)" > "$W_DIR/event.json"
: > "$W_DIR/empty.json"
# An ambiguous outcome on record: a running cool-down, then a durable claim.
jq -n --indent 4 --arg c "$(date -u -d "@$(( $(date +%s) + 86400 ))" +%Y-%m-%dT%H:%M:%SZ)" \
  '{kind: "EtcdCluster", status: {maintenance: {cooldownUntil: $c}}}' > "$W_DIR/ambiguous.json"
jq -n --indent 4 '{kind: "EtcdCluster", status: {maintenance: {recovery: {memberID: "abc"}}}}' >> "$W_DIR/ambiguous.json"
printf 'C;unsettled: cool-down running\nC;unsettled: durable ambiguous claim (status.maintenance.recovery present)\n' > "$W_DIR/ambiguous.want"
W_KES="$(es36 8589934592 8589934592 8589934592)"
# etcdctl's member list carries each member's ID (the status rows'
# header.member_id) beside its name and URLs.
W_KML='{"members":[{"ID":1,"name":"m1","clientURLs":["https://10.0.0.1:2379"]},{"ID":2,"name":"m2","clientURLs":["https://10.0.0.2:2379"]},{"ID":3,"name":"m3","clientURLs":["https://10.0.0.3:2379"]}]}'
# The cases source this file ($KSTORE's directory is $WORK): the paths and
# fixtures, then the softly extracted functions.
printf 'W_DIR=%q\nW_KES=%q\nW_KML=%q\nsource %q\n' "$W_DIR" "$W_KES" "$W_KML" "$WFNS" > "$WORK/watch-env.sh"

expect_ok "control: a patch without -o answers kubectl's human line, never the object" '
  kput mgmt etcdcluster "$MAIN" u
  out="$(kc mgmt -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type=merge -p "{\"spec\":{}}")"
  [ "$out" = "etcdcluster.etcd-multicluster.managed.openshift.io/eqo-tuning-main patched" ]'
expect_ok "act D: the watch reader records every pending-list write of a pretty-printed watch stream, in order (a truncated tail adds nothing), and no ambiguous outcome" '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" m3 < "$W_DIR/cycle.json"
  same_bytes "$p" "$W_DIR/cycle.want" || exit 3
  [ ! -s "$c" ] || exit 4
  leader_last_samples_ok "$p"'
expect_ok "act D: the reader records every ambiguous outcome on record (a running cool-down, a durable claim) as C;<verdict>, in order" '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" m3 < "$W_DIR/ambiguous.json"
  same_bytes "$c" "$W_DIR/ambiguous.want" || exit 3
  [ ! -s "$p" ] || exit 4'
expect_ok "act D: the reader unwraps a watch event object" '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" m3 < "$W_DIR/event.json"
  [ "$(cat "$p")" = "m3;m1,m2,m3" ]'
expect_refused "act D: an empty watch stream (a dropped watch) records nothing, and the leader-last assertion FAILS" leader_last_samples_ok '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" m3 < "$W_DIR/empty.json"
  [ ! -s "$p" ] || exit 3
  refuses leader_last_samples_ok "$p"'
expect_refused "act D: a cycle that put the leader first is caught through the watch" leader_last_samples_ok '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" m3 < "$W_DIR/misordered.json"
  refuses leader_last_samples_ok "$p"'
expect_refused "act D: an unreadable leader (empty) never passes the leader-last assertion" leader_last_samples_ok '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" "" < "$W_DIR/cycle.json"
  refuses leader_last_samples_ok "$p"'
expect_ok "act D: leader_held passes the same voter in the same Raft term" '
  source "${KSTORE%/*}/watch-env.sh"; leader_held "m3 7" "m3 7"'
expect_refused "act D: leader_held fails a re-election of the same voter (a new term: an election ran)" leader_held '
  source "${KSTORE%/*}/watch-env.sh"; refuses leader_held "m3 7" "m3 8"'
expect_refused "act D: leader_held fails a leadership change" leader_held '
  source "${KSTORE%/*}/watch-env.sh"; refuses leader_held "m3 7" "m1 8"'
expect_refused "act D: leader_held fails an unreadable leader at either read" leader_held '
  source "${KSTORE%/*}/watch-env.sh"; must_refuse leader_held "" ""; refuses leader_held "m3 7" ""'
expect_refused "act D: leader_held fails a read without a term" leader_held '
  source "${KSTORE%/*}/watch-env.sh"; refuses leader_held "m3" "m3"'
expect_ok "act D: leader_term reads the leader's member name and its Raft term from one status read" '
  source "${KSTORE%/*}/watch-env.sh"
  etcdc() { case "$*" in *"endpoint status"*) printf "%s" "$W_KES";; *"member list"*) printf "%s" "$W_KML";; *) return 1;; esac; }
  [ "$(leader_term "$MAIN")" = "m1 2" ]'
expect_refused "act D: leader_term fails a failed read (never a leader)" leader_term '
  source "${KSTORE%/*}/watch-env.sh"
  etcdc() { return 1; }
  refuses leader_term "$MAIN"'
expect_refused "act D: leader_term fails when no endpoint reports itself the leader" leader_term '
  source "${KSTORE%/*}/watch-env.sh"
  etcdc() { case "$*" in *"endpoint status"*) printf "%s" "$W_KES" | jq -c "map(.Status.leader = 9)";; *"member list"*) printf "%s" "$W_KML";; *) return 1;; esac; }
  refuses leader_term "$MAIN"'
expect_ok "act D: a watch whose connection drops is reaped by maint_watch_stop, every write it saw recorded in order, the FIFO removed" '
  source "${KSTORE%/*}/watch-env.sh"
  TMP="$KSTORE/tmp"; mkdir -p "$TMP"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  KWATCH_STREAM="$W_DIR/cycle.json"
  maint_watch_start "$MAIN" m3 "$p" "$c"
  d="$MAINT_FIFO_DIR"; pw="$MAINT_WATCH_PID"; pr="$MAINT_PID"
  [ -p "$d/watch" ] || exit 3
  wait "$pw" || true
  maint_watch_stop 2> "$KSTORE/err"
  [ -z "$MAINT_WATCH_PID$MAINT_PID$MAINT_FIFO_DIR" ] || exit 4
  [ ! -e "$d" ] || exit 5
  if kill -0 "$pr" 2>/dev/null; then exit 6; fi
  same_bytes "$p" "$W_DIR/cycle.want" || exit 7
  grep -q "the quorum watch had already ended" "$KSTORE/err" || exit 8
  leader_last_samples_ok "$p"'
expect_log "the watch is kc's own argv: kubectl get --watch -o json on the quorum object" \
  '^KUBECTL --kubeconfig /synthetic/kubeconfig --context eqo-synthetic-mgmt -n etcd-multicluster get etcdcluster eqo-tuning-main --watch -o json$'
expect_refused "act D: a watch that fails before printing anything records nothing; it is reaped and the leader-last assertion FAILS" leader_last_samples_ok '
  source "${KSTORE%/*}/watch-env.sh"
  TMP="$KSTORE/tmp"; mkdir -p "$TMP"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  KWATCH_ERR="connection refused"
  maint_watch_start "$MAIN" m3 "$p" "$c"
  wait "$MAINT_WATCH_PID" || true
  maint_watch_stop 2>/dev/null
  [ -z "$MAINT_WATCH_PID$MAINT_PID$MAINT_FIFO_DIR" ] || exit 3
  [ ! -s "$p" ] || exit 4
  refuses leader_last_samples_ok "$p"'
expect_ok "act D: a watch still open is stopped and reaped by maint_watch_stop, without holding the act" '
  source "${KSTORE%/*}/watch-env.sh"
  TMP="$KSTORE/tmp"; mkdir -p "$TMP"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  KWATCH_STREAM="$W_DIR/cycle.json"; KWATCH_HOLD=1
  maint_watch_start "$MAIN" m3 "$p" "$c"
  pw="$MAINT_WATCH_PID"; pr="$MAINT_PID"; d="$MAINT_FIFO_DIR"; t0=$SECONDS
  maint_watch_stop
  [ $((SECONDS - t0)) -lt 15 ] || exit 3
  if kill -0 "$pw" 2>/dev/null; then exit 4; fi
  if kill -0 "$pr" 2>/dev/null; then exit 5; fi
  [ ! -e "$d" ] || exit 6'
expect_ok "act D: cleanup (the EXIT trap) stops and reaps a watch still open, and its reader, and removes the FIFO" '
  source "${KSTORE%/*}/watch-env.sh"
  TMP="$KSTORE/tmp"; mkdir -p "$TMP"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  KWATCH_HOLD=1
  maint_watch_start "$MAIN" m3 "$p" "$c"
  pw="$MAINT_WATCH_PID"; pr="$MAINT_PID"; d="$MAINT_FIFO_DIR"; t0=$SECONDS
  cleanup
  [ $((SECONDS - t0)) -lt 15 ] || exit 3
  if kill -0 "$pw" 2>/dev/null; then exit 4; fi
  if kill -0 "$pr" 2>/dev/null; then exit 5; fi
  [ ! -e "$d" ] || exit 6'
expect_refused "act E3/E5: updating_reason_not never reads a failed read as not refused" updating_reason_not '
  source "${KSTORE%/*}/watch-env.sh"
  KERR="apiserver down"
  refuses updating_reason_not "$MAIN" InsufficientCapacity'
expect_ok "act E3/E5: updating_reason_not passes a readable other reason" '
  source "${KSTORE%/*}/watch-env.sh"
  kc() { printf "%s" RollingOut; }
  updating_reason_not "$MAIN" InsufficientCapacity'
expect_refused "act E3/E5: updating_reason_not refuses the readable reason itself" updating_reason_not '
  source "${KSTORE%/*}/watch-env.sh"
  kc() { printf "%s" InsufficientCapacity; }
  refuses updating_reason_not "$MAIN" InsufficientCapacity'
# Static: the wiring, over fully captured streams. The leader and the watch
# come before the first fragmentation write (so before any voter can pass
# the thresholds), the watch stops only once the verdict is in, the leader
# is read again after it, and the held check precedes the unchanged
# leader-last assertion.
w_lb="$(line_of '^D_LEADER_BEFORE="\$\(leader_term "\$MAIN"\)"' "$SUITE")"
w_start="$(line_of '^maint_watch_start "\$MAIN" ' "$SUITE")"
w_writes="$(line_of '^log "act D: writing ' "$SUITE")"
w_thr="$(line_of '^wait_for "act D: every voter past BOTH thresholds' "$SUITE")"
w_verdict="$(line_of "^wait_for \"act D: the cycle's verdict reported" "$SUITE")"
w_stop="$(line_of '^maint_watch_stop$' "$SUITE")"
w_la="$(line_of '^D_LEADER_AFTER="\$\(leader_term "\$MAIN"\)"' "$SUITE")"
w_held="$(line_of '^  leader_held "\$D_LEADER_BEFORE" "\$D_LEADER_AFTER"$' "$SUITE")"
w_last="$(line_of '^assert "act D: the pending list was observed with the Raft leader LAST \(followers first\)" \\$' "$SUITE")"
w_order=1
for w_pair in "$w_lb $w_start" "$w_start $w_writes" "$w_writes $w_thr" "$w_thr $w_verdict" \
              "$w_verdict $w_stop" "$w_stop $w_la" "$w_la $w_held" "$w_held $w_last"; do
  set -- $w_pair
  if [ "$#" != 2 ] || [ "$1" -ge "$2" ]; then w_order=0; fi
done
set --
if [ "$w_order" = 1 ]; then ok
else bad "act D: leader read -> watch start -> fragmentation writes -> threshold wait -> verdict reported -> watch stop -> leader re-read -> leader held -> leader last (lines: ${w_lb:-none} ${w_start:-none} ${w_writes:-none} ${w_thr:-none} ${w_verdict:-none} ${w_stop:-none} ${w_la:-none} ${w_held:-none} ${w_last:-none})"; fi
w_body="$(fn_body "$SUITE" maint_watch_start || true)"
w_kc="$(fn_body "$AWSLIB" kc || true)"
if grep -qF 'kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" --watch -o json' <<< "$w_body" \
   && [ "$w_kc" = 'kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }' ]; then ok
else bad "act D: maint_watch_start watches the quorum object with kc's own argv (kubectl --kubeconfig \"\$KCFG\" --context \"\$FLEET-mgmt\" ... get --watch -o json), and lib.sh's kc still has that argv"; fi
if grep -qE 'maint_sampler_|leader_name' <<< "$SUITE_LOGICAL"; then
  bad "act D: the polling sampler (maint_sampler_* with a leader_name read per sample) is gone"
else ok; fi
# --- the watch fails closed: proven established, still running at the verdict -----
expect_ok "act D: the watch reader marks the watch established at its first object and its end at EOF (the records unchanged)" '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; m="$KSTORE/live"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" m3 "$m" < "$W_DIR/cycle.json"
  [ -e "$m" ] || exit 3
  [ -e "$m.eof" ] || exit 4
  same_bytes "$p" "$W_DIR/cycle.want"'
expect_ok "act D: a watch that never printed an object is never marked established" '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; c="$KSTORE/cool"; m="$KSTORE/live"; : > "$p"; : > "$c"
  maint_watch_reader "$p" "$c" m3 "$m" < "$W_DIR/empty.json"
  [ ! -e "$m" ] || exit 3
  [ -e "$m.eof" ]'
expect_refused "act D: maint_watch_live is false until the reader has marked the watch established" maint_watch_live '
  source "${KSTORE%/*}/watch-env.sh"
  MAINT_FIFO_DIR="$KSTORE/wd"; mkdir -p "$MAINT_FIFO_DIR"
  : > "$MAINT_FIFO_DIR/live"; maint_watch_live || exit 3; rm -f "$MAINT_FIFO_DIR/live"
  refuses maint_watch_live'
expect_ok "act D: a watch established and still running when stopped is complete, and its leader-last records pass" '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; cp "$W_DIR/cycle.want" "$p"
  MAINT_FIFO_DIR="$KSTORE/wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"
  sleep 30 & MAINT_WATCH_PID=$!; pw=$MAINT_WATCH_PID
  maint_watch_stop 2> "$KSTORE/err"
  [ "$MAINT_WATCH_STATE" = complete ] || exit 3
  if kill -0 "$pw" 2>/dev/null; then exit 4; fi
  if grep -q "already ended" "$KSTORE/err"; then exit 5; fi
  leader_last_trace_ok "$p"'
expect_refused "act D: a watch that ended before it was stopped (the reader saw EOF) FAILS the leader-last assertion, however complete its records" leader_last_trace_ok '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; cp "$W_DIR/cycle.want" "$p"
  MAINT_FIFO_DIR="$KSTORE/wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"; : > "$MAINT_FIFO_DIR/live.eof"
  sleep 30 & MAINT_WATCH_PID=$!
  maint_watch_stop 2> "$KSTORE/err"
  [ "$MAINT_WATCH_STATE" = incomplete ] || exit 3
  grep -q "the quorum watch had already ended before it was stopped" "$KSTORE/err" || exit 4
  leader_last_samples_ok "$p" || exit 5
  refuses leader_last_trace_ok "$p"'
expect_refused "act D: a watch whose process was already gone when stopped FAILS the leader-last assertion, even with one leader-last record" leader_last_trace_ok '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; printf "m3;m1,m3\n" > "$p"
  MAINT_FIFO_DIR="$KSTORE/wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"
  true & pw=$!; wait "$pw"; MAINT_WATCH_PID=$pw
  maint_watch_stop 2>/dev/null
  [ "$MAINT_WATCH_STATE" = incomplete ] || exit 3
  refuses leader_last_trace_ok "$p"'
expect_refused "act D: a watch never established (no first object) FAILS the leader-last assertion" leader_last_trace_ok '
  source "${KSTORE%/*}/watch-env.sh"
  p="$KSTORE/pending"; cp "$W_DIR/cycle.want" "$p"
  MAINT_FIFO_DIR="$KSTORE/wd"; mkdir -p "$MAINT_FIFO_DIR"
  sleep 30 & MAINT_WATCH_PID=$!
  maint_watch_stop 2>/dev/null
  [ "$MAINT_WATCH_STATE" = incomplete ] || exit 3
  refuses leader_last_trace_ok "$p"'
expect_ok "act D: maint_watch_stop records the watch's exit status and its stderr in the evidence log" '
  source "${KSTORE%/*}/watch-env.sh"
  MAINT_FIFO_DIR="$KSTORE/wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"
  printf "error: unable to decode an event from the watch stream (injected)\n" > "$MAINT_FIFO_DIR/watch.err"
  sleep 30 & MAINT_WATCH_PID=$!
  maint_watch_stop 2> "$KSTORE/err"
  grep -q "the quorum watch exited with status [0-9]" "$KSTORE/err" || exit 3
  grep -q "unable to decode an event from the watch stream" "$KSTORE/err"'
expect_ok "act D: maint_watch_start keeps the watch's stderr (a watch that fails is logged, never silenced)" '
  source "${KSTORE%/*}/watch-env.sh"
  TMP="$KSTORE/tmp"; mkdir -p "$TMP"
  p="$KSTORE/pending"; c="$KSTORE/cool"; : > "$p"; : > "$c"
  KWATCH_ERR="connection refused (injected)"
  maint_watch_start "$MAIN" m3 "$p" "$c"
  wait "$MAINT_WATCH_PID" || true
  grep -q "connection refused (injected)" "$MAINT_FIFO_DIR/watch.err" || exit 3
  maint_watch_stop 2> "$KSTORE/err"
  grep -q "connection refused (injected)" "$KSTORE/err" || exit 4
  [ "$MAINT_WATCH_STATE" = incomplete ]'
l_trace="$(line_of '^assert "act D: the pending list was observed with the Raft leader LAST \(followers first\)" \\$' "$SUITE")"
if [ -n "$l_trace" ] && [ "$(sed -n "$((l_trace + 1))p" "$SUITE")" = '  leader_last_trace_ok "$D_PENDING_LOG"' ]; then ok
else bad "act D: the unchanged leader-last assertion judges leader_last_trace_ok (the watch complete AND the leader last)"; fi
# --- the leader, joined to the member list by member ID ----------------------------
expect_ok "act D: leader_term joins the leader by member ID even when the member list's URLs differ textually from the status Endpoint" '
  source "${KSTORE%/*}/watch-env.sh"
  ML="$(printf "%s" "$W_KML" | jq -c ".members |= map(.clientURLs = [\"https://\(.name).example.invalid:2379/\"])")"
  etcdc() { case "$*" in *"endpoint status"*) printf "%s" "$W_KES";; *"member list"*) printf "%s" "$ML";; *) return 1;; esac; }
  [ "$(leader_term "$MAIN")" = "m1 2" ]'
expect_refused "act D: leader_term fails two endpoints each reporting itself the leader (never the first one's word)" leader_term '
  source "${KSTORE%/*}/watch-env.sh"
  etcdc() { case "$*" in *"endpoint status"*) printf "%s" "$W_KES" | jq -c ".[1].Status.leader = 2";; *"member list"*) printf "%s" "$W_KML";; *) return 1;; esac; }
  refuses leader_term "$MAIN"'
expect_refused "act D: leader_term fails a leader whose member ID the member list does not name (a URL match is never enough)" leader_term '
  source "${KSTORE%/*}/watch-env.sh"
  etcdc() { case "$*" in *"endpoint status"*) printf "%s" "$W_KES";; *"member list"*) printf "%s" "$W_KML" | jq -c ".members |= map(.ID += 3)";; *) return 1;; esac; }
  refuses leader_term "$MAIN"'
expect_refused "control: leader_term fails an unreadable member list" leader_term '
  source "${KSTORE%/*}/watch-env.sh"
  etcdc() { case "$*" in *"endpoint status"*) printf "%s" "$W_KES";; *) return 1;; esac; }
  refuses leader_term "$MAIN"'

# === 17. act D's DefragStarted counts: THIS quorum object's, by UID =============
# A rerun founds the quorum under the same name, and the API server keeps
# events for an hour: a by-name count also counts an earlier run's event,
# and loses it when it expires (the kind drill's live failure: before=1,
# then 1 again). The suite's recorded counts are driven as shipped — every
# line from the UID read (or the count before the cycle) to the note, each
# with its continuation lines — against the stub's time-stepped event store
# (kevents): the read before the cycle sees phase 0, the read after it phase
# 1. The helpers are extracted softly: one the suite does not ship fails its
# cases as a setup error (command not found), never as a verdict.
EFNS="$WORK/events-fns.sh"
: > "$EFNS"
for fn in quorum_uid defrag_started_count; do
  body="$(fn_body "$SUITE" "$fn" || true)"
  if [ -n "$body" ]; then printf '%s\n' "$body" >> "$EFNS"; fi
done
awk '/^(D_MAIN_UID|D_EVENTS_BEFORE|D_EVENTS_AFTER)=|^note "\[act D\] DefragStarted events visible / { f = 1 }
     f { print; if (!/\\$/) f = 0 }' "$SUITE" > "$WORK/events-block.sh"
if ! grep -q '^D_EVENTS_BEFORE=' "$WORK/events-block.sh" ||
   ! grep -qF 'note "[act D] DefragStarted events visible for $MAIN: before=$D_EVENTS_BEFORE after=' "$WORK/events-block.sh"; then
  printf 'aws-tuning-safety-test: the act D DefragStarted counts and their note not found in %s\n' "$SUITE" >&2
  exit 1
fi
# The cases source this file ($KSTORE's directory is $WORK): the softly
# extracted helpers, and where the shipped lines are.
printf 'source %q\nEV_BLOCK=%q\n' "$EFNS" "$WORK/events-block.sh" > "$WORK/events-env.sh"
EV_NOTE_TAIL='(recorded, not gated: the EKS event channel drops repeats)'

expect_ok "control: the events stub answers a by-name list with every same-name object's event, one phase per read, and honours a UID selector" '
  printf "ev-old %s uid-old-run DefragStarted\n" "$MAIN" > "$KSTORE/.events.0"
  printf "ev-new %s uid-this-run DefragStarted\nev-x other-quorum uid-x DefragStarted\n" "$MAIN" > "$KSTORE/.events.1"
  sel="involvedObject.name=$MAIN,reason=DefragStarted"
  a="$(kc mgmt -n "$QUORUM_NAMESPACE" get events --field-selector "$sel" -o name)"
  b="$(kc mgmt -n "$QUORUM_NAMESPACE" get events --field-selector "$sel" -o name)"
  c="$(kc mgmt -n "$QUORUM_NAMESPACE" get events --field-selector "involvedObject.uid=uid-old-run,$sel" -o name 2>/dev/null)"
  [ "$a" = event/ev-old ] && [ "$b" = event/ev-new ] && [ -z "$c" ]'
expect_ok "act D: the recorded DefragStarted counts are THIS object's — an earlier same-name quorum's event that expires during the cycle is never counted (before=0 after=1, never 1 and 1)" "
  source \"\${KSTORE%/*}/events-env.sh\"
  kput mgmt etcdcluster \"\$MAIN\" uid-this-run; OWNED[etcdcluster/\$MAIN]=uid-this-run
  printf 'ev-old %s uid-old-run DefragStarted\n' \"\$MAIN\" > \"\$KSTORE/.events.0\"
  printf 'ev-new %s uid-this-run DefragStarted\n' \"\$MAIN\" > \"\$KSTORE/.events.1\"
  source \"\$EV_BLOCK\" > \"\$KSTORE/note\"
  [ \"\$(cat \"\$KSTORE/note\")\" = \"NOTE  [act D] DefragStarted events visible for \$MAIN: before=0 after=1 $EV_NOTE_TAIL\" ]"
expect_ok "act D: an earlier same-name quorum's event still listed is never counted (before=0 after=1, never 1 and 2)" "
  source \"\${KSTORE%/*}/events-env.sh\"
  kput mgmt etcdcluster \"\$MAIN\" uid-this-run; OWNED[etcdcluster/\$MAIN]=uid-this-run
  printf 'ev-old %s uid-old-run DefragStarted\n' \"\$MAIN\" > \"\$KSTORE/.events.0\"
  printf 'ev-old %s uid-old-run DefragStarted\nev-new %s uid-this-run DefragStarted\n' \"\$MAIN\" \"\$MAIN\" > \"\$KSTORE/.events.1\"
  source \"\$EV_BLOCK\" > \"\$KSTORE/note\"
  [ \"\$(cat \"\$KSTORE/note\")\" = \"NOTE  [act D] DefragStarted events visible for \$MAIN: before=0 after=1 $EV_NOTE_TAIL\" ]"
expect_ok "act D: a failed DefragStarted read is recorded as unreadable, never as 0" "
  source \"\${KSTORE%/*}/events-env.sh\"
  kput mgmt etcdcluster \"\$MAIN\" uid-this-run; OWNED[etcdcluster/\$MAIN]=uid-this-run
  printf 'ERR\n' > \"\$KSTORE/.events.0\"
  printf 'ev-new %s uid-this-run DefragStarted\n' \"\$MAIN\" > \"\$KSTORE/.events.1\"
  source \"\$EV_BLOCK\" > \"\$KSTORE/note\"
  [ \"\$(cat \"\$KSTORE/note\")\" = \"NOTE  [act D] DefragStarted events visible for \$MAIN: before=unreadable after=1 $EV_NOTE_TAIL\" ]"
expect_fail "act D: an unreadable quorum UID fails the act, never a by-name count" \
  'FAIL: act D: cannot read the UID of eqo-tuning-main' '
  source "${KSTORE%/*}/events-env.sh"
  OWNED[etcdcluster/$MAIN]=uid-this-run
  printf "ev-new %s uid-this-run DefragStarted\n" "$MAIN" > "$KSTORE/.events.1"
  source "$EV_BLOCK"'
expect_no_log "act D: ...and no event was listed without the object's UID" ' get events '
expect_fail "act D: a live UID other than the one this run's create response registered fails the act" \
  'FAIL: act D: cannot read the UID of eqo-tuning-main' '
  source "${KSTORE%/*}/events-env.sh"
  kput mgmt etcdcluster "$MAIN" uid-foreign-object; OWNED[etcdcluster/$MAIN]=uid-this-run
  printf "ev-new %s uid-foreign-object DefragStarted\n" "$MAIN" > "$KSTORE/.events.1"
  source "$EV_BLOCK"'
# Static: every events read in the suite (any act, logical lines) is scoped
# to the object's UID.
ev_lines="$(grep -E '(^|[^a-z_])get events( |$)' <<< "$SUITE_LOGICAL" || true)"
if [ -n "$ev_lines" ] && ! grep -vq 'involvedObject\.uid=' <<< "$ev_lines"; then ok
else bad "every events read in the EKS suite is scoped to the object's UID (by-name only: $(grep -vc 'involvedObject\.uid=' <<< "$ev_lines" || true) of $(grep -c . <<< "$ev_lines" || true))"; fi

# === 18. C1's fieldValidation=Ignore witness: a dry run that reaches admission ===
# Two live failures, each 209 passed and 1 failed. With the read object's
# resourceVersion, the controller wrote the object between q_json's read and
# the PUT, and the API server answered 409 Conflict before admission ran
# (fcfe0a9). Without it, the API server answered 422 Invalid
# (metadata.resourceVersion must be specified for an update; a custom
# resource never takes an unconditional update) — also before admission
# (35c1c4e). Either way the field was never judged. The shipped block — from
# its first line through the witness — is driven with the suite's own q_json
# and `rejected`, in a fresh `env -i` bash, against a `kc` stub that answers
# as that API server did:
#   - a PUT without metadata.resourceVersion: the live 422 text;
#   - a PUT whose resourceVersion is not the object's current one: the live
#     409 Conflict text;
#   - a PUT carrying the current one reaches admission, whose denial names
#     spec.tuning.tls.curvePreferences (C1_ANSWER=plain: a denial naming no
#     field; C1_ANSWER=invalid: every PUT is a 422 naming another field).
# The stored resourceVersion is bumped right after the first read (the
# controller write) and then held (C1_CHURN=once), bumped after every read
# (always), or never (none). The stub logs every read (GET) and PUT in order
# and keeps the Nth posted object as posted.N.json. A run counts only after
# its readiness line, and output carrying a setup error fails it.
C1D="$WORK/c1"
mkdir -p "$C1D"
# From the block's first line (C1_ATTEMPTS, or the object file of a suite
# that PUTs once) through the end of the witness's rejected call.
awk '/^C1_OBJ=/ || /^C1_ATTEMPTS=/ { f = 1 }
     f && /^rejected "C1: the same refusal holds under fieldValidation=Ignore/ { r = 1 }
     f { print }
     r && !/\\$/ { exit }' "$SUITE" > "$C1D/block.sh"
if ! grep -qF 'rejected "C1: the same refusal holds under fieldValidation=Ignore (a real server dry run, never a CLI flag)"' "$C1D/block.sh" ||
   ! grep -qF '?fieldValidation=Ignore&dryRun=All' "$C1D/block.sh"; then
  printf 'aws-tuning-safety-test: the C1 fieldValidation=Ignore witness not found in %s\n' "$SUITE" >&2
  exit 1
fi
: > "$C1D/fns.sh"
for fn in q_json rejected; do
  body="$(fn_body "$SUITE" "$fn")" || {
    printf 'aws-tuning-safety-test: %s() not found in %s\n' "$fn" "$SUITE" >&2
    exit 1
  }
  printf '%s\n' "$body" >> "$C1D/fns.sh"
done
cat > "$C1D/stubs.sh" <<'STUBS'
log()  { printf '[tuning] %s\n' "$*" >&2; }
fail() { printf '[tuning] FAIL: %s\n' "$*" >&2; exit 1; }
# kc: the quorum read and the dry-run PUT on mgmt, answered as the live API
# server answered, nothing else; "GET <args>" / "PUT <args>" per call in
# $C1_LOG, in order.
kc() {
  local cluster="$1" all="$*" fmt="" raw="" file="" name reads puts sent cur pos=()
  shift
  if [ "$cluster" != mgmt ]; then printf 'unsupported kc call (stub): %s\n' "$all" >&2; return 3; fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -n) shift 2;;
      -o) fmt="$2"; shift 2;;
      --raw) raw="$2"; shift 2;;
      -f) file="$2"; shift 2;;
      -*) printf 'unsupported kc call (stub): %s\n' "$all" >&2; return 3;;
      *) pos+=("$1"); shift;;
    esac
  done
  case "${pos[*]}" in
    "get etcdcluster eqo-tuning-main")
      if [ "$fmt" != json ]; then printf 'unsupported kc call (stub): %s\n' "$all" >&2; return 3; fi
      printf 'GET %s\n' "$all" >> "$C1_LOG"
      cat "$C1_DIR/object.json"
      reads=$(( $(cat "$C1_DIR/reads") + 1 ))
      printf '%s\n' "$reads" > "$C1_DIR/reads"
      if [ "$C1_CHURN" = always ] || { [ "$C1_CHURN" = once ] && [ "$reads" -eq 1 ]; }; then
        jq -c '.metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)' \
          "$C1_DIR/object.json" > "$C1_DIR/object.next"
        mv "$C1_DIR/object.next" "$C1_DIR/object.json"
      fi ;;
    replace)
      if [ -z "$raw" ] || [ -z "$file" ]; then printf 'unsupported kc call (stub): %s\n' "$all" >&2; return 3; fi
      printf 'PUT %s\n' "$all" >> "$C1_LOG"
      puts=$(( $(cat "$C1_DIR/puts") + 1 ))
      printf '%s\n' "$puts" > "$C1_DIR/puts"
      cp "$file" "$C1_DIR/posted.$puts.json"
      name="${raw%%\?*}"; name="${name##*/}"
      if [ "$C1_ANSWER" = invalid ]; then
        printf 'The etcdclusters "%s" is invalid: spec.members: Invalid value: 3: an injected 422 naming another field\n' "$name" >&2
        return 1
      fi
      sent="$(jq -r '.metadata.resourceVersion // ""' "$file")"
      cur="$(jq -r '.metadata.resourceVersion' "$C1_DIR/object.json")"
      if [ -z "$sent" ]; then
        printf 'The etcdclusters "%s" is invalid: metadata.resourceVersion: Invalid value: 0: must be specified for an update\n' "$name" >&2
        return 1
      fi
      if [ "$sent" != "$cur" ]; then
        printf 'Error from server (Conflict): Operation cannot be fulfilled on etcdclusters.etcd-multicluster.managed.openshift.io "%s": the object has been modified; please apply your changes to the latest version and try again\n' "$name" >&2
        return 1
      fi
      if [ "$C1_ANSWER" = plain ]; then
        echo 'Error from server (InternalError): Internal error occurred: failed calling webhook (injected; it names no field)' >&2
      else
        printf 'The EtcdCluster "%s" is invalid: spec.tuning.tls.curvePreferences: Forbidden: a required TLS group preference cannot be honoured (injected admission denial)\n' "$name" >&2
      fi
      return 1 ;;
    *) printf 'unsupported kc call (stub): %s\n' "$all" >&2; return 3 ;;
  esac
}
QUORUM_NAMESPACE="etcd-multicluster"
MAIN=eqo-tuning-main
E2E_PASSES=0; E2E_FAILURES=0
STUBS
C1_OBJ_JSON='{"apiVersion":"etcd-multicluster.managed.openshift.io/v1alpha1","kind":"EtcdCluster","metadata":{"name":"eqo-tuning-main","namespace":"etcd-multicluster","uid":"uid-c1-main","resourceVersion":"4711","generation":3},"spec":{"members":3,"tuning":{"logLevel":"Debug","tls":{"minVersion":"VersionTLS12","cipherSuites":["TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"]}}},"status":{"tuning":{"adoption":"Baseline"}}}'
C1_PATH='/apis/etcd-multicluster.managed.openshift.io/v1alpha1/namespaces/etcd-multicluster/etcdclusters/eqo-tuning-main?fieldValidation=Ignore&dryRun=All'
C1_WITNESS='C1: the same refusal holds under fieldValidation=Ignore (a real server dry run, never a CLI flag)'
C1_RC=0; C1_OUT=""; C1_RUN=""
# run_c1 <tag> <none|once|always> <naming|plain|invalid> — the shipped C1
# block against the stub; the tag's directory is recreated empty (it is also
# the block's TMP).
run_c1() {
  local d="$C1D/$1"
  rm -rf -- "$d"
  mkdir -p "$d"
  C1_RUN="$d"
  : > "$d/calls.log"
  printf '0\n' > "$d/reads"
  printf '0\n' > "$d/puts"
  printf '%s\n' "$C1_OBJ_JSON" > "$d/object.json"
  {
    printf 'set -euo pipefail\n'
    printf 'export C1_LOG=%q C1_DIR=%q C1_CHURN=%q C1_ANSWER=%q\n' "$d/calls.log" "$d" "$2" "$3"
    printf 'TMP=%q\n' "$d"
    cat "$C1D/stubs.sh" "$C1D/fns.sh"
    printf 'for f in kc q_json rejected; do declare -F "$f" >/dev/null || { echo "NOT-READY $f"; exit 90; }; done\n'
    printf 'echo %q\n' "C1-READY-$READY_TOKEN"
    cat "$C1D/block.sh"
    printf 'echo "C1-DONE passes=$E2E_PASSES failures=$E2E_FAILURES"\n'
  } > "$d/driver.sh"
  C1_RC=0
  C1_OUT="$(env -i PATH="$PATH" bash "$d/driver.sh" 2>&1)" || C1_RC=$?
}
c1_check() { # c1_check <desc> <command...> — judged only on a ready run without a setup error
  local desc="$1"; shift
  if grep -qx "C1-READY-$READY_TOKEN" <<< "$C1_OUT" &&
     ! grep -qE 'unbound variable|command not found|syntax error|parse error|compile error|unsupported .*\(stub\)' <<< "$C1_OUT" &&
     "$@"; then ok
  else bad "$desc (rc $C1_RC; $(tail -n1 <<< "$C1_OUT" || true))"; fi
}
c1_calls() { # the run's reads and PUTs in order: G per read, P per PUT
  awk '{ printf "%s", substr($1, 1, 1) } END { printf "\n" }' "$C1_RUN/calls.log"
}
c1_puts_queried() { # every PUT went through the fieldValidation=Ignore&dryRun=All query
  [ "$(grep -c '^PUT ' "$C1_RUN/calls.log" || true)" = "$(grep -cF -- "replace --raw $C1_PATH -f " "$C1_RUN/calls.log" || true)" ]
}
c1_posted_this() { # every object the run posted: this object's uid, a resourceVersion, the curve preference
  local f n=0
  for f in "$C1_RUN"/posted.*.json; do
    [ -e "$f" ] || return 1
    jq -e '(.metadata.resourceVersion | type) == "string" and .metadata.resourceVersion != ""
           and .metadata.uid == "uid-c1-main" and .spec.tuning.tls.curvePreferences == ["X25519"]' "$f" >/dev/null || return 1
    n=$((n + 1))
  done
  [ "$n" -ge 1 ]
}
c1_passed_after_retry() { # a: one Conflict, then a fresh read whose PUT reached admission — PASS (counted)
  [ "$C1_RC" -eq 0 ] && grep -qxF "PASS  $C1_WITNESS" <<< "$C1_OUT" &&
    grep -qx 'C1-DONE passes=1 failures=0' <<< "$C1_OUT" && ! grep -q 'Conflict' <<< "$C1_OUT" &&
    [ "$(c1_calls)" = GPGP ] && c1_puts_queried && c1_posted_this &&
    [ "$(jq -r .metadata.resourceVersion "$C1_RUN/posted.1.json")" = 4711 ] &&
    [ "$(jq -r .metadata.resourceVersion "$C1_RUN/posted.2.json")" = 4712 ]
}
c1_never_unversioned() { # b: over every run, each posted object carries metadata.resourceVersion
  local f n=0
  for f in "$C1D"/*/posted.*.json; do
    [ -e "$f" ] || return 1
    jq -e '(.metadata.resourceVersion | type) == "string" and .metadata.resourceVersion != ""' "$f" >/dev/null || return 1
    n=$((n + 1))
  done
  [ "$n" -ge 1 ]
}
c1_failed_unnamed() { # the witness FAILED as a denial naming no field, counted once
  [ "$C1_RC" -eq 0 ] && grep -qF "FAIL  $C1_WITNESS (denied without naming curvePreferences)" <<< "$C1_OUT" &&
    grep -qx 'C1-DONE passes=0 failures=1' <<< "$C1_OUT" && ! grep -qF "PASS  $C1_WITNESS" <<< "$C1_OUT"
}
c1_exhausted() { # c: a Conflict on every one of the 5 attempts, each from a fresh read — FAIL, naming them
  c1_failed_unnamed && [ "$(c1_calls)" = GPGPGPGPGP ] && c1_puts_queried && c1_posted_this &&
    grep -qF 'all 5 dry-run PUT attempts met a 409 Conflict on eqo-tuning-main' <<< "$C1_OUT"
}
c1_invalid_once() { # e: a 422 ends the attempts at once — exactly one PUT, FAIL
  c1_failed_unnamed && [ "$(c1_calls)" = GP ] && grep -qF 'is invalid: spec.members' <<< "$C1_OUT"
}

run_c1 conflict-once once naming
c1_check "C1: the fieldValidation=Ignore witness PASSES when the first PUT meets a 409 Conflict (the object changed after the read) and the retry, from a fresh read, reaches admission" \
  c1_passed_after_retry
run_c1 conflict-always always naming
c1_check "C1: a 409 Conflict on every attempt FAILS the witness after exactly 5 attempts, each from a fresh read, naming the exhausted Conflicts (never a pass by exhaustion)" \
  c1_exhausted
run_c1 unnamed none plain
c1_check "control: a denial that names no field still FAILS the fieldValidation=Ignore witness" \
  c1_failed_unnamed
run_c1 invalid none invalid
c1_check "C1: a 422 is never retried (exactly one PUT) and FAILS the witness" \
  c1_invalid_once
c1_check "C1: a PUT without metadata.resourceVersion is never sent (every object posted in every run carries one)" \
  c1_never_unversioned

total=$((pass + failed))
if [ "$total" -lt 340 ]; then
  printf 'aws-tuning-safety-test: only %d cases ran — the battery lost cases\n' "$total" >&2
  exit 1
fi
printf 'aws-tuning-safety-test: %d/%d cases pass (%d broken-setup controls judged right)\n' "$pass" "$total" "$ctl_pass"
[ "$failed" -eq 0 ] || exit 1

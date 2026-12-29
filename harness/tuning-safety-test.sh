#!/usr/bin/env bash
# Offline regression tests for the e2e-tuning drill's safety machinery
# (#15, ADR-0057): the fail-fast preflight, the create-response UID
# registration, the UID-preconditioned raw DELETE, the RV-tested
# Dataplane-template patch/rollback and the registered-only cleanup in
# harness/e2e/tuning.sh — plus the live-shape gauges: the quota gauge fed
# the REAL etcd 3.6 `endpoint status -w json` shape (Status.dbSizeQuota)
# and the 3.5 client's field-absent shape, and the PriorityClass shape
# check fed the API's omitted globalDefault. Neither was extracted before,
# so the battery never saw the gauge read a key etcd does not emit, nor
# the class check reject the API's omitted false. And act D's fragmentation
# writes, driven as shipped through lib.sh's real etcd_client against a
# stub etcdctl that refuses any argv string past MAX_ARG_STRLEN: each 1 MiB
# value must be streamed on stdin, never passed as an argument (E2BIG).
# The same block is then driven through its threshold wait against the
# stub's backend model (etcd 3.6.16: dbSizeInUse keeps a compaction's freed
# pages until a later write commits): one small write of its own must land
# after the compaction and before the threshold read.
#
# The functions under test are extracted VERBATIM from the shipped suite
# (the meta-test 4f sed pattern), so the code that runs live is the code
# tested — no drift. kubectl is a stub backed by synthetic objects with a
# call log and error injection; the object store is FILE-backed because
# the shipped helpers capture write responses in command substitutions
# (subshells), so in-memory state would silently vanish. The stub
# REJECTS a plain name-keyed delete outright — every delete must be a
# raw DELETE carrying a DeleteOptions UID precondition — and rejects a
# JSON patch without a passing resourceVersion test op. It can simulate
# a concurrent edit landing between the helper's single read and its
# write (KCONCURRENT) and hands out FRESH UIDs from every create
# response. Every fail-fast case asserts ZERO destructive calls (no
# delete, no patch, no create) reached the stub. Bash only, no clusters;
# runs inside the devcontainer (make lint).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUITE="$ROOT/harness/e2e/tuning.sh"
[ -f "$SUITE" ] || { printf 'tuning-safety-test: %s missing\n' "$SUITE" >&2; exit 1; }

pass=0; failed=0
ok()  { pass=$((pass + 1)); }
bad() { failed=$((failed + 1)); printf 'tuning-safety-test: FAIL %s\n' "$1" >&2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
KLOG="$WORK/calls.log"
KSTATE="$WORK/kstate"
KSEQ="$WORK/kseq"
FNS="$WORK/fns.sh"

# --- extract the shipped functions ---------------------------------------------
# extract <name> — the function must exist in the suite and end with a
# top-level "}", or the test fails closed: a renamed or restructured
# helper must update this list deliberately.
extract() {
  local fn="$1"
  if ! grep -q "^${fn}() {" "$SUITE"; then
    printf 'tuning-safety-test: %s() not found in %s\n' "$fn" "$SUITE" >&2
    exit 1
  fi
  sed -n "/^${fn}() {/,/^}/p" "$SUITE" >> "$FNS"
}
: > "$FNS"
for fn in preflight_refuse_foreign_quorums preflight_refuse_fixture_collisions \
          preflight_require_free_planes owned_register raw_delete_path \
          owned_delete owned_wait_gone quorum_gone ns_gone_everywhere \
          volume_templates_json canon plane_read plane_rv plane_cur \
          plane_write plane_response_tpl dataplane_template_free \
          dataplane_stamped plane_restore patch_planes restore_planes cleanup \
          quota_all_json quota_gauge_ok priority_class_ok_json member_class_shape_ok; do
  extract "$fn"
done

# --- the per-case preamble: globals, stubs, then the shipped functions ---------
PRE="$WORK/preamble.sh"
cat > "$PRE" <<'PRE_EOF'
set -euo pipefail
# The drill's own globals, as the live suite defines them.
MGMT="kind-mgmt"
QUORUM_NAMESPACE="etcd-multicluster"
DATA_PLANES=(dp1 dp2 dp3 dp4)
MAIN="tuning-main"; LEGACY="tuning-legacy"; CAP="tuning-cap"; RESTORED="tuning-restored"
S3MOCK_NAME="tuning-s3mock"; CRED_SECRET="tuning-backup-creds"
STORAGE_CLASS="standard"
RESULTS=""; MAINT_SAMPLES=""; WRITER_PID=""; MAINT_PID=""
declare -A OWNED=()
declare -A DP_SET=()
CLEANUP_ERRORS=0
kctx() { echo "kind-$1"; }
log()  { printf '[tuning] %s\n' "$*" >&2; }
fail() { printf '[tuning] FAIL: %s\n' "$*" >&2; exit 1; }

# --- the synthetic API: a FILE-backed object store -----------------------------
# One line per object in $KSTATE: "<kind>/<name>|<uid>|<rv>|<extra>" —
# <extra> holds a Dataplane's COMPLETE volumeClaimTemplates JSON (""
# absent). File-backed because the shipped helpers capture write
# responses in $(...), so a subshell must be able to persist a mutation.
# Every kubectl call is appended to $KLOG. Error injection:
#   KERR          every call fails (an API/RBAC error)
#   KPATCH_FAIL   one dataplane patch fails
#   KDELETE_FAIL  one raw delete fails
#   KCONCURRENT   "<name>=<extra>": before the NEXT patch to <name>, the
#                 object's value becomes <extra> and its rv bumps — a
#                 concurrent edit landing between the helper's single
#                 read and its write. (Subshell-scoped: the flag does not
#                 clear; cases use it for exactly one write.)
KERR=""; KPATCH_FAIL=""; KDELETE_FAIL=""; KCONCURRENT=""

kline() { # <kind> <name> — the object's store line, "" when absent
  local l line=""
  while IFS= read -r l; do
    case "$l" in
      "$1/$2|"*) line="$l"; break ;;
    esac
  done < "$KSTATE"
  printf '%s' "$line"
}
kuid() { # <kind> <name>
  local l
  l="$(kline "$1" "$2")"
  l="${l#*|}"
  printf '%s' "${l%%|*}"
}
krv() { # <kind> <name>
  local l
  l="$(kline "$1" "$2")"
  l="${l#*|}"
  l="${l#*|}"
  printf '%s' "${l%%|*}"
}
kextra() { # <kind> <name>
  local l
  l="$(kline "$1" "$2")"
  l="${l#*|*|*|}"
  printf '%s' "$l"
}
kset() { # <kind> <name> <uid> <rv> <extra> — upsert one object
  local tmp="$KSTATE.tmp" key="$1/$2" l
  : > "$tmp"
  while IFS= read -r l; do
    case "$l" in
      "$key|"*) ;;
      *) printf '%s\n' "$l" >> "$tmp" ;;
    esac
  done < "$KSTATE"
  printf '%s|%s|%s|%s\n' "$key" "$3" "$4" "$5" >> "$tmp"
  mv "$tmp" "$KSTATE"
}
kdel() { # <kind> <name>
  local tmp="$KSTATE.tmp" key="$1/$2" l
  : > "$tmp"
  while IFS= read -r l; do
    case "$l" in
      "$key|"*) ;;
      *) printf '%s\n' "$l" >> "$tmp" ;;
    esac
  done < "$KSTATE"
  mv "$tmp" "$KSTATE"
}
knext_uid() { # a FRESH uid per create, file-backed so a $(...)-captured create persists it
  local n=0
  if [ -f "$KSEQ" ]; then n="$(cat "$KSEQ" 2>/dev/null)"; fi
  if [ -z "$n" ]; then n=0; fi
  n=$((n + 1))
  printf '%s' "$n" > "$KSEQ"
  printf 'uid-created-%s' "$n"
}
kput() { kset "$1" "$2" "$3" 1 "${4:-}"; }       # kput <kind> <name> <uid> [extra]
ktemplate() { # ktemplate <dp> <complete-json|-> — set/clear a Dataplane's template (bumps rv)
  local tpl="${2:-}" uid rv
  if [ "$tpl" = "-" ]; then tpl=""; fi
  uid="$(kuid dataplane "$1")"
  if [ -z "$uid" ]; then uid="dp-uid"; fi
  rv="$(krv dataplane "$1")"
  if [ -z "$rv" ]; then rv=0; fi
  kset dataplane "$1" "$uid" "$((rv + 1))" "$tpl"
}
kplanes_free() { local d; for d in "${DATA_PLANES[@]}"; do kput dataplane "$d" dp-uid; done; }
ktemplate_of() { kextra dataplane "$1"; }
kobj_json() { # <kind> <name> — the full object JSON (get -o json / patch response)
  local kind="$1" name="$2" uid rv extra tpl
  uid="$(kuid "$kind" "$name")"; rv="$(krv "$kind" "$name")"; extra="$(kextra "$kind" "$name")"
  if [ "$kind" = "dataplane" ]; then
    if [ -z "$extra" ]; then tpl=null; else tpl="$extra"; fi
    printf '{"kind":"Dataplane","metadata":{"name":"%s","uid":"%s","resourceVersion":"%s"},"spec":{"volumeClaimTemplates":%s}}\n' \
      "$name" "$uid" "$rv" "$tpl"
  elif [ "$kind" = "priorityclass" ]; then
    # <extra> holds the class's top-level fields exactly as the API
    # serves them (a false globalDefault is OMITTED, never "false").
    if [ -z "$extra" ]; then extra='{}'; fi
    printf '{"kind":"PriorityClass","metadata":{"name":"%s","uid":"%s","resourceVersion":"%s"}}' \
      "$name" "$uid" "$rv" | jq -c --argjson x "$extra" '. + $x'
  else
    printf '{"kind":"%s","metadata":{"name":"%s","uid":"%s","resourceVersion":"%s"}}\n' \
      "$kind" "$name" "$uid" "$rv"
  fi
}
oreg() { # oreg <kind> <name> <Kind> <uid> — register a synthetic create response
  owned_register "$1" "$2" "{\"kind\":\"$3\",\"metadata\":{\"name\":\"$2\",\"uid\":\"$4\"}}"
}

kubectl() {
  printf 'CALL %s\n' "$*" >> "$KLOG"
  if [ -n "$KERR" ]; then echo "error: $KERR" >&2; return 1; fi
  local args=("$@") i=0 verb="" fmt="" patch="" raw="" ffile="" ign=0
  local pos=()
  while [ "$i" -lt "${#args[@]}" ]; do
    local a="${args[$i]}"
    case "$a" in
      --context|-n|-o|-p)
        case "$a" in
          -o) fmt="${args[$((i+1))]}";;
          -p) patch="${args[$((i+1))]}";;
        esac
        i=$((i+2));;
      -f) ffile="${args[$((i+1))]}"; i=$((i+2));;
      --raw) raw="${args[$((i+1))]}"; i=$((i+2));;
      --ignore-not-found) ign=1; i=$((i+1));;
      --type=*|-A|--wait=*|--all|--validate=*) i=$((i+1));;
      get|patch|delete|create) verb="$a"; i=$((i+1));;
      *) pos+=("$a"); i=$((i+1));;
    esac
  done
  case "$verb" in
    get)
      if [ "${pos[0]:-}" = "etcdclusters" ] && [ "${#pos[@]}" = 1 ]; then
        local l
        while IFS= read -r l; do
          case "$l" in etcdcluster/*) printf '%s\n' "${l%%|*}";; esac
        done < "$KSTATE"
        return 0
      fi
      local kind="${pos[0]:-}" name="${pos[1]:-}"
      if [ -z "$(kline "$kind" "$name")" ]; then
        if [ "$ign" = 1 ]; then return 0; fi
        echo "Error from server (NotFound): $kind $name not found" >&2
        return 1
      fi
      case "$fmt" in
        *metadata.uid*) printf '%s\n' "$(kuid "$kind" "$name")";;
        *name*) printf '%s\n' "$kind/$name";;
        *json*) kobj_json "$kind" "$name";;
        *) return 0;;
      esac
      return 0;;
    patch)
      local kind="${pos[0]:-}" name="${pos[1]:-}" uid rv extra want_rv op
      if [ -n "$KPATCH_FAIL" ] && [ "$name" = "$KPATCH_FAIL" ]; then
        echo "error: patch denied (injected)" >&2
        return 1
      fi
      uid="$(kuid "$kind" "$name")"; rv="$(krv "$kind" "$name")"; extra="$(kextra "$kind" "$name")"
      # a concurrent edit landing between the caller's read and this write
      if [ -n "$KCONCURRENT" ] && [ "${KCONCURRENT%%=*}" = "$name" ]; then
        extra="${KCONCURRENT#*=}"
        rv=$((rv + 1))
        kset "$kind" "$name" "$uid" "$rv" "$extra"
      fi
      want_rv="$(printf '%s' "$patch" | jq -r '.[0].value // ""')"
      if [ "$want_rv" != "$rv" ]; then
        echo "Error from server (Conflict): jsonpatch test failed: /metadata/resourceVersion wants $want_rv, live $rv (injected)" >&2
        return 1
      fi
      op="$(printf '%s' "$patch" | jq -r '.[1].op // ""')"
      case "$op" in
        add|replace) extra="$(printf '%s' "$patch" | jq -c '.[1].value')";;
        remove) extra="";;
        *) echo "error: jsonpatch without an RV test op or a known op (injected)" >&2; return 1;;
      esac
      kset "$kind" "$name" "$uid" "$((rv + 1))" "$extra"
      printf 'PATCHED %s %s\n' "$name" "$((rv + 1))" >> "$KLOG"
      kobj_json "$kind" "$name"
      return 0;;
    delete)
      # The drill deletes ONLY through raw DELETEs carrying DeleteOptions
      # UID preconditions; a plain name-keyed delete is refused loudly so
      # a regression cannot pass silently.
      if [ -z "$raw" ]; then
        echo "error: unpreconditioned delete (injected) — the drill deletes only through owned_delete" >&2
        return 1
      fi
      local kind name body want_uid
      case "$raw" in
        */etcdclusters/*) kind=etcdcluster; name="${raw##*/}";;
        */deployments/*)  kind=deployment;  name="${raw##*/}";;
        */services/*)     kind=service;     name="${raw##*/}";;
        */secrets/*)      kind=secret;      name="${raw##*/}";;
        */configmaps/*)   kind=configmap;   name="${raw##*/}";;
        *) echo "error: unknown raw path (injected): $raw" >&2; return 1;;
      esac
      if [ "${ffile:-}" != "-" ]; then
        echo "error: raw delete without a DeleteOptions body on stdin (injected)" >&2
        return 1
      fi
      body="$(cat)"
      printf 'DELETE-OPTIONS %s\n' "$body" >> "$KLOG"
      want_uid="$(printf '%s' "$body" | jq -r '.preconditions.uid // ""')"
      if [ -z "$(kline "$kind" "$name")" ]; then
        echo "Error from server (NotFound): $kind $name not found" >&2
        return 1
      fi
      if [ -n "$KDELETE_FAIL" ] && [ "$kind/$name" = "$KDELETE_FAIL" ]; then
        echo "error: delete denied (injected)" >&2
        return 1
      fi
      if [ -z "$want_uid" ]; then
        echo "Error from server (Conflict): raw delete carried no UID precondition (injected)" >&2
        return 1
      fi
      if [ "$want_uid" != "$(kuid "$kind" "$name")" ]; then
        echo "Error from server (Conflict): the UID in the precondition ($want_uid) does not match the UID in record ($(kuid "$kind" "$name")) — refusing to delete another actor's object" >&2
        return 1
      fi
      kdel "$kind" "$name"
      printf 'DELETED %s/%s %s\n' "$kind" "$name" "$want_uid" >> "$KLOG"
      printf '{"kind":"Status","apiVersion":"v1","status":"Success"}\n'
      return 0;;
    create)
      local body ykind kind name uid
      body="$(cat)"
      ykind="$(printf '%s' "$body" | sed -n 's/^kind:[[:space:]]*//p')"
      name="$(printf '%s' "$body" | sed -n 's/^  name:[[:space:]]*//p')"
      if [ -z "$ykind" ] || [ -z "$name" ]; then
        echo "error: cannot parse the create body (injected)" >&2
        return 1
      fi
      kind="$(printf '%s' "$ykind" | tr '[:upper:]' '[:lower:]')"
      if [ -n "$(kline "$kind" "$name")" ]; then
        echo "Error from server (AlreadyExists): $kind $name already exists" >&2
        return 1
      fi
      uid="$(knext_uid)"
      kset "$kind" "$name" "$uid" 1 ""
      # fresh ownership-proof data: the API returns the object IT created
      printf '{"kind":"%s","metadata":{"name":"%s","uid":"%s","resourceVersion":"1"}}\n' "$ykind" "$name" "$uid"
      return 0;;
    *) return 0;;
  esac
}

# etcd_client (lib.sh's etcdctl wrapper) answers with the case's $KES —
# a captured-shape `endpoint status -w json` array — or fails under KERR.
KES=""
etcd_client() {
  printf 'ETCDCTL %s\n' "$*" >> "$KLOG"
  if [ -n "$KERR" ]; then echo "Error: context deadline exceeded (injected)" >&2; return 1; fi
  printf '%s\n' "$KES"
}
# clean_false <cmd...> — exit 0 only when the predicate returned exactly 1
# (a clean NO): an error (127 command not found, a jq compile error's 3)
# is never mistaken for a refusal.
clean_false() {
  local rc=0
  "$@" || rc=$?
  [ "$rc" = 1 ]
}

source "$FNS"
PRE_EOF

# --- case runner ----------------------------------------------------------------
# run_case <snippet> — one case in an isolated shell with the preamble
# applied. $KLOG and $KSTATE are reset per case; the file-backed store is
# what lets a subshell-captured write response persist to the assertions.
run_case() {
  : > "$KLOG"
  : > "$KSTATE"
  printf '0\n' > "$KSEQ"
  KLOG="$KLOG" KSTATE="$KSTATE" KSEQ="$KSEQ" FNS="$FNS" bash -c 'source "$1"; eval "$2"' _ "$PRE" "$1"
}

# destructive_count — destructive calls in the LAST case's log: the
# fail-fast contract is that a refused preflight reaches zero of them.
destructive_count() {
  grep -cE ' (delete|patch|create) ' "$KLOG" || true
}
# log_has <pattern> — the last case's log contains it
log_has() {
  grep -qE -- "$1" "$KLOG"
}
# expect_fail <desc> <snippet> — the case must exit non-zero
expect_fail() {
  local desc="$1" rc=0
  run_case "$2" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then ok; else bad "$desc: expected a refusal (non-zero exit), got 0"; fi
}
# expect_ok <desc> <snippet> — the case must exit 0
expect_ok() {
  local desc="$1" rc=0
  run_case "$2" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then ok; else bad "$desc: expected exit 0, got $rc"; fi
}
# expect_zero_destructive <desc> — the last case issued NO destructive call
expect_zero_destructive() {
  local n; n="$(destructive_count)"
  if [ "$n" = 0 ]; then ok; else bad "$1: $n destructive call(s) reached the stub"; fi
}
# expect_log <desc> <pattern> — the last case's log matches
expect_log() {
  local desc="$1" pat="$2"
  if log_has "$pat"; then ok; else bad "$desc: no log line matches [$pat]"; fi
}
# expect_no_log <desc> <pattern>
expect_no_log() {
  local desc="$1" pat="$2"
  if log_has "$pat"; then bad "$desc: log line matches [$pat]"; else ok; fi
}
# expect_deletes_preconditioned <desc> — EVERY delete in the last case's
# log carried a DeleteOptions UID precondition (each delete CALL line has
# its DELETE-OPTIONS line)
expect_deletes_preconditioned() {
  local desc="$1"
  if [ "$(grep -c ' delete ' "$KLOG" || true)" = "$(grep -c 'DELETE-OPTIONS .*preconditions' "$KLOG" || true)" ]; then
    ok
  else
    bad "$desc: a delete without a UID precondition reached the stub"
  fi
}
# expect_delete_preconditioned <desc> <plural> <name> <uid> — the last
# case's log shows the raw DELETE of <plural>/<name> carrying exactly <uid>
expect_delete_preconditioned() {
  local desc="$1" plural="$2" name="$3" uid="$4"
  if log_has "CALL .* delete --raw .*/$plural/$name -f -$" \
     && log_has "DELETE-OPTIONS .*\"preconditions\":{\"uid\":\"$uid\"}"; then
    ok
  else
    bad "$desc: no preconditioned raw DELETE of $plural/$name with uid $uid in the log"
  fi
}
# expect_patches_rv_tested <desc> — EVERY patch in the last case's log
# carried the API-side resourceVersion test op
expect_patches_rv_tested() {
  local desc="$1"
  if [ "$(grep -c ' patch ' "$KLOG" || true)" = "$(grep -c ' patch .*"op":"test","path":"/metadata/resourceVersion"' "$KLOG" || true)" ]; then
    ok
  else
    bad "$desc: a patch without the RV test op reached the stub"
  fi
}

# === 1. the clean fleet passes ====================================================
expect_ok "preflight passes on a clean, dedicated fleet" '
  kplanes_free
  preflight_refuse_foreign_quorums
  preflight_refuse_fixture_collisions
  preflight_require_free_planes
'
expect_log "preflight on a clean fleet queried the fleet" '^CALL .* get etcdclusters'
expect_zero_destructive "preflight on a clean fleet mutates nothing"

# === 2. a foreign quorum anywhere: refuse, never sweep ============================
expect_fail "a standing foreign EtcdCluster (any namespace) refuses the run" '
  kplanes_free
  kput etcdcluster other-quorum uid-foreign-a
  preflight_refuse_foreign_quorums
'
expect_zero_destructive "the foreign-quorum refusal sweeps nothing"
expect_fail "a standing quorum under the suite namespace refuses the run too" '
  kplanes_free
  kput etcdcluster cluster1 uid-foreign-b
  preflight_refuse_foreign_quorums
'
expect_zero_destructive "the same-namespace refusal deletes nothing"

# === 3. fixture-name collisions: refuse, never adopt ==============================
expect_fail "a pre-existing EtcdCluster with the drill own fixture name refuses the run" '
  kplanes_free
  kput etcdcluster "$MAIN" uid-foreign-c
  preflight_refuse_fixture_collisions
'
expect_zero_destructive "the fixture-collision refusal adopts nothing"
expect_fail "a pre-existing S3 mock Deployment with the drill own fixture name refuses the run" '
  kplanes_free
  kput deployment "$S3MOCK_NAME" uid-foreign-d
  preflight_refuse_fixture_collisions
'
expect_zero_destructive "the mock-collision refusal adopts nothing"

# === 4. read errors are never an empty fleet, never a free plane ==================
expect_fail "a failing fleet-wide read refuses the run (never an empty fleet)" '
  KERR="apiserver down"
  preflight_refuse_foreign_quorums
'
expect_zero_destructive "the read-error refusal mutates nothing"
expect_fail "a failing fixture read refuses the run (never absence)" '
  KERR="apiserver down"
  preflight_refuse_fixture_collisions
'
expect_zero_destructive "the fixture read-error refusal mutates nothing"
expect_fail "a failing Dataplane read refuses the run (never a free plane)" '
  KERR="apiserver down"
  preflight_require_free_planes
'
expect_zero_destructive "the plane read-error refusal patches nothing"

# === 5. a foreign plane template: refuse, never overwrite =========================
expect_fail "a Dataplane template this run did not set refuses the run" '
  kplanes_free
  ktemplate dp2 "[{\"name\":\"data\",\"spec\":{\"accessModes\":[\"ReadWriteOnce\"],\"storageClassName\":\"foreign-class\",\"resources\":{\"requests\":{\"storage\":\"9Gi\"}}}}]"
  preflight_require_free_planes
'
expect_zero_destructive "the foreign-template refusal overwrites nothing"
expect_fail "an EMPTY template list is a foreign shape, not a free plane" '
  kplanes_free
  ktemplate dp2 "[]"
  preflight_require_free_planes
'
expect_zero_destructive "the empty-list refusal patches nothing"
expect_fail "quorum_gone does not read a failed read as absence" '
  KERR="apiserver down"
  quorum_gone "$MAIN"
'
expect_fail "ns_gone_everywhere does not read a failed read as absence" '
  KERR="apiserver down"
  ns_gone_everywhere some-ns
'
expect_ok "quorum_gone reads a truly absent quorum as gone" 'quorum_gone "$MAIN"'
expect_ok "ns_gone_everywhere reads a truly absent namespace as gone" 'ns_gone_everywhere some-ns'

# === 6. run ownership: create-response UIDs, UID-preconditioned deletes ==========
expect_ok "create -> register -> delete: the UID comes from the create response, the delete is preconditioned" '
  BODY="$(printf "apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1\nkind: EtcdCluster\nmetadata:\n  name: %s\n" "$MAIN")"
  resp="$(kubectl --context kind-mgmt -n etcd-multicluster create -f - -o json <<<"$BODY")"
  owned_register etcdcluster "$MAIN" "$resp"
  owned_delete etcdcluster "$MAIN" --wait=false
  [ -z "$(kline etcdcluster "$MAIN")" ] || exit 3
  [ "$CLEANUP_ERRORS" = 0 ] || exit 4
'
expect_delete_preconditioned "the delete was a raw DELETE carrying the fresh UID" etcdclusters tuning-main uid-created-1
expect_deletes_preconditioned "the only delete was UID-preconditioned"

expect_fail "owned_delete REFUSES a same-name object another actor created" '
  kput etcdcluster "$MAIN" uid-foreign-e
  oreg etcdcluster "$MAIN" EtcdCluster uid-run-main
  rc=0
  owned_delete etcdcluster "$MAIN" --wait=false || rc=$?
  [ "$rc" -ne 0 ] || exit 4          # fail-closed, not a silent skip
  [ -n "$(kline etcdcluster "$MAIN")" ] || exit 3   # NOT deleted
  [ "$CLEANUP_ERRORS" = 1 ] || exit 5
  exit "$rc"
'
expect_delete_preconditioned "the refused delete was still UID-preconditioned (the API did the refusing)" \
  etcdclusters tuning-main uid-run-main
expect_no_log "no plain name-keyed delete was issued" 'CALL .* delete etcdcluster'
expect_no_log "nothing was deleted" '^DELETED '
expect_deletes_preconditioned "every delete attempt carried the precondition"

expect_fail "owned_delete on an API failure deletes nothing and reports unverified" '
  kput etcdcluster "$MAIN" uid-run-main
  oreg etcdcluster "$MAIN" EtcdCluster uid-run-main
  KERR="rbac denied"
  rc=0
  owned_delete etcdcluster "$MAIN" --wait=false || rc=$?
  [ "$rc" -ne 0 ] || exit 4
  [ -n "$(kline etcdcluster "$MAIN")" ] || exit 3
  [ "$CLEANUP_ERRORS" = 1 ] || exit 5
  exit "$rc"
'
expect_no_log "nothing was deleted despite the API failure" '^DELETED '

expect_ok "owned_delete reads a registered-but-gone object as gone (NotFound is not an error)" '
  oreg etcdcluster "$MAIN" EtcdCluster uid-run-main
  owned_delete etcdcluster "$MAIN" --wait=false
  [ "$CLEANUP_ERRORS" = 0 ] || exit 3
'
expect_deletes_preconditioned "the gone-object check itself was a preconditioned delete"

expect_fail "owned_delete NEVER deletes an unregistered object (never a name-only delete)" '
  kput etcdcluster "$MAIN" uid-run-main
  rc=0
  owned_delete etcdcluster "$MAIN" --wait=false || rc=$?
  [ "$rc" -ne 0 ] || exit 4
  [ -n "$(kline etcdcluster "$MAIN")" ] || exit 3
  [ "$CLEANUP_ERRORS" = 1 ] || exit 5
  exit "$rc"
'
expect_no_log "no delete call at all was issued for the unregistered object" 'CALL .* delete'

expect_ok "owned_register rejects a create response that does not prove THIS object" '
  oreg etcdcluster "$MAIN" EtcdCluster uid-run-main
  owned_register etcdcluster "$LEGACY" "{\"kind\":\"EtcdCluster\",\"metadata\":{\"name\":\"tuning-main\",\"uid\":\"uid-run-main\"}}" || true
  [ -z "${OWNED["etcdcluster/$LEGACY"]:-}" ] || exit 3
  [ -n "${OWNED["etcdcluster/$MAIN"]:-}" ] || exit 4
  [ "$CLEANUP_ERRORS" = 1 ] || exit 5
'

expect_ok "two creates of the same name return DIFFERENT fresh UIDs (the store cannot be adopted by name)" '
  BODY="$(printf "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n" "$MAIN")"
  r1="$(kubectl --context kind-mgmt -n etcd-multicluster create -f - -o json <<<"$BODY")"
  owned_register configmap "$MAIN" "$r1"
  owned_delete configmap "$MAIN" --wait=false || exit 3
  r2="$(kubectl --context kind-mgmt -n etcd-multicluster create -f - -o json <<<"$BODY")"
  [ "$(printf "%s" "$r1" | jq -r .metadata.uid)" != "$(printf "%s" "$r2" | jq -r .metadata.uid)" ] || exit 4
'

# === 7. cleanup: registered-only, continues past errors, never a false green =====
expect_ok "cleanup completes past a failed delete and reports it (never claims success)" '
  kput etcdcluster "$MAIN" uid-run-main
  kput etcdcluster "$LEGACY" uid-run-legacy
  kput deployment "$S3MOCK_NAME" uid-run-mock
  oreg etcdcluster "$MAIN" EtcdCluster uid-run-main
  oreg etcdcluster "$LEGACY" EtcdCluster uid-run-legacy
  oreg deployment "$S3MOCK_NAME" Deployment uid-run-mock
  KDELETE_FAIL="deployment/$S3MOCK_NAME"
  cleanup
  [ -z "$(kline etcdcluster "$MAIN")" ] || exit 3
  [ -z "$(kline etcdcluster "$LEGACY")" ] || exit 4
  [ -n "$(kline deployment "$S3MOCK_NAME")" ] || exit 5
  [ "$CLEANUP_ERRORS" = 1 ] || exit 6
'
expect_log "cleanup deleted the owned quorums despite the failing step" 'CALL .* delete --raw .*etcdclusters/tuning-main'
expect_deletes_preconditioned "every cleanup delete was UID-preconditioned"

expect_ok "cleanup deletes only owned fixtures, never a foreign same-name takeover" '
  kput etcdcluster "$MAIN" uid-run-main
  kput deployment "$S3MOCK_NAME" uid-foreign-f
  oreg etcdcluster "$MAIN" EtcdCluster uid-run-main
  oreg deployment "$S3MOCK_NAME" Deployment uid-run-mock
  cleanup
  [ -z "$(kline etcdcluster "$MAIN")" ] || exit 3
  [ -n "$(kline deployment "$S3MOCK_NAME")" ] || exit 4
  [ "$CLEANUP_ERRORS" = 1 ] || exit 5
'
expect_no_log "no plain delete of the foreign same-name mock was issued" 'CALL .* delete deployment tuning-s3mock'
expect_deletes_preconditioned "every cleanup delete attempt was preconditioned (the API refused the takeover)"

expect_ok "cleanup attempts ONLY registered resources — an unregistered fixture is never touched" '
  kput etcdcluster "$RESTORED" uid-foreign-restored
  kput etcdcluster "$MAIN" uid-run-main
  oreg etcdcluster "$MAIN" EtcdCluster uid-run-main
  cleanup
  [ -z "$(kline etcdcluster "$MAIN")" ] || exit 3
  [ -n "$(kline etcdcluster "$RESTORED")" ] || exit 4
  [ "$CLEANUP_ERRORS" = 0 ] || exit 5
'
expect_no_log "no delete call at all named the unregistered fixture" 'CALL .* tuning-restored'

# === 8. patch_planes: foreign values, partial rollback, atomic RV tests ==========
expect_fail "patch_planes refuses to stamp over a foreign template" '
  kplanes_free
  ktemplate dp2 "[{\"name\":\"data\",\"spec\":{\"accessModes\":[\"ReadWriteOnce\"],\"storageClassName\":\"foreign-class\",\"resources\":{\"requests\":{\"storage\":\"9Gi\"}}}}]"
  rc=0
  patch_planes 16Gi || rc=$?
  [ "$rc" -ne 0 ] || exit 4
  [ -z "$(ktemplate_of dp1)" ] || exit 3
  exit "$rc"
'
expect_no_log "the foreign template was NOT overwritten" 'CALL .* patch dataplane dp2'
expect_patches_rv_tested "the rollback of dp1 was RV-tested"

expect_fail "patch_planes refuses to stamp over an unreadable template" '
  kplanes_free
  KERR="apiserver down"
  rc=0
  patch_planes 16Gi || rc=$?
  [ "$rc" -ne 0 ] || exit 3
  exit "$rc"
'
expect_zero_destructive "the unreadable-template refusal patches nothing"

expect_fail "patch_planes rolls back EVERY plane a partial failure already stamped" '
  kplanes_free
  KPATCH_FAIL=dp3
  rc=0
  patch_planes 16Gi || rc=$?
  [ "$rc" -ne 0 ] || exit 4
  [ -z "$(ktemplate_of dp1)" ] || exit 3
  [ -z "$(ktemplate_of dp2)" ] || exit 5
  [ -z "$(ktemplate_of dp3)" ] || exit 6
  exit "$rc"
'
expect_log "dp1 and dp2 were stamped before the failure" 'CALL .* patch dataplane dp1'
expect_log "dp2 was stamped too" 'CALL .* patch dataplane dp2'
expect_log "the stamped planes were rolled back (remove ops issued)" \
  'CALL .* patch dataplane dp1 .*"op":"remove","path":"/spec/volumeClaimTemplates"'
expect_log "dp2 was rolled back too" \
  'CALL .* patch dataplane dp2 .*"op":"remove","path":"/spec/volumeClaimTemplates"'
expect_no_log "the failing plane was never rolled back to a value it never held" \
  'CALL .* patch dataplane dp3 .*"op":"remove"'
expect_patches_rv_tested "every patch carried the RV test op"

expect_ok "a re-stamp whose plane fails rolls back to the COMPLETE prior value, never to null" '
  kplanes_free
  T4="$(volume_templates_json 4Gi | canon)"
  patch_planes 4Gi || exit 3
  KPATCH_FAIL=dp3
  rc=0
  patch_planes 16Gi || rc=$?
  [ "$rc" -ne 0 ] || exit 4
  [ "$(ktemplate_of dp1)" = "$T4" ] || exit 5
  [ "$(ktemplate_of dp2)" = "$T4" ] || exit 6
  [ "$(ktemplate_of dp3)" = "$T4" ] || exit 7
  [ -n "${DP_SET[dp1]:-}" ] || exit 8
'
expect_log "the rollback was a REPLACE of the prior list, not a null patch" \
  'CALL .* patch dataplane dp1 .*"op":"replace","path":"/spec/volumeClaimTemplates".*4Gi'

expect_fail "a concurrent edit between the read and the write is never overwritten" '
  kplanes_free
  FOREIGN="[{\"name\":\"concurrent\",\"spec\":{\"accessModes\":[\"ReadWriteOnce\"],\"storageClassName\":\"foreign-class\",\"resources\":{\"requests\":{\"storage\":\"8Gi\"}}}}]"
  KCONCURRENT="dp2=$FOREIGN"
  rc=0
  patch_planes 16Gi || rc=$?
  [ "$rc" -ne 0 ] || exit 3
  [ "$(ktemplate_of dp2)" = "$FOREIGN" ] || exit 4
  [ -z "$(ktemplate_of dp1)" ] || exit 5
  exit "$rc"
'
expect_no_log "the concurrently edited plane was NOT patched over" '^PATCHED dp2 '
expect_patches_rv_tested "the rv-test failures and the rollback were all RV-tested attempts"

# === 9. restore_planes: CAS on the value this run set ============================
expect_ok "restore_planes restores a plane still carrying this run own template" '
  T16="$(volume_templates_json 16Gi | canon)"
  ktemplate dp1 "$T16"
  ktemplate dp2 "$T16"
  DP_SET[dp1]="$T16"
  DP_SET[dp2]="$T16"
  restore_planes
  [ -z "${DP_SET[*]:-}" ] || exit 3
  [ -z "$(ktemplate_of dp1)" ] || exit 4
  [ -z "$(ktemplate_of dp2)" ] || exit 5
'
expect_log "restore_planes issued the RV-tested remove for the owned plane" \
  'CALL .* patch dataplane dp1 .*"op":"test","path":"/metadata/resourceVersion"'
expect_patches_rv_tested "the restore was RV-tested"

expect_fail "restore_planes never clobbers a concurrent operator edit" '
  T16="$(volume_templates_json 16Gi | canon)"
  T8="$(volume_templates_json 8Gi | canon)"
  ktemplate dp1 "$T8"
  DP_SET[dp1]="$T16"
  rc=0
  restore_planes || rc=$?
  [ "$rc" -ne 0 ] || exit 4
  [ "$(ktemplate_of dp1)" = "$T8" ] || exit 3
  exit "$rc"
'
expect_no_log "the concurrently edited plane was NOT patched" 'CALL .* patch dataplane dp1'

expect_fail "restore_planes on a read failure restores nothing and reports unverified" '
  T16="$(volume_templates_json 16Gi | canon)"
  ktemplate dp1 "$T16"
  DP_SET[dp1]="$T16"
  KERR="apiserver down"
  rc=0
  restore_planes || rc=$?
  [ "$rc" -ne 0 ] || exit 3
  [ -n "${DP_SET[dp1]:-}" ] || exit 4
  exit "$rc"
'
expect_no_log "no restore patch was issued despite the read failure" 'CALL .* patch dataplane'

expect_fail "restore_planes reports a failed restore patch instead of claiming success" '
  T16="$(volume_templates_json 16Gi | canon)"
  ktemplate dp1 "$T16"
  DP_SET[dp1]="$T16"
  KPATCH_FAIL=dp1
  rc=0
  restore_planes || rc=$?
  [ "$rc" -ne 0 ] || exit 3
  [ -n "${DP_SET[dp1]:-}" ] || exit 4    # the unremoved mutation stays tracked
  [ "$(ktemplate_of dp1)" = "$T16" ] || exit 5
  exit "$rc"
'
expect_patches_rv_tested "the failed restore attempt was still RV-tested"

expect_fail "a concurrent edit between the restore read and write leaves the foreign value intact" '
  T16="$(volume_templates_json 16Gi | canon)"
  T8="$(volume_templates_json 8Gi | canon)"
  ktemplate dp1 "$T16"
  DP_SET[dp1]="$T16"
  KCONCURRENT="dp1=$T8"
  rc=0
  restore_planes || rc=$?
  [ "$rc" -ne 0 ] || exit 3
  [ "$(ktemplate_of dp1)" = "$T8" ] || exit 4   # the intervening edit survived
  [ -n "${DP_SET[dp1]:-}" ] || exit 5           # still tracked, reported unrestored
  exit "$rc"
'
expect_patches_rv_tested "the refused restore was RV-tested"

# === 10. the live-shape gauges: the quota gauge and the PriorityClass shape ====
# es36 <quota>... — the etcd 3.6 client's `endpoint status -w json` array,
# one endpoint per quota (Status.dbSizeQuota); es35 <n> — the 3.5 client's
# array against the same 3.6 server: the same keys, dbSizeQuota absent.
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
expect_ok "the quota gauge passes the etcd 3.6 shape (Status.dbSizeQuota) at the quota on every endpoint" "
  KES='$(es36 8589934592 8589934592 8589934592)'
  quota_gauge_ok /certs ep1,ep2,ep3 8589934592
"
expect_log "the gauge read etcd's endpoint status over the cluster" '^ETCDCTL /certs ep1,ep2,ep3 endpoint status --cluster -w json$'
expect_ok "the quota gauge fails the etcd 3.5 client shape (dbSizeQuota absent) — never a pass" "
  KES='$(es35 3)'
  clean_false quota_gauge_ok /certs ep1,ep2,ep3 8589934592
"
expect_ok "the quota gauge fails one endpoint on another quota" "
  KES='$(es36 8589934592 2147483648 8589934592)'
  clean_false quota_gauge_ok /certs ep1,ep2,ep3 8589934592
"
expect_ok "the quota gauge fails the invented Status.quota key" '
  KES="[{\"Status\":{\"quota\":8589934592}},{\"Status\":{\"quota\":8589934592}}]"
  clean_false quota_gauge_ok /certs ep1,ep2 8589934592
'
expect_ok "the quota gauge fails an empty endpoint list" '
  KES="[]"
  clean_false quota_gauge_ok /certs ep1 8589934592
'
expect_ok "the quota gauge fails a failed read (never an empty pass)" '
  KERR="etcd unreachable"
  clean_false quota_gauge_ok /certs ep1 8589934592
'
expect_ok "the class check passes a class with globalDefault OMITTED (the API's false)" '
  kput priorityclass etcd-multicluster-member pc-uid "{\"value\":100002000,\"preemptionPolicy\":\"Never\"}"
  member_class_shape_ok dp1 etcd-multicluster-member
'
expect_log "the class check read the class on the plane" '^CALL --context kind-dp1 get priorityclass etcd-multicluster-member -o json$'
expect_ok "the class check passes an explicit globalDefault false" '
  kput priorityclass etcd-multicluster-member pc-uid "{\"value\":100002000,\"preemptionPolicy\":\"Never\",\"globalDefault\":false}"
  member_class_shape_ok dp1 etcd-multicluster-member
'
expect_ok "the class check fails an explicit globalDefault true" '
  kput priorityclass etcd-multicluster-member pc-uid "{\"value\":100002000,\"preemptionPolicy\":\"Never\",\"globalDefault\":true}"
  clean_false member_class_shape_ok dp1 etcd-multicluster-member
'
expect_ok "the class check fails a preempting class" '
  kput priorityclass etcd-multicluster-member pc-uid "{\"value\":100002000,\"preemptionPolicy\":\"PreemptLowerPriority\"}"
  clean_false member_class_shape_ok dp1 etcd-multicluster-member
'
expect_ok "the class check fails a missing class" '
  clean_false member_class_shape_ok dp1 etcd-multicluster-member
'
expect_ok "the class check fails a failed read (never a present class)" '
  kput priorityclass etcd-multicluster-member pc-uid "{\"value\":100002000,\"preemptionPolicy\":\"Never\"}"
  KERR="apiserver down"
  clean_false member_class_shape_ok dp1 etcd-multicluster-member
'

# === 11. act D's fragmentation writes: no argv string past MAX_ARG_STRLEN =======
# Linux caps ONE argv string at MAX_ARG_STRLEN (32 pages = 131072 bytes,
# the terminating NUL included), whatever ARG_MAX says: a 1 MiB value
# passed as `etcdctl put KEY VALUE` fails the exec with E2BIG (exit 126)
# before etcdctl runs. Act D's write block is driven as shipped — from its
# `log "act D: writing` line through its loop's `done` — with the suite's
# own FRAG_* values and lib.sh's REAL etcd_client, against a stub etcdctl
# on PATH. The stub refuses any argv string of 131072 bytes or more (the
# kernel would not even start it), records whether each value arrived on
# stdin or as an argument, its byte count and whether it is all x, and can
# fail one put WITHOUT reading its stdin, so head and tr die of SIGPIPE
# upstream while etcdctl's own status must still decide the pipeline.
LIB="$ROOT/harness/e2e/lib.sh"
AWS_TUNING="$ROOT/harness/aws/e2e/tuning.sh"
ACTD="$WORK/actd"
mkdir -p "$ACTD/bin"
if ! grep -q '^etcd_client() {' "$LIB"; then
  printf 'tuning-safety-test: etcd_client() not found in %s\n' "$LIB" >&2
  exit 1
fi
sed -n '/^etcd_client() {/,/^}/p' "$LIB" > "$ACTD/etcd_client.sh"
awk '/^log "act D: writing / { f = 1 } f { print } f && /^done$/ { exit }' "$SUITE" > "$ACTD/block.sh"
if ! grep -qF 'for i in $(seq 1 "$FRAG_COUNT"); do' "$ACTD/block.sh" ||
   ! grep -qF 'put "${FRAG_PREFIX}$i"' "$ACTD/block.sh"; then
  printf 'tuning-safety-test: the act D fragmentation write loop not found in %s\n' "$SUITE" >&2
  exit 1
fi
grep -E '^(FRAG_(PREFIX|COUNT|BYTES)|COMPACT_COMMIT_KEY)=' "$SUITE" > "$ACTD/frag.sh" || true
FRAG_COUNT_WANT="$(sed -n 's/^FRAG_COUNT=//p' "$ACTD/frag.sh")"
FRAG_BYTES_WANT="$(sed -n 's/^FRAG_BYTES=//p' "$ACTD/frag.sh")"
FRAG_PREFIX_WANT="$(sed -n 's/^FRAG_PREFIX="\(.*\)"$/\1/p' "$ACTD/frag.sh")"
cat > "$ACTD/bin/etcdctl" <<'STUB'
#!/usr/bin/env bash
# The stub etcdctl: one log line per call in $ACTD_LOG, and a backend model
# in $ACTD_STATE ("<revision> <dbSize> <dbSizeInUse> <live> <deleted>
# <pending>") after the etcd 3.6.16 probe: a value of a page or more grows
# the file and the bytes in use; a delete moves the live bytes to deleted;
# a compaction moves the deleted bytes to PENDING — freed, but still counted
# in use — and only a LATER write transaction (a put or a delete) releases
# them from dbSizeInUse. dbSize never shrinks (only a defragmentation does).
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
commit() { inuse=$((inuse - pending)); pending=0; } # a write transaction releases the pending pages
case "${pos[0]:-}" in
  put)
    n=$(( $(grep -c '^PUT ' "$ACTD_LOG" || true) + 1 ))
    if [ -n "${ACTD_FAIL_AT:-}" ] && [ "$n" -eq "$ACTD_FAIL_AT" ]; then
      printf 'FAILED-PUT %s\n' "${pos[1]:-}" >> "$ACTD_LOG"
      printf 'Error: context deadline exceeded (injected)\n' >&2
      exit 7
    fi
    if [ "${#pos[@]}" -gt 2 ]; then
      v="${#pos[2]}"
      printf 'PUT %s ARGV %s - api=%s flags=%s\n' "${pos[1]:-}" "$v" "${ETCDCTL_API:-}" "${flags[*]}" >> "$ACTD_LOG"
    else
      tmp="$(mktemp "$ACTD_DIR/value-XXXXXX")"
      cat > "$tmp"
      bytes=$(( $(wc -c < "$tmp") ))
      nonx=$(( $(tr -d x < "$tmp" | wc -c) ))
      rm -f "$tmp"
      v="$bytes"
      printf 'PUT %s STDIN %s %s api=%s flags=%s\n' "${pos[1]:-}" "$bytes" "$nonx" "${ETCDCTL_API:-}" "${flags[*]}" >> "$ACTD_LOG"
    fi
    rev=$((rev + 1))
    commit
    if [ "$v" -ge 4096 ]; then
      size=$((size + v + 4096)); inuse=$((inuse + v + 4096)); live=$((live + v + 4096))
    fi
    save ;;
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
    for i in 1 2 3; do
      out+="${out:+,}{\"Endpoint\":\"https://10.0.0.$i:2379\",\"Status\":{\"header\":{\"member_id\":$i,\"revision\":$rev},\"version\":\"3.6.16\",\"dbSize\":$size,\"leader\":1,\"dbSizeInUse\":$inuse}}"
    done
    printf '[%s]\n' "$out" ;;
  *) printf 'CALL %s\n' "${pos[*]}" >> "$ACTD_LOG" ;;
esac
STUB
chmod +x "$ACTD/bin/etcdctl"
ACTD_STATE0="1 28672 24576 0 0 0" # the probe's fresh single-member backend

ACTD_RC=0; ACTD_OUT=""; ACTD_LOG=""
# run_actd [fail-at] — act D's shipped write block under the suite's own
# shell options, lib.sh's etcd_client and the stub; [fail-at] fails that
# put (exit 7, stdin unread).
run_actd() {
  ACTD_LOG="$ACTD/calls-${1:-none}.log"
  : > "$ACTD_LOG"
  printf '%s\n' "$ACTD_STATE0" > "$ACTD/state-${1:-none}"
  {
    printf 'set -euo pipefail\n'
    printf 'export ACTD_LOG=%q ACTD_DIR=%q ACTD_FAIL_AT=%q ACTD_STATE=%q\n' "$ACTD_LOG" "$ACTD" "${1:-}" "$ACTD/state-${1:-none}"
    printf 'PATH=%q:"$PATH"\n' "$ACTD/bin"
    printf 'log() { printf "[tuning] %%s\\n" "$*" >&2; }\n'
    printf 'fail() { printf "[tuning] FAIL: %%s\\n" "$*" >&2; exit 1; }\n'
    cat "$ACTD/etcd_client.sh" "$ACTD/frag.sh"
    printf 'MAIN_CERT=/certs\nmain_eps() { printf "https://10.0.0.1:2379 https://10.0.0.2:2379"; }\n'
    cat "$ACTD/block.sh"
    printf 'echo ACT-D-WRITES-DONE\n'
  } > "$ACTD/driver-${1:-none}.sh"
  ACTD_RC=0
  ACTD_OUT="$(bash "$ACTD/driver-${1:-none}.sh" 2>&1)" || ACTD_RC=$?
}
actd_check() { # actd_check <desc> <command...>
  local desc="$1"; shift
  if "$@"; then ok; else bad "$desc (rc $ACTD_RC; $(tail -n1 <<< "$ACTD_OUT" || true))"; fi
}
puts_count() { grep -c "^PUT ${1:-}" "$ACTD_LOG" || true; }
actd_keys_in_order() { # PUT keys are FRAG_PREFIX1..FRAG_PREFIX<count>, in order
  local want got
  want="$(for i in $(seq 1 "$FRAG_COUNT_WANT"); do printf '%s%s\n' "$FRAG_PREFIX_WANT" "$i"; done)"
  got="$(sed -n 's/^PUT \([^ ]*\) .*/\1/p' "$ACTD_LOG")"
  [ -n "$got" ] && [ "$got" = "$want" ]
}

run_actd
actd_check "act D: all $FRAG_COUNT_WANT fragmentation puts reach etcdctl and the act goes on (the 1 MiB argv value fails the exec with E2BIG)" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-WRITES-DONE <<< "$2" && [ "$3" = "$4" ]' \
  _ "$ACTD_RC" "$ACTD_OUT" "$(puts_count)" "$FRAG_COUNT_WANT"
actd_check "act D: every value arrives on stdin with exactly $FRAG_BYTES_WANT bytes, all x" \
  bash -c '[ "$(grep -c "^PUT [^ ]* STDIN $2 0 " "$1" || true)" = "$3" ] && ! grep -q "^PUT [^ ]* ARGV " "$1"' \
  _ "$ACTD_LOG" "$FRAG_BYTES_WANT" "$FRAG_COUNT_WANT"
actd_check "act D: no argv string reaches MAX_ARG_STRLEN (131072 bytes) — no E2BIG" \
  bash -c '! grep -q "^E2BIG" "$1" && ! grep -q "Argument list too long" <<< "$2" && grep -q "^PUT " "$1"' \
  _ "$ACTD_LOG" "$ACTD_OUT"
actd_check "act D: the keys are ${FRAG_PREFIX_WANT}1..${FRAG_PREFIX_WANT}$FRAG_COUNT_WANT, in order" actd_keys_in_order
actd_check "act D: every put goes through lib.sh's etcd_client (ETCDCTL_API=3, --command-timeout=5s, client mTLS, both endpoints)" \
  bash -c '[ "$(grep -cF -- "api=3 flags=--command-timeout=5s --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key --endpoints=https://10.0.0.1:2379,https://10.0.0.2:2379" "$1" || true)" = "$2" ]' \
  _ "$ACTD_LOG" "$FRAG_COUNT_WANT"

run_actd 3
actd_check "act D: a put that fails without reading its stdin stops the act with etcdctl's exit 7 (pipefail: not head's or tr's SIGPIPE)" \
  bash -c '[ "$1" -eq 7 ] && ! grep -q ACT-D-WRITES-DONE <<< "$2"' _ "$ACTD_RC" "$ACTD_OUT"
actd_check "act D: ...at that put: 2 puts recorded, the 3rd failed, no 4th attempted" \
  bash -c '[ "$(grep -c "^PUT " "$1" || true)" = 2 ] && [ "$(grep -c "^FAILED-PUT " "$1" || true)" = 1 ] &&
           grep -qx "FAILED-PUT ${2}3" "$1"' _ "$ACTD_LOG" "$FRAG_PREFIX_WANT"

# Static: the shipped shape, and the same rule across every e2e suite.
if grep -qE 'put "\$\{FRAG_PREFIX\}\$i" +"' "$ACTD/block.sh"; then
  bad "act D: its put passes no value argument (the value is streamed on stdin)"
else ok; fi
if grep -nE '^[[:space:]]*(local[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*="?\$\(head -c' \
     "$ROOT"/harness/e2e/*.sh "$ROOT"/harness/aws/e2e/*.sh >/dev/null 2>&1; then
  bad "no kind or EKS suite captures a head -c generated value into a variable (an argv-bound value)"
else ok; fi
if [ "$FRAG_COUNT_WANT" = 150 ] && [ "$FRAG_BYTES_WANT" = 1048576 ] && [ "$FRAG_PREFIX_WANT" = tuning-frag- ]; then ok
else bad "act D: FRAG_COUNT=150, FRAG_BYTES=1048576, FRAG_PREFIX=tuning-frag- unchanged (got $FRAG_COUNT_WANT/$FRAG_BYTES_WANT/$FRAG_PREFIX_WANT)"; fi
if grep -qF 'head -c "$FRAG_BYTES" /dev/zero | tr '"'"'\0'"'"' x | etcdc_stdin "$MAIN" put "${FRAG_PREFIX}$i" >/dev/null' "$AWS_TUNING"; then ok
else bad "control: the EKS act D streams each value on stdin through etcdc_stdin"; fi

# --- act D through the threshold wait: the compaction must be committed --------
# etcd 3.6.16 (the probe): after `compact`, dbSizeInUse still counts the
# freed pages until the backend commits a LATER write transaction; on an
# idle quorum it never does, so the >=45% threshold is never met. The
# shipped block is driven from its `log "act D: writing` line through the
# whole threshold `wait_for` statement, against the stub's backend model,
# with the suite's own all_past_thresholds. The driver's wait_for logs its
# budget and text and tries the predicate three times back to back (the
# model changes only on a write, so a longer poll cannot change the
# answer); a miss fails exactly as lib.sh's does.
awk '/^log "act D: writing / { f = 1 }
     f { print }
     f && /^wait_for "act D: every voter past BOTH thresholds/ { w = 1 }
     w && !/\\$/ { exit }' "$SUITE" > "$ACTD/blockd.sh"
if ! grep -qF 'compact "$FRAG_REV"' "$ACTD/blockd.sh" || ! grep -qF 'all_past_thresholds' "$ACTD/blockd.sh"; then
  printf 'tuning-safety-test: act D through its threshold wait not found in %s\n' "$SUITE" >&2
  exit 1
fi
if ! grep -q '^all_past_thresholds() {' "$SUITE"; then
  printf 'tuning-safety-test: all_past_thresholds() not found in %s\n' "$SUITE" >&2
  exit 1
fi
sed -n '/^all_past_thresholds() {/,/^}/p' "$SUITE" > "$ACTD/thresholds.sh"
cat > "$ACTD/wait_for.sh" <<'WF'
wait_for() {
  local d="$1" t="$2" try; shift 2
  printf 'WAIT %s %s\n' "$t" "$d" >> "$ACTD_LOG"
  for try in 1 2 3; do
    if "$@" >/dev/null 2>&1; then printf 'WAIT-MET %s\n' "$try" >> "$ACTD_LOG"; return 0; fi
  done
  fail "timed out after ${t}s waiting for: $d"
}
WF
# run_actd_thresholds [fail-at] — act D's shipped block through the threshold
# wait; [fail-at] fails that put (exit 7).
run_actd_thresholds() {
  local tag="thr-${1:-none}"
  ACTD_LOG="$ACTD/calls-$tag.log"
  : > "$ACTD_LOG"
  printf '%s\n' "$ACTD_STATE0" > "$ACTD/state-$tag"
  {
    printf 'set -euo pipefail\n'
    printf 'export ACTD_LOG=%q ACTD_DIR=%q ACTD_FAIL_AT=%q ACTD_STATE=%q\n' "$ACTD_LOG" "$ACTD" "${1:-}" "$ACTD/state-$tag"
    printf 'PATH=%q:"$PATH"\n' "$ACTD/bin"
    printf 'log() { printf "[tuning] %%s\\n" "$*" >&2; }\n'
    printf 'fail() { printf "[tuning] FAIL: %%s\\n" "$*" >&2; exit 1; }\n'
    cat "$ACTD/etcd_client.sh" "$ACTD/frag.sh" "$ACTD/thresholds.sh" "$ACTD/wait_for.sh"
    printf 'MAIN_CERT=/certs\nmain_eps() { printf "https://10.0.0.1:2379 https://10.0.0.2:2379"; }\n'
    cat "$ACTD/blockd.sh"
    printf 'echo ACT-D-THRESHOLDS-MET\n'
  } > "$ACTD/driver-$tag.sh"
  ACTD_RC=0
  ACTD_OUT="$(bash "$ACTD/driver-$tag.sh" 2>&1)" || ACTD_RC=$?
}
# marker_ok <log> <frag-prefix> — between the compaction and the next status
# read (the threshold predicate's) exactly ONE put, small, under a key of its
# own: not under the fragmentation prefix, not a sentinel, not the post-cycle
# write's key, not the writer's counter.
marker_ok() {
  awk -v fp="$2" '
    /^COMPACT / { c = NR; next }
    c && !s && /^PUT / { n++; key = $2; size = $4 + 0 }
    c && !s && /^STATUS / { s = NR }
    END {
      if (!c || !s || n != 1) exit 1
      if (index(key, fp) == 1 || key ~ /^tuning-sentinel-/ || key == "tuning-post-defrag" || key == "counter") exit 1
      if (size >= 4096) exit 1
    }' "$1"
}
# quiet_until_compact <log> <frag-prefix> — after the last fragmentation put,
# nothing is written but the one delete until the compaction, and the
# compaction names the revision current when it ran.
quiet_until_compact() {
  awk -v fp="$2" '
    /^PUT / && index($2, fp) == 1 { last = NR; between = 0; dels = 0; next }
    last && !c && /^PUT / { between++ }
    last && !c && /^DEL / { dels++ }
    last && !c && /^COMPACT / { c = NR; rev = $2; cur = $3 }
    END { exit (!last || !c || between != 0 || dels != 1 || cur != "current=" rev) }' "$1"
}
# actd_model_ok — the stub's backend reproduces the probe: after a compaction
# dbSizeInUse is unchanged across reads until a later write frees it, and
# dbSize never moves.
actd_model_ok() {
  local st="$ACTD/state-model" lg="$ACTD/calls-model.log" rev a b c
  printf '%s\n' "$ACTD_STATE0" > "$st"
  : > "$lg"
  mstub() { ACTD_LOG="$lg" ACTD_STATE="$st" ACTD_DIR="$ACTD" ACTD_FAIL_AT="" "$ACTD/bin/etcdctl" "$@"; }
  mread() { mstub endpoint status --cluster -w json | jq -r '.[0].Status | "\(.dbSize) \(.dbSizeInUse)"'; }
  head -c 8192 /dev/zero | tr '\0' x | mstub put model-1 >/dev/null || return 1
  mstub del --prefix model- >/dev/null || return 1
  rev="$(mstub endpoint status --cluster -w json | jq -r '.[0].Status.header.revision')" || return 1
  mstub compact "$rev" >/dev/null || return 1
  a="$(mread)" || return 1
  b="$(mread)" || return 1
  mstub put model-commit small >/dev/null || return 1
  c="$(mread)" || return 1
  [ "$a" = "$b" ] && [ "${a%% *}" = "${c%% *}" ] && [ "${a#* }" -gt 24576 ] && [ "${c#* }" = 24576 ]
}
ln_of() { grep -m1 -nE -- "$1" "$2" | cut -d: -f1 || true; }

run_actd_thresholds
actd_check "act D: the threshold wait is met after the compaction (on an idle backend dbSizeInUse keeps the freed pages until a later write commits)" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-THRESHOLDS-MET <<< "$2" && grep -q "^WAIT-MET " "$3"' _ "$ACTD_RC" "$ACTD_OUT" "$ACTD_LOG"
actd_check "act D: exactly one small write lands after the compaction and before the threshold read, under its own key (not under FRAG_PREFIX, not a sentinel, not the post-cycle key)" \
  marker_ok "$ACTD_LOG" "$FRAG_PREFIX_WANT"
actd_check "act D: nothing is written between the last fragmentation put and the compaction (only the delete and the revision read), and it compacts the current revision" \
  quiet_until_compact "$ACTD_LOG" "$FRAG_PREFIX_WANT"
actd_check "act D: the threshold wait keeps its 300 s budget and its text" \
  grep -qxF 'WAIT 300 act D: every voter past BOTH thresholds (>=100MiB on disk, >=45% fragmented)' "$ACTD_LOG"
if grep -qF '[ "$size" -ge $((100 * 1024 * 1024)) ] || return 1' "$ACTD/thresholds.sh" &&
   grep -qF '(s - u) / s * 100 < 45)' "$ACTD/thresholds.sh"; then ok
else bad "act D: all_past_thresholds keeps >=100 MiB on disk and >=45% fragmented"; fi

run_actd_thresholds $((FRAG_COUNT_WANT + 1))
actd_check "act D: a failed compaction-commit write stops the act with etcdctl's exit 7, before the threshold wait" \
  bash -c '[ "$1" -eq 7 ] && grep -q "^FAILED-PUT " "$2" && ! grep -q "^FAILED-PUT $3" "$2" && ! grep -q "^WAIT " "$2"' \
  _ "$ACTD_RC" "$ACTD_LOG" "$FRAG_PREFIX_WANT"

if actd_model_ok; then ok
else bad "control: the stub's backend keeps dbSizeInUse after a compaction until a later write, then frees it (the etcd 3.6.16 probe)"; fi

commit_key="$(sed -n 's/^COMPACT_COMMIT_KEY="\(.*\)"$/\1/p' "$ACTD/frag.sh")"
l_compact="$(ln_of '^etcd_client "\$MAIN_CERT" "\$\(main_eps\)" compact "\$FRAG_REV"' "$SUITE")"
l_commit="$(ln_of '^etcd_client "\$MAIN_CERT" "\$\(main_eps\)" put "\$COMPACT_COMMIT_KEY" ' "$SUITE")"
l_wait="$(ln_of '^wait_for "act D: every voter past BOTH thresholds' "$SUITE")"
l_before="$(ln_of '^D_BEFORE_SIZES=' "$SUITE")"
if [ -n "$commit_key" ] && [ "${commit_key#"$FRAG_PREFIX_WANT"}" = "$commit_key" ] \
   && [ "${commit_key#tuning-sentinel-}" = "$commit_key" ] \
   && [ "$commit_key" != tuning-post-defrag ] && [ "$commit_key" != counter ] \
   && [ -n "$l_compact" ] && [ -n "$l_commit" ] && [ -n "$l_wait" ] && [ -n "$l_before" ] \
   && [ "$l_compact" -lt "$l_commit" ] && [ "$l_commit" -lt "$l_wait" ] && [ "$l_wait" -lt "$l_before" ]; then ok
else bad "act D: COMPACT_COMMIT_KEY (${commit_key:-unset}) is its own key, written through etcd_client after the compaction and before the threshold wait and the pre-cycle dbSize read (compact=${l_compact:-none} commit=${l_commit:-none} wait=${l_wait:-none} before=${l_before:-none})"; fi

total=$((pass + failed))
if [ "$total" -lt 40 ]; then
  printf 'tuning-safety-test: only %d cases ran — the battery lost cases\n' "$total" >&2
  exit 1
fi
printf 'tuning-safety-test: %d/%d cases pass\n' "$pass" "$total"
[ "$failed" -eq 0 ] || exit 1

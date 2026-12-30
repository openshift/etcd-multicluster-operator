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
# after the compaction and before the threshold read. Act D's leader-last
# proof is driven through its watch: the reader fed kubectl's real
# `get --watch -o json` stream shape records every pending-list write in
# order, a dropped watch records nothing and fails the assertion, a held one
# is stopped and reaped (by maint_watch_stop and by cleanup), and the leader
# held only when the same voter leads in the same Raft term. Act D's
# DefragStarted wait is driven as shipped against a time-stepped event
# store: an earlier same-name quorum's event (another UID) is never
# counted, its expiry never masks this object's new event, and an
# unreadable UID or count fails the act. And the
# absence reads of acts E-G (no claims, no volumes, no applied
# configuration, no flag, no capacity refusal, identity unchanged) never
# read a failed read as the absence they assert. Act D's measurements are
# driven from the writes through the reclaim wait wherever the cadence tick
# lands (at the compaction-commit write, just after the threshold poll):
# every baseline is read before the quorum can turn eligible, every voter
# is named by member ID (zero rows, a lost or duplicated voter and a voter
# the cycle skipped all fail), the watch must be proven established and
# still running when the cycle closes, and the leader is joined to the
# member list by ID. Act C's fieldValidation=Ignore witness is driven as
# shipped against a stub that answers as the API server does (no
# resourceVersion: 422; a stale one: 409 Conflict; the current one:
# admission): every PUT carries this object's uid and resourceVersion from a
# fresh read, a Conflict alone is retried (at most 5 attempts), a 422 or any
# other answer is judged at once, and a Conflict on every attempt fails.
#
# The functions under test are extracted VERBATIM from the shipped suite
# (the meta-test 4f sed pattern), so the code that runs live is the code
# tested — no drift. kubectl is a stub backed by synthetic objects with a
# call log and error injection; the object store is FILE-backed because
# the shipped helpers capture write responses in command substitutions
# (subshells), so in-memory state would silently vanish. Like kubectl, the
# stub prints a write's post-write object only when asked (-o json);
# otherwise its human "<resource>/<name> patched|created" line, so a helper
# that parses a response it never asked for fails here as it does live. An
# output format, list form or verb it does not model fails loudly (exit 3),
# never with a silent empty answer. The stub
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
RESULTS=""; MAINT_SAMPLES=""; WRITER_PID=""; MAINT_PID=""; MAINT_WATCH_PID=""; MAINT_FIFO_DIR=""
MAINT_WATCH_STATE=""
MEMBER_COUNT=3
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
#   KWATCH_STREAM what `get --watch -o json` prints (the object, then one
#                 object per change)
#   KWATCH_ERR    the watch's connection drops with an error first
#   KWATCH_HOLD   the watch stays open after the stream: the process
#                 becomes a sleep, so a kill of the watch PID ends it
#   KJSONPATH_OUT what a jsonpath read other than the object's own uid or
#                 resourceVersion prints for an object that exists
KERR=""; KPATCH_FAIL=""; KDELETE_FAIL=""; KCONCURRENT=""
KWATCH_STREAM=""; KWATCH_ERR=""; KWATCH_HOLD=""; KJSONPATH_OUT=""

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
kres() { # <kind> — the resource as kubectl's human and -o name output names it
  case "$1" in
    dataplane|etcdcluster|member) printf '%s.etcd-multicluster.managed.openshift.io' "$1";;
    deployment) printf 'deployment.apps';;
    *) printf '%s' "$1";;
  esac
}
kjsonpath() { # <kind> <name> <fmt> — a jsonpath answer: the object's own uid and
  # resourceVersion; any other expression answers the case's $KJSONPATH_OUT
  case "$3" in
    'jsonpath={.metadata.uid}') printf '%s' "$(kuid "$1" "$2")";;
    'jsonpath={.metadata.resourceVersion}') printf '%s' "$(krv "$1" "$2")";;
    *) printf '%s' "$KJSONPATH_OUT";;
  esac
}
klist() { # <pvc|pv> <all> <noheaders> — a plane-wide list as kubectl prints it with
  # --no-headers: one row per object on stdout ("<namespace> <name> ..." for
  # claims across namespaces); an empty list prints "No resources found" on
  # STDERR and exits 0. Claims are stored as "pvc/<namespace>/<name>".
  local l key n=0
  if [ "$3" != 1 ] || { [ "$1" = pvc ] && [ "$2" != 1 ]; }; then
    echo "error: unsupported list form (stub): $1" >&2
    return 3
  fi
  while IFS= read -r l; do
    key="${l%%|*}"
    case "$key" in
      pvc/*/*)
        [ "$1" = pvc ] || continue
        key="${key#pvc/}"
        printf '%s   %s   Bound   pvc-%s   4Gi   RWO   standard   <unset>   5m\n' "${key%%/*}" "${key#*/}" "$n"
        n=$((n + 1));;
      pv/*)
        [ "$1" = pv ] || continue
        printf '%s   4Gi   RWO   Delete   Bound   some-ns/some-claim   standard   <unset>   5m\n' "${key#pv/}"
        n=$((n + 1));;
    esac
  done < "$KSTATE"
  if [ "$n" = 0 ]; then echo "No resources found" >&2; fi
  return 0
}

kubectl() {
  printf 'CALL %s\n' "$*" >> "$KLOG"
  if [ -n "$KERR" ]; then echo "error: $KERR" >&2; return 1; fi
  local args=("$@") i=0 verb="" fmt="" patch="" raw="" ffile="" ign=0 watch=0 noheaders=0 all=0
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
      --watch|-w) watch=1; i=$((i+1));;
      --no-headers) noheaders=1; i=$((i+1));;
      -A) all=1; i=$((i+1));;
      --type=*|--wait=*|--all|--validate=*) i=$((i+1));;
      get|patch|delete|create) verb="$a"; i=$((i+1));;
      *) pos+=("$a"); i=$((i+1));;
    esac
  done
  case "$verb" in
    get)
      if [ "$watch" = 1 ]; then
        if [ -n "$KWATCH_ERR" ]; then echo "error: $KWATCH_ERR" >&2; return 1; fi
        if [ "$fmt" != json ]; then echo "error: unsupported watch output format (stub): '$fmt'" >&2; return 3; fi
        if [ -n "$KWATCH_STREAM" ]; then cat "$KWATCH_STREAM"; fi
        if [ -n "$KWATCH_HOLD" ]; then exec sleep 30; fi
        return 0
      fi
      if [ "${pos[0]:-}" = "etcdclusters" ] && [ "${#pos[@]}" = 1 ]; then
        local l
        while IFS= read -r l; do
          case "$l" in etcdcluster/*) l="${l%%|*}"; printf '%s/%s\n' "$(kres etcdcluster)" "${l#etcdcluster/}";; esac
        done < "$KSTATE"
        return 0
      fi
      if { [ "${pos[0]:-}" = pvc ] || [ "${pos[0]:-}" = pv ]; } && [ "${#pos[@]}" = 1 ]; then
        klist "${pos[0]}" "$all" "$noheaders"
        return $?
      fi
      local kind="${pos[0]:-}" name="${pos[1]:-}"
      if [ -z "$(kline "$kind" "$name")" ]; then
        if [ "$ign" = 1 ]; then return 0; fi
        echo "Error from server (NotFound): $kind $name not found" >&2
        return 1
      fi
      case "$fmt" in
        json) kobj_json "$kind" "$name";;
        name) printf '%s/%s\n' "$(kres "$kind")" "$name";;
        jsonpath=*) kjsonpath "$kind" "$name" "$fmt";;
        *) echo "error: unsupported output format (stub): '$fmt'" >&2; return 3;;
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
      # kubectl prints the post-write object only when asked; otherwise its
      # human line, which carries no object at all.
      case "$fmt" in
        "") printf '%s/%s patched\n' "$(kres "$kind")" "$name";;
        json) kobj_json "$kind" "$name";;
        name) printf '%s/%s\n' "$(kres "$kind")" "$name";;
        jsonpath=*) kjsonpath "$kind" "$name" "$fmt";;
        *) echo "error: unsupported output format (stub): '$fmt'" >&2; return 3;;
      esac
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
      # fresh ownership-proof data: the API returns the object IT created —
      # printed only when asked (-o json), as kubectl does
      case "$fmt" in
        json) printf '{"kind":"%s","metadata":{"name":"%s","uid":"%s","resourceVersion":"1"}}\n' "$ykind" "$name" "$uid";;
        "") printf '%s/%s created\n' "$(kres "$kind")" "$name";;
        name) printf '%s/%s\n' "$(kres "$kind")" "$name";;
        *) echo "error: unsupported output format (stub): '$fmt'" >&2; return 3;;
      esac
      return 0;;
    *) echo "error: unsupported verb (stub): '${verb:-none}' in: $*" >&2; return 3;;
  esac
}

# etcd_client (lib.sh's etcdctl wrapper) answers with the case's $KES —
# a captured-shape `endpoint status -w json` array — and a `member list`
# with $KML when the case sets it (else $KES too); it fails under KERR.
KES=""; KML=""
etcd_client() {
  printf 'ETCDCTL %s\n' "$*" >> "$KLOG"
  if [ -n "$KERR" ]; then echo "Error: context deadline exceeded (injected)" >&2; return 1; fi
  case " $* " in
    *" member list "*) printf '%s\n' "${KML:-$KES}";;
    *) printf '%s\n' "$KES";;
  esac
}
# clean_false <cmd...> — exit 0 only when the predicate returned exactly 1
# (a clean NO): an error (127 command not found, a jq compile error's 3)
# is never mistaken for a refusal.
clean_false() {
  local rc=0
  "$@" || rc=$?
  [ "$rc" = 1 ]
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

source "$FNS"
PRE_EOF

# --- case runner ----------------------------------------------------------------
# run_case <snippet> — one case in an isolated shell with the preamble
# applied. $KLOG and $KSTATE are reset per case; the file-backed store is
# what lets a subshell-captured write response persist to the assertions.
# Every case-private side file and directory lives at "$KSTATE.<suffix>"
# (samples, err, live, live.eof, the wd FIFO directory, kset's tmp) and is
# removed here first, so no case can inherit another's watch markers or
# leftovers, whatever order the cases run in or wherever one aborts.
run_case() {
  rm -rf -- "$KSTATE".*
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
# The stub prints a patch's post-write object only for -o json, as kubectl
# does (the live act E failure: "does not carry the template this run just
# stamped (write response: dataplane.../dp1 patched)"), so the write-response
# comparison runs against what kubectl actually prints.
expect_ok "control: a patch without -o answers kubectl's human line, never the object" '
  kplanes_free
  out="$(kubectl --context kind-mgmt patch dataplane dp1 --type=json -p "[{\"op\":\"test\",\"path\":\"/metadata/resourceVersion\",\"value\":\"1\"},{\"op\":\"add\",\"path\":\"/spec/volumeClaimTemplates\",\"value\":[]}]")"
  [ "$out" = "dataplane.etcd-multicluster.managed.openshift.io/dp1 patched" ] || exit 3
'
expect_ok "patch_planes stamps every plane and reads each stamped template back from the write response (plane_write asks for -o json)" '
  kplanes_free
  T16="$(volume_templates_json 16Gi | canon)"
  patch_planes 16Gi
  for d in dp1 dp2 dp3 dp4; do
    [ "$(ktemplate_of "$d")" = "$T16" ] || exit 3
    [ "${DP_SET[$d]:-}" = "$T16" ] || exit 4
  done
'
expect_log "every template write asked for the post-write object as JSON" \
  '^CALL --context kind-mgmt patch dataplane dp4 --type=json -p .* -o json$'
expect_no_log "no stamped plane was rolled back for an unreadable write response" '"op":"remove"'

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
# The hub's defrag cycle is modelled when $ACTD_CYCLE names WHEN its
# cadence tick lands — it runs only while the backend is eligible (>=100
# MiB on disk, >=45% of it free), once, and records one DefragStarted event
# in $ACTD_STATE.events:
#   commit           in the compaction-commit write itself (the tick lands
#                    the moment the quorum turns eligible)
#   after-threshold  right after the first status read that saw the
#                    backend eligible (the tick lands just after the
#                    threshold poll)
#   cadence          at the second events poll that finds it eligible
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
commit() { inuse=$((inuse - pending)); pending=0; } # a write transaction releases the pending pages
defragged=0
if [ -e "$ACTD_STATE.cycle" ]; then defragged=1; fi
eligible() { [ "$defragged" = 0 ] && [ "$size" -ge 104857600 ] && [ $(( (size - inuse) * 100 )) -ge $(( 45 * size )) ]; }
cycle() { : > "$ACTD_STATE.cycle"; defragged=1; printf 'ev\n' >> "$ACTD_STATE.events"; printf 'CYCLE %s\n' "$1" >> "$ACTD_LOG"; }
case "${pos[0]:-}" in
  __tick)
    # the events poll (the executable kubectl stub's): the cadence tick
    if [ "${ACTD_CYCLE:-}" = cadence ] && eligible; then
      t=1
      if [ -e "$ACTD_STATE.ticks" ]; then t=$(( $(cat "$ACTD_STATE.ticks") + 1 )); fi
      printf '%s\n' "$t" > "$ACTD_STATE.ticks"
      if [ "$t" -ge 2 ]; then cycle cadence; fi
    fi
    if [ -e "$ACTD_STATE.events" ]; then grep -c . "$ACTD_STATE.events" || true; else echo 0; fi ;;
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
    if [ "${ACTD_CYCLE:-}" = after-threshold ] && eligible; then cycle after-threshold; fi ;;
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
# The per-voter readers the block (and all_past_thresholds) may call, and
# the UID-scoped event helpers, softly: a helper the suite does not ship is
# absent, and a block that calls it fails its own cases.
: > "$ACTD/voters.sh"
for fn in voter_rows_json voter_sizes_json voters_reclaimed_ok voter_sizes all_reclaimed \
          all_past_thresholds_or_reclaimed db_sizes quorum_uid defrag_started_count defrag_started_since; do
  if grep -q "^${fn}() {" "$SUITE"; then sed -n "/^${fn}() {/,/^}/p" "$SUITE" >> "$ACTD/voters.sh"; fi
done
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
    printf 'MEMBER_COUNT=3\n'
    cat "$ACTD/etcd_client.sh" "$ACTD/frag.sh" "$ACTD/thresholds.sh" "$ACTD/voters.sh" "$ACTD/wait_for.sh"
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
l_del="$(ln_of '^etcd_client "\$MAIN_CERT" "\$\(main_eps\)" del --prefix "\$FRAG_PREFIX"' "$SUITE")"
# The fragmented dbSize baseline is read after the delete and BEFORE the
# compaction (no voter can be eligible yet, so no cycle can have shrunk
# one): read after the threshold wait, a cycle the tick landed at the
# commit write made it a post-reclaim value.
if [ -n "$commit_key" ] && [ "${commit_key#"$FRAG_PREFIX_WANT"}" = "$commit_key" ] \
   && [ "${commit_key#tuning-sentinel-}" = "$commit_key" ] \
   && [ "$commit_key" != tuning-post-defrag ] && [ "$commit_key" != counter ] \
   && [ -n "$l_del" ] && [ -n "$l_compact" ] && [ -n "$l_commit" ] && [ -n "$l_wait" ] && [ -n "$l_before" ] \
   && [ "$l_del" -lt "$l_before" ] && [ "$l_before" -lt "$l_compact" ] \
   && [ "$l_compact" -lt "$l_commit" ] && [ "$l_commit" -lt "$l_wait" ]; then ok
else bad "act D: COMPACT_COMMIT_KEY (${commit_key:-unset}) is its own key, written through etcd_client after the compaction and before the threshold wait; the fragmented dbSize baseline is read after the delete and before the compaction (del=${l_del:-none} before=${l_before:-none} compact=${l_compact:-none} commit=${l_commit:-none} wait=${l_wait:-none})"; fi

# === 12. act D's leader-last proof: the quorum watch ============================
# The operator persists the pending list (followers first, the leader last)
# in its own status write at the cycle's start and before each voter's
# defrag; the live KIND cycle finished inside a second, so a 5 s poller
# recorded no sample at all. The proof is a watch on the quorum object:
# kubectl's `get --watch -o json` prints the object and then one object per
# change, pretty-printed back to back. The functions below are extracted
# softly: a function the suite does not ship fails its own cases (command
# not found is never exit 0, never clean_false's exact 1) instead of
# aborting the battery.
WFNS="$WORK/watch-fns.sh"
: > "$WFNS"
for fn in leader_term leader_held leader_last_samples_ok maint_watch_reader maint_watch_start \
          maint_watch_stop pod_args pod_lacks_arg q_field_empty member_field_empty \
          updating_reason_none_of no_claims_in no_claims_on no_volumes_on same_identity \
          voter_rows_json voter_sizes_json voters_reclaimed_ok voter_sizes all_past_thresholds \
          all_reclaimed all_past_thresholds_or_reclaimed leader_term_json \
          maint_watch_live leader_last_trace_ok; do
  if grep -q "^${fn}() {" "$SUITE"; then sed -n "/^${fn}() {/,/^}/p" "$SUITE" >> "$WFNS"; fi
done
W_DIR="$WORK/watch"
mkdir -p "$W_DIR"
# wobj <pending-csv|""> [action-member] — one EtcdCluster as kubectl's watch
# prints it (pretty JSON, 4-space indent), its maintenance status carrying
# that pending list and in-flight action
wobj() {
  jq -n --indent 4 --arg p "$1" --arg a "${2:-}" '{
    apiVersion: "etcd-multicluster.managed.openshift.io/v1alpha1", kind: "EtcdCluster",
    metadata: {name: "tuning-main", namespace: "etcd-multicluster"},
    status: {maintenance: (
      (if $p == "" then {} else {pendingMembers: ($p | split(",") | map({memberID: "abc", name: .}))} end)
      + (if $a == "" then {} else {action: {memberID: "abc", name: $a}} end))}}'
}
# The cycle as the controller writes it (leader m3): the start [m1,m2,m3],
# each claim (the list one shorter, with its action), each outcome (action
# cleared), the close (empty); then a truncated object (the watch killed
# mid-write).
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
W_KES="$(es36 8589934592 8589934592 8589934592)"
# etcdctl's member list carries each member's ID (the status rows'
# header.member_id) beside its name and URLs.
W_KML='{"members":[{"ID":1,"name":"tuning-main-dp1","clientURLs":["https://10.0.0.1:2379"]},{"ID":2,"name":"tuning-main-dp2","clientURLs":["https://10.0.0.2:2379"]},{"ID":3,"name":"tuning-main-dp3","clientURLs":["https://10.0.0.3:2379"]}]}'
# The cases source this file ($KSTATE's directory is $WORK): the paths and
# fixtures, then the softly extracted functions.
printf 'W_DIR=%q\nW_KES=%q\nW_KML=%q\nsource %q\n' "$W_DIR" "$W_KES" "$W_KML" "$WFNS" > "$WORK/watch-env.sh"

expect_ok "act D: the watch reader records every pending-list write of a pretty-printed watch stream, in order, as \"<leader>;<pending csv>\" (a truncated tail adds nothing)" '
  source "${KSTATE%/*}/watch-env.sh"
  f="$KSTATE.samples"; : > "$f"
  maint_watch_reader "$f" m3 < "$W_DIR/cycle.json"
  same_bytes "$f" "$W_DIR/cycle.want" || exit 3
  leader_last_samples_ok "$f"
'
expect_ok "act D: the reader unwraps a watch event object" '
  source "${KSTATE%/*}/watch-env.sh"
  f="$KSTATE.samples"; : > "$f"
  maint_watch_reader "$f" m3 < "$W_DIR/event.json"
  [ "$(cat "$f")" = "m3;m1,m2,m3" ] || exit 3
'
expect_ok "act D: an empty watch stream (a dropped watch) records nothing, and the leader-last assertion FAILS" '
  source "${KSTATE%/*}/watch-env.sh"
  f="$KSTATE.samples"; : > "$f"
  maint_watch_reader "$f" m3 < "$W_DIR/empty.json"
  [ ! -s "$f" ] || exit 3
  clean_false leader_last_samples_ok "$f"
'
expect_ok "act D: a cycle that put the leader first is caught through the watch" '
  source "${KSTATE%/*}/watch-env.sh"
  f="$KSTATE.samples"; : > "$f"
  maint_watch_reader "$f" m3 < "$W_DIR/misordered.json"
  clean_false leader_last_samples_ok "$f"
'
expect_ok "act D: an unreadable leader (empty) never passes the leader-last assertion" '
  source "${KSTATE%/*}/watch-env.sh"
  f="$KSTATE.samples"; : > "$f"
  maint_watch_reader "$f" "" < "$W_DIR/cycle.json"
  clean_false leader_last_samples_ok "$f"
'
expect_ok "act D: leader_held passes the same voter in the same Raft term" '
  source "${KSTATE%/*}/watch-env.sh"
  leader_held "m3 7" "m3 7"
'
expect_ok "act D: leader_held fails a re-election of the same voter (a new term: an election ran)" '
  source "${KSTATE%/*}/watch-env.sh"
  clean_false leader_held "m3 7" "m3 8"
'
expect_ok "act D: leader_held fails a leadership change" '
  source "${KSTATE%/*}/watch-env.sh"
  clean_false leader_held "m3 7" "m1 8"
'
expect_ok "act D: leader_held fails an unreadable leader at either read" '
  source "${KSTATE%/*}/watch-env.sh"
  clean_false leader_held "" ""
  clean_false leader_held "m3 7" ""
'
expect_ok "act D: leader_held fails a read without a term" '
  source "${KSTATE%/*}/watch-env.sh"
  clean_false leader_held "m3" "m3"
'
expect_ok "act D: leader_term reads the leader's member name and its Raft term from one status read" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="$W_KES"; KML="$W_KML"
  [ "$(leader_term /certs ep1,ep2,ep3)" = "tuning-main-dp1 2" ] || exit 3
'
expect_ok "act D: leader_term fails a failed read (never a leader)" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="$W_KES"; KML="$W_KML"; KERR="etcd unreachable"
  clean_false leader_term /certs ep1,ep2,ep3
'
expect_ok "act D: leader_term fails when no endpoint reports itself the leader" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="$(printf "%s" "$W_KES" | jq -c "map(.Status.leader = 9)")"; KML="$W_KML"
  clean_false leader_term /certs ep1,ep2,ep3
'
expect_ok "act D: a watch whose connection drops is reaped by maint_watch_stop, every write it saw recorded in order, the FIFO removed" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; : > "$MAINT_SAMPLES"
  KWATCH_STREAM="$W_DIR/cycle.json"
  maint_watch_start m3
  d="$MAINT_FIFO_DIR"; pw="$MAINT_WATCH_PID"; pr="$MAINT_PID"
  [ -p "$d/watch" ] || exit 3
  wait "$pw" || true
  maint_watch_stop 2> "$KSTATE.err"
  [ -z "$MAINT_WATCH_PID$MAINT_PID$MAINT_FIFO_DIR" ] || exit 4
  [ ! -e "$d" ] || exit 5
  if kill -0 "$pr" 2>/dev/null; then exit 6; fi
  same_bytes "$MAINT_SAMPLES" "$W_DIR/cycle.want" || exit 7
  grep -q "the quorum watch had already ended" "$KSTATE.err" || exit 8
  leader_last_samples_ok "$MAINT_SAMPLES"
'
expect_log "the watch is kubectl get --watch -o json on the quorum object" \
  '^CALL --context kind-mgmt -n etcd-multicluster get etcdcluster tuning-main --watch -o json$'
expect_ok "act D: a watch that fails before printing anything records nothing; it is reaped and the leader-last assertion FAILS" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; : > "$MAINT_SAMPLES"
  KWATCH_ERR="connection refused"
  maint_watch_start m3
  wait "$MAINT_WATCH_PID" || true
  maint_watch_stop 2>/dev/null
  [ -z "$MAINT_WATCH_PID$MAINT_PID$MAINT_FIFO_DIR" ] || exit 3
  [ ! -s "$MAINT_SAMPLES" ] || exit 4
  clean_false leader_last_samples_ok "$MAINT_SAMPLES"
'
expect_ok "act D: a watch still open is stopped and reaped by maint_watch_stop, without holding the act" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; : > "$MAINT_SAMPLES"
  KWATCH_STREAM="$W_DIR/cycle.json"; KWATCH_HOLD=1
  maint_watch_start m3
  pw="$MAINT_WATCH_PID"; pr="$MAINT_PID"; d="$MAINT_FIFO_DIR"; t0=$SECONDS
  maint_watch_stop
  [ $((SECONDS - t0)) -lt 15 ] || exit 3
  if kill -0 "$pw" 2>/dev/null; then exit 4; fi
  if kill -0 "$pr" 2>/dev/null; then exit 5; fi
  [ ! -e "$d" ] || exit 6
'
expect_ok "act D: cleanup (the EXIT trap) stops and reaps a watch still open, and its reader, and removes the FIFO" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; : > "$MAINT_SAMPLES"
  KWATCH_HOLD=1
  maint_watch_start m3
  pw="$MAINT_WATCH_PID"; pr="$MAINT_PID"; d="$MAINT_FIFO_DIR"; t0=$SECONDS
  cleanup
  [ $((SECONDS - t0)) -lt 15 ] || exit 3
  if kill -0 "$pw" 2>/dev/null; then exit 4; fi
  if kill -0 "$pr" 2>/dev/null; then exit 5; fi
  [ ! -e "$d" ] || exit 6
'
# Static: the wiring. The leader and the watch come before the first
# fragmentation write (so before any voter can pass the thresholds), the
# watch stops only after the cycle closed, the leader is read again after
# it, and the held check precedes the unchanged leader-last assertion.
w_lb="$(ln_of '^D_LEADER_BEFORE="\$\(leader_term ' "$SUITE")"
w_start="$(ln_of '^maint_watch_start ' "$SUITE")"
w_writes="$(ln_of '^log "act D: writing ' "$SUITE")"
w_thr="$(ln_of '^wait_for "act D: every voter past BOTH thresholds' "$SUITE")"
w_closed="$(ln_of '^wait_for "act D: the cycle closed clean' "$SUITE")"
w_stop="$(ln_of '^maint_watch_stop$' "$SUITE")"
w_la="$(ln_of '^D_LEADER_AFTER="\$\(leader_term ' "$SUITE")"
w_held="$(ln_of '^  leader_held "\$D_LEADER_BEFORE" "\$D_LEADER_AFTER"$' "$SUITE")"
w_last="$(ln_of '^assert "act D: the pending list was observed with the Raft leader LAST \(followers first\)" \\$' "$SUITE")"
w_order=1
for w_pair in "$w_lb $w_start" "$w_start $w_writes" "$w_writes $w_thr" "$w_thr $w_closed" \
              "$w_closed $w_stop" "$w_stop $w_la" "$w_la $w_held" "$w_held $w_last"; do
  set -- $w_pair
  if [ "$#" != 2 ] || [ "$1" -ge "$2" ]; then w_order=0; fi
done
set --
if [ "$w_order" = 1 ]; then ok
else bad "act D: leader read -> watch start -> fragmentation writes -> threshold wait -> cycle closed -> watch stop -> leader re-read -> leader held -> leader last (lines: ${w_lb:-none} ${w_start:-none} ${w_writes:-none} ${w_thr:-none} ${w_closed:-none} ${w_stop:-none} ${w_la:-none} ${w_held:-none} ${w_last:-none})"; fi
w_body="$(sed -n '/^maint_watch_start() {/,/^}/p' "$SUITE")"
if grep -qF 'kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$MAIN" --watch -o json' <<< "$w_body"; then ok
else bad "act D: maint_watch_start watches the quorum object with kubectl get --watch -o json"; fi
if grep -qF "q_field \"\$MAIN\" '{.status.maintenance.pendingMembers" "$SUITE" || grep -q 'leader_name' "$SUITE"; then
  bad "act D: the polling sampler (q_field pendingMembers + leader_name per sample) is gone"
else ok; fi

# === 13. acts E-G: an absence read never reads a failed read as absence ========
# Each "nothing there" check of acts E-G was an inline `[ -z "$(kubectl ...)" ]`
# or `! kubectl ... | grep -q`: an API, RBAC or connection error (empty
# stdout) passed as the absence it asserts. The stub lists claims and volumes
# as kubectl does (rows on stdout; "No resources found" on stderr, exit 0).
expect_ok "act F: no_claims_in never reads a failed read as claims gone" '
  source "${KSTATE%/*}/watch-env.sh"
  KERR="apiserver down"
  clean_false no_claims_in dp1 fleet-ns-cap
'
expect_ok "act F: no_claims_in sees a claim still in the namespace" '
  source "${KSTATE%/*}/watch-env.sh"
  kput pvc "fleet-ns-cap/tuning-cap-dp1-data" pvc-uid-1
  clean_false no_claims_in dp1 fleet-ns-cap
'
expect_ok "act F: no_claims_in passes when only other namespaces hold claims (a name-prefix sibling included) or none remain" '
  source "${KSTATE%/*}/watch-env.sh"
  no_claims_in dp1 fleet-ns-cap
  kput pvc "fleet-ns-cap2/x-data" pvc-uid-2
  kput pvc "other-ns/y-data" pvc-uid-3
  no_claims_in dp1 fleet-ns-cap
'
expect_log "the claims read is kubectl get pvc -A --no-headers on the plane" '^CALL --context kind-dp1 get pvc -A --no-headers$'
expect_ok "teardown: no_claims_on never reads a failed read as no claims, and sees one claim" '
  source "${KSTATE%/*}/watch-env.sh"
  ( KERR="apiserver down"; clean_false no_claims_on dp1 ) || exit 3
  no_claims_on dp1
  kput pvc "some-ns/z-data" pvc-uid-4
  clean_false no_claims_on dp1
'
expect_ok "teardown: no_volumes_on never reads a failed read as no volumes, and sees one volume" '
  source "${KSTATE%/*}/watch-env.sh"
  ( KERR="apiserver down"; clean_false no_volumes_on dp1 ) || exit 3
  no_volumes_on dp1
  kput pv pv-one pv-uid-1
  clean_false no_volumes_on dp1
'
expect_ok "act E: q_field_empty never reads a failed read (or a missing quorum) as empty" '
  source "${KSTATE%/*}/watch-env.sh"
  clean_false q_field_empty "$LEGACY" "{.status.tuning.appliedConfig.backendQuota}"
  kput etcdcluster "$LEGACY" uid-legacy
  ( KERR="apiserver down"; clean_false q_field_empty "$LEGACY" "{.status.tuning.appliedConfig.backendQuota}" ) || exit 3
  q_field_empty "$LEGACY" "{.status.tuning.appliedConfig.backendQuota}"
  KJSONPATH_OUT=8Gi
  clean_false q_field_empty "$LEGACY" "{.status.tuning.appliedConfig.backendQuota}"
'
expect_ok "act E: member_field_empty never reads a failed read as no effective configuration" '
  source "${KSTATE%/*}/watch-env.sh"
  kput member tuning-legacy-dp1 uid-m1
  ( KERR="apiserver down"; clean_false member_field_empty dp1 fleet-ns-legacy tuning-legacy-dp1 "{.spec.effectiveConfig}" ) || exit 3
  member_field_empty dp1 fleet-ns-legacy tuning-legacy-dp1 "{.spec.effectiveConfig}"
  KJSONPATH_OUT="{\"backendQuotaBytes\":1}"
  clean_false member_field_empty dp1 fleet-ns-legacy tuning-legacy-dp1 "{.spec.effectiveConfig}"
'
expect_ok "act E: pod_lacks_arg needs READABLE args — a failed read or a pod without the etcd container never lacks a flag" '
  source "${KSTATE%/*}/watch-env.sh"
  kput pod tuning-legacy-dp1 uid-p1
  ( KERR="apiserver down"; clean_false pod_lacks_arg dp1 fleet-ns-legacy tuning-legacy-dp1 --quota-backend-bytes ) || exit 3
  clean_false pod_lacks_arg dp1 fleet-ns-legacy tuning-legacy-dp1 --quota-backend-bytes
  KJSONPATH_OUT="[\"--name=tuning-legacy-dp1\",\"--data-dir=/var/lib/etcd\"]"
  pod_lacks_arg dp1 fleet-ns-legacy tuning-legacy-dp1 --quota-backend-bytes
  KJSONPATH_OUT="[\"--name=tuning-legacy-dp1\",\"--quota-backend-bytes=2147483648\"]"
  clean_false pod_lacks_arg dp1 fleet-ns-legacy tuning-legacy-dp1 --quota-backend-bytes
'
expect_ok "act E3: updating_reason_none_of never reads a failed read as never refused, and catches either capacity refusal" '
  source "${KSTATE%/*}/watch-env.sh"
  kput etcdcluster "$LEGACY" uid-legacy
  ( KERR="apiserver down"; clean_false updating_reason_none_of "$LEGACY" InsufficientCapacity CapacityUnverified ) || exit 3
  updating_reason_none_of "$LEGACY" InsufficientCapacity CapacityUnverified
  KJSONPATH_OUT=InsufficientCapacity
  clean_false updating_reason_none_of "$LEGACY" InsufficientCapacity CapacityUnverified
  KJSONPATH_OUT=CapacityUnverified
  clean_false updating_reason_none_of "$LEGACY" InsufficientCapacity CapacityUnverified
'
expect_ok "acts E4/F: same_identity never passes an empty or incomplete snapshot as unchanged" '
  source "${KSTATE%/*}/watch-env.sh"
  s="$(printf "a u1 p1\nb u2 p2\nc u3 p3")"
  same_identity "$s" "$s"
  clean_false same_identity "" ""
  clean_false same_identity "$(printf "a u1 p1\nb u2\nc u3 p3")" "$(printf "a u1 p1\nb u2\nc u3 p3")"
  clean_false same_identity "$s" "$(printf "a u1 p1\nb u2 p9\nc u3 p3")"
'
# Static: no inline absence read is left in acts E-G and the teardown (code
# lines only; the helpers' own comments name the old shapes).
e_code="$(awk '/^# Act E: legacy opt-in/ { on = 1 } on && !/^[[:space:]]*#/' "$SUITE")"
if [ -z "$e_code" ]; then
  bad "acts E-G not found in $SUITE (the 'Act E: legacy opt-in' banner)"
elif grep -qE '\[ -z \\"\\\$\(kubectl|! kubectl|test "\$[A-Z4]+_SNAP" = ' <<< "$e_code"; then
  bad "acts E-G still carry an inline absence read (a failed read passes as absence): $(grep -nE '\[ -z \\"\\\$\(kubectl|! kubectl|test "\$[A-Z4]+_SNAP" = ' <<< "$e_code" | head -n 3 | tr '\n' ' ' || true)"
else ok; fi

# === 14. act D's DefragStarted wait: THIS quorum object's events, by UID ========
# A rerun founds the quorum under the same name, and the API server keeps
# events for an hour. The live failure: the previous run's DefragStarted
# event was still listed by name when the count before the cycle was read
# (before=1); it expired as the new cycle's own arrived, so a by-name count
# stayed at 1 and "more than before" never came. The shipped block — from
# its UID read (or the count before it) through the whole "defragmented a
# voter" wait — is driven with the suite's own helpers and budget against
# an executable kubectl stub on PATH (the wait's predicate may run in a
# child shell). The stub's event store is time-stepped: each events list
# reads the next phase (the last one repeats), each line "<event>
# <involvedObject.name> <involvedObject.uid> <reason>", ERR failing that
# read, and it honours the field selector as the API server does (a field it
# does not model fails loudly). The driver's wait_for tries the predicate
# four times back to back; a miss fails exactly as lib.sh's does.
EVD="$WORK/events"
mkdir -p "$EVD/bin"
# The three statements, in the suite's order, each with its continuation
# lines: the UID read, the count before the cycle and the wait (the act
# reads its baselines at its start, long before the wait; what runs in
# between is driven in section 15).
awk '/^D_(MAIN_UID|EVENTS_BEFORE)=/ || /^wait_for "act D: the check cycle defragmented a voter/ { f = 1 }
     f { print; if (!/\\$/) f = 0 }' "$SUITE" > "$EVD/block.sh"
if ! grep -qF 'wait_for "act D: the check cycle defragmented a voter (a NEW DefragStarted event, $MAIN)"' "$EVD/block.sh" ||
   ! grep -q '^D_EVENTS_BEFORE=' "$EVD/block.sh"; then
  printf 'tuning-safety-test: act D from its DefragStarted count through its wait not found in %s\n' "$SUITE" >&2
  exit 1
fi
grep -E '^MAINT_CHECK_BUDGET_S=' "$SUITE" > "$EVD/budget.sh" || true
# Extracted softly: a helper the suite does not ship is simply absent, and a
# block that calls it fails its own cases (command not found under set -e).
: > "$EVD/fns.sh"
for fn in quorum_uid defrag_started_count defrag_started_since; do
  if grep -q "^${fn}() {" "$SUITE"; then sed -n "/^${fn}() {/,/^}/p" "$SUITE" >> "$EVD/fns.sh"; fi
done
cat > "$EVD/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# The act D events stub: the quorum's uid read and the events list, nothing
# else. One log line per call in $EV_LOG.
printf 'CALL %s\n' "$*" >> "$EV_LOG"
fmt="" sel="" pos=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --context|-n) shift 2;;
    -o) fmt="$2"; shift 2;;
    --field-selector) sel="$2"; shift 2;;
    -*) printf 'error: unsupported flag (stub): %s\n' "$1" >&2; exit 3;;
    *) pos+=("$1"); shift;;
  esac
done
case "${pos[0]:-} ${pos[1]:-}" in
  "get etcdcluster")
    if [ "${#pos[@]}" != 3 ] || [ "$fmt" != 'jsonpath={.metadata.uid}' ]; then
      printf 'error: unsupported read (stub): %s\n' "${pos[*]} -o $fmt" >&2; exit 3
    fi
    if [ -z "$EV_OBJ_UID" ] || [ "${pos[2]}" != tuning-main ]; then
      printf 'Error from server (NotFound): etcdclusters.etcd-multicluster.managed.openshift.io "%s" not found\n' "${pos[2]}" >&2
      exit 1
    fi
    printf '%s' "$EV_OBJ_UID"
    exit 0;;
  "get events")
    if [ "${#pos[@]}" != 2 ] || [ "$fmt" != name ] || [ -z "$sel" ]; then
      printf 'error: unsupported events read (stub): -o %s --field-selector %s\n' "$fmt" "$sel" >&2; exit 3
    fi
    n="$(cat "$EV_DIR/phase")"
    printf '%s\n' "$((n + 1))" > "$EV_DIR/phase"
    while [ ! -e "$EV_DIR/events.$n" ] && [ "$n" -gt 0 ]; do n=$((n - 1)); done
    f="$EV_DIR/events.$n"
    if [ "$(cat "$f")" = ERR ]; then
      echo 'Error from server (InternalError): the events list failed (injected)' >&2; exit 1
    fi
    IFS=, read -ra terms <<< "$sel"
    hits=0
    while read -r ev iname iuid reason; do
      [ -n "$ev" ] || continue
      match=1
      for t in "${terms[@]}"; do
        case "$t" in
          involvedObject.name=*) [ "${t#*=}" = "$iname" ] || match=0;;
          involvedObject.uid=*) [ "${t#*=}" = "$iuid" ] || match=0;;
          reason=*) [ "${t#*=}" = "$reason" ] || match=0;;
          *) printf 'error: unsupported field selector (stub): %s\n' "$t" >&2; exit 3;;
        esac
      done
      if [ "$match" = 1 ]; then printf 'event/%s\n' "$ev"; hits=$((hits + 1)); fi
    done < "$f"
    if [ "$hits" = 0 ]; then echo 'No resources found in etcd-multicluster namespace.' >&2; fi
    exit 0;;
esac
printf 'error: unsupported verb (stub): kubectl %s\n' "$*" >&2
exit 3
STUB
chmod +x "$EVD/bin/kubectl"
cat > "$EVD/wait_for.sh" <<'WF'
wait_for() {
  local d="$1" t="$2" try; shift 2
  printf 'WAIT %s %s\n' "$t" "$d" >> "$EV_LOG"
  for try in 1 2 3 4; do
    if "$@" >/dev/null 2>&1; then printf 'WAIT-MET %s\n' "$try" >> "$EV_LOG"; return 0; fi
  done
  fail "timed out after ${t}s waiting for: $d"
}
WF
EV_RC=0; EV_OUT=""; EV_LOG=""
# run_events <tag> <live-uid|""> <phase>... — act D's shipped events block;
# this run's create response registered uid-this-run for tuning-main, the
# live object answers <live-uid> ("" = not found), and the Nth events list
# sees <phase N> (printf %b: "\n"-separated event lines, "" none, ERR).
# The tag's directory is recreated empty, so a run never reads another's
# events.N or phase.
run_events() {
  local tag="$1" live="$2" i=0 d ph
  shift 2
  d="$EVD/$tag"
  rm -rf -- "$d"
  mkdir -p "$d"
  EV_LOG="$d/calls.log"
  : > "$EV_LOG"
  printf '0\n' > "$d/phase"
  for ph in "$@"; do printf '%b' "$ph" > "$d/events.$i"; i=$((i + 1)); done
  {
    printf 'set -euo pipefail\n'
    printf 'export EV_LOG=%q EV_DIR=%q EV_OBJ_UID=%q\n' "$EV_LOG" "$d" "$live"
    printf 'PATH=%q:"$PATH"\n' "$EVD/bin"
    printf 'log() { printf "[tuning] %%s\\n" "$*" >&2; }\n'
    printf 'fail() { printf "[tuning] FAIL: %%s\\n" "$*" >&2; exit 1; }\n'
    printf 'MGMT=kind-mgmt\nQUORUM_NAMESPACE=etcd-multicluster\nMAIN=tuning-main\n'
    printf 'declare -A OWNED=([etcdcluster/tuning-main]=uid-this-run)\n'
    printf 'D_BEFORE_SIZES="184799232 182693888 179552256"\n'
    cat "$EVD/budget.sh" "$EVD/fns.sh" "$EVD/wait_for.sh" "$EVD/block.sh"
    printf 'echo ACT-D-DEFRAG-SEEN\n'
  } > "$d/driver.sh"
  EV_RC=0
  EV_OUT="$(bash "$d/driver.sh" 2>&1)" || EV_RC=$?
}
ev_check() { # ev_check <desc> <command...>
  local desc="$1"; shift
  if "$@"; then ok; else bad "$desc (rc $EV_RC; $(tail -n1 <<< "$EV_OUT" || true))"; fi
}
EV_OLD='ev-old tuning-main uid-old-run DefragStarted\n'
EV_NEW='ev-new tuning-main uid-this-run DefragStarted\n'
EV_SEL='--field-selector involvedObject.uid=uid-this-run,involvedObject.name=tuning-main,reason=DefragStarted -o name'

run_events stale-expires uid-this-run "$EV_OLD" "" "$EV_NEW"
ev_check "act D: the DefragStarted wait passes when an earlier same-name quorum's event expires mid-wait as this object's own arrives (a by-name count stays at 1, never more than before)" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-DEFRAG-SEEN <<< "$2" && grep -q "^WAIT-MET " "$3"' _ "$EV_RC" "$EV_OUT" "$EV_LOG"
ev_check "act D: the DefragStarted wait keeps its text and its 1500 s budget" \
  grep -qxF 'WAIT 1500 act D: the check cycle defragmented a voter (a NEW DefragStarted event, tuning-main)' "$EV_LOG"
ev_check "act D: every DefragStarted read is scoped to the object's UID (and its name, reason DefragStarted)" \
  bash -c 'n="$(grep -c " get events " "$1" || true)"; [ "$n" -ge 2 ] && [ "$(grep -cF -- " get events $2" "$1" || true)" = "$n" ]' _ "$EV_LOG" "$EV_SEL"

run_events stale-stays uid-this-run "$EV_OLD" "${EV_OLD}${EV_NEW}"
ev_check "control: with an earlier same-name quorum's event still listed, this object's new event still meets the wait" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-DEFRAG-SEEN <<< "$2"' _ "$EV_RC" "$EV_OUT"

run_events stale-only uid-this-run "" "$EV_OLD"
ev_check "act D: an earlier same-name quorum's event alone never meets the wait (it times out)" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-DEFRAG-SEEN <<< "$2" && grep -qF "timed out after 1500s waiting for: act D: the check cycle defragmented a voter" <<< "$2"' _ "$EV_RC" "$EV_OUT"

run_events before-unreadable uid-this-run ERR "$EV_OLD"
ev_check "act D: a failed DefragStarted read before the cycle fails the act — never a count of 0 that a stale event then exceeds" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-DEFRAG-SEEN <<< "$2" && ! grep -q "^WAIT " "$3"' _ "$EV_RC" "$EV_OUT" "$EV_LOG"

run_events uid-unreadable "" "" "$EV_NEW"
ev_check "act D: an unreadable quorum UID fails the act before any event is counted (never a by-name count)" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-DEFRAG-SEEN <<< "$2" && ! grep -q "^WAIT " "$3" && ! grep -q " get events " "$3" && grep -qF "act D: cannot read the UID of tuning-main" <<< "$2"' \
  _ "$EV_RC" "$EV_OUT" "$EV_LOG"

run_events uid-foreign uid-foreign-object "" 'ev-new tuning-main uid-foreign-object DefragStarted\n'
ev_check "act D: a live UID other than the one this run's create response registered fails the act before any event is counted" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-DEFRAG-SEEN <<< "$2" && ! grep -q "^WAIT " "$3" && ! grep -q " get events " "$3"' _ "$EV_RC" "$EV_OUT" "$EV_LOG"

# Static: the suite lists events in ONE place, defrag_started_count, scoped
# to the object's UID; no by-name-only events read is left in any act.
ev_get="$(grep -c 'get events' "$SUITE" || true)"
ev_name="$(grep -c 'involvedObject\.name=' "$SUITE" || true)"
ev_scoped="$(grep -cF -- '--field-selector "involvedObject.uid=$1,involvedObject.name=$MAIN,reason=DefragStarted"' "$SUITE" || true)"
if [ "$ev_get" = 1 ] && [ "$ev_name" = 1 ] && [ "$ev_scoped" = 1 ]; then ok
else bad "the kind suite reads events only through defrag_started_count, scoped to the object's UID (get events: $ev_get, involvedObject.name selectors: $ev_name, UID-scoped: $ev_scoped)"; fi

# === 15. act D's measurements (the Astra review) ================================
# --- act D through the reclaim wait, wherever the cadence tick lands ----------
# The cadence tick can land anywhere: at the compaction-commit write (the
# quorum turns eligible and a cycle can finish before the first threshold
# poll), or just after the threshold poll (before the baselines the act
# compared against were read). The act's own UID and DefragStarted reads
# (wherever the suite reads them), then its block from the fragmentation
# writes through the whole reclaim wait, are driven with the suite's own
# helpers and budgets against the stub's backend model and an executable
# kubectl stub whose events poll is the cadence tick.
CYC="$WORK/actd-cycle"
mkdir -p "$CYC/bin"
awk '/^D_(MAIN_UID|EVENTS_BEFORE)=/ { f = 1 } f { print; if (!/\\$/) f = 0 }' "$SUITE" > "$CYC/prelude.sh"
awk '/^log "act D: writing / { f = 1 }
     f { print }
     f && /^wait_for "act D: every voter reclaimed/ { w = 1 }
     w && !/\\$/ { exit }' "$SUITE" > "$CYC/block.sh"
if ! grep -q '^D_MAIN_UID=' "$CYC/prelude.sh" || ! grep -q '^D_EVENTS_BEFORE=' "$CYC/prelude.sh" ||
   ! grep -qF 'compact "$FRAG_REV"' "$CYC/block.sh" || ! grep -q '^D_BEFORE_SIZES=' "$CYC/block.sh" ||
   ! grep -qF 'wait_for "act D: every voter reclaimed' "$CYC/block.sh"; then
  printf 'tuning-safety-test: act D from its writes through its reclaim wait not found in %s\n' "$SUITE" >&2
  exit 1
fi
grep -E '^MAINT_(CHECK|CYCLE)_BUDGET_S=' "$SUITE" > "$CYC/budget.sh" || true
cat > "$CYC/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# The act D cycle stub: the quorum's uid read and the DefragStarted events
# poll (the cadence tick of the etcdctl stub's model), nothing else.
printf 'KCALL %s\n' "$*" >> "$ACTD_LOG"
case " $* " in
  *" get etcdcluster tuning-main -o jsonpath={.metadata.uid} "*) printf 'uid-this-run'; exit 0;;
  *" get events "*" -o name "*)
    n="$(etcdctl __tick)" || exit 1
    i=0
    while [ "$i" -lt "$n" ]; do printf 'event/ev-%s\n' "$i"; i=$((i + 1)); done
    exit 0;;
esac
printf 'error: unsupported (stub): kubectl %s\n' "$*" >&2
exit 3
STUB
chmod +x "$CYC/bin/kubectl"
# run_actd_cycle <tag> <commit|after-threshold|cadence> [scale] [skip] [rows]
run_actd_cycle() {
  local tag="cyc-$1"
  ACTD_LOG="$ACTD/calls-$tag.log"
  : > "$ACTD_LOG"
  rm -f "$ACTD/state-$tag.cycle" "$ACTD/state-$tag.events" "$ACTD/state-$tag.ticks"
  printf '%s\n' "$ACTD_STATE0" > "$ACTD/state-$tag"
  {
    printf 'set -euo pipefail\n'
    printf 'export ACTD_LOG=%q ACTD_DIR=%q ACTD_FAIL_AT="" ACTD_STATE=%q ACTD_CYCLE=%q ACTD_SCALE=%q ACTD_SKIP=%q ACTD_ROWS=%q\n' \
      "$ACTD_LOG" "$ACTD" "$ACTD/state-$tag" "$2" "${3:-1 1 1}" "${4:-0}" "${5:-3}"
    printf 'PATH=%q:%q:"$PATH"\n' "$CYC/bin" "$ACTD/bin"
    printf 'log() { printf "[tuning] %%s\\n" "$*" >&2; }\n'
    printf 'fail() { printf "[tuning] FAIL: %%s\\n" "$*" >&2; exit 1; }\n'
    printf 'MEMBER_COUNT=3\nMGMT=kind-mgmt\nQUORUM_NAMESPACE=etcd-multicluster\nMAIN=tuning-main\n'
    printf 'declare -A OWNED=([etcdcluster/tuning-main]=uid-this-run)\n'
    cat "$ACTD/etcd_client.sh" "$ACTD/frag.sh" "$CYC/budget.sh" "$ACTD/thresholds.sh" "$ACTD/voters.sh" "$ACTD/wait_for.sh"
    printf 'MAIN_CERT=/certs\nmain_eps() { printf "https://10.0.0.1:2379 https://10.0.0.2:2379"; }\n'
    cat "$CYC/prelude.sh" "$CYC/block.sh"
    printf 'echo ACT-D-RECLAIMED\n'
  } > "$ACTD/driver-$tag.sh"
  ACTD_RC=0
  ACTD_OUT="$(bash "$ACTD/driver-$tag.sh" 2>&1)" || ACTD_RC=$?
}

run_actd_cycle cadence cadence
actd_check "control: a cycle the cadence tick lands after the threshold wait is seen and every voter reclaimed" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-RECLAIMED <<< "$2" && grep -q "^CYCLE cadence" "$3"' _ "$ACTD_RC" "$ACTD_OUT" "$ACTD_LOG"
run_actd_cycle commit commit
actd_check "act D: a cycle the tick lands AT the compaction-commit write (finished before the first threshold poll) still meets the threshold wait, the DefragStarted wait and the reclaim wait — never a 300 s timeout" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-RECLAIMED <<< "$2" && grep -q "^CYCLE commit" "$3"' _ "$ACTD_RC" "$ACTD_OUT" "$ACTD_LOG"
actd_check "act D: ...and the threshold wait keeps its 300 s budget and its text" \
  grep -qxF 'WAIT 300 act D: every voter past BOTH thresholds (>=100MiB on disk, >=45% fragmented)' "$ACTD_LOG"
run_actd_cycle after-threshold after-threshold
actd_check "act D: a cycle the tick lands right after the threshold poll is counted as NEW (its event is never absorbed into the baseline) and reclaim is judged against the fragmented sizes (never post-reclaim ones)" \
  bash -c '[ "$1" -eq 0 ] && grep -qx ACT-D-RECLAIMED <<< "$2" && grep -q "^CYCLE after-threshold" "$3"' _ "$ACTD_RC" "$ACTD_OUT" "$ACTD_LOG"
run_actd_cycle skew cadence "3 1 1" 2
actd_check "act D: a voter the cycle never defragmented fails the reclaim wait, even when the sorted sizes pair up as halved (voter 1 was three times larger)" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-RECLAIMED <<< "$2" && grep -qF "timed out after 900s waiting for: act D: every voter reclaimed" <<< "$2"' _ "$ACTD_RC" "$ACTD_OUT"
run_actd_cycle lost-voter cadence "1 1 1" 0 2
actd_check "act D: a status read answering for 2 of the 3 voters fails the act at the fragmented baseline, before the compaction — never \"every voter\"" \
  bash -c '[ "$1" -ne 0 ] && ! grep -qx ACT-D-RECLAIMED <<< "$2" && ! grep -q "^COMPACT " "$3"' _ "$ACTD_RC" "$ACTD_OUT" "$ACTD_LOG"
# Static: every baseline is read before anything can make the quorum
# eligible — the UID and the DefragStarted count at the act's start, the
# leader and the established watch before the first fragmentation write.
b_uid="$(ln_of '^D_MAIN_UID="\$\(quorum_uid ' "$SUITE")"
b_ev="$(ln_of '^D_EVENTS_BEFORE="\$\(defrag_started_count ' "$SUITE")"
b_lb="$(ln_of '^D_LEADER_BEFORE="\$\(leader_term ' "$SUITE")"
b_start="$(ln_of '^maint_watch_start ' "$SUITE")"
b_live="$(ln_of '^wait_for "act D: the quorum watch is established \(its first object observed\)" 180 maint_watch_live$' "$SUITE")"
b_writes="$(ln_of '^log "act D: writing ' "$SUITE")"
b_order=1
for b_pair in "$b_uid $b_ev" "$b_ev $b_lb" "$b_lb $b_start" "$b_start $b_live" "$b_live $b_writes"; do
  set -- $b_pair
  if [ "$#" != 2 ] || [ "$1" -ge "$2" ]; then b_order=0; fi
done
set --
if [ "$b_order" = 1 ]; then ok
else bad "act D: UID read -> DefragStarted count -> leader read -> watch start -> watch established (180 s) -> fragmentation writes (lines: ${b_uid:-none} ${b_ev:-none} ${b_lb:-none} ${b_start:-none} ${b_live:-none} ${b_writes:-none})"; fi

# --- act D's per-voter reads: exactly the expected voters, by member ID -----------
# esv <id:dbSize:dbSizeInUse>... — `endpoint status -w json` rows keyed by
# member ID; a "-" dbSizeInUse omits the field.
esv() {
  local t out="" id s u inuse
  for t in "$@"; do
    IFS=: read -r id s u <<< "$t"
    inuse=""
    if [ "$u" != - ]; then inuse=",\"dbSizeInUse\":$u"; fi
    out+="${out:+,}{\"Endpoint\":\"https://10.0.0.$id:2379\",\"Status\":{\"header\":{\"member_id\":$id,\"revision\":9},\"version\":\"3.6.16\",\"dbSize\":$s,\"leader\":1,\"raftTerm\":2$inuse}}"
  done
  printf '[%s]' "$out"
}
expect_ok "control: all_past_thresholds passes three identified voters past both thresholds" "
  source \"\${KSTATE%/*}/watch-env.sh\"
  KES='$(esv 1:180000000:50000000 2:181000000:50000000 3:182000000:50000000)'
  all_past_thresholds /certs ep1,ep2,ep3
"
expect_ok "act D: all_past_thresholds fails ZERO rows (never \"every voter\")" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="[]"
  clean_false all_past_thresholds /certs ep1,ep2,ep3
'
expect_ok "act D: all_past_thresholds fails 2 of the 3 voters" "
  source \"\${KSTATE%/*}/watch-env.sh\"
  KES='$(esv 1:180000000:50000000 2:181000000:50000000)'
  clean_false all_past_thresholds /certs ep1,ep2,ep3
"
expect_ok "act D: all_past_thresholds fails three rows from two voters (a duplicated member ID)" "
  source \"\${KSTATE%/*}/watch-env.sh\"
  KES='$(esv 1:180000000:50000000 1:180000000:50000000 2:181000000:50000000)'
  clean_false all_past_thresholds /certs ep1,ep2,ep3
"
expect_ok "act D: all_past_thresholds fails a failed status read (never zero rows that pass)" '
  source "${KSTATE%/*}/watch-env.sh"
  KERR="etcd unreachable"
  clean_false all_past_thresholds /certs ep1,ep2,ep3
'
expect_ok "control: all_past_thresholds fails a voter without dbSizeInUse, and a voter under 45% fragmented" "
  source \"\${KSTATE%/*}/watch-env.sh\"
  KES='$(esv 1:180000000:- 2:181000000:50000000 3:182000000:50000000)'
  clean_false all_past_thresholds /certs ep1,ep2,ep3
  KES='$(esv 1:180000000:50000000 2:181000000:150000000 3:182000000:50000000)'
  clean_false all_past_thresholds /certs ep1,ep2,ep3
"
expect_ok "act D: voter_sizes_json keys every size by member ID, sorted by ID whatever the row order" "
  source \"\${KSTATE%/*}/watch-env.sh\"
  [ \"\$(voter_sizes_json '$(esv 3:300:1 1:100:1 2:200:1)' 3)\" = '1=100 2=200 3=300' ]
"
expect_ok "act D: voters_reclaimed_ok passes every voter halved against its OWN before" '
  source "${KSTATE%/*}/watch-env.sh"
  voters_reclaimed_ok "1=180 2=170 3=160" "1=80 2=80 3=70" 3
'
expect_ok "act D: voters_reclaimed_ok fails a voter never reclaimed though the sorted sizes pair up as halved" '
  source "${KSTATE%/*}/watch-env.sh"
  clean_false voters_reclaimed_ok "1=300 2=100 3=100" "1=10 2=100 3=10" 3
  clean_false voters_reclaimed_ok "1=180 2=170 3=160" "1=80 2=90 3=70" 3
'
expect_ok "act D: voters_reclaimed_ok fails a lost, swapped-in, duplicated or unreadable voter, and an empty read" '
  source "${KSTATE%/*}/watch-env.sh"
  clean_false voters_reclaimed_ok "1=180 2=170 3=160" "1=80 2=80" 3
  clean_false voters_reclaimed_ok "1=180 2=170 3=160" "1=80 2=80 4=70" 3
  clean_false voters_reclaimed_ok "1=180 2=170 3=160" "1=80 1=80 2=70" 3
  clean_false voters_reclaimed_ok "1=180 2=170 3=160" "1=80 2=null 3=70" 3
  clean_false voters_reclaimed_ok "1=180 2=170" "1=80 2=80" 3
  clean_false voters_reclaimed_ok "" "" 3
'
if grep -qF 'act D: real reclaim — every endpoint'"'"'s dbSize halved (was: ' "$SUITE"; then ok
else bad "act D: the real-reclaim assertion keeps its text"; fi

# --- act D's watch: proven established, and still running when the cycle closed --
expect_ok "act D: the watch reader marks the watch established at its first object and its end at EOF (the samples unchanged)" '
  source "${KSTATE%/*}/watch-env.sh"
  f="$KSTATE.samples"; : > "$f"; m="$KSTATE.live"
  maint_watch_reader "$f" m3 "$m" < "$W_DIR/cycle.json"
  [ -e "$m" ] || exit 3
  [ -e "$m.eof" ] || exit 4
  same_bytes "$f" "$W_DIR/cycle.want"
'
expect_ok "act D: a watch that never printed an object is never marked established" '
  source "${KSTATE%/*}/watch-env.sh"
  f="$KSTATE.samples"; : > "$f"; m="$KSTATE.live"
  maint_watch_reader "$f" m3 "$m" < "$W_DIR/empty.json"
  [ ! -e "$m" ] || exit 3
  [ -e "$m.eof" ]
'
expect_ok "act D: maint_watch_live is true only once the reader has marked the watch established" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_FIFO_DIR="$KSTATE.wd"; mkdir -p "$MAINT_FIFO_DIR"
  clean_false maint_watch_live
  : > "$MAINT_FIFO_DIR/live"
  maint_watch_live || exit 3
  MAINT_FIFO_DIR=""
  clean_false maint_watch_live
'
expect_ok "act D: a watch established and still running when stopped is complete, and its leader-last samples pass" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; cp "$W_DIR/cycle.want" "$MAINT_SAMPLES"
  MAINT_FIFO_DIR="$KSTATE.wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"
  sleep 30 & MAINT_WATCH_PID=$!; pw=$MAINT_WATCH_PID
  maint_watch_stop 2> "$KSTATE.err"
  [ "$MAINT_WATCH_STATE" = complete ] || exit 3
  if kill -0 "$pw" 2>/dev/null; then exit 4; fi
  if grep -q "already ended" "$KSTATE.err"; then exit 5; fi
  leader_last_trace_ok "$MAINT_SAMPLES"
'
expect_ok "act D: a watch that ended before it was stopped (the reader saw EOF) FAILS the leader-last assertion, however complete its samples" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; cp "$W_DIR/cycle.want" "$MAINT_SAMPLES"
  MAINT_FIFO_DIR="$KSTATE.wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"; : > "$MAINT_FIFO_DIR/live.eof"
  sleep 30 & MAINT_WATCH_PID=$!
  maint_watch_stop 2> "$KSTATE.err"
  [ "$MAINT_WATCH_STATE" = incomplete ] || exit 3
  grep -q "the quorum watch had already ended before it was stopped" "$KSTATE.err" || exit 4
  leader_last_samples_ok "$MAINT_SAMPLES" || exit 5
  clean_false leader_last_trace_ok "$MAINT_SAMPLES"
'
expect_ok "act D: a watch whose process was already gone when stopped FAILS the leader-last assertion, even with one leader-last sample" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; printf "m3;m1,m3\n" > "$MAINT_SAMPLES"
  MAINT_FIFO_DIR="$KSTATE.wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"
  true & pw=$!; wait "$pw"; MAINT_WATCH_PID=$pw
  maint_watch_stop 2>/dev/null
  [ "$MAINT_WATCH_STATE" = incomplete ] || exit 3
  clean_false leader_last_trace_ok "$MAINT_SAMPLES"
'
expect_ok "act D: a watch never established (no first object) FAILS the leader-last assertion" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; cp "$W_DIR/cycle.want" "$MAINT_SAMPLES"
  MAINT_FIFO_DIR="$KSTATE.wd"; mkdir -p "$MAINT_FIFO_DIR"
  sleep 30 & MAINT_WATCH_PID=$!
  maint_watch_stop 2>/dev/null
  [ "$MAINT_WATCH_STATE" = incomplete ] || exit 3
  clean_false leader_last_trace_ok "$MAINT_SAMPLES"
'
expect_ok "act D: maint_watch_stop records the watch's exit status and its stderr in the evidence log" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; : > "$MAINT_SAMPLES"
  MAINT_FIFO_DIR="$KSTATE.wd"; mkdir -p "$MAINT_FIFO_DIR"; : > "$MAINT_FIFO_DIR/live"
  printf "error: unable to decode an event from the watch stream (injected)\n" > "$MAINT_FIFO_DIR/watch.err"
  sleep 30 & MAINT_WATCH_PID=$!
  maint_watch_stop 2> "$KSTATE.err"
  grep -q "the quorum watch exited with status [0-9]" "$KSTATE.err" || exit 3
  grep -q "unable to decode an event from the watch stream" "$KSTATE.err"
'
expect_ok "act D: maint_watch_start keeps the watch's stderr (a watch that fails is logged, never silenced)" '
  source "${KSTATE%/*}/watch-env.sh"
  MAINT_SAMPLES="$KSTATE.samples"; : > "$MAINT_SAMPLES"
  KWATCH_ERR="connection refused (injected)"
  maint_watch_start m3
  wait "$MAINT_WATCH_PID" || true
  grep -q "connection refused (injected)" "$MAINT_FIFO_DIR/watch.err" || exit 3
  maint_watch_stop 2> "$KSTATE.err"
  grep -q "connection refused (injected)" "$KSTATE.err" || exit 4
  [ "$MAINT_WATCH_STATE" = incomplete ]
'
l_trace="$(ln_of '^assert "act D: the pending list was observed with the Raft leader LAST \(followers first\)" \\$' "$SUITE")"
if [ -n "$l_trace" ] && [ "$(sed -n "$((l_trace + 1))p" "$SUITE")" = '  leader_last_trace_ok "$MAINT_SAMPLES"' ]; then ok
else bad "act D: the unchanged leader-last assertion judges leader_last_trace_ok (the watch complete AND the leader last)"; fi

# --- act D's leader: joined to the member list by member ID ------------------------
expect_ok "act D: leader_term joins the leader by member ID even when the member list's URLs differ textually from the status Endpoint" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="$W_KES"
  KML="{\"members\":[{\"ID\":1,\"name\":\"tuning-main-dp1\",\"clientURLs\":[\"https://tuning-main-dp1.example.invalid:2379/\"]},{\"ID\":2,\"name\":\"tuning-main-dp2\",\"clientURLs\":[\"https://tuning-main-dp2.example.invalid:2379/\"]},{\"ID\":3,\"name\":\"tuning-main-dp3\",\"clientURLs\":[\"https://tuning-main-dp3.example.invalid:2379/\"]}]}"
  [ "$(leader_term /certs ep1,ep2,ep3)" = "tuning-main-dp1 2" ]
'
expect_ok "act D: leader_term fails two endpoints each reporting itself the leader (never the first one's word)" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="$(printf "%s" "$W_KES" | jq -c ".[1].Status.leader = 2")"; KML="$W_KML"
  clean_false leader_term /certs ep1,ep2,ep3
'
expect_ok "act D: leader_term fails a leader whose member ID the member list does not name (a URL match is never enough)" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="$W_KES"; KML="$(printf "%s" "$W_KML" | jq -c ".members |= map(.ID += 3)")"
  clean_false leader_term /certs ep1,ep2,ep3
'
expect_ok "control: leader_term fails an unreadable member list" '
  source "${KSTATE%/*}/watch-env.sh"
  KES="$W_KES"; KML="Error: context deadline exceeded"
  clean_false leader_term /certs ep1,ep2,ep3
'

# === 16. C1's fieldValidation=Ignore witness: a dry run that reaches admission ===
# Two live EKS failures. With the read object's resourceVersion, a controller
# write between the read and the PUT was answered 409 Conflict before
# admission ran (fcfe0a9). Without it, the API server answered 422 Invalid
# (metadata.resourceVersion must be specified for an update; a custom
# resource never takes an unconditional update) — also before admission
# (35c1c4e). Either way the field was never judged. The shipped block — from
# its first line through the witness (and its cleanup, where it has one) —
# is driven with the suite's own `rejected` against an executable kubectl
# stub on PATH that answers as that API server did:
#   - a PUT without metadata.resourceVersion: the live 422 text;
#   - a PUT whose resourceVersion is not the object's current one: the live
#     409 Conflict text;
#   - a PUT carrying the current one reaches admission, whose denial names
#     spec.tuning.tls.curvePreferences (C1_ANSWER=plain: a denial naming no
#     field; C1_ANSWER=invalid: every PUT is a 422 naming another field).
# The stored resourceVersion is bumped right after the first read (the
# controller write) and then held (C1_CHURN=once), bumped after every read
# (always), or never (none). The stub logs every read (GET) and PUT in order
# and keeps the Nth posted object as posted.N.json.
C1D="$WORK/c1"
mkdir -p "$C1D/bin"
# From the block's first line (C1_ATTEMPTS, or the temp file of a suite that
# PUTs once) through the end of the witness's rejected call, plus the temp
# file's cleanup line where one follows.
awk '/^C1_OBJ=/ || /^C1_ATTEMPTS=/ { f = 1 }
     f && /^rejected "C1: the same refusal holds under fieldValidation=Ignore/ { r = 1 }
     f { print }
     r && !/\\$/ { if ((getline nxt) > 0 && nxt ~ /^rm -f "\$C1_OBJ"$/) print nxt; exit }' "$SUITE" > "$C1D/block.sh"
if ! grep -qF 'rejected "C1: the same refusal holds under fieldValidation=Ignore (a real server dry run, never a CLI flag)"' "$C1D/block.sh" ||
   ! grep -qF '?fieldValidation=Ignore&dryRun=All' "$C1D/block.sh"; then
  printf 'tuning-safety-test: the C1 fieldValidation=Ignore witness not found in %s\n' "$SUITE" >&2
  exit 1
fi
# Extracted softly: a suite without `rejected` fails these cases (command not
# found), never the battery.
: > "$C1D/fns.sh"
if grep -q '^rejected() {' "$SUITE"; then sed -n '/^rejected() {/,/^}/p' "$SUITE" >> "$C1D/fns.sh"; fi
cat > "$C1D/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# The C1 stub: the quorum read and the dry-run PUT, answered as the live API
# server answered. "GET <args>" / "PUT <args>" per call in $C1_LOG, in order.
all="$*"
fmt="" raw="" file="" pos=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --context|-n) shift 2;;
    -o) fmt="$2"; shift 2;;
    --raw) raw="$2"; shift 2;;
    -f) file="$2"; shift 2;;
    -*) printf 'error: unsupported flag (stub): %s\n' "$1" >&2; exit 3;;
    *) pos+=("$1"); shift;;
  esac
done
case "${pos[*]}" in
  "get etcdcluster tuning-main")
    if [ "$fmt" != json ]; then printf 'error: unsupported read (stub): -o %s\n' "$fmt" >&2; exit 3; fi
    printf 'GET %s\n' "$all" >> "$C1_LOG"
    cat "$C1_DIR/object.json"
    reads=$(( $(cat "$C1_DIR/reads") + 1 ))
    printf '%s\n' "$reads" > "$C1_DIR/reads"
    if [ "$C1_CHURN" = always ] || { [ "$C1_CHURN" = once ] && [ "$reads" -eq 1 ]; }; then
      jq -c '.metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)' \
        "$C1_DIR/object.json" > "$C1_DIR/object.next"
      mv "$C1_DIR/object.next" "$C1_DIR/object.json"
    fi
    exit 0;;
  replace)
    if [ -z "$raw" ] || [ -z "$file" ]; then printf 'error: unsupported replace (stub): %s\n' "$all" >&2; exit 3; fi
    printf 'PUT %s\n' "$all" >> "$C1_LOG"
    puts=$(( $(cat "$C1_DIR/puts") + 1 ))
    printf '%s\n' "$puts" > "$C1_DIR/puts"
    cp "$file" "$C1_DIR/posted.$puts.json"
    name="${raw%%\?*}"; name="${name##*/}"
    if [ "$C1_ANSWER" = invalid ]; then
      printf 'The etcdclusters "%s" is invalid: spec.members: Invalid value: 3: an injected 422 naming another field\n' "$name" >&2
      exit 1
    fi
    sent="$(jq -r '.metadata.resourceVersion // ""' "$file")"
    cur="$(jq -r '.metadata.resourceVersion' "$C1_DIR/object.json")"
    if [ -z "$sent" ]; then
      printf 'The etcdclusters "%s" is invalid: metadata.resourceVersion: Invalid value: 0: must be specified for an update\n' "$name" >&2
      exit 1
    fi
    if [ "$sent" != "$cur" ]; then
      printf 'Error from server (Conflict): Operation cannot be fulfilled on etcdclusters.etcd-multicluster.managed.openshift.io "%s": the object has been modified; please apply your changes to the latest version and try again\n' "$name" >&2
      exit 1
    fi
    if [ "$C1_ANSWER" = plain ]; then
      echo 'Error from server (InternalError): Internal error occurred: failed calling webhook (injected; it names no field)' >&2
    else
      printf 'The EtcdCluster "%s" is invalid: spec.tuning.tls.curvePreferences: Forbidden: a required TLS group preference cannot be honoured (injected admission denial)\n' "$name" >&2
    fi
    exit 1;;
esac
printf 'error: unsupported verb (stub): kubectl %s\n' "$all" >&2
exit 3
STUB
chmod +x "$C1D/bin/kubectl"
C1_OBJ_JSON='{"apiVersion":"etcd-multicluster.managed.openshift.io/v1alpha1","kind":"EtcdCluster","metadata":{"name":"tuning-main","namespace":"etcd-multicluster","uid":"uid-c1-main","resourceVersion":"4711","generation":3},"spec":{"members":3,"tuning":{"logLevel":"Debug","tls":{"minVersion":"VersionTLS12","cipherSuites":["TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"]}}},"status":{"tuning":{"adoption":"Baseline"}}}'
C1_PATH='/apis/etcd-multicluster.managed.openshift.io/v1alpha1/namespaces/etcd-multicluster/etcdclusters/tuning-main?fieldValidation=Ignore&dryRun=All'
C1_WITNESS='C1: the same refusal holds under fieldValidation=Ignore (a real server dry run, never a CLI flag)'
C1_RC=0; C1_OUT=""; C1_RUN=""
# run_c1 <tag> <none|once|always> <naming|plain|invalid> — the shipped C1
# block against the stub; the tag's directory is recreated empty, so a run
# never reads another's files.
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
    printf 'PATH=%q:"$PATH"\n' "$C1D/bin"
    printf 'log() { printf "[tuning] %%s\\n" "$*" >&2; }\n'
    printf 'fail() { printf "[tuning] FAIL: %%s\\n" "$*" >&2; exit 1; }\n'
    printf 'MGMT=kind-mgmt\nQUORUM_NAMESPACE=etcd-multicluster\nMAIN=tuning-main\nE2E_FAILURES=0\n'
    cat "$C1D/fns.sh" "$C1D/block.sh"
    printf 'echo "C1-DONE failures=$E2E_FAILURES"\n'
  } > "$d/driver.sh"
  C1_RC=0
  C1_OUT="$(bash "$d/driver.sh" 2>&1)" || C1_RC=$?
}
c1_check() { # c1_check <desc> <command...> — never on a run carrying a setup error
  local desc="$1"; shift
  if ! grep -qE 'unbound variable|command not found|syntax error|unsupported .*\(stub\)' <<< "$C1_OUT" && "$@"; then ok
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
c1_passed_after_retry() { # a: one Conflict, then a fresh read whose PUT reached admission — PASS
  [ "$C1_RC" -eq 0 ] && grep -qxF "PASS  $C1_WITNESS" <<< "$C1_OUT" &&
    grep -qx 'C1-DONE failures=0' <<< "$C1_OUT" && ! grep -q 'Conflict' <<< "$C1_OUT" &&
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
    grep -qx 'C1-DONE failures=1' <<< "$C1_OUT" && ! grep -qF "PASS  $C1_WITNESS" <<< "$C1_OUT"
}
c1_exhausted() { # c: a Conflict on every one of the 5 attempts, each from a fresh read — FAIL, naming them
  c1_failed_unnamed && [ "$(c1_calls)" = GPGPGPGPGP ] && c1_puts_queried && c1_posted_this &&
    grep -qF 'all 5 dry-run PUT attempts met a 409 Conflict on tuning-main' <<< "$C1_OUT"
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
if [ "$total" -lt 40 ]; then
  printf 'tuning-safety-test: only %d cases ran — the battery lost cases\n' "$total" >&2
  exit 1
fi
printf 'tuning-safety-test: %d/%d cases pass\n' "$pass" "$total"
[ "$failed" -eq 0 ] || exit 1

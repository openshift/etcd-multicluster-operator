#!/usr/bin/env bash
# Offline OUTER-CHAIN regression for the opt-in EKS tuning word (#15,
# ADR-0057). It runs the REAL chain runner end to end — harness/aws/e2e/
# run.sh's mode gate, its steps, its EXIT trap, its exit file and exit code
# — with the REAL lib.sh and chain-modes.sh, and (for every refusal and
# early-failure scenario) the REAL harness/aws/e2e/tuning.sh, copied into a
# throwaway sandbox whose transport is stubbed:
#   - kubectl is an executable stand-in over a namespaced JSON store with a
#     call log: UID-preconditioned raw DELETEs (Conflict on a mismatch),
#     name-keyed deletes logged as NAMEDELETE (the #39 sweep's form), merge
#     patches refusing a changed metadata.uid, label-selected lists, the
#     sweep's jsonpath template, error injection by regex (KERR_MATCH) and
#     a one-shot hook that lets "another actor" create or replace an object
#     mid-run. Anything it does not model fails LOUDLY (exit 3, logged
#     STUB-UNSUPPORTED) and fails the scenario's readiness.
#   - scripts/lib.sh, scripts/aws/lib.sh, nlb.sh, verify.sh and deploy.sh are
#     stand-ins carrying a synthetic binding (no site.env is read), the real
#     wait_for (extracted verbatim from scripts/lib.sh) and a fake clock
#     (sleep advances it; `date +%s` reads it) so bounded waits run in
#     seconds. The real aws and skopeo binaries are shadowed by failing
#     stubs: nothing reaches a cloud, a cluster or the network.
#   - The other chain suites (update, launch, ... the merge-batch steps) are
#     STAND-INS that pass, fail, fail leaving a harness-labelled quorum, or
#     SWEEP: run the real clean slate that update.sh, mixed-arch.sh and the
#     other creator suites run first — clear_harness_quorums from the REAL
#     lib.sh — so a runner that ever let a prefix run beside tuning would
#     show the actual name-keyed deletes in the call log.
#   - The POSITIVE tuning path uses a stand-in tuning step (it creates and
#     removes one fixture of its own by UID): the live acts need a real
#     fleet and are never claimed here. Every refusal/early-failure scenario
#     runs the real suite.
#
#   J   every mode naming tuning other than `tuning` alone — prefixes that
#       sweep (`update tuning`, `mixed-arch tuning`, the old R5/P2/B1 modes),
#       other prefixes and suffixes, composite modes and flags (`smoke
#       tuning`, `merge-batch tuning`, `--help tuning`), tuning twice and
#       argumentized tuning — exits 2 with the run-alone reason BESIDE two
#       pre-existing labelled quorums and SWEEPING prefix stand-ins: no
#       client call, no prefix or verify/deploy callback, no log or exit
#       file (the state dir is exactly as seeded), both quorums keep their
#       UIDs.
#
# What else it proves (each scenario must first be READY: the real runner
# reached its step loop, an exit file was written whose rc equals the
# process exit code, no stub call went unmodelled, no shell setup error):
#   R1  a pre-existing harness-labelled quorum (two namespaces): tuning
#       refuses, the chain deletes NOTHING (no sweep, no raw delete), the
#       quorums keep their UIDs, residue fails the chain visibly; the same
#       with TEARDOWN=0 (the read-only verification still runs).
#   R2  the fleet-wide EtcdCluster list FAILS: tuning refuses, and the
#       chain's strict zero state reports a FAIL (a failed read is never an
#       empty fleet); nothing deleted.
#   R3  a same-name successor (another actor's eqo-tuning-main) appears after
#       the empty listing: tuning's create is refused, the successor is never
#       deleted or written, tuning's own fixtures are removed by UID.
#   R3b a differently named labelled quorum appears after the empty listing:
#       never swept; tuning's own quorum and namespace are removed by UID.
#   R4  tuning fails early after creating its quorum: its cleanup removes
#       exactly its own fixtures with their create-response UIDs, one
#       preconditioned delete each (bounded), and the chain verifies zero.
#   R4b the quorum is REPLACED under its name before cleanup: the UID
#       precondition refuses the delete, the replacement is left as found,
#       and the chain fails visibly.
#   P1  the stand-in tuning step green (`tuning`): rc 0, stopped_at=-,
#       FAIL 0, certified by aws-verify-chain.sh's own certify_chain_exit.
#   P3  merge-batch (stand-in steps): 18 steps, the #39 broad teardown runs
#       unchanged, certified green.
#   P4  every step green but the trap's zero-state read fails: rc 1 in the
#       exit file AND the process exit code; certification refuses it.
#   S1  `update verify` (no tuning) beside the same pre-existing quorums,
#       with the SWEEPING update stand-in: its clean slate deletes both by
#       name before verify runs, the #39 trap runs, the chain is green —
#       the non-tuning semantics unchanged, and proof that the J stand-ins
#       would have shown the sweep had the runner let them run.
#   B2  a non-tuning chain fails leaving a harness quorum: the #39 sweep
#       still clears it (semantics unchanged).
# Bash only; runs inside the devcontainer (make lint).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
E2E="$ROOT/harness/aws/e2e"
CHAIN="$ROOT/scripts/sop-control/aws-verify-chain.sh"
SCRIPTS_LIB="$ROOT/scripts/lib.sh"
for f in "$E2E/run.sh" "$E2E/lib.sh" "$E2E/chain-modes.sh" "$E2E/tuning.sh" "$SCRIPTS_LIB" "$CHAIN"; do
  [ -f "$f" ] || { printf 'aws-tuning-chain-test: %s missing\n' "$f" >&2; exit 1; }
done

pass=0; failed=0
ok()  { pass=$((pass + 1)); }
bad() { failed=$((failed + 1)); printf 'aws-tuning-chain-test: FAIL %s\n' "$1" >&2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FLEET_NAME=offline-fleet-x
QNS=etcd-multicluster
SETUP_ERR='unbound variable|command not found|syntax error|bad substitution|unexpected EOF|\(stub\)'

WAIT_FOR_SRC="$(sed -n '/^wait_for()[[:space:]]*{/,/^}/p' "$SCRIPTS_LIB")"
if [ -z "$WAIT_FOR_SRC" ]; then
  printf 'aws-tuning-chain-test: wait_for() not found in scripts/lib.sh\n' >&2
  exit 1
fi

# --- the sandbox template --------------------------------------------------------
TPL="$WORK/tpl"
mkdir -p "$TPL/harness/aws/e2e" "$TPL/scripts/aws" "$TPL/bin" "$TPL/state/aws/test" "$TPL/standin"
cp "$E2E/run.sh" "$E2E/lib.sh" "$E2E/chain-modes.sh" "$E2E/tuning.sh" "$TPL/harness/aws/e2e/"

cat > "$TPL/scripts/lib.sh" <<'STUB_EOF'
# STAND-IN for scripts/lib.sh (harness/aws-tuning-chain-test.sh): synthetic
# operand pins, the real log/fail format, a fake clock, and the real
# wait_for (appended verbatim by the test).
DATA_PLANES=(dp1 dp2 dp3 dp4)
QUORUM_NAMESPACE="${QUORUM_NAMESPACE:-etcd-multicluster}"
ETCD_IMAGE_V0_DIGEST="sha256:feedfacev0"
ETCD_IMAGE_V1_DIGEST="sha256:feedfacev1"
ETCD_IMAGE_V2_DIGEST="sha256:feedfacev2"
ETCD_VERSION_V0="synthetic-etcd-v0"; ETCD_VERSION_V1="synthetic-etcd-v1"; ETCD_VERSION_V2="synthetic-etcd-v2"
ETCD_DELIVERED_V0="synthetic-v0"; ETCD_DELIVERED_V1="synthetic-v1"; ETCD_DELIVERED_V2="synthetic-v2"
ETCD_RESPIN_REPO="registry.example/etcd-respin"
MEMBER_DATA_ROOT="/var/lib/synthetic-member-data"
log()  { printf '[%s] %s\n' "$(basename "$0")" "$*" >&2; }
fail() { printf '[%s] FAIL: %s\n' "$(basename "$0")" "$*" >&2; exit 1; }
index_verify() { printf 'INDEX-VERIFY %s\n' "$*" >> "$KLOG"; return 0; }
# The fake clock: bounded waits (wait_for, settle) run in seconds.
date() {
  if [ "$#" -eq 1 ] && [ "$1" = "+%s" ]; then cat "$KSTORE/.clock"; else command date "$@"; fi
}
sleep() {
  local n="${1%%.*}"
  n="${n%s}"
  printf '%s\n' "$(( $(cat "$KSTORE/.clock") + ${n:-1} ))" > "$KSTORE/.clock"
}
STUB_EOF
printf '%s\n' "$WAIT_FOR_SRC" >> "$TPL/scripts/lib.sh"

cat > "$TPL/scripts/aws/lib.sh" <<'STUB_EOF'
# STAND-IN for scripts/aws/lib.sh (harness/aws-tuning-chain-test.sh): a
# synthetic binding and shape — no site binding is read — and an awsx that
# answers only the reads the chain makes, from the sandbox store.
set -euo pipefail
ROOT="$CT_SB"
AWS_DIR="$CT_SB/scripts/aws"
FLEET="$CT_FLEET"
AWS_PROFILE=offline-profile-x
AWS_REGION=offline-region-x
AWS_CLUSTERS=(mgmt dp1 dp2 dp3 dp4)
NODE_LAUNCH_S=1
MEMBER_STORAGE_CLASS=etcd-gp3
AWS_STATE_DIR="$CT_SB/state/aws/test"
mkdir -p "$AWS_STATE_DIR"
AWS_IMAGES_ENV="$AWS_STATE_DIR/images.env"
MGMT_CLUSTER=mgmt
is_data_plane() {
  local c
  for c in "${DATA_PLANES[@]}"; do
    if [ "$c" = "$1" ]; then return 0; fi
  done
  return 1
}
has_mgmt() { [ -n "$MGMT_CLUSTER" ]; }
awsx() {
  printf 'AWS %s\n' "$*" >> "$KLOG"
  if [ -n "${KAWS_ERR_MATCH:-}" ] && [[ "$*" =~ $KAWS_ERR_MATCH ]]; then
    echo "An error occurred (injected): the AWS read failed" >&2
    return 255
  fi
  case "$1 ${2:-}" in
    "ecr get-login-password") printf 'offline-token\n' ;;
    "ec2 describe-volumes") if [ -f "$KSTORE/aws-volumes" ]; then cat "$KSTORE/aws-volumes"; fi ;;
    "elbv2 describe-load-balancers") if [ -f "$KSTORE/aws-nlbs" ]; then cat "$KSTORE/aws-nlbs"; fi ;;
    *)
      printf 'STUB-UNSUPPORTED awsx %s\n' "$*" >> "$KLOG"
      echo "awsx: unsupported call $* (stub)" >&2
      return 3 ;;
  esac
}
STUB_EOF

printf '# STAND-IN for scripts/act-pairs.sh (offline chain test): nothing to resolve.\n' > "$TPL/scripts/act-pairs.sh"

cat > "$TPL/scripts/aws/nlb.sh" <<'STUB_EOF'
#!/usr/bin/env bash
# STAND-IN for scripts/aws/nlb.sh (offline chain test): `pool` lists the
# sandbox's synthetic pool NLBs.
printf 'NLB %s\n' "$*" >> "$KLOG"
case "${1:-}" in
  pool) if [ -f "$KSTORE/aws-nlbs" ]; then tr '\t ' '\n\n' < "$KSTORE/aws-nlbs"; fi ;;
  *) printf 'STUB-UNSUPPORTED nlb.sh %s\n' "$*" >> "$KLOG"; echo "nlb.sh: unsupported $* (stub)" >&2; exit 3 ;;
esac
STUB_EOF

cat > "$TPL/scripts/aws/verify.sh" <<'STUB_EOF'
#!/usr/bin/env bash
# STAND-IN for scripts/aws/verify.sh (offline chain test).
printf 'STAND-IN verify.sh\n' >> "$KLOG"
printf 'PASS  verify stand-in\nall fleet connectivity checks passed\n'
STUB_EOF

cat > "$TPL/scripts/aws/deploy.sh" <<'STUB_EOF'
#!/usr/bin/env bash
# STAND-IN for scripts/aws/deploy.sh (offline chain test): the pool bracket's
# operator redeploy and restore.
printf 'STAND-IN deploy.sh %s range=%s\n' "$*" "${ENDPOINT_PORT_RANGE:-default}" >> "$KLOG"
STUB_EOF

for tool in aws skopeo; do
  cat > "$TPL/bin/$tool" <<'STUB_EOF'
#!/usr/bin/env bash
# The real cloud/registry CLI is never reached from the offline chain test.
printf 'STUB-UNSUPPORTED %s %s\n' "$(basename "$0")" "$*" >> "$KLOG"
echo "$(basename "$0"): never called offline (stub)" >&2
exit 97
STUB_EOF
done

cat > "$TPL/bin/kubectl" <<'STUB_EOF'
#!/usr/bin/env bash
# kubectl STAND-IN (harness/aws-tuning-chain-test.sh): a namespaced JSON
# object store under $KSTORE (<cluster>/<kind>/<namespace|_>/<name>.json);
# every call is logged to $KLOG. A verb, flag, output format or jsonpath it
# does not model fails LOUDLY (exit 3, STUB-UNSUPPORTED in the log).
set -uo pipefail
: "${KSTORE:?}" "${KLOG:?}"
RANGE_TPL='jsonpath={range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.status.fleet.id}{"\n"}{end}'

unsupported() {
  printf 'STUB-UNSUPPORTED kubectl %s\n' "$*" >> "$KLOG"
  printf 'error: unsupported %s (stub)\n' "$*" >&2
  exit 3
}
norm_kind() {
  case "$1" in
    etcdcluster|etcdclusters) echo etcdcluster ;;
    namespace|namespaces|ns) echo namespace ;;
    configmap|configmaps|cm) echo configmap ;;
    pod|pods) echo pod ;;
    pvc|persistentvolumeclaim|persistentvolumeclaims) echo pvc ;;
    pv|persistentvolume|persistentvolumes) echo pv ;;
    crd|crds|customresourcedefinition|customresourcedefinitions) echo crd ;;
    serviceaccount|serviceaccounts|sa) echo serviceaccount ;;
    secret|secrets) echo secret ;;
    dataplane|dataplanes) echo dataplane ;;
    storageclass|storageclasses) echo storageclass ;;
    priorityclass|priorityclasses) echo priorityclass ;;
    deployment|deployments) echo deployment ;;
    *) return 1 ;;
  esac
}
cluster_scoped() { case "$1" in namespace|pv|crd|dataplane|storageclass|priorityclass) return 0 ;; *) return 1 ;; esac; }
nsdir() { if cluster_scoped "$1"; then printf '_'; else printf '%s' "${2:-default}"; fi; }
opath() { printf '%s/%s/%s/%s/%s.json' "$KSTORE" "$1" "$2" "$3" "$4"; }
obj_put() { mkdir -p "$KSTORE/$1/$2/$3"; printf '%s\n' "$5" | jq -c . > "$(opath "$1" "$2" "$3" "$4")"; }
obj_mod() { local p; p="$(opath "$1" "$2" "$3" "$4")"; jq -c "$5" "$p" > "$p.tmp" && mv "$p.tmp" "$p"; }
seq_next() {
  local n=0
  if [ -f "$KSTORE/.seq" ]; then n="$(cat "$KSTORE/.seq")"; fi
  n=$((n + 1))
  printf '%s' "$n" > "$KSTORE/.seq"
  printf '%s' "$n"
}
not_found() { printf 'Error from server (NotFound): %s "%s" not found\n' "$1" "$2" >&2; exit 1; }
parse_manifest() { # stdin: one YAML manifest -> kind=/name=/namespace=/label=k=v lines
  awk '
    /^[^ ]/ { top = $0; sub(/:.*/, "", top); inmeta = (top == "metadata"); inlab = 0 }
    /^kind:/ { v = $0; sub(/^kind:[[:space:]]*/, "", v); print "kind=" v }
    inmeta && /^  name:/ { v = $0; sub(/^  name:[[:space:]]*/, "", v); print "name=" v }
    inmeta && /^  namespace:/ { v = $0; sub(/^  namespace:[[:space:]]*/, "", v); print "namespace=" v }
    inmeta && /^  labels:/ { inlab = 1; next }
    inmeta && inlab && /^    [^ ]/ { v = $0; sub(/^    /, "", v); k = v; sub(/:.*/, "", k); sub(/^[^:]*:[[:space:]]*/, "", v); gsub(/"/, "", v); print "label=" k "=" v; next }
    inmeta && /^  [^ ]/ { inlab = 0 }'
}

cluster=""; ns=""; verb=""; fmt=""; raw=""; ffile=""; patch=""; sub=""; sel=""
ign=0; all=0; nohead=0
pos=(); shown=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --kubeconfig) shift 2; continue ;;
    --context) cluster="${2##*-}"; shift 2; continue ;;
  esac
  case "$1" in
    -n|--namespace) ns="$2"; shown+=("$1" "$2"); shift 2 ;;
    -o) fmt="$2"; shown+=("$1" "$2"); shift 2 ;;
    -l) sel="$2"; shown+=("$1" "$2"); shift 2 ;;
    -p) patch="$2"; shown+=("$1" "$2"); shift 2 ;;
    -f) ffile="$2"; shown+=("$1" "$2"); shift 2 ;;
    --raw) raw="$2"; shown+=("$1" "$2"); shift 2 ;;
    --ignore-not-found) ign=1; shown+=("$1"); shift ;;
    -A|--all-namespaces) all=1; shown+=("$1"); shift ;;
    --no-headers) nohead=1; shown+=("$1"); shift ;;
    --subresource=*) sub="${1#--subresource=}"; shown+=("$1"); shift ;;
    --type=*|--wait=*) shown+=("$1"); shift ;;
    -*) shown+=("$1"); printf 'CALL %s %s\n' "${cluster:-none}" "${shown[*]}" >> "$KLOG"; unsupported "flag $1" ;;
    *) if [ -z "$verb" ]; then verb="$1"; else pos+=("$1"); fi; shown+=("$1"); shift ;;
  esac
done
joined="${shown[*]}"
printf 'CALL %s %s\n' "${cluster:-none}" "$joined" >> "$KLOG"
[ -n "$cluster" ] || unsupported "a call without --context"

# One-shot hook: another actor acts just before the matching call.
if [ -f "$KSTORE/.hook.sh" ] && [ -f "$KSTORE/.hook.match" ]; then
  hook_re="$(cat "$KSTORE/.hook.match")"
  if [[ "$joined" =~ $hook_re ]]; then
    mv "$KSTORE/.hook.sh" "$KSTORE/.hook.fired"
    printf 'HOOK-FIRED %s\n' "$joined" >> "$KLOG"
    # shellcheck disable=SC1091
    source "$KSTORE/.hook.fired"
  fi
fi
if [ -n "${KERR_MATCH:-}" ] && [[ "$joined" =~ $KERR_MATCH ]]; then
  printf 'INJECTED-ERROR %s\n' "$joined" >> "$KLOG"
  echo "error: the server is currently unable to handle the request (injected)" >&2
  exit 1
fi

case "$verb" in
  get)
    kind="$(norm_kind "${pos[0]:-}")" || unsupported "get kind ${pos[0]:-none}"
    name="${pos[1]:-}"
    if [ -z "$name" ]; then
      files=()
      if cluster_scoped "$kind"; then dirs=("$KSTORE/$cluster/$kind/_")
      elif [ "$all" = 1 ]; then dirs=("$KSTORE/$cluster/$kind"/*)
      else dirs=("$KSTORE/$cluster/$kind/${ns:-default}"); fi
      for d in "${dirs[@]}"; do
        for f in "$d"/*.json; do
          if [ -f "$f" ]; then files+=("$f"); fi
        done
      done
      if [ "${#files[@]}" -gt 0 ]; then items="$(jq -cs . "${files[@]}")"; else items='[]'; fi
      if [ -n "$sel" ]; then
        items="$(jq -c --arg k "${sel%%=*}" --arg v "${sel#*=}" '[.[] | select(((.metadata.labels // {})[$k]) == $v)]' <<<"$items")"
      fi
      case "$fmt" in
        name) jq -r --arg k "$kind" '.[] | "\($k)/\(.metadata.name)"' <<<"$items" ;;
        json) jq -c '{kind: "List", items: .}' <<<"$items" ;;
        "$RANGE_TPL") jq -r '.[] | "\(.metadata.namespace // "") \(.metadata.name) \(.status.fleet.id // "")"' <<<"$items" ;;
        "")
          if [ "$nohead" = 1 ]; then
            jq -r '.[] | "\(.metadata.namespace // "") \(.metadata.name)"' <<<"$items"
          else
            unsupported "a list without -o or --no-headers"
          fi ;;
        *) unsupported "list output $fmt" ;;
      esac
      exit 0
    fi
    nd="$(nsdir "$kind" "$ns")"
    p="$(opath "$cluster" "$kind" "$nd" "$name")"
    if [ ! -f "$p" ]; then
      if [ "$kind" = serviceaccount ] && [ "$name" = default ] && [ -f "$(opath "$cluster" namespace _ "${ns:-default}")" ]; then
        obj_put "$cluster" serviceaccount "$nd" default \
          "{\"kind\":\"ServiceAccount\",\"metadata\":{\"name\":\"default\",\"namespace\":\"${ns:-default}\",\"uid\":\"sa-$(seq_next)\"}}"
      elif [ "$ign" = 1 ]; then
        exit 0
      else
        not_found "$kind" "$name"
      fi
    fi
    case "$fmt" in
      json) cat "$p" ;;
      name) printf '%s/%s\n' "$kind" "$name" ;;
      "") printf 'NAME\n%s\n' "$name" ;;
      *)
        if [[ "$fmt" =~ ^jsonpath=\{((\.[A-Za-z0-9_]+)+)\}$ ]]; then
          jq -r "${BASH_REMATCH[1]} // empty | if type == \"string\" then . else tojson end" "$p"
        else
          unsupported "output $fmt"
        fi ;;
    esac
    exit 0 ;;
  create)
    [ "$ffile" = - ] || unsupported "create without -f -"
    body="$(cat)"
    parsed="$(printf '%s\n' "$body" | parse_manifest)"
    ykind="$(sed -n 's/^kind=//p' <<<"$parsed")"
    name="$(sed -n 's/^name=//p' <<<"$parsed")"
    yns="$(sed -n 's/^namespace=//p' <<<"$parsed")"
    labels="$(sed -n 's/^label=//p' <<<"$parsed" \
      | jq -Rn '[inputs | select(length > 0) | capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): .v}] | add // {}')"
    kind="$(norm_kind "$(printf '%s' "$ykind" | tr '[:upper:]' '[:lower:]')")" || unsupported "create kind ${ykind:-none}"
    [ -n "$name" ] || unsupported "a create without metadata.name"
    if cluster_scoped "$kind"; then ons=""; else ons="${yns:-${ns:-default}}"; fi
    nd="$(nsdir "$kind" "$ons")"
    p="$(opath "$cluster" "$kind" "$nd" "$name")"
    if [ -f "$p" ]; then
      printf 'CREATE-REFUSED %s %s %s/%s\n' "$cluster" "$kind" "$nd" "$name" >> "$KLOG"
      printf 'Error from server (AlreadyExists): %s "%s" already exists\n' "$kind" "$name" >&2
      exit 1
    fi
    uid="uid-$cluster-$(seq_next)"
    obj_put "$cluster" "$kind" "$nd" "$name" "$(jq -nc --arg k "$ykind" --arg n "$name" --arg ns "$ons" --arg u "$uid" --argjson l "$labels" \
      '{apiVersion: "v1", kind: $k, metadata: ({name: $n, uid: $u, resourceVersion: "1", labels: $l} + (if $ns == "" then {} else {namespace: $ns} end))}')"
    printf 'CREATED %s %s %s/%s %s\n' "$cluster" "$kind" "$nd" "$name" "$uid" >> "$KLOG"
    case "$fmt" in
      json) cat "$p" ;;
      "") printf '%s/%s created\n' "$kind" "$name" ;;
      *) unsupported "create -o $fmt" ;;
    esac
    exit 0 ;;
  delete)
    if [ -n "$raw" ]; then
      [ "$ffile" = - ] || unsupported "a raw delete without a DeleteOptions body"
      if [[ "$raw" =~ ^/api/v1/namespaces/([^/]+)$ ]]; then
        kind=namespace; nd=_; name="${BASH_REMATCH[1]}"
      elif [[ "$raw" =~ ^/apis?/.+/namespaces/([^/]+)/([^/]+)/([^/]+)$ ]]; then
        nd="${BASH_REMATCH[1]}"; name="${BASH_REMATCH[3]}"
        kind="$(norm_kind "${BASH_REMATCH[2]}")" || unsupported "raw delete path $raw"
      else
        unsupported "raw delete path $raw"
      fi
      body="$(cat)"
      printf 'DELETE-OPTIONS %s %s\n' "$raw" "$body" >> "$KLOG"
      want="$(jq -r '.preconditions.uid // ""' <<<"$body" 2>/dev/null)" || want=""
      p="$(opath "$cluster" "$kind" "$nd" "$name")"
      [ -f "$p" ] || not_found "$kind" "$name"
      have="$(jq -r '.metadata.uid // ""' "$p")"
      if [ -z "$want" ] || [ "$want" != "$have" ]; then
        printf 'Error from server (Conflict): Operation cannot be fulfilled on %s "%s": Precondition failed: UID in precondition: %s, UID in object meta: %s\n' \
          "$kind" "$name" "${want:-none}" "$have" >&2
        exit 1
      fi
      rm -f "$p"
      if [ "$kind" = namespace ]; then rm -rf "$KSTORE/$cluster"/*/"$name"; fi
      printf 'DELETED %s %s %s/%s %s\n' "$cluster" "$kind" "$nd" "$name" "$want" >> "$KLOG"
      printf '{"kind":"Status","apiVersion":"v1","status":"Success"}\n'
      exit 0
    fi
    kind="$(norm_kind "${pos[0]:-}")" || unsupported "delete kind ${pos[0]:-none}"
    name="${pos[1]:-}"
    [ -n "$name" ] || unsupported "a nameless delete"
    nd="$(nsdir "$kind" "$ns")"
    p="$(opath "$cluster" "$kind" "$nd" "$name")"
    printf 'NAMEDELETE %s %s %s/%s\n' "$cluster" "$kind" "$nd" "$name" >> "$KLOG"
    if [ ! -f "$p" ]; then
      if [ "$ign" = 1 ]; then exit 0; fi
      not_found "$kind" "$name"
    fi
    rm -f "$p"
    printf '%s "%s" deleted\n' "$kind" "$name"
    exit 0 ;;
  patch)
    kind="$(norm_kind "${pos[0]:-}")" || unsupported "patch kind ${pos[0]:-none}"
    name="${pos[1]:-}"
    nd="$(nsdir "$kind" "$ns")"
    p="$(opath "$cluster" "$kind" "$nd" "$name")"
    [ -f "$p" ] || not_found "$kind" "$name"
    if ! jq -e 'type == "object"' <<<"$patch" >/dev/null 2>&1; then
      echo "error: the merge patch is not a JSON object" >&2
      exit 1
    fi
    uid="$(jq -r '.metadata.uid' "$p")"; rv="$(jq -r '.metadata.resourceVersion' "$p")"
    p_uid="$(jq -r '.metadata.uid // ""' <<<"$patch")"
    p_rv="$(jq -r '.metadata.resourceVersion // ""' <<<"$patch")"
    case "$sub" in
      status)
        if [ -n "$p_rv" ] && [ "$p_rv" != "$rv" ]; then
          printf 'Error from server (Conflict): Operation cannot be fulfilled on %s "%s": the object has been modified\n' "$kind" "$name" >&2
          exit 1
        fi
        obj_mod "$cluster" "$kind" "$nd" "$name" ".status = ((.status // {}) * ($patch | .status // {})) | .metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)" ;;
      "")
        if [ -n "$p_uid" ] && [ "$p_uid" != "$uid" ]; then
          printf 'The %s "%s" is invalid: metadata.uid: Invalid value: "%s": field is immutable\n' "$kind" "$name" "$p_uid" >&2
          exit 1
        fi
        obj_mod "$cluster" "$kind" "$nd" "$name" ". * ($patch | del(.metadata)) | .metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring)" ;;
      *) unsupported "patch subresource $sub" ;;
    esac
    printf 'PATCHED %s %s %s/%s\n' "$cluster" "$kind" "$nd" "$name" >> "$KLOG"
    cat "$p"
    exit 0 ;;
  *) unsupported "verb ${verb:-none}" ;;
esac
STUB_EOF

cat > "$TPL/harness/aws/e2e/stand-in-suite.sh" <<'STUB_EOF'
#!/usr/bin/env bash
# STAND-IN for a chain suite (offline chain test): FAKE_<NAME> = pass (the
# default), fail, fail-with-quorum (leaves a harness-labelled quorum), or
# sweep (the creator suites' real clean slate: clear_harness_quorums from
# the REAL harness lib, deleting every harness quorum by name).
set -euo pipefail
name="$(basename "$0" .sh)"
var="FAKE_$(printf '%s' "$name" | tr 'a-z-' 'A-Z_')"
mode="${!var:-pass}"
printf 'STAND-IN-SUITE %s %s\n' "$name" "$mode" >> "$KLOG"
case "$mode" in
  pass)
    printf 'PASS  %s stand-in\n' "$name"
    printf '== %s.sh: 1 passed, 0 failed\n' "$name" ;;
  fail)
    printf 'FAIL  %s stand-in\n' "$name"
    exit 1 ;;
  fail-with-quorum)
    printf 'apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1\nkind: EtcdCluster\nmetadata:\n  name: eqo-%s-leftover\n  namespace: etcd-multicluster\n  labels:\n    harness-quorum: "true"\n' "$name" \
      | kubectl --context "$CT_FLEET-mgmt" create -f - >/dev/null
    printf 'FAIL  %s stand-in (left a harness quorum behind)\n' "$name"
    exit 1 ;;
  sweep)
    # shellcheck disable=SC1091
    source "$CT_SB/harness/aws/e2e/lib.sh"
    clear_harness_quorums
    printf 'PASS  %s stand-in (ran the clean-slate sweep)\n' "$name"
    printf '== %s.sh: 1 passed, 0 failed\n' "$name" ;;
  *) printf 'stand-in: unknown mode %s\n' "$mode" >&2; exit 2 ;;
esac
STUB_EOF
for s in launch operate stop failover move multi readvertise samename pool update mixed-arch; do
  cp "$TPL/harness/aws/e2e/stand-in-suite.sh" "$TPL/harness/aws/e2e/$s.sh"
done

cat > "$TPL/standin/tuning.sh" <<'STUB_EOF'
#!/usr/bin/env bash
# STAND-IN for the tuning step in the offline chain test's POSITIVE path: it
# creates one fixture of its own and removes it by UID. The live acts need a
# real fleet and are never claimed by this stand-in.
set -euo pipefail
resp="$(printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: eqo-tuning-standin\n' \
  | kubectl --context "$CT_FLEET-mgmt" -n etcd-multicluster create -f - -o json)"
uid="$(jq -r '.metadata.uid' <<<"$resp")"
printf '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"%s"}}' "$uid" \
  | kubectl --context "$CT_FLEET-mgmt" delete --raw /api/v1/namespaces/etcd-multicluster/configmaps/eqo-tuning-standin -f - >/dev/null
printf 'PASS  stand-in tuning step (offline chain test — not the live acts)\n'
printf '== tuning.sh: 1 passed, 0 failed\n'
STUB_EOF

printf 'offline kubeconfig placeholder (the kubectl stand-in ignores it)\n' > "$TPL/state/aws/test/kubeconfig"
cat > "$TPL/state/aws/test/images.env" <<'STUB_EOF'
ECR_ETCD_IMAGE_V0=registry.example/etcd@sha256:feedfacev0
ECR_ETCD_IMAGE_V1=registry.example/etcd@sha256:feedfacev1
ECR_ETCD_IMAGE_V2=registry.example/etcd@sha256:feedfacev2
ECR_ETCD_RESPIN_REPO=registry.example/etcd-respin
STUB_EOF

# --- the synthetic fleet ------------------------------------------------------------
sput() { # <store> <cluster> <kind> <namespace|_> <name> <json>
  mkdir -p "$1/$2/$3/$4"
  printf '%s\n' "$6" | jq -c . > "$1/$2/$3/$4/$5.json"
}
quorum_json() { # <name> <namespace> <uid> — a harness-labelled EtcdCluster
  jq -nc --arg n "$1" --arg ns "$2" --arg u "$3" \
    '{apiVersion: "etcd-multicluster.managed.openshift.io/v1alpha1", kind: "EtcdCluster",
      metadata: {name: $n, namespace: $ns, uid: $u, resourceVersion: "1", labels: {"harness-quorum": "true"}}}'
}
seed_fleet() { # <store>
  local st="$1" dp
  for dp in dp1 dp2 dp3 dp4; do
    sput "$st" mgmt dataplane _ "$dp" "$(jq -nc --arg dp "$dp" --arg f "$FLEET_NAME" '{
      kind: "Dataplane", metadata: {name: $dp, uid: ("dp-uid-" + $dp), resourceVersion: "1"},
      spec: {sts: {clusterName: ($f + "-" + $dp)},
             volumeClaimTemplates: [{name: "data", spec: {accessModes: ["ReadWriteOnce"],
               storageClassName: "etcd-gp3", resources: {requests: {storage: "8Gi"}}}}]},
      status: {conditions: [{type: "Ready", status: "True"}]}}')"
    sput "$st" "$dp" storageclass _ etcd-gp3 \
      '{"kind":"StorageClass","metadata":{"name":"etcd-gp3","uid":"sc-uid"},"provisioner":"ebs.csi.example","volumeBindingMode":"WaitForFirstConsumer"}'
    sput "$st" "$dp" priorityclass _ etcd-multicluster-member \
      '{"kind":"PriorityClass","metadata":{"name":"etcd-multicluster-member","uid":"pc-uid"},"value":1000,"preemptionPolicy":"Never","globalDefault":false}'
    sput "$st" "$dp" crd _ members.etcd-multicluster.managed.openshift.io \
      '{"kind":"CustomResourceDefinition","metadata":{"name":"members.etcd-multicluster.managed.openshift.io","uid":"crd-m"},"spec":{"versions":[{"name":"v1alpha1","schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{"effectiveConfig":{"type":"object"}}}}}}}]}}'
    sput "$st" "$dp" deployment etcd-multicluster-member-operator etcd-multicluster-member-operator-controller-manager \
      '{"kind":"Deployment","metadata":{"name":"etcd-multicluster-member-operator-controller-manager","uid":"dep-m"},"spec":{"replicas":1},"status":{"readyReplicas":1}}'
  done
  sput "$st" mgmt crd _ etcdclusters.etcd-multicluster.managed.openshift.io \
    '{"kind":"CustomResourceDefinition","metadata":{"name":"etcdclusters.etcd-multicluster.managed.openshift.io","uid":"crd-ec"},"spec":{"versions":[{"name":"v1alpha1","schema":{"openAPIV3Schema":{"properties":{"spec":{"properties":{"tuning":{"properties":{"tls":{"properties":{"curvePreferences":{"type":"array"}}}}}}}}}}}]}}'
  sput "$st" mgmt deployment etcd-multicluster-operator etcd-multicluster-operator-controller-manager \
    '{"kind":"Deployment","metadata":{"name":"etcd-multicluster-operator-controller-manager","uid":"dep-c"},"spec":{"replicas":1},"status":{"readyReplicas":1}}'
}

# --- scenario runner --------------------------------------------------------------
# run_chain <id> [VAR=value ...] -- <run.sh args...> — a fresh sandbox, the
# fleet seeded, SETUP_FN (if set) applied, then the REAL run.sh under env -i.
# Sets S_DIR S_STORE S_KLOG S_OUT S_RC S_EXIT S_READY.
SETUP_FN=""
STANDIN=0
run_chain() {
  local id="$1" f
  shift
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "$#" -gt 0 ] && shift
  S_DIR="$WORK/$id"
  cp -a "$TPL" "$S_DIR"
  chmod +x "$S_DIR/bin/"* "$S_DIR/scripts/aws/"*.sh "$S_DIR/harness/aws/e2e/"*.sh "$S_DIR/standin/tuning.sh"
  if [ "$STANDIN" = 1 ]; then cp "$S_DIR/standin/tuning.sh" "$S_DIR/harness/aws/e2e/tuning.sh"; fi
  S_STORE="$S_DIR/store"
  S_KLOG="$S_DIR/calls.log"
  S_OUT="$S_DIR/out.txt"
  mkdir -p "$S_STORE"
  : > "$S_KLOG"
  command date +%s > "$S_STORE/.clock"
  seed_fleet "$S_STORE"
  if [ -n "$SETUP_FN" ]; then "$SETUP_FN"; fi
  S_RC=0
  env -i "PATH=$S_DIR/bin:$PATH" "HOME=$S_DIR" "LC_ALL=C" "CT_SB=$S_DIR" "CT_FLEET=$FLEET_NAME" \
    "KSTORE=$S_STORE" "KLOG=$S_KLOG" "${envs[@]}" \
    bash "$S_DIR/harness/aws/e2e/run.sh" "$@" 2>&1 | cat > "$S_OUT"
  S_RC="${PIPESTATUS[0]}"
  S_EXIT=""
  for f in "$S_DIR/state/aws/test"/chain-*.exit; do
    if [ -e "$f" ]; then S_EXIT="$f"; fi
  done
  S_READY=0
}
# scenario_ready <label> — the REAL runner reached its step loop, the stubs
# modelled every call, and the exit file agrees with the exit code. Counted.
scenario_ready() {
  local hit
  S_READY=0
  if ! grep -qE '^\[chain\] mode=' "$S_OUT"; then
    bad "$1: the real runner never reached its step loop — $(tail -4 "$S_OUT" | tr '\n' ' ')"; return
  fi
  hit="$(grep -m1 -E -- "$SETUP_ERR" "$S_OUT" || true)"
  if [ -n "$hit" ]; then bad "$1: a setup error, never a verdict: $hit"; return; fi
  hit="$(grep -m1 '^STUB-UNSUPPORTED' "$S_KLOG" || true)"
  if [ -n "$hit" ]; then bad "$1: an unmodelled stub call: $hit"; return; fi
  if ! grep -q '^CALL ' "$S_KLOG"; then bad "$1: no fleet call reached the stub"; return; fi
  if [ -z "$S_EXIT" ] || [ ! -s "$S_EXIT" ]; then bad "$1: the chain wrote no exit file"; return; fi
  if ! grep -qx "rc=$S_RC" "$S_EXIT"; then
    bad "$1: the process exited $S_RC but the exit file records $(grep '^rc=' "$S_EXIT" | tr '\n' ' ')"; return
  fi
  S_READY=1
  ok
}
check() { # <desc> <cmd...> — counted; only meaningful on a ready scenario
  local desc="$1"; shift
  if [ "$S_READY" != 1 ]; then bad "$desc: its scenario never became ready"; return; fi
  if "$@"; then ok; else bad "$desc"; fi
}
check_not() { # <desc> <cmd...>
  local desc="$1"; shift
  if [ "$S_READY" != 1 ]; then bad "$desc: its scenario never became ready"; return; fi
  if "$@"; then bad "$desc"; else ok; fi
}
out_has()  { grep -qE -- "$1" "$S_OUT"; }
log_has()  { grep -qE -- "$1" "$S_KLOG"; }
exit_has() { grep -qE -- "$1" "$S_EXIT"; }
log_count_is() { [ "$(grep -cE -- "$1" "$S_KLOG" || true)" = "$2" ]; } # <ERE> <n>
uid_is() { [ "$(jq -r '.metadata.uid // ""' "$S_STORE/$1.json" 2>/dev/null || true)" = "$2" ]; } # <cluster/kind/ns/name> <uid>
gone() { [ ! -e "$S_STORE/$1.json" ]; }
any_delete() { log_has '^CALL [^ ]+ (.* )?delete '; }
# every delete call was a raw DELETE carrying a UID precondition, none by name
deletes_owned_only() {
  [ "$(grep -cE '^CALL [^ ]+ (.* )?delete ' "$S_KLOG" || true)" \
    = "$(grep -cE '^DELETE-OPTIONS [^ ]+ .*"preconditions":\{"uid":"[^"]+"\}' "$S_KLOG" || true)" ] \
    && ! log_has '^NAMEDELETE ' && ! log_has '^CALL [^ ]+ (.* )?delete (etcdcluster|etcdclusters|namespace|configmap) '
}
certified() { ( source "$CHAIN"; certify_chain_exit "$S_EXIT" ) >/dev/null 2>&1; }
# The sweep's and the scoped trap's own lines.
SWEEP='^\[chain\] teardown: clearing harness quorums'
SCOPED='^\[chain\] teardown: scoped \(tuning mode\) — the chain deletes nothing'
RESIDUE='^\[chain\] teardown: ZERO STATE FAILED — residue left as found \(nothing deleted\)'
ZERO_HOLDS='^\[chain\] teardown: the zero state holds$'

# ere <literal> — the literal as an extended regex
ere() { printf '%s' "$1" | sed 's/[][\.*^$(){}?+|]/\\&/g'; }
# Two pre-existing harness-labelled quorums (two namespaces), another
# owner's: J, R1 and S1 run beside them.
setup_r1() {
  sput "$S_STORE" mgmt etcdcluster "$QNS" eqo-three "$(quorum_json eqo-three "$QNS" uid-pre-1)"
  sput "$S_STORE" mgmt etcdcluster hub-b eqo-one "$(quorum_json eqo-one hub-b uid-pre-2)"
}
# Every prefix stand-in SWEEPS (the creator suites' real clean slate).
SWEEP_ALL=(FAKE_LAUNCH=sweep FAKE_OPERATE=sweep FAKE_STOP=sweep FAKE_FAILOVER=sweep FAKE_MOVE=sweep
           FAKE_MULTI=sweep FAKE_READVERTISE=sweep FAKE_SAMENAME=sweep FAKE_POOL=sweep
           FAKE_UPDATE=sweep FAKE_MIXED_ARCH=sweep)

# === J: every mode naming tuning except `tuning` alone — refused before ANY work ===
# Had the real runner sourced its fleet library, written a log or exit file,
# installed its trap or launched a single step, the call log would show it,
# and a sweeping prefix would have deleted both quorums by name.
J_MODES=("update tuning" "mixed-arch tuning" "verify tuning" "verify update tuning"
         "launch:one tuning" "pool tuning" "tuning update" "update tuning verify"
         "smoke tuning" "merge-batch tuning" "--help tuning" "tuning --help"
         "tuning tuning" "tuning:one" "tuning:" "tuning one")
for mode in "${J_MODES[@]}"; do
  id="j-$(printf '%s' "$mode" | tr ' :' '__')"
  SETUP_FN=setup_r1
  # shellcheck disable=SC2086 # the mode is a word list
  run_chain "$id" "${SWEEP_ALL[@]}" -- $mode
  SETUP_FN=""
  if [ "$S_RC" = 2 ]; then ok; else bad "J '$mode': want exit 2, got $S_RC — $(tail -3 "$S_OUT" | tr '\n' ' ')"; fi
  if grep -qE -- "^chain mode: tuning runs alone .*\\(got: $(ere "$mode")\\)" "$S_OUT" \
     && grep -qE 'unsupported tuning mode' "$S_OUT"; then
    ok; else bad "J '$mode': refused without the run-alone reason naming the mode — $(tail -3 "$S_OUT" | tr '\n' ' ')"; fi
  if [ ! -s "$S_KLOG" ]; then
    ok; else bad "J '$mode': a client call or a prefix/verify/deploy callback happened before the refusal: $(sed -n '1,3p' "$S_KLOG" | tr '\n' ' ')"; fi
  if [ "$(ls -A "$S_DIR/state/aws/test" | tr '\n' ' ')" = "images.env kubeconfig " ]; then
    ok; else bad "J '$mode': the refused run wrote state (a log, an exit file, anything): $(ls -A "$S_DIR/state/aws/test" | tr '\n' ' ')"; fi
  if ! grep -qE -- "$SETUP_ERR" "$S_OUT"; then ok; else bad "J '$mode': a setup error: $(grep -m1 -E -- "$SETUP_ERR" "$S_OUT")"; fi
  if uid_is "mgmt/etcdcluster/$QNS/eqo-three" uid-pre-1 && uid_is mgmt/etcdcluster/hub-b/eqo-one uid-pre-2; then
    ok; else bad "J '$mode': a pre-existing quorum was deleted or replaced"; fi
done

# === R1: pre-existing harness-labelled quorums — refuse, delete NOTHING =========
r1_checks() { # <label>
  check     "$1: the REAL tuning preflight refused beside the standing quorums" out_has '\[tuning\.sh\] FAIL: refusing to run beside standing EtcdCluster\(s\)'
  check     "$1: the chain stopped at tuning" exit_has '^stopped_at=tuning$'
  check     "$1: the trap took the scoped (tuning) branch" out_has "$SCOPED"
  check_not "$1: the trap never ran the harness-quorum sweep" out_has "$SWEEP"
  check_not "$1: no delete of any kind reached the fleet" any_delete
  check     "$1: the pre-existing quorum in $QNS keeps its UID" uid_is "mgmt/etcdcluster/$QNS/eqo-three" uid-pre-1
  check     "$1: the pre-existing quorum in another namespace keeps its UID" uid_is mgmt/etcdcluster/hub-b/eqo-one uid-pre-2
  check     "$1: the strict zero state reports the standing quorums" out_has '^FAIL  no EtcdCluster of any label remains on the fleet \(the list read succeeded\)$'
  check     "$1: residue is reported and left as found" out_has "$RESIDUE"
  # rc only: the exit file's FAIL tally greps the tee'd log right after the
  # trap printed its own FAIL lines, so it may not count them yet (the
  # out_has check above reads the fully drained output instead).
  check     "$1: the chain result is red (rc=1)" exit_has '^CHAIN_RESULT: PASS [0-9]+ FAIL [0-9]+ rc=1$'
  check_not "$1: certification refuses the red chain" certified
}
SETUP_FN=setup_r1
run_chain r1 -- tuning
scenario_ready "R1 (tuning beside pre-existing labelled quorums)"
r1_checks R1
run_chain r1-teardown0 TEARDOWN=0 -- tuning
scenario_ready "R1t (the same with TEARDOWN=0)"
r1_checks R1t
check_not "R1t: TEARDOWN=0 never skips the read-only verification once tuning started" out_has 'teardown skipped \(TEARDOWN=0\)'
SETUP_FN=""

# === R2: a failed fleet-wide read is never an empty fleet =======================
run_chain r2 'KERR_MATCH=get etcdclusters -A' -- tuning
scenario_ready "R2 (the EtcdCluster list fails)"
check     "R2: the tuning preflight refused on the failed list" out_has 'FAIL: cannot list EtcdClusters across the management cluster — a read failure is not an empty fleet'
check     "R2: the trap's strict list read failed and was reported as a FAIL" out_has '^FAIL  no EtcdCluster of any label remains on the fleet \(the list read succeeded\)$'
check_not "R2: the failed read never printed as a PASS" out_has '^PASS  no EtcdCluster of any label'
check     "R2: residue reported (a failed read is residue)" out_has "$RESIDUE"
check_not "R2: nothing deleted" any_delete
check     "R2: rc=1, stopped at tuning" exit_has '^stopped_at=tuning$'

# === R3: a same-name successor after the empty listing ==========================
setup_r3() {
  printf '%s' 'patch configmap eqo-tuning-uid-probe-' > "$S_STORE/.hook.match"
  cat > "$S_STORE/.hook.sh" <<'HOOK_EOF'
obj_put mgmt etcdcluster etcd-multicluster eqo-tuning-main '{"apiVersion":"etcd-multicluster.managed.openshift.io/v1alpha1","kind":"EtcdCluster","metadata":{"name":"eqo-tuning-main","namespace":"etcd-multicluster","uid":"uid-successor-actor","resourceVersion":"7","labels":{"harness-quorum":"true"}}}'
HOOK_EOF
}
SETUP_FN=setup_r3
run_chain r3 -- tuning
SETUP_FN=""
scenario_ready "R3 (a same-name successor appears mid-run)"
check     "R3: the successor appeared after the preflight's empty listing" log_has '^HOOK-FIRED .*patch configmap eqo-tuning-uid-probe-'
check     "R3: tuning's create was refused by the API (never adopted)" log_has '^CREATE-REFUSED mgmt etcdcluster etcd-multicluster/eqo-tuning-main$'
check     "R3: the successor keeps its UID and was never written" uid_is mgmt/etcdcluster/etcd-multicluster/eqo-tuning-main uid-successor-actor
check_not "R3: the successor was never patched" log_has '^PATCHED mgmt etcdcluster '
check_not "R3: no delete ever targeted an EtcdCluster" log_has '^DELETE-OPTIONS /apis/.*/etcdclusters/'
check     "R3: every delete was UID-preconditioned and none by name" deletes_owned_only
check     "R3: tuning's own client namespace was removed by its UID" log_has '^DELETED dp4 namespace _/eqo-tuning-client uid-dp4-'
check     "R3: tuning's own UID probe was removed by its UID" log_has '^DELETED mgmt configmap etcd-multicluster/eqo-tuning-uid-probe-[0-9]+ uid-mgmt-'
check     "R3: residue (the successor) reported, left as found" out_has "$RESIDUE"
check_not "R3: no sweep" out_has "$SWEEP"
check     "R3: rc=1, stopped at tuning" exit_has '^stopped_at=tuning$'

# === R3b: a differently named labelled quorum after the empty listing ============
setup_r3b() {
  printf '%s' 'patch configmap eqo-tuning-uid-probe-' > "$S_STORE/.hook.match"
  cat > "$S_STORE/.hook.sh" <<'HOOK_EOF'
obj_put mgmt etcdcluster hub-b tenant-late '{"apiVersion":"etcd-multicluster.managed.openshift.io/v1alpha1","kind":"EtcdCluster","metadata":{"name":"tenant-late","namespace":"hub-b","uid":"uid-late-actor","resourceVersion":"3","labels":{"harness-quorum":"true"}}}'
HOOK_EOF
}
SETUP_FN=setup_r3b
run_chain r3b -- tuning
SETUP_FN=""
scenario_ready "R3b (a labelled quorum of another name appears mid-run)"
check     "R3b: tuning failed early (fleet identity never published)" out_has 'timed out after 300s waiting for: act A: eqo-tuning-main fleet identity published'
check     "R3b: the late quorum keeps its UID" uid_is mgmt/etcdcluster/hub-b/tenant-late uid-late-actor
check_not "R3b: the late quorum was never deleted or written" log_has '^(DELETE-OPTIONS|DELETED|NAMEDELETE|PATCHED) .*tenant-late'
check     "R3b: tuning's own quorum was removed by its create-response UID" log_has '^DELETED mgmt etcdcluster etcd-multicluster/eqo-tuning-main uid-mgmt-'
check     "R3b: every delete was UID-preconditioned and none by name" deletes_owned_only
check     "R3b: residue (the late quorum) reported, left as found" out_has "$RESIDUE"
check_not "R3b: no sweep" out_has "$SWEEP"

# === R4: early failure — owned cleanup removes exactly its own fixtures ==========
run_chain r4 -- tuning
scenario_ready "R4 (tuning fails after creating its quorum)"
# first_created <prefix> — the UID on the first CREATED line with that
# prefix (sed quits by itself; no early-exiting reader downstream)
first_created() { sed -n "\\#^CREATED $1 #{s#^CREATED $1 ##p;q;}" "$S_KLOG"; }
main_uid="$(first_created 'mgmt etcdcluster etcd-multicluster/eqo-tuning-main' || true)"
ns_uid="$(first_created 'dp4 namespace _/eqo-tuning-client' || true)"
check     "R4: tuning created its quorum and client namespace (create-response UIDs read)" test -n "$main_uid" -a -n "$ns_uid"
check     "R4: tuning failed at the fleet-identity wait" out_has 'timed out after 300s waiting for: act A: eqo-tuning-main fleet identity published'
check     "R4: its quorum was removed with ITS create-response UID" log_has "^DELETED mgmt etcdcluster etcd-multicluster/eqo-tuning-main ${main_uid:-none}\$"
check     "R4: its client namespace was removed with ITS create-response UID" log_has "^DELETED dp4 namespace _/eqo-tuning-client ${ns_uid:-none}\$"
check     "R4: bounded — exactly one delete for its quorum" log_count_is '^DELETE-OPTIONS /apis/.*/etcdclusters/eqo-tuning-main ' 1
check     "R4: bounded — exactly one delete for its namespace" log_count_is '^DELETE-OPTIONS /api/v1/namespaces/eqo-tuning-client ' 1
check     "R4: every delete was UID-preconditioned and none by name" deletes_owned_only
check     "R4: its quorum is gone" gone mgmt/etcdcluster/etcd-multicluster/eqo-tuning-main
check     "R4: its namespace is gone" gone dp4/namespace/_/eqo-tuning-client
check     "R4: the chain verified the zero state read-only" out_has "$SCOPED"
check     "R4: the zero state holds after its own cleanup" out_has "$ZERO_HOLDS"
check_not "R4: no sweep" out_has "$SWEEP"
check     "R4: the chain result is the step's failure (rc=1, stopped at tuning)" exit_has '^stopped_at=tuning$'
check     "R4: CHAIN_RESULT rc=1" exit_has '^CHAIN_RESULT: PASS [0-9]+ FAIL [0-9]+ rc=1$'

# === R4b: the quorum REPLACED under its name before cleanup =====================
setup_r4b() {
  printf '%s' 'get etcdcluster eqo-tuning-main -o jsonpath=' > "$S_STORE/.hook.match"
  cat > "$S_STORE/.hook.sh" <<'HOOK_EOF'
obj_mod mgmt etcdcluster etcd-multicluster eqo-tuning-main '.metadata.uid = "uid-replacement-actor" | .metadata.resourceVersion = "99"'
HOOK_EOF
}
SETUP_FN=setup_r4b
run_chain r4b -- tuning
SETUP_FN=""
scenario_ready "R4b (tuning's quorum replaced under its name)"
orig_uid="$(first_created 'mgmt etcdcluster etcd-multicluster/eqo-tuning-main' || true)"
check     "R4b: the replacement happened after tuning's create" log_has '^HOOK-FIRED .*get etcdcluster eqo-tuning-main -o jsonpath='
check     "R4b: cleanup's ONE delete carried the ORIGINAL UID" log_count_is "^DELETE-OPTIONS /apis/.*/etcdclusters/eqo-tuning-main .*\"uid\":\"${orig_uid:-none}\"" 1
check_not "R4b: the replacement was never deleted" log_has '^DELETED mgmt etcdcluster '
check     "R4b: the replacement keeps its UID" uid_is mgmt/etcdcluster/etcd-multicluster/eqo-tuning-main uid-replacement-actor
check     "R4b: cleanup reported the refusal" out_has "etcdcluster eqo-tuning-main exists but is NOT this run's \\(the API refused the UID precondition\\) — NOT deleted"
check     "R4b: cleanup still removed its own namespace" log_has '^DELETED dp4 namespace _/eqo-tuning-client '
check     "R4b: every delete was UID-preconditioned and none by name" deletes_owned_only
check     "R4b: residue (the replacement) reported, left as found" out_has "$RESIDUE"
check_not "R4b: no sweep" out_has "$SWEEP"

# (`update tuning` beside a pre-existing quorum — the former R5, P2 and B1
# modes — is in J: refused before any step, beside a SWEEPING update.)

# === P1: the stand-in tuning step green ==========================================
STANDIN=1
run_chain p1 -- tuning
scenario_ready "P1 (stand-in tuning step green)"
check     "P1: exit 0" test "$S_RC" = 0
check     "P1: stopped_at=-" exit_has '^stopped_at=-$'
check     "P1: CHAIN_RESULT green" exit_has '^CHAIN_RESULT: PASS [1-9][0-9]* FAIL 0 rc=0$'
check     "P1: the scoped trap verified the zero state" out_has "$ZERO_HOLDS"
check_not "P1: no sweep" out_has "$SWEEP"
check     "P1: the step's own fixture was removed by its UID" log_has '^DELETED mgmt configmap etcd-multicluster/eqo-tuning-standin uid-mgmt-'
check     "P1: every delete was UID-preconditioned and none by name" deletes_owned_only
check     "P1: aws-verify-chain certifies the exit file" certified
check     "P1: one step, the tuning mode" out_has '^\[chain\] mode=tuning steps=1 '
check     "P1: the scoped trap ran" out_has "$SCOPED"

# === P4: every step green, the trap's zero-state read fails: never green ==========
run_chain p4 'KERR_MATCH=get etcdclusters -A' -- tuning
scenario_ready "P4 (green step, failed zero-state read)"
check     "P4: the tuning step itself finished" out_has '^CHAIN_STEP_DONE: tuning '
check     "P4: stopped_at=- (no step failed)" exit_has '^stopped_at=-$'
check     "P4: the failed read made the chain red (rc=1 in the exit file)" exit_has '^CHAIN_RESULT: PASS [0-9]+ FAIL [0-9]+ rc=1$'
check     "P4: the trap printed the failed read as a FAIL" out_has '^FAIL  no EtcdCluster of any label remains on the fleet \(the list read succeeded\)$'
check     "P4: the process exit code is the recorded rc" test "$S_RC" = 1
check_not "P4: certification refuses it" certified
STANDIN=0

# === P3: merge-batch keeps the #39 broad teardown, unchanged =====================
run_chain p3 -- merge-batch
scenario_ready "P3 (merge-batch with stand-in steps)"
check     "P3: 18 steps, merge-batch's count unchanged" out_has '^\[chain\] mode=merge-batch steps=18 '
check_not "P3: tuning is not a merge-batch step" out_has '^CHAIN_STEP: [0-9]+/18 tuning '
check     "P3: the #39 broad teardown ran" out_has "$SWEEP"
check_not "P3: no scoped branch" out_has "$SCOPED"
check     "P3: the pool bracket restored the operator" log_has '^STAND-IN deploy\.sh operators range=default$'
check     "P3: green" exit_has '^CHAIN_RESULT: PASS [1-9][0-9]* FAIL 0 rc=0$'
check     "P3: certified" certified

# === S1: `update verify` (no tuning) — the sweeping stand-in is real ===============
# The non-tuning semantics are unchanged: update's own clean slate deletes
# EVERY harness quorum by name (here, the two pre-existing ones) before verify
# runs, and the #39 trap runs. This is the same stand-in J refuses to reach:
# had the runner let it run beside tuning, J would have seen exactly this.
SETUP_FN=setup_r1
run_chain s1 FAKE_UPDATE=sweep -- update verify
SETUP_FN=""
scenario_ready "S1 (update verify beside pre-existing quorums, sweeping update stand-in)"
check     "S1: two steps, the original update verify mode" out_has '^\[chain\] mode=update steps=2 '
check     "S1: the update stand-in ran its clean-slate sweep" log_has '^STAND-IN-SUITE update sweep$'
check     "S1: the sweep deleted the quorum in $QNS by name" log_has "^NAMEDELETE mgmt etcdcluster $QNS/eqo-three\$"
check     "S1: the sweep deleted the quorum in another namespace by name" log_has '^NAMEDELETE mgmt etcdcluster hub-b/eqo-one$'
s1_first_delete="$(grep -m1 -n '^NAMEDELETE ' "$S_KLOG" | cut -d: -f1 || true)"
s1_verify="$(grep -m1 -n '^STAND-IN verify\.sh$' "$S_KLOG" | cut -d: -f1 || true)"
check     "S1: the deletes came from update's own clean slate, before verify ran" \
  test -n "$s1_first_delete" -a -n "$s1_verify" -a "${s1_first_delete:-0}" -lt "${s1_verify:-0}"
check     "S1: both quorums are gone" sh -c '[ ! -e "$1" ] && [ ! -e "$2" ]' _ \
  "$S_STORE/mgmt/etcdcluster/$QNS/eqo-three.json" "$S_STORE/mgmt/etcdcluster/hub-b/eqo-one.json"
check     "S1: the #39 trap ran" out_has "$SWEEP"
check_not "S1: no scoped branch" out_has "$SCOPED"
check     "S1: green, stopped_at=-" exit_has '^stopped_at=-$'
check     "S1: certified" certified

# === B2: a non-tuning failure keeps the #39 sweep ================================
run_chain b2 FAKE_UPDATE=fail-with-quorum -- update
scenario_ready "B2 (a non-tuning chain fails leaving a quorum)"
check     "B2: stopped at update" exit_has '^stopped_at=update$'
check     "B2: the #39 sweep ran" out_has "$SWEEP"
check     "B2: the leftover was swept by name" log_has '^NAMEDELETE mgmt etcdcluster etcd-multicluster/eqo-update-leftover$'
check     "B2: the leftover is gone" gone mgmt/etcdcluster/etcd-multicluster/eqo-update-leftover

total=$((pass + failed))
if [ "$total" -lt 200 ]; then
  printf 'aws-tuning-chain-test: only %d checks ran — the battery lost checks\n' "$total" >&2
  exit 1
fi
printf 'aws-tuning-chain-test: %d/%d checks pass\n' "$pass" "$total"
[ "$failed" -eq 0 ] || exit 1

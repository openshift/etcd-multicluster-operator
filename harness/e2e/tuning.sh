#!/usr/bin/env bash
# E2E suite: tuning — #15's focused drill (ADR-0057), executed against the
# standing kind fleet. Self-contained and fail-fast: it owns a DEDICATED
# fleet — a read-only preflight refuses to run beside any standing
# EtcdCluster (any namespace), any object already carrying one of its
# fixture names, or any Dataplane carrying a data claim template this run
# did not set, BEFORE any mutation and BEFORE the cleanup trap is
# installed. It never sweeps a foreign quorum or its data. Every fixture
# it creates is registered from the CREATE RESPONSE's UID (never a UID
# adopted from a later independent GET) and removed only through an
# API-side UID-preconditioned DELETE (DeleteOptions on a raw DELETE), so
# an object another actor replaced under the same name is refused by the
# API server, never deleted; the Dataplane template it stamps is written
# through resourceVersion-tested JSON patches that restore each plane's
# COMPLETE prior value (absence included) only while the live value is
# still one this run set — a concurrent operator edit is never clobbered;
# and a cleanup step that cannot be verified is reported, never claimed
# successful. The one PVC-backed adoption act (E) is born on proven
# correctly sized claims; the temporary plane templates are removed at
# teardown.
#
#   A  Fresh baseline: a 3-member quorum created with NO spec.tuning is
#      admitted with nothing stored in the spec (fresh admission vs
#      stored schema defaults), stamped Baseline, and every member runs
#      the resolved production baseline: the canonical etcd args
#      (--quota-backend-bytes=8589934592, --snapshot-count=10000,
#      --heartbeat-interval=100, --election-timeout=1000,
#      --log-level=info, --metrics=extensive, --tls-min-version=TLS1.2),
#      300m/600Mi requests with no limits, the non-preempting
#      etcd-multicluster-member class, Member.status.appliedConfigHash
#      equal to the identity both operators derive, and the 8 GiB quota
#      gauge live on every endpoint.
#   B  Same-image config-only roll: logLevel Debug plus an explicit TLS
#      1.2 cipher-suite allowlist roll out under a continuous writer;
#      every member's args, identity and applied status advance, the
#      client still connects over the tightened TLS, and no keys are
#      lost.
#   C  Fail-closed guards, before any rollout:
#      C1 a REQUIRED unsupported TLS group (tls.curvePreferences) is
#         rejected at admission — the field exists in the schema
#         precisely so a policy that needs curve preferences cannot be
#         pruned into silence, and the refusal holds under an explicit
#         fieldValidation=Ignore server dry run too (kubectl patch has
#         no --field-validation flag; a CLI refusal is not an admission
#         refusal), with the stored spec and the member set proven
#         unchanged afterwards;
#      C2 a quota reduction of a running quorum is refused
#         (Updating=False/QuotaReductionRejected), no member moves;
#      C3 removing the explicit cipher-suite requirement (a TLS
#         lowering) is refused (TLSDowngradeRejected), no member moves;
#      C4 a COMBINED image+config roll naming a priority class the
#         planes do not carry is refused before any voter is taken down
#         (PriorityClassMissing, appliedImage unchanged, the tightened
#         TLS and the quota the members run preserved); fixing the class
#         lets the SAME combined target converge (image V1 -> V2 plus
#         the config edit), still under the writer, with the tightened
#         TLS carried on every member.
#   D  Maintenance, for real: 150 MiB of 1 MiB keys are written, deleted
#      and compacted until every voter is past BOTH fixed thresholds
#      (>=100 MiB on disk, >=45% fragmentation, rounded to .01), then
#      the hub-coordinated defrag cycle (Automatic by default on a
#      baseline quorum) is observed through its own events (scoped to the
#      quorum object's UID, so an earlier same-name run's events never
#      count) and a watch
#      on status.maintenance, proven established before the first write
#      and still running when the cycle closes, that records every
#      pending-list write in order: followers first, the Raft leader last
#      (judged against the leader read before the cycle, joined to the
#      member list by member ID, which must still lead in the same Raft
#      term after it), one voter per pass, and real reclaim on every
#      voter afterwards (each voter, by member ID, against its own
#      fragmented size read before the compaction) with every key intact
#      and the quorum healthy.
#   E  Legacy opt-in and durable removal: a quorum created paused and
#      pre-seeded with durable projection proof is stamped Legacy on its
#      first pass (the conservative branch), bootstraps PVC-BACKED on
#      the drill's 16Gi data claim template (the storage guard's proof:
#      bound claims, twice the 8 GiB production quota, owned by the
#      members themselves) while still rendering legacy (2 GiB
#      binary-default quota, no tuning flags, maintenance off);
#      maintenance alone adopts NO workload setting; one workload field
#      opts in and rolls the quorum to the resolved baseline — the 8 GiB
#      enrollment passes the capacity guard on the actual bound claims,
#      never on an unverifiable hostPath floor; clearing the workload
#      fields again never reverts it (the applied configuration is the
#      durable proof of enrollment, no roll follows).
#   F  Insufficient capacity guard on PVC-backed members: the Dataplanes
#      carry a 4Gi data claim template; a fresh quorum at a 1Gi quota
#      with a 4Gi floor binds 4Gi claims; raising the quota to 4Gi —
#      which needs 8Gi of bound capacity per member — is refused before
#      any voter is disturbed (Updating=False/InsufficientCapacity), and
#      the live members keep their identity, their claims and their 1Gi
#      gauge.
#   G  Effective settings on a restored 1 -> 3 quorum: the baseline
#      quorum is backed up to the in-cluster S3 mock (the drill's own
#      fixture, the backup drill's image), and a brand-new quorum
#      created from the snapshot with an explicit spec.tuning (4Gi
#      quota, snapshot every 5000, a creation-time 150/1500 Raft pair,
#      400m/1Gi requests, the same tightened TLS) restores, grows to 3
#      voters and runs exactly that effective configuration on every
#      member — the snapshot's keys intact, new writes landing.
#
# The three constants of the maintenance cycle (10 minutes, 100 MiB,
# 45%) are not knobs (ADR-0057): the drill waits out the cadence instead
# of configuring it. Budget ~90-120 minutes.
set -euo pipefail
# shellcheck source=lib.sh disable=SC1091
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
MEMBER_COUNT=3
MAIN="tuning-main"
LEGACY="tuning-legacy"
CAP="tuning-cap"
RESTORED="tuning-restored"
CRED_SECRET="tuning-backup-creds"
# The drill's OWN S3 mock fixture — the backup drill's IMAGE under a
# distinct name and NodePort, so the two drills never overwrite or tear
# down each other's mock, even run side by side (backup.sh owns
# etcd-quorum-s3mock:30900; this one owns tuning-s3mock:30905).
S3MOCK_NAME="tuning-s3mock"
S3MOCK_IMAGE="${REGISTRY_PULL_HOST}/etcd-quorum-s3mock:dev"
S3MOCK_NODEPORT=30905
# The region every SigV4 signature is minted for. Arbitrary on purpose:
# the mock never checks it, and the portability gate keeps real region
# literals out of portable files.
S3_REGION="kind-local-1"
# The PVC-backed acts (pvc.sh's shape): kind's local-path class. Act E's
# template proves room for the production 8 GiB enrollment (claims born
# at 16Gi, twice the quota the storage guard demands); act F's template
# is deliberately undersized so the guard's refusal is exercised.
STORAGE_CLASS="standard"
E_TEMPLATE_SIZE="16Gi"
CAP_TEMPLATE_SIZE="4Gi"
# The fragmentation payload: 150 x 1MiB values keep every voter past
# both thresholds (on-disk >= 100 MiB after the delete+compact, and the
# share of it no longer in use >= 45%).
FRAG_PREFIX="tuning-frag-"
FRAG_COUNT=150
FRAG_BYTES=1048576
# Act D's one small write after the compaction, under its own key: not a
# sentinel, not under FRAG_PREFIX, not the post-cycle write's key.
COMPACT_COMMIT_KEY="tuning-compact-commit"
# The maintenance cadence is fixed at ten minutes: the wait budget
# covers one full interval plus the cycle's own serial passes.
MAINT_CHECK_BUDGET_S=1500
MAINT_CYCLE_BUDGET_S=900

# --- read helpers -----------------------------------------------------------
q_field() { # <quorum> <jsonpath>
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath="$2" 2>/dev/null || true
}
q_healthy() { [ "$(q_field "$1" '{.status.conditions[?(@.type=="QuorumHealthy")].status}')" = True ]; }
# The member endpoints are re-read every time: a replacement roll
# recreates each member Service with new NodePorts, so a captured list
# goes stale the moment a roll finishes.
main_eps()     { q_field "$MAIN" '{.status.endpoints[*]}'; }
legacy_eps()   { q_field "$LEGACY" '{.status.endpoints[*]}'; }
cap_eps()      { q_field "$CAP" '{.status.endpoints[*]}'; }
restored_eps() { q_field "$RESTORED" '{.status.endpoints[*]}'; }
# Read helpers: a FAILED read is never an empty fleet and never an
# absence. --ignore-not-found makes a missing object an empty answer
# with exit 0, while an API/RBAC/connection error exits non-zero — so
# every predicate below reports "not yet" on a read failure (a wait
# keeps polling, a preflight fails loudly) instead of passing vacuously.
quorum_gone() {
  local out
  out="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    --ignore-not-found -o name 2>/dev/null)" || return 1
  [ -z "$out" ]
}
dp_status_is() {
  [ "$(kubectl --context "$MGMT" get dataplane "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="'"$2"'")].status}' 2>/dev/null || true)" = "$3" ]
}
ns_gone_everywhere() { # <namespace> — gone from every data plane
  local dp out
  for dp in "${DATA_PLANES[@]}"; do
    out="$(kubectl --context "$(kctx "$dp")" get namespace "$1" \
      --ignore-not-found -o name 2>/dev/null)" || return 1
    [ -z "$out" ] || return 1
  done
  return 0
}

# rejected <description> <expected-message-substring> <command...> — PASS
# iff the command fails AND its output names the substring (the update.sh
# helper, verbatim: a denial is proven by both the failure and the
# message).
rejected() {
  local desc="$1" want="$2"; shift 2
  local out=""
  if out="$("$@" 2>&1)"; then
    printf 'FAIL  %s (unexpectedly accepted)\n' "$desc"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  elif printf '%s' "$out" | grep -q "$want"; then
    printf 'PASS  %s\n' "$desc"
  else
    printf 'FAIL  %s (denied without naming %q) — denial output: %s\n' "$desc" "$want" "$out"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}

# cert_dir_for <quorum> — the quorum's client certificate material in a
# tmpdir (lib.sh's client_cert_dir is bound to cluster1; this suite runs
# four quorums).
cert_dir_for() {
  local dir; dir="$(mktemp -d /tmp/quorum-client-XXXXXX)"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "${1}-client-tls" \
    -o jsonpath='{.data.ca\.crt}'  | base64 -d > "$dir/ca.crt"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "${1}-client-tls" \
    -o jsonpath='{.data.tls\.crt}' | base64 -d > "$dir/tls.crt"
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "${1}-client-tls" \
    -o jsonpath='{.data.tls\.key}' | base64 -d > "$dir/tls.key"
  echo "$dir"
}

# --- the effective-configuration identity ------------------------------------
# effective_identity <quotaBytes> <snapshotCount> <heartbeat> <election>
#                   <cpuMillis> <memBytes> <class> <logLevel> <tlsMin> <suitesCsv|->
# The canonical Resolved JSON the member operator fingerprints
# (pkg/effectiveconfig, #15): the field order, the omitted empty suite
# list and the fixed extensive metrics level are the pinned encoding —
# the same convention Member.status.appliedConfigHash reports, so the
# suite recomputes it independently of both operators.
effective_identity() {
  local json suites=""
  if [ "${10}" != "-" ]; then
    suites=",\"tlsCipherSuites\":[$(printf '%s' "${10}" | tr ',' '\n' | sed 's/.*/"&"/' | paste -sd, -)]"
  fi
  json="$(printf '{"backendQuotaBytes":%s,"snapshotCount":%s,"heartbeatIntervalMillis":%s,"electionTimeoutMillis":%s,"cpuRequestMillis":%s,"memoryRequestBytes":%s,"cpuLimitMillis":0,"memoryLimitBytes":0,"priorityClassName":"%s","logLevel":"%s","metricsLevel":"Extensive","tlsMinVersion":"%s"%s}' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "$suites")"
  printf '%s' "$json" | sha256sum | cut -c1-16
}
BASELINE_ID="$(effective_identity 8589934592 10000 100 1000 300 629145600 etcd-multicluster-member Normal VersionTLS12 -)"
TUNED_ID="$(effective_identity 8589934592 10000 100 1000 300 629145600 etcd-multicluster-member Debug VersionTLS12 TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256)"
TUNED2_ID="$(effective_identity 8589934592 10000 100 1000 300 629145600 etcd-multicluster-member Normal VersionTLS12 TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256)"
RESTORED_ID="$(effective_identity 4294967296 5000 150 1500 400 1073741824 etcd-multicluster-member Normal VersionTLS12 TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256)"

# --- per-member live-truth helpers -------------------------------------------
pod_args() { # <plane> <planeNs> <member> — the etcd container's args
  kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" \
    -o jsonpath='{.spec.containers[?(@.name=="etcd")].args}' 2>/dev/null || true
}
pod_has_arg() { # <plane> <planeNs> <member> <substring>
  pod_args "$1" "$2" "$3" | grep -qF -- "$4"
}
pod_lacks_arg() { # <plane> <planeNs> <member> <substring> — the args must be READABLE:
  # a failed read (or a pod without an etcd container) never lacks anything
  local args
  args="$(kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" \
    -o jsonpath='{.spec.containers[?(@.name=="etcd")].args}' 2>/dev/null)" || return 1
  [ -n "$args" ] || return 1
  ! grep -qF -- "$4" <<< "$args"
}
member_hash_is() { # <plane> <planeNs> <member> <identity>
  [ "$(kubectl --context "$(kctx "$1")" -n "$2" get member "$3" -o jsonpath='{.status.appliedConfigHash}' 2>/dev/null || true)" = "$4" ]
}
member_hash_live() { # <plane> <planeNs> <member> — hash present and pinned to the LIVE pod
  local mh poduid pu
  mh="$(kubectl --context "$(kctx "$1")" -n "$2" get member "$3" -o jsonpath='{.status.appliedConfigHash}' 2>/dev/null || true)"
  poduid="$(kubectl --context "$(kctx "$1")" -n "$2" get member "$3" -o jsonpath='{.status.podUID}' 2>/dev/null || true)"
  pu="$(kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  [ -n "$mh" ] && [ -n "$pu" ] && [ "$poduid" = "$pu" ]
}
member_resources() { # <plane> <planeNs> <member> — "cpu memory"
  kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" \
    -o jsonpath='{.spec.containers[?(@.name=="etcd")].resources.requests.cpu} {.spec.containers[?(@.name=="etcd")].resources.requests.memory}' 2>/dev/null || true
}
member_priority() { # <plane> <planeNs> <member>
  kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" \
    -o jsonpath='{.spec.priorityClassName}' 2>/dev/null || true
}
member_no_limits() { # <plane> <planeNs> <member> — the baseline carries no limits
  [ -z "$(kubectl --context "$(kctx "$1")" -n "$2" get pod "$3" \
    -o jsonpath='{.spec.containers[?(@.name=="etcd")].resources.limits}' 2>/dev/null || true)" ]
}
member_uids() { # <quorum> <planeNs> — "<member> <member-uid> <pod-uid>" sorted
  local plane member
  while read -r plane member; do
    [ -n "$member" ] || continue
    printf '%s %s %s\n' "$member" \
      "$(kubectl --context "$(kctx "$plane")" -n "$2" get member "$member" -o jsonpath='{.metadata.uid}')" \
      "$(kubectl --context "$(kctx "$plane")" -n "$2" get pod "$member" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  done < <(placement_members "$QUORUM_NAMESPACE" "$1") | sort
}
# member_claim_proven <plane> <planeNs> <member> <want-size> — the member's
# data claim is Bound on the drill's class, carries <want-size> of ACTUAL
# capacity (read from the claim's own status.capacity, never assumed from
# the request), and is controlled by the member itself: exactly the bound
# claim the storage guard's quota-raise check reads (ADR-0057 D4).
member_claim_proven() {
  kubectl --context "$(kctx "$1")" -n "$2" get pvc "$3-data" -o json | jq -e \
    --arg class "$STORAGE_CLASS" --arg size "$4" --arg member "$3" '
    .status.phase == "Bound"
    and .spec.storageClassName == $class
    and .status.capacity.storage == $size
    and any(.metadata.ownerReferences[]?; .kind == "Member" and .name == $member and .controller == true)' >/dev/null
}

# --- absence reads: a failed read is never an absence ---------------------------
# Every "nothing there" check captures kubectl's output and its exit status
# on its own. An inline `[ -z "$(kubectl ...)" ]` or `! kubectl ... | grep -q`
# reads an API, RBAC or connection error (empty stdout) as the very absence
# it asserts.
q_field_empty() { # <quorum> <jsonpath> — EMPTY on a readable object
  local v
  v="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath="$2" 2>/dev/null)" || return 1
  [ -z "$v" ]
}
member_field_empty() { # <plane> <planeNs> <member> <jsonpath> — EMPTY on a readable Member
  local v
  v="$(kubectl --context "$(kctx "$1")" -n "$2" get member "$3" -o jsonpath="$4" 2>/dev/null)" || return 1
  [ -z "$v" ]
}
updating_reason_none_of() { # <quorum> <reason>... — the Updating reason is READABLE and none of them
  local v r
  v="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="Updating")].reason}' 2>/dev/null)" || return 1
  shift
  for r in "$@"; do
    [ "$v" != "$r" ] || return 1
  done
}
no_claims_in() { # <plane> <planeNs> — the plane lists no claim in the namespace
  local out
  out="$(kubectl --context "$(kctx "$1")" get pvc -A --no-headers 2>/dev/null)" || return 1
  ! grep -q -- "^$2 " <<< "$out"
}
no_claims_on() { # <plane> — the plane lists no claim in any namespace
  local out
  out="$(kubectl --context "$(kctx "$1")" get pvc -A --no-headers 2>/dev/null)" || return 1
  [ -z "$out" ]
}
no_volumes_on() { # <plane> — the plane lists no persistent volume
  local out
  out="$(kubectl --context "$(kctx "$1")" get pv --no-headers 2>/dev/null)" || return 1
  [ -z "$out" ]
}
# same_identity <before> <after> — both member_uids snapshots complete
# (MEMBER_COUNT lines of "<member> <member-uid> <pod-uid>") and identical: a
# failed read leaves a field (or the whole snapshot) empty and can never pass
# as "unchanged". Byte-identical to the EKS suite's (the EKS battery checks).
same_identity() {
  [ "$1" = "$2" ] && awk -v want="$MEMBER_COUNT" 'NF != 3 { bad = 1 } END { exit (bad || NR != want) }' <<< "$1"
}

# The two pure predicates below are byte-identical to the EKS suite's
# (harness/aws/e2e/tuning.sh); harness/aws-tuning-safety-test.sh fails on
# any drift, so the kind and EKS drills judge the same live shapes the
# same way.
#
# quota_all_json reads etcd's own field: `etcdctl endpoint status -w json`
# reports the backend quota as Status.dbSizeQuota (etcd 3.6). A 3.5
# etcdctl omits the field entirely, even against a 3.6 server, so an
# absent or non-numeric value is never a pass — it means the client
# cannot report the quota, never that the quota is right.
quota_all_json() { # <endpoint-status-json> <want-bytes> — the live quota (Status.dbSizeQuota) on every endpoint
  printf '%s' "$1" | jq -e --argjson want "$2" \
    'length > 0 and all(.[]; (.Status.dbSizeQuota | type) == "number" and .Status.dbSizeQuota == $want)' >/dev/null
}
priority_class_ok_json() { # <priorityclass-json> — non-global-default, PreemptNever (ADR-0057 D8)
  printf '%s' "$1" | jq -e '((.globalDefault // false) == false) and .preemptionPolicy == "Never"' >/dev/null
}
# Also byte-identical to the EKS suite's (the EKS battery checks): act D's
# per-voter reads and the leader join. A voter is its etcd member ID
# (Status.header.member_id of the endpoint that answered), never a list
# position or a URL string.
#
# voter_rows_json <endpoint-status-json> <want> — "<member-id> <dbSize>
# <dbSizeInUse>" per voter, sorted by member ID, only when the read holds
# exactly <want> rows with distinct numeric member IDs and numeric sizes;
# anything else (no rows, a lost voter, a duplicate, a non-number) prints
# nothing and fails.
voter_rows_json() {
  printf '%s' "$1" | jq -r --argjson want "$2" '
    if type == "array" and length == $want
       and all(.[]; (.Status.header.member_id | type) == "number"
                    and (.Status.dbSize | type) == "number"
                    and (.Status.dbSizeInUse | type) == "number")
       and ([.[].Status.header.member_id] | unique | length) == $want
    then sort_by(.Status.header.member_id)[] | "\(.Status.header.member_id) \(.Status.dbSize) \(.Status.dbSizeInUse)"
    else error("not exactly \($want) identified voters") end' 2>/dev/null || return 1
}
voter_sizes_json() { # <endpoint-status-json> <want> — "<member-id>=<dbSize> ..." per voter, or nothing and a failure
  local rows
  rows="$(voter_rows_json "$1" "$2")" || return 1
  awk '{ printf "%s%s=%s", (NR > 1 ? " " : ""), $1, $2 } END { if (NR == 0) exit 1; printf "\n" }' <<< "$rows"
}
# voters_reclaimed_ok <before> <after> <want> — both "<member-id>=<dbSize> ..."
# with exactly <want> distinct voters and the SAME voters, and every voter's
# dbSize halved against its OWN before (never a sorted pairing that could
# match an unreclaimed voter with another voter's larger baseline).
voters_reclaimed_ok() {
  awk -v b="$1" -v a="$2" -v want="$3" 'BEGIN {
    nb = split(b, bb, " "); na = split(a, aa, " ")
    if (want < 1 || nb != want || na != want) exit 1
    for (i = 1; i <= nb; i++) {
      if (split(bb[i], kv, "=") != 2 || kv[2] !~ /^[0-9]+$/ || (kv[1] in B)) exit 1
      B[kv[1]] = kv[2] + 0
    }
    for (i = 1; i <= na; i++) {
      if (split(aa[i], kv, "=") != 2 || kv[2] !~ /^[0-9]+$/ || !(kv[1] in B) || (kv[1] in A)) exit 1
      A[kv[1]] = 1
      if (kv[2] * 2 >= B[kv[1]]) exit 1
    }
    exit 0 }'
}
# leader_term_json <endpoint-status-json> <member-list-json> — "<leader name>
# <raft term>": exactly one endpoint reports itself the leader (Status.leader
# equal to its own member ID), and the member list names that member ID
# once. The join is by member ID, never by URL text (a scheme, a trailing
# slash or a hostname for an address can never yield an empty leader); an
# ambiguous or unknown leader fails.
leader_term_json() {
  jq -nr --argjson s "$1" --argjson m "$2" '
    [$s[]? | select((.Status.leader | type) == "number" and .Status.leader == .Status.header.member_id)] as $l
    | if ($l | length) == 1 and (($l[0].Status.raftTerm | type) == "number") then
        [$m.members[]? | select(.ID == $l[0].Status.leader) | .name | select(type == "string" and length > 0)] as $n
        | if ($n | length) == 1 then "\($n[0]) \($l[0].Status.raftTerm)" else error("the leader is not one listed member") end
      else error("no single leader") end' 2>/dev/null || return 1
}

# quota_gauge_ok <certdir> <endpoints> <want-bytes> — the LIVE quota on
# every endpoint (etcdctl endpoint status --cluster, the assertion truth
# the #15 evidence used). It needs the devcontainer's etcdctl to be a 3.6
# release (.devcontainer/Containerfile ETCDCTL_VERSION, the release the
# top rung measures): an older client drops Status.dbSizeQuota and the
# gauge fails closed.
quota_gauge_ok() {
  local got
  got="$(etcd_client "$1" "$2" endpoint status --cluster -w json 2>/dev/null || true)"
  [ -n "$got" ] || return 1
  quota_all_json "$got" "$3"
}
voters_ok() { # <certdir> <endpoints> <want> — <want> voters, no learners
  local members
  members="$(etcd_client "$1" "$2" member list -w json 2>/dev/null || true)"
  [ -n "$members" ] || return 1
  echo "$members" | jq -e --argjson want "$3" \
    '(.members | length) == $want and ([.members[] | select(.isLearner == true)] | length) == 0' >/dev/null
}

# The class the baseline names exists on every plane, non-preempting and
# not a global default (the member manifests install it, #15). The API
# omits a false globalDefault, so an absent key is the non-default shape;
# a missing class (or a failed read) never passes.
member_class_shape_ok() { # <plane> <class>
  local pc
  pc="$(kubectl --context "$(kctx "$1")" get priorityclass "$2" -o json 2>/dev/null)" || return 1
  priority_class_ok_json "$pc"
}

# --- maintenance (Act D) helpers ----------------------------------------------
# Every act D read names its voters: exactly $MEMBER_COUNT rows, keyed by
# member ID. A failed read, a lost or duplicated voter, or a non-numeric
# field fails — zero rows can never pass as "every voter".
voter_sizes() { # <certdir> <endpoints> — "<member-id>=<dbSize> ..." for every voter, or a failure
  local status
  status="$(etcd_client "$1" "$2" endpoint status --cluster -w json 2>/dev/null)" || return 1
  voter_sizes_json "$status" "$MEMBER_COUNT"
}
all_past_thresholds() { # <certdir> <endpoints> — every one of the $MEMBER_COUNT voters past BOTH fixed thresholds
  local status rows id size inuse
  status="$(etcd_client "$1" "$2" endpoint status --cluster -w json 2>/dev/null)" || return 1
  rows="$(voter_rows_json "$status" "$MEMBER_COUNT")" || return 1
  while read -r id size inuse; do
    [ -n "$id" ] && [ -n "$size" ] || return 1
    [ "$size" -ge $((100 * 1024 * 1024)) ] || return 1
    awk -v s="$size" -v u="$inuse" 'BEGIN { if (s <= 0 || u >= s || (s - u) / s * 100 < 45) exit 1 }' || return 1
  done <<< "$rows"
  return 0
}
all_reclaimed() { # <certdir> <endpoints> <before> — every voter's dbSize halved against ITS OWN before
  local after
  after="$(voter_sizes "$1" "$2")" || return 1
  voters_reclaimed_ok "$3" "$after" "$MEMBER_COUNT"
}
# all_past_thresholds_or_reclaimed <certdir> <endpoints> <before> — act D's
# eligibility wait: every voter past both thresholds, OR every voter already
# reclaimed against the fragmented baseline. The cadence tick can land the
# moment the compaction-commit write makes the quorum eligible, and the
# cycle can defragment every voter before the first poll: only a
# defragmentation shrinks a voter's dbSize, and the operator defragments
# only voters past the thresholds, so a halved voter proves its eligibility
# was reached — the wait cannot miss a cycle it cannot outrun.
all_past_thresholds_or_reclaimed() {
  all_past_thresholds "$1" "$2" || all_reclaimed "$1" "$2" "$3"
}
leader_term() { # <certdir> <endpoints> — "<leader member name> <raft term>", both from ONE status read
  local status members
  status="$(etcd_client "$1" "$2" endpoint status --cluster -w json 2>/dev/null)" || return 1
  members="$(etcd_client "$1" "$2" member list -w json 2>/dev/null)" || return 1
  leader_term_json "$status" "$members"
}
# leader_last_samples_ok <file> — every recorded "<leader>;<pending csv>"
# sample with the leader present and >=2 pending voters has the leader
# LAST, and at least one such sample was recorded.
leader_last_samples_ok() {
  awk -F';' '
    { n = split($2, a, ",")
      if (n < 2 || $1 == "" || $1 == "unknown") next
      found = 0
      for (i = 1; i <= n; i++) if (a[i] == $1) found = i
      if (found == 0) next
      if (found != n) { bad = 1 } else { ok = 1 } }
    END { if (bad || !ok) exit 1 }' "$1"
}
# leader_held <before> <after> — both leader_term reads succeeded and are
# identical: the same voter led in the same Raft term at both reads, so no
# election ran in between (any leadership change, a flap back included,
# advances the term) and that voter led at every pending-list write the
# watch recorded in between. The kind and EKS bodies are byte-identical.
leader_held() {
  [ -n "${1%% *}" ] && [ "${1#* }" != "$1" ] && [ -n "${1#* }" ] && [ "$1" = "$2" ]
}
# --- act D's DefragStarted events: THIS quorum object's, by UID -----------------
# A rerun founds a quorum under the same name, and the API server keeps
# events for an hour: an earlier run's DefragStarted event is still listed
# by name when act D starts, and its expiry mid-wait cancels the new one in
# a by-name count (before=1, then 1 again: never "more"). Every count is
# therefore scoped to the object's UID, read once and fail-closed.
quorum_uid() { # <quorum> — the live object's UID; fails (prints nothing) on a failed
  # read, an empty UID, or a UID other than the one this run's create
  # response registered (owned_register): never another object's UID.
  local uid
  uid="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.metadata.uid}' 2>/dev/null)" || return 1
  [ -n "$uid" ] && [ "$uid" = "${OWNED[etcdcluster/$1]:-}" ] || return 1
  printf '%s\n' "$uid"
}
defrag_started_count() { # <quorum-uid> — DefragStarted events on THAT object ($MAIN by name
  # and by UID); a failed read, or no UID, fails — never "0 events"
  local out
  [ -n "${1:-}" ] || return 1
  out="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get events \
    --field-selector "involvedObject.uid=$1,involvedObject.name=$MAIN,reason=DefragStarted" -o name 2>/dev/null)" || return 1
  grep -c . <<< "$out" || true
}
defrag_started_since() { # <quorum-uid> <before> — that object has MORE DefragStarted
  # events than <before>; a failed read is never a new event
  local n
  n="$(defrag_started_count "$1")" || return 1
  [ "$n" -gt "$2" ]
}

# --- the act D quorum watch ------------------------------------------------------
# The cycle persists the pending list (every voter past the thresholds,
# followers first and the leader last) in its own status write at its start,
# and again, one voter shorter, before each defragmentation. A whole cycle
# can finish inside a second, far inside any poll interval, and the API
# events cannot carry the order (repeats aggregate into the first object), so
# act D WATCHES the quorum object: kubectl's `get --watch -o json` prints the
# object once and then once per change, in resourceVersion order.
#
# maint_watch_reader <samples-file> <leader> [<live-marker>] — the watch's
# consumer: reads the JSON stream on stdin (pretty-printed objects back to
# back; a watch event's .object is unwrapped) and appends "<leader>;<pending
# csv>" for every object whose status.maintenance.pendingMembers is
# non-empty, in arrival order. The first object it reads creates
# <live-marker>: the proof the watch is established (kubectl prints the
# object it watches from before any change). It ends at EOF (the watch
# stopped, or its connection dropped) and then creates <live-marker>.eof;
# a truncated last object ends the stream without a sample, never with a
# guessed one.
maint_watch_reader() {
  local obj pend
  { jq --unbuffered -c 'if type == "object" and (.object | type) == "object" then .object else . end' 2>/dev/null || true; } \
    | while IFS= read -r obj; do
        if [ -n "${3:-}" ] && [ ! -e "$3" ]; then
          : > "$3"
        fi
        pend="$(printf '%s' "$obj" | jq -r '[.status.maintenance.pendingMembers[]?.name] | join(",")' 2>/dev/null || true)"
        if [ -n "$pend" ]; then
          printf '%s;%s\n' "$2" "$pend" >> "$1"
        fi
      done
  if [ -n "${3:-}" ]; then
    : > "$3.eof"
  fi
}
# maint_watch_start <leader> — kubectl's watch on $MAIN writes into a FIFO
# that maint_watch_reader drains into $MAINT_SAMPLES. This shell opens the
# FIFO read-write first (on Linux that never blocks), so neither background
# open waits on the other; each child and then this shell close that
# descriptor, leaving the watch the FIFO's only writer: the reader sees EOF
# the moment the watch exits. Both PIDs are recorded — the watch's is
# kubectl's own — for maint_watch_stop and cleanup. The watch's stderr is
# kept beside the FIFO for maint_watch_stop's evidence line.
maint_watch_start() {
  local hold
  MAINT_WATCH_STATE=""
  MAINT_FIFO_DIR="$(mktemp -d /tmp/quorum-tuning-watch-XXXXXX)"
  mkfifo "$MAINT_FIFO_DIR/watch"
  exec {hold}<>"$MAINT_FIFO_DIR/watch"
  maint_watch_reader "$MAINT_SAMPLES" "$1" "$MAINT_FIFO_DIR/live" < "$MAINT_FIFO_DIR/watch" {hold}>&- &
  MAINT_PID=$!
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$MAIN" --watch -o json \
    > "$MAINT_FIFO_DIR/watch" 2> "$MAINT_FIFO_DIR/watch.err" {hold}>&- &
  MAINT_WATCH_PID=$!
  exec {hold}>&-
}
# maint_watch_live — the reader has read the watch's first object: the
# watch is established and every later status write reaches the samples.
maint_watch_live() { [ -n "${MAINT_FIFO_DIR:-}" ] && [ -e "$MAINT_FIFO_DIR/live" ]; }
# maint_watch_stop — stop the watch and reap it, then reap the reader once
# it has drained what the watch already wrote (EOF), and remove the FIFO.
# Safe to call twice and from cleanup. The watch's exit status and the tail
# of its stderr go to the evidence log. A watch that had already ended
# before it was stopped (its connection dropped, or the server closed it:
# the reader saw EOF first, or the PID was already gone) is reported, and
# MAINT_WATCH_STATE is "complete" only for a watch that was established
# and still running when stopped — anything else is "incomplete", and the
# leader-last assertion fails however many samples it recorded.
maint_watch_stop() {
  local early=0 rc=0 live=0
  if [ -n "${MAINT_WATCH_PID:-}" ]; then
    if [ -n "${MAINT_FIFO_DIR:-}" ] && [ -e "$MAINT_FIFO_DIR/live.eof" ]; then
      early=1
    fi
    if ! kill "$MAINT_WATCH_PID" 2>/dev/null; then
      early=1
    fi
    if [ "$early" -eq 1 ]; then
      log "act D: the quorum watch had already ended before it was stopped (connection dropped or closed by the server) — later status writes were not observed"
    fi
    wait "$MAINT_WATCH_PID" 2>/dev/null || rc=$?
    MAINT_WATCH_PID=""
    log "act D: the quorum watch exited with status $rc"
    if [ -n "${MAINT_FIFO_DIR:-}" ] && [ -s "$MAINT_FIFO_DIR/watch.err" ]; then
      log "act D: the quorum watch's stderr (last 5 lines): $(tail -n 5 "$MAINT_FIFO_DIR/watch.err" | tr '\n' ' ' || true)"
    fi
  fi
  if [ -n "${MAINT_PID:-}" ]; then
    wait "$MAINT_PID" 2>/dev/null || true
    MAINT_PID=""
  fi
  if [ -n "${MAINT_FIFO_DIR:-}" ]; then
    if [ -e "$MAINT_FIFO_DIR/live" ]; then
      live=1
    fi
    if [ "$live" -eq 1 ] && [ "$early" -eq 0 ]; then
      MAINT_WATCH_STATE=complete
    else
      MAINT_WATCH_STATE=incomplete
    fi
    rm -rf "$MAINT_FIFO_DIR"
    MAINT_FIFO_DIR=""
  fi
}
# leader_last_trace_ok <samples-file> — the watch covered the whole cycle
# (established before the fragmentation writes, still running after the
# cycle closed) AND its samples put the leader last.
leader_last_trace_ok() {
  [ "${MAINT_WATCH_STATE:-}" = complete ] && leader_last_samples_ok "$1"
}

# --- the writer (acts B and C) ------------------------------------------------
writer_failures() { grep -c write-failure "$RESULTS" 2>/dev/null || true; }
writer_recovered() { # <label> — the write path acknowledged a new write
  local label="$1" v0 v deadline
  deadline=$(( $(date +%s) + 300 ))
  v0=""
  while :; do
    v="$(etcd_client "$MAIN_CERT" "$(main_eps)" get counter --print-value-only 2>/dev/null || true)"
    if [ -z "$v0" ]; then
      v0="$v"
    elif [ -n "$v" ] && [ "$v" -gt "$v0" ]; then
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "[$label] the writer acknowledged no write within 300s (counter stuck at '${v:-unreadable}')"
    fi
    sleep 2
  done
}
assert_writer_bounded() { # <label> <before-count> <windows>
  local label="$1" before="$2" windows="$3" delta
  writer_recovered "$label"
  delta=$(( $(writer_failures) - before ))
  assert "[$label] writer failures bounded (got $delta over $windows member-restart window(s))" \
    test "$delta" -le $((3 * windows))
}

# --- sentinels -----------------------------------------------------------------
declare -a SENT_KEYS=() SENT_VALS=()
for i in $(seq 1 12); do
  SENT_KEYS+=("tuning-sentinel-$i"); SENT_VALS+=("sentinel-$$-$i")
done
sentinels_intact() { # <certdir> <endpoints>
  local idx got
  for idx in "${!SENT_KEYS[@]}"; do
    got="$(etcd_client "$1" "$2" get "${SENT_KEYS[$idx]}" --print-value-only 2>/dev/null || true)"
    [ "$got" = "${SENT_VALS[$idx]}" ] || return 1
  done
}

# --- run ownership: the drill only touches what it can prove it created --------
# Every fixture is registered from the UID the API RETURNED in the create
# response — never a UID adopted from a later independent GET, which would
# own whatever a racer put under the name between create and read. Every
# deletion — the trap cleanup, the in-suite teardown, each act's own
# removal — goes through owned_delete: a raw DELETE carrying DeleteOptions
# with a UID precondition, so the API SERVER refuses (409 Conflict) when
# the object is no longer the one this run created. A bare name-keyed
# delete is never issued: a read-then-delete race cannot delete a foreign
# same-name object because no client-side check participates in the
# decision. A read failure is never absence (it fails closed); an
# unregistered object is never deleted; a step that cannot be verified is
# counted and reported, never claimed successful.
declare -A OWNED=()      # "<kind>/<name>" -> the UID from this run's create response
CLEANUP_ERRORS=0
owned_register() { # <kind> <name> <create-response-json> — record the UID the API
  # returned at creation. The response must prove ownership — kind, name
  # and a fresh UID — or the object stays unregistered (and is therefore
  # never deleted by this run) and the failure is counted.
  local kind="$1" name="$2" resp="$3" uid rname rkind
  uid="$(printf '%s' "$resp" | jq -r '.metadata.uid // ""' 2>/dev/null)" || uid=""
  rname="$(printf '%s' "$resp" | jq -r '.metadata.name // ""' 2>/dev/null)" || rname=""
  rkind="$(printf '%s' "$resp" | jq -r '.kind // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]')" || rkind=""
  if [ -z "$uid" ] || [ "$rname" != "$name" ] || [ "$rkind" != "$kind" ]; then
    log "WARN: the create response for $kind $name does not prove this run's ownership (kind=${rkind:-none} name=${rname:-none} uid=${uid:-none}) — NOT registered, this run will never delete it"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  fi
  OWNED["$kind/$name"]="$uid"
}
raw_delete_path() { # <kind> <name> — the API path of the UID-preconditioned DELETE
  case "$1" in
    etcdcluster) printf '/apis/etcd-multicluster.managed.openshift.io/v1alpha1/namespaces/%s/etcdclusters/%s' "$QUORUM_NAMESPACE" "$2" ;;
    deployment)   printf '/apis/apps/v1/namespaces/%s/deployments/%s' "$QUORUM_NAMESPACE" "$2" ;;
    service)      printf '/api/v1/namespaces/%s/services/%s' "$QUORUM_NAMESPACE" "$2" ;;
    secret)       printf '/api/v1/namespaces/%s/secrets/%s' "$QUORUM_NAMESPACE" "$2" ;;
    configmap)    printf '/api/v1/namespaces/%s/configmaps/%s' "$QUORUM_NAMESPACE" "$2" ;;
    *) printf 'raw_delete_path: unknown kind %s\n' "$1" >&2; return 1 ;;
  esac
}
owned_delete() { # <kind> <name> [--wait=false] — DELETE only this run's own object,
  # through an API-side UID precondition. Fails closed (returns 1 after
  # counting) on every refusal or unverified step; callers keep going —
  # the counter is the report, never a false green.
  local kind="$1" name="$2" path uid out rc
  shift 2
  local do_wait=1
  if [ "${1:-}" = "--wait=false" ]; then do_wait=0; fi
  uid="${OWNED[$kind/$name]:-}"
  if [ -z "$uid" ]; then
    log "WARN: cleanup: $kind $name was never registered from a create response — NOT deleted (never a name-only delete)"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  fi
  path="$(raw_delete_path "$kind" "$name")" || {
    log "WARN: cleanup: no raw DELETE path for $kind $name — NOT deleted"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  }
  rc=0
  out="$(kubectl --context "$MGMT" delete --raw "$path" -f - \
    <<<"$(printf '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"%s"}}' "$uid")" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    log "cleanup: removed this run's $kind $name (uid-preconditioned delete accepted)"
    if [ "$do_wait" = 0 ]; then
      return 0
    fi
    if owned_wait_gone "$kind" "$name" 120; then
      return 0
    fi
    log "WARN: cleanup: $kind $name still present (or unreadable) after the accepted delete — removal unverified"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  fi
  if printf '%s' "$out" | grep -q 'NotFound'; then
    return 0 # already gone: nothing of ours remains
  fi
  if printf '%s' "$out" | grep -qiE 'Conflict|precondition'; then
    log "WARN: cleanup: $kind $name exists but is NOT this run's (the API refused the UID precondition) — NOT deleted"
  else
    log "WARN: cleanup: deleting $kind $name failed (API/RBAC error) — removal unverified, manual removal needed: $out"
  fi
  CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
  return 1
}
owned_wait_gone() { # <kind> <name> <budget-s> — poll until the object is truly gone.
  # A read failure is never absence: it fails the wait (never passes it).
  local kind="$1" name="$2" out
  local deadline=$(( $(date +%s) + "$3" ))
  while :; do
    out="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get "$kind" "$name" \
      --ignore-not-found -o name 2>/dev/null)" || return 1
    if [ -z "$out" ]; then
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

# --- the Dataplane storage patch (the pvc.sh shape), owned end to end -----------
# The data claim template is PLANE-WIDE state the drill borrows. The
# preflight requires every Dataplane template-free, so the pre-run state
# is provably "absent". Every write below is a JSON patch carrying an
# API-side resourceVersion test: the read that observes the current state
# and the write that changes it share one resourceVersion, so ANY
# intervening edit — another worker, the operator, a label, an access
# mode, another template — fails the whole write instead of being
# overwritten. The compared and restored value is the COMPLETE
# volumeClaimTemplates list from that one read (absence kept distinct
# from an empty list), never a name/class/size projection. A successful
# mutation is recorded from the WRITE RESPONSE before any readback, so a
# failing readback cannot strand an untracked change; a partial failure
# rolls back every plane this call already stamped, each to its own
# complete prior value; the pre-run state is restored only where the live
# value is still one this run set.
declare -A DP_SET=()     # dp -> the canonical template list this run last stamped ("" never stored)
volume_templates_json() { # <size> — the drill's own data claim template list (the complete value)
  printf '%s' '[{"name":"data","spec":{"accessModes":["ReadWriteOnce"],"storageClassName":"'"$STORAGE_CLASS"'","resources":{"requests":{"storage":"'"$1"'"}}}}]'
}
canon() { # canonical JSON: key order and whitespace can never break equality
  jq -cS .
}
plane_read() { # <dp> — ONE read: "<resourceVersion>\n<canonical template list; empty
  # line when absent>". The rv and the COMPLETE current value come from a
  # single read, the pair every write below tests atomically.
  kubectl --context "$MGMT" get dataplane "$1" -o json | jq -r '
    def canon: walk(if type == "object" then (to_entries | sort_by(.key) | from_entries) else . end);
    [ .metadata.resourceVersion,
      (if .spec.volumeClaimTemplates == null then "" else (.spec.volumeClaimTemplates | canon | tojson) end) ]
    | .[]'
}
plane_rv() { # <plane-read-output> — the resourceVersion half
  printf '%s' "${1%%$'\n'*}"
}
plane_cur() { # <plane-read-output> — the complete template list half ("" when absent)
  if [[ "$1" == *$'\n'* ]]; then
    printf '%s' "${1#*$'\n'}"
  else
    printf ''
  fi
}
plane_write() { # <dp> <rv> <add|replace|remove> [value-json] — one RV-tested JSON
  # patch to the template field only; prints the write response, the
  # post-write object as JSON (-o json: without it kubectl prints only its
  # human "<resource>/<name> patched" line, which carries no template to
  # compare). The test op names the rv from the caller's single read: the
  # API applies the patch only if the object still carries it.
  local ops
  if [ "$3" = remove ]; then
    ops="$(printf '[{"op":"test","path":"/metadata/resourceVersion","value":"%s"},{"op":"remove","path":"/spec/volumeClaimTemplates"}]' "$2")"
  else
    ops="$(printf '[{"op":"test","path":"/metadata/resourceVersion","value":"%s"},{"op":"%s","path":"/spec/volumeClaimTemplates","value":%s}]' "$2" "$3" "$4")"
  fi
  kubectl --context "$MGMT" patch dataplane "$1" --type=json -p "$ops" -o json
}
plane_response_tpl() { # <write-response-json> — the canonical template list in a write
  # response ("" when absent); a non-JSON response yields "" (the caller
  # compares against what it stamped)
  printf '%s' "$1" | jq -r '
    def canon: walk(if type == "object" then (to_entries | sort_by(.key) | from_entries) else . end);
    if .spec.volumeClaimTemplates == null then "" else (.spec.volumeClaimTemplates | canon | tojson) end' 2>/dev/null || printf ''
}
dataplane_template_free() { # <dp> — exit 0 iff NO template is set (a read failure is not free;
  # an EMPTY list is a foreign shape, not a free plane)
  local read
  read="$(plane_read "$1")" || return 1
  [ -z "$(plane_cur "$read")" ]
}
dataplane_stamped() { # <dp> <size> — the drill's own template at <size> is live
  local read
  read="$(plane_read "$1")" || return 1
  [ "$(plane_cur "$read")" = "$(volume_templates_json "$2" | canon)" ]
}
plane_restore() { # <dp> <prior> — put one Dataplane back to its COMPLETE prior value
  # ("" = absent), only while it still carries what this run stamped: the
  # value check and the RV test share one read, so an intervening edit
  # fails the write instead of being clobbered. Returns 1 — after
  # reporting — when the restore cannot be verified. The mutation is
  # recorded from the write response before any readback.
  local dp="$1" prior="$2" read rv cur out
  read="$(plane_read "$dp")" || {
    log "WARN: cleanup: cannot read Dataplane $dp's template (API/RBAC error) — NOT restored, removal unverified"
    return 1
  }
  rv="$(plane_rv "$read")"
  cur="$(plane_cur "$read")"
  if [ "$cur" = "$prior" ]; then
    # already the prior state (whatever put it there) — nothing to write
    if [ -z "$prior" ]; then
      if [ -n "${DP_SET[$dp]:-}" ]; then unset "DP_SET[$dp]"; fi
    else
      DP_SET[$dp]="$prior"
    fi
    return 0
  fi
  if [ "$cur" != "${DP_SET[$dp]:-}" ]; then
    log "WARN: cleanup: Dataplane $dp's template changed since this run set it ($cur, this run set ${DP_SET[$dp]:-none}) — NOT restored"
    return 1
  fi
  out=""
  if [ -z "$prior" ]; then
    if out="$(plane_write "$dp" "$rv" remove 2>&1)"; then
      if [ -n "${DP_SET[$dp]:-}" ]; then unset "DP_SET[$dp]"; fi
      return 0
    fi
  else
    if out="$(plane_write "$dp" "$rv" replace "$prior" 2>&1)"; then
      if [ "$(plane_response_tpl "$out")" = "$prior" ]; then
        DP_SET[$dp]="$prior"
        return 0
      fi
      log "WARN: cleanup: restoring Dataplane $dp's template left an unexpected value (write response: $out) — manual removal needed"
      return 1
    fi
  fi
  log "WARN: cleanup: restoring Dataplane $dp's template failed (API/RBAC error) — manual removal needed: $out"
  return 1
}
patch_planes() { # <size> — stamp the drill's data claim template on every Dataplane.
  # Fails closed (returns 1) after rolling back EVERY plane this call
  # already stamped, each to its own complete prior value; the caller
  # fails the suite with its act's context.
  local dp read rv cur op out got want p err
  declare -A this_set=() this_prior=()
  want="$(volume_templates_json "$1" | canon)"
  for dp in "${DATA_PLANES[@]}"; do
    if ! read="$(plane_read "$dp")"; then
      err="cannot read Dataplane $dp's current data claim template — refusing to patch over an unreadable value"
      break
    fi
    rv="$(plane_rv "$read")"
    cur="$(plane_cur "$read")"
    if [ -n "$cur" ] && [ "$cur" != "${DP_SET[$dp]:-}" ]; then
      err="Dataplane $dp carries a data claim template this run did not set ($cur) — refusing to overwrite a foreign template"
      break
    fi
    this_prior["$dp"]="$cur" # absent (the preflight proved it) or this run's own earlier value
    if [ -n "$cur" ]; then op=replace; else op=add; fi
    if ! out="$(plane_write "$dp" "$rv" "$op" "$want" 2>&1)"; then
      err="patching Dataplane $dp with the $1 data claim template failed: $out"
      break
    fi
    # The mutation is tracked from the WRITE RESPONSE before any
    # readback, so a failing readback cannot strand an untracked change.
    DP_SET[$dp]="$want"
    this_set["$dp"]=1
    got="$(plane_response_tpl "$out")"
    if [ "$got" != "$want" ]; then
      err="Dataplane $dp does not carry the template this run just stamped (write response: $out)"
      break
    fi
  done
  if [ -n "${err:-}" ]; then
    # Roll back EVERY plane this call already stamped, each to its own
    # complete prior value, before reporting.
    for p in "${!this_set[@]}"; do
      plane_restore "$p" "${this_prior[$p]}" || true
    done
    log "FAIL: patch_planes: $err"
    return 1
  fi
  log "Dataplanes ${DATA_PLANES[*]} carry the drill's $STORAGE_CLASS $1 data claim template"
}
restore_planes() { # safe in an EXIT trap: put every plane still carrying this run's
  # template back to the pre-run state (absent — the preflight proved it),
  # each restore an RV-tested write that never clobbers a concurrent edit.
  # Returns 1 if any plane was left unrestored or unverified.
  local dp failed=0
  for dp in "${DATA_PLANES[@]}"; do
    [ -n "${DP_SET[$dp]:-}" ] || continue
    plane_restore "$dp" "" || failed=1
  done
  return "$failed"
}

# --- the S3 mock (Act G) — the backup drill's IMAGE under this drill's
# own fixture name and NodePort, so the two drills never touch each
# other's objects -------------------------------------------------------------
s3_endpoint() { echo "http://$(node_ip mgmt):$S3MOCK_NODEPORT"; }
s3mock_up() {
  [ "$(curl -s -m 5 "http://$(node_ip mgmt):$S3MOCK_NODEPORT/healthz" 2>/dev/null || true)" = "ok" ]
}
s3mock_in_registry() {
  local host
  host="$(registry_read_host 2>/dev/null || true)"
  [ -n "$host" ] || host="$REGISTRY_PULL_HOST"
  skopeo inspect --tls-verify=false "docker://$host/etcd-quorum-s3mock:dev" >/dev/null 2>&1
}
deploy_s3mock() {
  # create, never apply: the preflight proved no object carries this
  # fixture's name, so a create that races a concurrent worker fails
  # loudly instead of adopting (and later tearing down) its object. The
  # fresh pod starts with an empty store by construction. Each create's
  # RESPONSE is captured — the UID the drill registers comes from the API's
  # own create reply, never from a later independent GET.
  local djson sjson
  djson="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $S3MOCK_NAME
  labels:
    app: $S3MOCK_NAME
spec:
  replicas: 1
  selector:
    matchLabels:
      app: $S3MOCK_NAME
  template:
    metadata:
      labels:
        app: $S3MOCK_NAME
    spec:
      containers:
      - name: s3mock
        image: $S3MOCK_IMAGE
        ports:
        - containerPort: 9000
        readinessProbe:
          httpGet:
            path: /healthz
            port: 9000
EOF
)"
  owned_register deployment "$S3MOCK_NAME" "$djson"
  sjson="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: v1
kind: Service
metadata:
  name: $S3MOCK_NAME
spec:
  type: NodePort
  selector:
    app: $S3MOCK_NAME
  ports:
  - port: 9000
    targetPort: 9000
    nodePort: $S3MOCK_NODEPORT
EOF
)"
  owned_register service "$S3MOCK_NAME" "$sjson"
}
create_credentials() {
  local sjson
  sjson="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $CRED_SECRET
type: Opaque
stringData:
  credentials: |
    [default]
    aws_access_key_id = test
    aws_secret_access_key = testsecret
EOF
)"
  owned_register secret "$CRED_SECRET" "$sjson"
}

# --- cleanup (safe in an EXIT trap) --------------------------------------------
# The trap is installed only AFTER the preflight passes (below): before
# that, nothing this run owns exists, so there is nothing to clean and
# nothing it may delete. Cleanup attempts ONLY what this run registered
# from a create response (an unregistered object is never touched), every
# delete is UID-preconditioned (owned_delete) and the plane restore is
# value- and RV-verified (restore_planes). Every step is fail-closed but
# never stops the next one — a partial failure completes the rest and is
# counted and reported, never claimed successful.
RESULTS=""
MAINT_SAMPLES=""
WRITER_PID=""
MAINT_PID=""
MAINT_WATCH_PID=""
MAINT_FIFO_DIR=""
MAINT_WATCH_STATE=""
cleanup() {
  if [ -n "${WRITER_PID:-}" ]; then kill -TERM "$WRITER_PID" 2>/dev/null || true; wait "$WRITER_PID" 2>/dev/null || true; fi
  # The act D watch first (its exit is the reader's EOF), then the reader.
  if [ -n "${MAINT_WATCH_PID:-}" ]; then kill "$MAINT_WATCH_PID" 2>/dev/null || true; wait "$MAINT_WATCH_PID" 2>/dev/null || true; fi
  if [ -n "${MAINT_PID:-}" ]; then kill "$MAINT_PID" 2>/dev/null || true; wait "$MAINT_PID" 2>/dev/null || true; fi
  if [ -n "${MAINT_FIFO_DIR:-}" ]; then rm -rf "$MAINT_FIFO_DIR" 2>/dev/null || true; fi
  rm -f "${RESULTS:-}" "${MAINT_SAMPLES:-}" 2>/dev/null || true
  # Only what this run registered — sorted for a deterministic order, each
  # step fail-closed (`|| true` keeps the loop going; owned_delete counts
  # its own refusals) so one failure never hides the rest.
  local key
  for key in $(printf '%s\n' "${!OWNED[@]}" | sort); do
    owned_delete "${key%%/*}" "${key#*/}" --wait=false || true
  done
  restore_planes || CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
  [ "$CLEANUP_ERRORS" = 0 ] || \
    log "WARN: cleanup: $CLEANUP_ERRORS step(s) incomplete or unverified — manual removal needed"
  return 0
}

# --- preflight: refuse before ANY mutation (the trap is not installed yet) -----
# The drill is destructive only to objects it can prove it created. Every
# read below must SUCCEED: a read failure is never an empty fleet, never
# an absence, never a free plane. A refusal names the objects and exits
# non-zero with nothing deleted, patched or created.
preflight_refuse_foreign_quorums() {
  local standing
  standing="$(kubectl --context "$MGMT" get etcdclusters -A -o name)" \
    || fail "cannot list EtcdClusters across the management cluster — a read failure is not an empty fleet"
  [ -z "$standing" ] || fail "refusing to run beside standing EtcdCluster(s): $(echo "$standing" | tr '\n' ' ') — this drill never sweeps a foreign quorum or its data; run 'make e2e-destroy' or remove them first"
}
preflight_refuse_fixture_collisions() {
  local kind name out
  for name in "$MAIN" "$LEGACY" "$CAP" "$RESTORED"; do
    out="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$name" --ignore-not-found -o name)" \
      || fail "cannot read EtcdCluster $name — a read failure is not an empty fleet"
    [ -z "$out" ] || fail "refusing to run: EtcdCluster $name already exists (another run or a leftover fixture) — this drill never adopts or deletes a foreign object; remove it first"
  done
  for kind in deployment service; do
    out="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get "$kind" "$S3MOCK_NAME" --ignore-not-found -o name)" \
      || fail "cannot read $kind $S3MOCK_NAME — a read failure is not an empty fleet"
    [ -z "$out" ] || fail "refusing to run: $kind $S3MOCK_NAME already exists (another run or a leftover fixture) — this drill never adopts or deletes a foreign object; remove it first"
  done
  out="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get secret "$CRED_SECRET" --ignore-not-found -o name)" \
    || fail "cannot read Secret $CRED_SECRET — a read failure is not an empty fleet"
  [ -z "$out" ] || fail "refusing to run: Secret $CRED_SECRET already exists (another run or a leftover fixture) — this drill never adopts or deletes a foreign object; remove it first"
}
preflight_require_free_planes() {
  local dp read
  for dp in "${DATA_PLANES[@]}"; do
    if ! read="$(plane_read "$dp")"; then
      fail "cannot read Dataplane $dp's data claim template — a read failure is not a template-free plane"
    fi
    [ -z "$(plane_cur "$read")" ] \
      || fail "refusing to run: Dataplane $dp carries a data claim template this run did not set — the drill never overwrites a foreign template; remove it first (harness/e2e/pvc.sh leaves the registry template-free)"
  done
}

s3mock_in_registry \
  || fail "no etcd-quorum-s3mock:dev in the local registry — run 'scripts/kind/images.sh s3mock' (or make images) first"
_reg_read="$(registry_read_host)" || fail "no kind-network address for the local registry — run clusters-up/registry-up"
index_verify "$_reg_read/$OPERAND_REPO_NAME" "$ETCD_IMAGE_V1_DIGEST" --tls-verify=false \
  || fail "the V1 rung is not served by the local registry — run 'make images' first"
index_verify "$_reg_read/$OPERAND_REPO_NAME" "$ETCD_IMAGE_V2_DIGEST" --tls-verify=false \
  || fail "the V2 rung is not served by the local registry — run 'make images' first"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "Dataplane $dp Ready (fleet standing)" 180 dp_status_is "$dp" Ready True
  wait_for "Dataplane $dp Available (probes green, #59)" 180 dp_status_is "$dp" Available True
  assert "StorageClass $STORAGE_CLASS exists on $dp (the PVC acts' provisioner)" \
    kubectl --context "$(kctx "$dp")" get storageclass "$STORAGE_CLASS"
done

# The whole shape is checked BEFORE any mutation, and only then is the
# cleanup trap installed: a failed preflight leaves the fleet exactly as
# it was, with nothing deleted and no trap that could delete anything.
preflight_refuse_foreign_quorums
preflight_refuse_fixture_collisions
preflight_require_free_planes
trap cleanup EXIT

# Before any real fixture exists, prove THIS kubectl against THIS
# apiserver really sends the DeleteOptions body of the raw DELETE: a
# precondition naming a deliberately wrong UID must be REFUSED with a
# Conflict. If it were accepted, the "preconditioned" delete would really
# be a bare name delete — the one unsafe shape this drill must never
# issue — so the run refuses to start. The probe object is this run's own,
# registered from its create response and covered by the trap.
PROBE="tuning-uid-probe-$$"
PROBE_JSON="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $PROBE
data:
  probe: "$PROBE"
EOF
)"
owned_register configmap "$PROBE" "$PROBE_JSON"
# The deliberately wrong UID: the probe's OWN UID (from this run's create
# response, registered above) with its last group replaced by a nonnumeric
# marker — always nonempty, provably different from the probe's UID and
# from any server-assigned UUID, and free of the digit runs the
# portability gate scans for.
MISMATCH_UID="${OWNED[configmap/$PROBE]%-*}-deliberately-mismatched-uid"
if PROBE_OUT="$(kubectl --context "$MGMT" delete --raw "$(raw_delete_path configmap "$PROBE")" -f - \
    <<<"$(printf '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"%s"}}' "$MISMATCH_UID")" 2>&1)"; then
  fail "a raw DELETE with a mismatched UID precondition was ACCEPTED — this kubectl does not send the DeleteOptions body, so the drill's UID-preconditioned deletes cannot be made safe; refusing to run"
fi
printf '%s' "$PROBE_OUT" | grep -qiE 'Conflict|precondition' \
  || fail "the mismatched-UID raw DELETE failed without citing the UID precondition (output: $PROBE_OUT) — the drill cannot prove this kubectl sends DeleteOptions bodies; refusing to run"
owned_delete configmap "$PROBE" || fail "the raw-DELETE precondition probe could not clean up after itself"

# ============================================================================
# Act A: the fresh baseline quorum
# ============================================================================
log "act A: founding $MAIN with NO spec.tuning (every omitted field resolves the production baseline)"
A_JSON="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $MAIN
spec:
  members: $MEMBER_COUNT
  image: ${ETCD_IMAGE_V1}
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
EOF
)"
owned_register etcdcluster "$MAIN" "$A_JSON"
MAIN_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$MAIN")"
wait_for "act A: $MAIN healthy (3 members)" 420 q_healthy "$MAIN"
assert_placement "act A (baseline launch)" "$QUORUM_NAMESPACE" "$MAIN"

MAIN_CERT="$(cert_dir_for "$MAIN")"
wait_for "act A: 3 voters on $MAIN, no learners" 180 voters_ok "$MAIN_CERT" "$(main_eps)" "$MEMBER_COUNT"

# Fresh admission stores no defaulted tuning: the resolution is the
# operator's, never the API server's.
assert "act A: fresh admission stores NOTHING in spec.tuning (no stored schema defaults)" \
  bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.spec.tuning}')\" ]"
assert "act A: adoption stamped Baseline at first projection (the durable discriminator)" \
  test "$(q_field "$MAIN" '{.status.tuning.adoption}')" = Baseline
assert "act A: appliedConfig.backendQuota is the baseline 8Gi" \
  test "$(q_field "$MAIN" '{.status.tuning.appliedConfig.backendQuota}')" = 8Gi
assert "act A: appliedConfig.snapshotCount is 10000" \
  test "$(q_field "$MAIN" '{.status.tuning.appliedConfig.snapshotCount}')" = 10000
assert "act A: appliedConfig carries the measured 100/1000 Raft pair" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.heartbeatIntervalMillis}')\" = 100 ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.electionTimeoutMillis}')\" = 1000 ]"
assert "act A: appliedConfig requests are 300m/600Mi" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.cpuRequest}')\" = 300m ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.memoryRequest}')\" = 600Mi ]"
assert "act A: appliedConfig.priorityClassName is etcd-multicluster-member" \
  test "$(q_field "$MAIN" '{.status.tuning.appliedConfig.priorityClassName}')" = etcd-multicluster-member
assert "act A: appliedConfig TLS floor is VersionTLS12 with no suite list" \
  bash -c "[ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.tlsMinVersion}')\" = VersionTLS12 ] &&
  [ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.tlsCipherSuites[*]}')\" ]"

while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act A: $member runs --quota-backend-bytes=8589934592" pod_has_arg "$plane" "$MAIN_NS" "$member" "--quota-backend-bytes=8589934592"
  assert "act A: $member runs --snapshot-count=10000" pod_has_arg "$plane" "$MAIN_NS" "$member" "--snapshot-count=10000"
  assert "act A: $member runs the measured 100/1000 Raft timing pair" \
    bash -c "$(declare -f kctx pod_args pod_has_arg); pod_has_arg '$plane' '$MAIN_NS' '$member' '--heartbeat-interval=100' &&
      pod_has_arg '$plane' '$MAIN_NS' '$member' '--election-timeout=1000'"
  assert "act A: $member runs --log-level=info and --metrics=extensive" \
    bash -c "$(declare -f kctx pod_args pod_has_arg); pod_has_arg '$plane' '$MAIN_NS' '$member' '--log-level=info' &&
      pod_has_arg '$plane' '$MAIN_NS' '$member' '--metrics=extensive'"
  assert "act A: $member runs --tls-min-version=TLS1.2 (the TLS floor)" \
    pod_has_arg "$plane" "$MAIN_NS" "$member" "--tls-min-version=TLS1.2"
  assert "act A: $member requests 300m CPU and 600Mi memory, no limits" \
    bash -c "[ \"\$(kubectl --context $(kctx "$plane") -n $MAIN_NS get pod $member \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].resources.requests.cpu}')\" = 300m ] &&
      [ \"\$(kubectl --context $(kctx "$plane") -n $MAIN_NS get pod $member \
        -o jsonpath='{.spec.containers[?(@.name==\"etcd\")].resources.requests.memory}')\" = 600Mi ]"
  assert "act A: $member carries no CPU/memory limits (requests are the posture)" \
    member_no_limits "$plane" "$MAIN_NS" "$member"
  assert "act A: $member's pod names the etcd-multicluster-member priority class" \
    test "$(member_priority "$plane" "$MAIN_NS" "$member")" = etcd-multicluster-member
  assert "act A: the class on $plane is non-global-default and PreemptNever" \
    member_class_shape_ok "$plane" etcd-multicluster-member
  assert "act A: $member's observed identity is the baseline ($BASELINE_ID)" \
    member_hash_is "$plane" "$MAIN_NS" "$member" "$BASELINE_ID"
  assert "act A: $member's observed identity is pinned to its live pod UID" \
    member_hash_live "$plane" "$MAIN_NS" "$member"
done < <(placement_members "$QUORUM_NAMESPACE" "$MAIN")
assert "act A: the live quota gauge is 8Gi (8589934592) on every endpoint" \
  quota_gauge_ok "$MAIN_CERT" "$(main_eps)" 8589934592
for idx in "${!SENT_KEYS[@]}"; do
  etcd_client "$MAIN_CERT" "$(main_eps)" put "${SENT_KEYS[$idx]}" "${SENT_VALS[$idx]}" >/dev/null
done
assert "act A: sentinel keys committed and read back through the VIP" \
  sentinels_intact "$MAIN_CERT" "$(main_eps)"

# ============================================================================
# Act B: same-image config-only roll (logLevel Debug + tightened TLS suites),
# under the writer.
# ============================================================================
log "act B: same-image config-only roll — logLevel Debug plus an explicit TLS 1.2 suite allowlist"
RESULTS="$(mktemp /tmp/quorum-tuning-writer-XXXXXX.results)"
"$(dirname "$0")/writer.sh" "$MAIN_CERT" "$(quorum_endpoint "$QUORUM_NAMESPACE" "$MAIN")" "$RESULTS" &
WRITER_PID=$!
log "writer started (pid $WRITER_PID)"
B_WFAIL="$(writer_failures)"
sleep 5 # a few acknowledged writes before the roll

kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p '{"spec":{"tuning":{"logLevel":"Debug","tls":{"minVersion":"VersionTLS12","cipherSuites":["TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"]}}}}' >/dev/null
wait_for "act B: appliedConfig advanced to Debug with the explicit suite list" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.logLevel}')\" = Debug ] &&
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.tuning.appliedConfig.tlsCipherSuites[0]}')\" = TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256 ]"
wait_for "act B: $MAIN healthy after the roll" 300 q_healthy "$MAIN"
assert "act B: the quota the members run is unchanged (the baseline 8Gi)" \
  test "$(q_field "$MAIN" '{.status.tuning.appliedConfig.backendQuota}')" = 8Gi

while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act B: $member runs --log-level=debug" pod_has_arg "$plane" "$MAIN_NS" "$member" "--log-level=debug"
  assert "act B: $member runs --cipher-suites=TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256 (tightened TLS)" \
    pod_has_arg "$plane" "$MAIN_NS" "$member" "--cipher-suites=TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
  assert "act B: $member's observed identity is the tuned one ($TUNED_ID)" \
    member_hash_is "$plane" "$MAIN_NS" "$member" "$TUNED_ID"
done < <(placement_members "$QUORUM_NAMESPACE" "$MAIN")
assert "act B: the quota gauge is still 8Gi on every endpoint (a config roll is not a quota change)" \
  quota_gauge_ok "$MAIN_CERT" "$(main_eps)" 8589934592
assert "act B: the client still connects over the tightened TLS and every sentinel survives" \
  sentinels_intact "$MAIN_CERT" "$(main_eps)"
assert_writer_bounded "act B" "$B_WFAIL" "$MEMBER_COUNT"
assert_placement "after act B (the config-only roll)" "$QUORUM_NAMESPACE" "$MAIN"

# ============================================================================
# Act C: the fail-closed guards — every refusal happens BEFORE any rollout.
# ============================================================================
C_SNAP="$(member_uids "$MAIN" "$MAIN_NS")"
identity_unchanged() { [ "$C_SNAP" = "$(member_uids "$MAIN" "$MAIN_NS")" ]; }

# C1: a REQUIRED unsupported TLS group. The field is IN the schema, so a
# policy that needs curve preferences cannot be pruned into silence:
# admission rejects it, whatever the field-validation mode — the CRD's
# CEL rule and the webhook both name the field.
C1_TUNING_BEFORE="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$MAIN" -o json \
  | jq -c '.spec.tuning')"
rejected "C1: a required TLS group preference (tls.curvePreferences) is rejected at admission" \
  "curvePreferences" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
    -p '{"spec":{"tuning":{"tls":{"curvePreferences":["X25519"]}}}}'
# The fieldValidation=Ignore witness is a REAL API request, not a CLI
# flag: kubectl patch has no --field-validation option, and a client-side
# flag error is not an admission refusal. The current object with the
# curve preference added is PUT through kubectl replace --raw with an
# explicit fieldValidation=Ignore&dryRun=All query — the API server
# itself must do the rejecting (the CRD's CEL rule / the webhook,
# whichever fires), naming the field, and the dry run leaves the stored
# object untouched. `rejected` fails the witness unless the denial both
# fails AND cites the field, so a CLI or connection error cannot pass.
# The PUT is an update, and a custom resource's update must carry
# metadata.resourceVersion (without it the API server answers 422 Invalid
# before admission). So the object is re-read and C1_OBJ rebuilt (uid and
# resourceVersion as read) immediately before EVERY attempt. A controller
# write between that read and the PUT is answered 409 Conflict on this
# object: refused before admission ran, so it is no verdict, and it is the
# ONLY answer retried — at most C1_ATTEMPTS attempts, no pause (each one
# starts from a fresh read). Any other answer, a 422 included, ends the loop
# and is judged by `rejected` as it stands. A Conflict on every attempt
# FAILS the witness with a message naming the exhausted Conflicts (it never
# cites the field, so it can never pass by exhaustion).
C1_ATTEMPTS=5
c1_ignore_put() { # the final attempt's answer on stdout, its status returned
  local obj attempt rc out=""
  obj="$(mktemp /tmp/tuning-c1-ignore-XXXXXX.json)"
  for ((attempt = 1; attempt <= C1_ATTEMPTS; attempt++)); do
    if ! kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$MAIN" -o json \
        | jq '.spec.tuning.tls.curvePreferences = ["X25519"]' > "$obj"; then
      rm -f "$obj"
      printf 'C1: cannot read %s to build dry-run PUT attempt %s\n' "$MAIN" "$attempt"
      return 1
    fi
    rc=0
    out="$(kubectl --context "$MGMT" replace --raw \
      "/apis/etcd-multicluster.managed.openshift.io/v1alpha1/namespaces/$QUORUM_NAMESPACE/etcdclusters/$MAIN?fieldValidation=Ignore&dryRun=All" \
      -f "$obj" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] &&
       [[ "$out" == *"(Conflict): Operation cannot be fulfilled on etcdclusters.etcd-multicluster.managed.openshift.io \"$MAIN\":"* ]]; then
      continue
    fi
    rm -f "$obj"
    printf '%s\n' "$out"
    return "$rc"
  done
  rm -f "$obj"
  printf 'C1: all %s dry-run PUT attempts met a 409 Conflict on %s (the object changed between each read and its PUT) — admission never ran, no verdict; the last answer: %s\n' \
    "$C1_ATTEMPTS" "$MAIN" "$out"
  return 1
}
rejected "C1: the same refusal holds under fieldValidation=Ignore (a real server dry run, never a CLI flag)" \
  "curvePreferences" \
  c1_ignore_put
# Proof the refusals changed nothing: the stored spec is byte-identical,
# no curve preference landed, and no member moved.
assert "C1: the stored spec.tuning is exactly what it was before the refused writes" \
  test "$C1_TUNING_BEFORE" = "$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$MAIN" -o json \
    | jq -c '.spec.tuning')"
assert "C1: the spec carries no curvePreferences after the refused writes" \
  bash -c "[ -z \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.spec.tuning.tls.curvePreferences[*]}')\" ]"
assert "C1: no member moved for the refused policy (identity snapshot unchanged)" identity_unchanged

# C2: a quota reduction of a running quorum — refused against the floor.
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p '{"spec":{"tuning":{"backendQuota":"4Gi"}}}' >/dev/null
wait_for "C2: the quota reduction is refused (Updating=False/QuotaReductionRejected)" 240 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].status}/{.status.conditions[?(@.type==\"Updating\")].reason}')\" \
    = False/QuotaReductionRejected ]"
assert "C2: the live members keep the 8Gi quota (the gauge never moved)" \
  quota_gauge_ok "$MAIN_CERT" "$(main_eps)" 8589934592
assert "C2: no member was disturbed by the refused reduction" identity_unchanged
log "C2: reverting the refused quota (clearing the block, not rolling anything)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p '{"spec":{"tuning":{"backendQuota":null}}}' >/dev/null
wait_for "C2: the roll gate clears on the revert" 240 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].reason}')\" != QuotaReductionRejected ]"

# C3: removing the explicit cipher-suite requirement is a TLS lowering.
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p '{"spec":{"tuning":{"tls":{"cipherSuites":null}}}}' >/dev/null
wait_for "C3: the TLS lowering is refused (Updating=False/TLSDowngradeRejected)" 240 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].status}/{.status.conditions[?(@.type==\"Updating\")].reason}')\" \
    = False/TLSDowngradeRejected ]"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "C3: $member still runs the explicit suite list (never silently rolled back)" \
    pod_has_arg "$plane" "$MAIN_NS" "$member" "--cipher-suites=TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
done < <(placement_members "$QUORUM_NAMESPACE" "$MAIN")
assert "C3: no member was disturbed by the refused lowering" identity_unchanged
log "C3: re-asserting the suite list (clearing the block)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p '{"spec":{"tuning":{"tls":{"cipherSuites":["TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"]}}}}' >/dev/null
wait_for "C3: the roll gate clears on the re-assertion" 240 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].reason}')\" != TLSDowngradeRejected ]"

# C4: a COMBINED image+config roll blocked by a missing priority class —
# refused before any voter is taken down, tightened TLS and quota
# preserved; fixing the class lets the same target converge.
C_WFAIL="$(writer_failures)"
log "act C4: combined roll — image V1 -> V2, logLevel back to Normal, and a priority class the planes do not carry"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V2\",\"deliveredVersion\":\"$ETCD_DELIVERED_V2\",\"tuning\":{\"priorityClassName\":\"tuning-missing-class\",\"logLevel\":\"Normal\"}}}" >/dev/null
wait_for "C4: the combined roll is refused (Updating=False/PriorityClassMissing)" 240 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].status}/{.status.conditions[?(@.type==\"Updating\")].reason}')\" \
    = False/PriorityClassMissing ]"
assert "C4: appliedImage never advanced past the refused roll (still V1)" \
  test "$(q_field "$MAIN" '{.status.appliedImage}')" = "$ETCD_IMAGE_V1"
assert "C4: no member was disturbed by the refused combined roll" identity_unchanged
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "C4: $member kept the tightened TLS through the refused roll" \
    pod_has_arg "$plane" "$MAIN_NS" "$member" "--cipher-suites=TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
done < <(placement_members "$QUORUM_NAMESPACE" "$MAIN")

log "act C4: fixing the class — the SAME combined target must converge"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p '{"spec":{"tuning":{"priorityClassName":"etcd-multicluster-member"}}}' >/dev/null
wait_for "C4: appliedImage advanced to the V2 rung" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.appliedImage}')\" = '$ETCD_IMAGE_V2' ]"
wait_for "C4: appliedVersion advanced to $ETCD_DELIVERED_V2" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.appliedVersion}')\" = '$ETCD_DELIVERED_V2' ]"
wait_for "C4: $MAIN healthy after the combined roll" 300 q_healthy "$MAIN"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "C4: $member runs the V2 image" \
    test "$(kubectl --context "$(kctx "$plane")" -n "$MAIN_NS" get pod "$member" \
      -o jsonpath='{.spec.containers[?(@.name=="etcd")].image}')" = "$ETCD_IMAGE_V2"
  assert "C4: $member runs --log-level=info again (the config half of the combined target)" \
    pod_has_arg "$plane" "$MAIN_NS" "$member" "--log-level=info"
  assert "C4: $member kept the tightened TLS through the roll (suite list preserved)" \
    pod_has_arg "$plane" "$MAIN_NS" "$member" "--cipher-suites=TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
  assert "C4: $member's observed identity is the converged one ($TUNED2_ID)" \
    member_hash_is "$plane" "$MAIN_NS" "$member" "$TUNED2_ID"
done < <(placement_members "$QUORUM_NAMESPACE" "$MAIN")
assert "C4: the quota gauge is still 8Gi on every endpoint (the quota held through both rolls)" \
  quota_gauge_ok "$MAIN_CERT" "$(main_eps)" 8589934592
assert "C4: every sentinel survived the combined roll" sentinels_intact "$MAIN_CERT" "$(main_eps)"
assert_writer_bounded "C4" "$C_WFAIL" "$MEMBER_COUNT"
assert_placement "after C4 (the combined image+config roll)" "$QUORUM_NAMESPACE" "$MAIN"

kill -TERM "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
WRITER_PID=""
WRITES="$(grep -o 'writes=[0-9]*' "$RESULTS" | cut -d= -f2 || true)"
WFAILURES="$(grep -o 'failures=[0-9]*' "$RESULTS" | cut -d= -f2 || true)"
WLAST="$(grep -o 'last=[0-9]*' "$RESULTS" | cut -d= -f2 || true)"
log "writer finished: writes=${WRITES:-0} failures=${WFAILURES:-unknown} last=${WLAST:-?}"
assert "acts B+C: the writer made progress through both rolls (${WRITES:-0} writes)" \
  test "${WRITES:-0}" -gt 20
FINAL_COUNTER="$(etcd_client "$MAIN_CERT" "$(main_eps)" get counter --print-value-only 2>/dev/null || true)"
assert "acts B+C: no lost writes (counter '$FINAL_COUNTER' >= last acknowledged '${WLAST:-?}')" \
  test "${FINAL_COUNTER:-0}" -ge "${WLAST:-0}"

# ============================================================================
# Act D: maintenance for real — thresholds, leader-last order, health, reclaim.
# ============================================================================
# Every baseline the act later compares against is read BEFORE anything
# can make the quorum eligible: the cadence tick lands anywhere, and the
# moment the compaction-commit write lands a cycle may start (and finish)
# before the next line runs.
#
# The cycle's DefragStarted events are counted on THIS object only (its
# UID, read once): an earlier same-name quorum's event can neither be
# counted nor, by expiring mid-wait, cancel the new one. The count is
# taken now, while no voter is past the thresholds, so an early cycle's
# event is counted as new, never absorbed into the baseline.
D_MAIN_UID="$(quorum_uid "$MAIN")" \
  || fail "act D: cannot read the UID of $MAIN (or it is not the object this run created) — its DefragStarted events cannot be told from an earlier same-name quorum's"
D_EVENTS_BEFORE="$(defrag_started_count "$D_MAIN_UID")" \
  || fail "act D: cannot read the DefragStarted events of $MAIN"
# The leader-last proof watches the quorum object for the whole act. The
# watch starts here and must be PROVEN established (the reader has read
# its first object) before the first fragmentation write — long before
# any voter can pass the thresholds, so no cycle can begin unobserved —
# and records every status write that carries a pending list, in order
# (maint_watch_reader). A watch that ends before the cycle closes fails
# the leader-last assertion (leader_last_trace_ok), whatever it recorded.
# The leader is read ONCE here, with its Raft term, and again once the
# cycle has closed: every sample is judged against this leader, and the
# act fails unless the same voter led in the same term at both reads
# (leader_held). A per-sample read would lag the very write it judges; an
# unchanged term proves no election ran in between, so this leader led at
# every recorded write.
D_LEADER_BEFORE="$(leader_term "$MAIN_CERT" "$(main_eps)")" || D_LEADER_BEFORE=""
MAINT_SAMPLES="$(mktemp /tmp/quorum-tuning-maint-XXXXXX)"
: > "$MAINT_SAMPLES"
maint_watch_start "${D_LEADER_BEFORE%% *}"
wait_for "act D: the quorum watch is established (its first object observed)" 180 maint_watch_live
log "act D: writing $FRAG_COUNT x 1MiB fragmentation keys, then deleting and compacting them"
# Each value is streamed on stdin (`etcdctl put KEY` with no value reads it
# there), as the EKS suite does: Linux caps ONE argv string at
# MAX_ARG_STRLEN (128 KiB), so a 1 MiB value argument fails the exec with
# E2BIG. Under pipefail the pipeline's status is etcdctl's whenever etcdctl
# fails (the rightmost non-zero), so a failed put still stops the suite.
for i in $(seq 1 "$FRAG_COUNT"); do
  head -c "$FRAG_BYTES" /dev/zero | tr '\0' x | etcd_client "$MAIN_CERT" "$(main_eps)" put "${FRAG_PREFIX}$i" >/dev/null
done
etcd_client "$MAIN_CERT" "$(main_eps)" del --prefix "$FRAG_PREFIX" >/dev/null
# The reclaim baseline: every voter's FRAGMENTED on-disk size, keyed by
# member ID, read after the delete and BEFORE the compaction. Until the
# compaction every deleted revision is still retained (dbSizeInUse stays
# within a sliver of dbSize), so no voter can be past the 45% threshold and
# no cycle can have shrunk a voter yet — whatever any other writer does. A
# dbSize only ever shrinks by a defragmentation, so this is each voter's
# largest size of the act: "halved against it" can only be met by a real
# defragmentation of that voter, and an early cycle can no longer land
# BEFORE the baseline and make it a post-reclaim value.
D_BEFORE_SIZES="$(voter_sizes "$MAIN_CERT" "$(main_eps)")" \
  || fail "act D: cannot read every voter's fragmented dbSize (exactly $MEMBER_COUNT voters, keyed by member ID)"
FRAG_REV="$(etcd_client "$MAIN_CERT" "$(main_eps)" endpoint status --cluster -w json \
  | jq -r '.[0].Status.header.revision')"
[ -n "$FRAG_REV" ] || fail "act D: could not read the quorum's current revision for compaction"
etcd_client "$MAIN_CERT" "$(main_eps)" compact "$FRAG_REV" >/dev/null
# The compaction frees its pages, but dbSizeInUse counts them free only once
# the backend commits a LATER write transaction: on this otherwise idle
# quorum (the act B/C writer is stopped) it would stay at the pre-compaction
# size and the >=45% threshold would never be met. One small write under
# its own key commits that transaction on every voter; a failed write stops
# the suite (set -e). From here a cycle may run at any moment: the wait
# below also accepts a cycle that already reclaimed every voter (only a
# defragmentation of an eligible voter halves it), so a tick landing
# between this write and the first poll can never time the wait out.
etcd_client "$MAIN_CERT" "$(main_eps)" put "$COMPACT_COMMIT_KEY" "compacted-$FRAG_REV" >/dev/null
wait_for "act D: every voter past BOTH thresholds (>=100MiB on disk, >=45% fragmented)" 300 \
  all_past_thresholds_or_reclaimed "$MAIN_CERT" "$(main_eps)" "$D_BEFORE_SIZES"
log "act D: every voter fragmented (dbSize by member ID: $(echo "$D_BEFORE_SIZES" | tr ' ' ',')); waiting out the fixed 10-minute check cadence"

wait_for "act D: the check cycle defragmented a voter (a NEW DefragStarted event, $MAIN)" \
  "$MAINT_CHECK_BUDGET_S" defrag_started_since "$D_MAIN_UID" "$D_EVENTS_BEFORE"
wait_for "act D: every voter reclaimed (each dbSize halved against its pre-cycle value)" \
  "$MAINT_CYCLE_BUDGET_S" all_reclaimed "$MAIN_CERT" "$(main_eps)" "$D_BEFORE_SIZES"
wait_for "act D: the cycle closed clean (MaintenanceDefrag=False/Idle, no cool-down)" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.conditions[?(@.type==\"MaintenanceDefrag\")].status}/{.status.conditions[?(@.type==\"MaintenanceDefrag\")].reason}')\" = False/Idle ]"
# The cycle is over: every pending-list write it made is in the watch's
# stream. Stop the watch, drain the reader, then read the leader again.
maint_watch_stop
D_LEADER_AFTER="$(leader_term "$MAIN_CERT" "$(main_eps)")" || D_LEADER_AFTER=""

assert "act D: the Raft leader held through the cycle (the same voter in the same term before and after it: ${D_LEADER_BEFORE:-unreadable} -> ${D_LEADER_AFTER:-unreadable})" \
  leader_held "$D_LEADER_BEFORE" "$D_LEADER_AFTER"
assert "act D: the pending list was observed with the Raft leader LAST (followers first)" \
  leader_last_trace_ok "$MAINT_SAMPLES"
log "act D: recorded pending-voter samples: $(grep -c . "$MAINT_SAMPLES" || true) (watch ${MAINT_WATCH_STATE:-never started})"
assert "act D: the quorum is healthy after the cycle" q_healthy "$MAIN"
assert "act D: real reclaim — every endpoint's dbSize halved (was: $(echo "$D_BEFORE_SIZES" | tr ' ' ','), now: $(voter_sizes "$MAIN_CERT" "$(main_eps)" | tr ' ' ',' || true))" \
  all_reclaimed "$MAIN_CERT" "$(main_eps)" "$D_BEFORE_SIZES"
assert "act D: every sentinel survived the defragmentation" sentinels_intact "$MAIN_CERT" "$(main_eps)"
etcd_client "$MAIN_CERT" "$(main_eps)" put tuning-post-defrag "post-$$" >/dev/null
assert "act D: a brand-new write lands after the cycle" \
  test "$(etcd_client "$MAIN_CERT" "$(main_eps)" get tuning-post-defrag --print-value-only 2>/dev/null || true)" = "post-$$"
rm -f "$MAINT_SAMPLES"

# ============================================================================
# Act E: legacy opt-in and durable removal.
# ============================================================================
# The production adoption act (E3's 2Gi -> 8Gi enrollment) runs on PROVEN
# storage, in line with the storage guard (ADR-0057 D4/D6): the drill
# stamps its own $E_TEMPLATE_SIZE data claim template first, so the
# legacy quorum is BORN PVC-backed with claims of twice the production
# quota — the exact bound-claim proof guardTuningRoll reads. The
# preflight guaranteed a dedicated fleet (zero foreign quorums in ANY
# namespace), so this plane-wide edit disturbs nobody else's members;
# the fleet's only standing quorum ($MAIN) is this run's own and is
# unaffected: templates are create-time only (ADR-0032).
log "act E: stamping the drill's $STORAGE_CLASS $E_TEMPLATE_SIZE data claim template (the adoption act's capacity proof)"
patch_planes "$E_TEMPLATE_SIZE" \
  || fail "act E: stamping the $STORAGE_CLASS $E_TEMPLATE_SIZE data claim template failed"
for dp in "${DATA_PLANES[@]}"; do
  assert "act E: Dataplane $dp carries the drill's $E_TEMPLATE_SIZE data claim template" \
    dataplane_stamped "$dp" "$E_TEMPLATE_SIZE"
done

log "act E: founding $LEGACY PAUSED, seeding durable projection proof, then unpausing (the conservative Legacy branch)"
E_JSON="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $LEGACY
  annotations:
    etcd-multicluster.managed.openshift.io/paused: "true"
spec:
  members: $MEMBER_COUNT
  image: ${ETCD_IMAGE_V1}
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
EOF
)"
owned_register etcdcluster "$LEGACY" "$E_JSON"
wait_for "act E: $LEGACY reports Paused=True (the operator saw it and stopped)" 180 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $LEGACY \
      -o jsonpath='{.status.conditions[?(@.type==\"Paused\")].status}')\" = True ]"
# The durable proof an operator predating the tuning contract would have
# left behind: a known member. While paused nothing reconciles, so the
# seed survives to the first unpaused pass, where the discriminator is
# decided once from durable state — never from a live member count.
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$LEGACY" --subresource=status \
  --type merge \
  -p '{"status":{"knownMembers":[{"memberName":"'"$LEGACY"'-dp1","dataPlane":"dp1"}]}}' >/dev/null
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" annotate etcdcluster "$LEGACY" \
  etcd-multicluster.managed.openshift.io/paused- >/dev/null
LEGACY_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$LEGACY")"
wait_for "act E: $LEGACY stamped Legacy (an old object with projection proof is never Baseline)" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $LEGACY \
      -o jsonpath='{.status.tuning.adoption}')\" = Legacy ]"
wait_for "act E: $LEGACY healthy on the legacy render" 420 q_healthy "$LEGACY"
LEGACY_CERT="$(cert_dir_for "$LEGACY")"
wait_for "act E: 3 voters on $LEGACY" 180 voters_ok "$LEGACY_CERT" "$(legacy_eps)" "$MEMBER_COUNT"
assert_placement "act E (legacy bootstrap)" "$QUORUM_NAMESPACE" "$LEGACY"

assert "act E: the legacy quorum carries no applied configuration" \
  q_field_empty "$LEGACY" '{.status.tuning.appliedConfig.backendQuota}'
assert "act E: maintenance is off for the unadopted legacy quorum (no MaintenanceDefrag condition)" \
  q_field_empty "$LEGACY" '{.status.conditions[?(@.type=="MaintenanceDefrag")]}'
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act E: legacy member $member carries NO effective configuration" \
    member_field_empty "$plane" "$LEGACY_NS" "$member" '{.spec.effectiveConfig}'
  assert "act E: legacy member $member renders no tuning flags (byte-for-byte legacy)" \
    pod_lacks_arg "$plane" "$LEGACY_NS" "$member" "--quota-backend-bytes"
  assert "act E: legacy member $member renders no snapshot-count flag" \
    pod_lacks_arg "$plane" "$LEGACY_NS" "$member" "--snapshot-count"
  assert "act E: legacy member $member is PVC-backed at birth on a Bound $E_TEMPLATE_SIZE claim it owns (the adoption act's capacity proof)" \
    member_claim_proven "$plane" "$LEGACY_NS" "$member" "$E_TEMPLATE_SIZE"
done < <(placement_members "$QUORUM_NAMESPACE" "$LEGACY")
assert "act E: the legacy binary default quota is live (2Gi gauge on every endpoint)" \
  quota_gauge_ok "$LEGACY_CERT" "$(legacy_eps)" 2147483648

# E2: maintenance ALONE adopts no workload setting — its election is separate.
log "act E2: setting maintenance alone on the legacy quorum (adopts no workload)"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$LEGACY" --type merge \
  -p '{"spec":{"tuning":{"maintenance":"Automatic"}}}' >/dev/null
wait_for "act E2: the MaintenanceDefrag condition exists (the election ran)" 300 bash -c "
  [ -n \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $LEGACY \
      -o jsonpath='{.status.conditions[?(@.type==\"MaintenanceDefrag\")]}')\" ]"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act E2: $member STILL renders legacy (maintenance adopted no workload)" \
    pod_lacks_arg "$plane" "$LEGACY_NS" "$member" "--quota-backend-bytes"
done < <(placement_members "$QUORUM_NAMESPACE" "$LEGACY")
assert "act E2: no applied configuration appeared (the members keep the legacy render)" \
  q_field_empty "$LEGACY" '{.status.tuning.appliedConfig.backendQuota}'
assert "act E2: the legacy 2Gi gauge still stands" quota_gauge_ok "$LEGACY_CERT" "$(legacy_eps)" 2147483648

# E3: explicit workload opt-in — the roll to the resolved baseline. The
# raise passes the storage guard on the ACTUAL bound claims the members
# hold (16Gi >= 2 x 8Gi), never on an unverifiable hostPath floor: the
# enrollment below proves, per member, that the claim the guard read is
# Bound, correctly sized and owned by the member that runs it.
log "act E3: opting in with one workload field (backendQuota 8Gi) — the roll to the baseline, proven on bound claims"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$LEGACY" --type merge \
  -p '{"spec":{"tuning":{"backendQuota":"8Gi"}}}' >/dev/null
wait_for "act E3: appliedConfig.backendQuota is 8Gi after the roll" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $LEGACY \
      -o jsonpath='{.status.tuning.appliedConfig.backendQuota}')\" = 8Gi ]"
assert "act E3: the raise was never refused for capacity (no InsufficientCapacity/CapacityUnverified block)" \
  updating_reason_none_of "$LEGACY" InsufficientCapacity CapacityUnverified
wait_for "act E3: $LEGACY healthy after the adoption roll" 300 q_healthy "$LEGACY"
assert "act E3: the adoption stamp never flips (still Legacy)" \
  test "$(q_field "$LEGACY" '{.status.tuning.adoption}')" = Legacy
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act E3: $member now runs --quota-backend-bytes=8589934592" \
    pod_has_arg "$plane" "$LEGACY_NS" "$member" "--quota-backend-bytes=8589934592"
  assert "act E3: $member's observed identity is the baseline ($BASELINE_ID)" \
    member_hash_is "$plane" "$LEGACY_NS" "$member" "$BASELINE_ID"
  assert "act E3: $member's data claim is still Bound at $E_TEMPLATE_SIZE and owned by the successor (retained through the roll, the guard's proof held)" \
    member_claim_proven "$plane" "$LEGACY_NS" "$member" "$E_TEMPLATE_SIZE"
done < <(placement_members "$QUORUM_NAMESPACE" "$LEGACY")
assert "act E3: the live quota gauge is 8Gi on every endpoint" \
  quota_gauge_ok "$LEGACY_CERT" "$(legacy_eps)" 8589934592

# E4: clearing the workload fields again — the enrollment is durable.
log "act E4: clearing the workload fields — the adoption must survive (never reverts to legacy)"
E4_SNAP="$(member_uids "$LEGACY" "$LEGACY_NS")"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$LEGACY" --type merge \
  -p '{"spec":{"tuning":{"backendQuota":null}}}' >/dev/null
# A bounded stability window: several reconcile cadences with nothing due.
sleep 90
assert "act E4: no roll followed the removal (member and pod identity stable)" \
  same_identity "$E4_SNAP" "$(member_uids "$LEGACY" "$LEGACY_NS")"
assert "act E4: the applied configuration is intact (the durable proof of enrollment)" \
  test "$(q_field "$LEGACY" '{.status.tuning.appliedConfig.backendQuota}')" = 8Gi
assert "act E4: the 8Gi gauge still stands (never reverted to the legacy render)" \
  quota_gauge_ok "$LEGACY_CERT" "$(legacy_eps)" 8589934592
assert "act E4: the quorum is healthy" q_healthy "$LEGACY"

# ============================================================================
# Act F: the insufficient-capacity guard on PVC-backed members.
# ============================================================================
log "act F: re-stamping the drill's template at $CAP_TEMPLATE_SIZE (deliberately undersized, so the guard refuses)"
patch_planes "$CAP_TEMPLATE_SIZE" \
  || fail "act F: re-stamping the $STORAGE_CLASS $CAP_TEMPLATE_SIZE data claim template failed"
for dp in "${DATA_PLANES[@]}"; do
  assert "act F: Dataplane $dp carries the data claim template" \
    dataplane_stamped "$dp" "$CAP_TEMPLATE_SIZE"
done

F_JSON="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $CAP
spec:
  members: $MEMBER_COUNT
  image: ${ETCD_IMAGE_V1}
  deliveredVersion: "${ETCD_DELIVERED_V1}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
  tuning:
    backendQuota: 1Gi
    minimumDataVolumeSize: 4Gi
EOF
)"
owned_register etcdcluster "$CAP" "$F_JSON"
CAP_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$CAP")"
wait_for "act F: $CAP healthy (PVC-backed, 3 members)" 600 q_healthy "$CAP"
assert_placement "act F (PVC-backed launch)" "$QUORUM_NAMESPACE" "$CAP"
CAP_CERT="$(cert_dir_for "$CAP")"
wait_for "act F: 3 voters on $CAP" 180 voters_ok "$CAP_CERT" "$(cap_eps)" "$MEMBER_COUNT"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act F: $member's data claim is Bound on $STORAGE_CLASS at the floor $CAP_TEMPLATE_SIZE, owned by the member" \
    member_claim_proven "$plane" "$CAP_NS" "$member" "$CAP_TEMPLATE_SIZE"
  assert "act F: $member runs the 1Gi quota it was created with" \
    pod_has_arg "$plane" "$CAP_NS" "$member" "--quota-backend-bytes=1073741824"
done < <(placement_members "$QUORUM_NAMESPACE" "$CAP")
assert "act F: the 1Gi quota gauge is live on every endpoint" \
  quota_gauge_ok "$CAP_CERT" "$(cap_eps)" 1073741824

F_SNAP="$(member_uids "$CAP" "$CAP_NS")"
log "act F: raising the quota to 4Gi — needs 8Gi of BOUND capacity per member, the claims hold 4Gi"
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$CAP" --type merge \
  -p '{"spec":{"tuning":{"backendQuota":"4Gi"}}}' >/dev/null
wait_for "act F: the raise is refused on bound capacity (Updating=False/InsufficientCapacity)" 300 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $CAP \
      -o jsonpath='{.status.conditions[?(@.type==\"Updating\")].status}/{.status.conditions[?(@.type==\"Updating\")].reason}')\" \
    = False/InsufficientCapacity ]"
assert "act F: no member was disturbed by the refused raise (identity stable)" \
  same_identity "$F_SNAP" "$(member_uids "$CAP" "$CAP_NS")"
assert "act F: the live members keep the 1Gi gauge" quota_gauge_ok "$CAP_CERT" "$(cap_eps)" 1073741824
assert "act F: $CAP stays healthy behind the refusal" q_healthy "$CAP"

log "act F: removing $CAP and the Dataplane templates"
owned_delete etcdcluster "$CAP" --wait=false
wait_for "act F: $CAP removed" 180 quorum_gone "$CAP"
for dp in "${DATA_PLANES[@]}"; do
  wait_for "act F: $CAP claims gone on $dp" "$CLEANUP_BUDGET_S" no_claims_in "$dp" "$CAP_NS"
done
wait_for "act F: $CAP namespace gone from every plane" "$CLEANUP_BUDGET_S" ns_gone_everywhere "$CAP_NS"
clean_member_data "$CAP_NS"
# restore_planes puts every plane back to the pre-run state (absent) —
# only where the current template is still one this run set; a failure
# here fails the suite instead of leaving a stamped plane behind.
restore_planes || fail "act F: the Dataplane template restore left a plane unrestored — manual removal needed"
for dp in "${DATA_PLANES[@]}"; do
  assert "act F: Dataplane $dp template removed (the registry is template-free again)" \
    dataplane_template_free "$dp"
done
rm -rf "$CAP_CERT"

# ============================================================================
# Act G: effective container settings on a restored 1 -> 3 quorum.
# ============================================================================
log "act G: deploying the S3 mock and enabling backup on $MAIN"
deploy_s3mock
create_credentials
wait_for "act G: s3mock ready and reachable at $(s3_endpoint)" 300 s3mock_up
kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" patch etcdcluster "$MAIN" --type merge \
  -p '{"spec":{"backup":{"intervalSeconds":3600,"retentionCount":2,"storage":{"storageType":"S3","s3":{"bucket":"backups","region":"'"$S3_REGION"'","keyPrefix":"e2e-tuning","endpoint":"'"$(s3_endpoint)"'","credentials":{"name":"'"$CRED_SECRET"'"}}}}}}' >/dev/null
wait_for "act G: the initial scheduled backup Job completed (lastSnapshotURL set)" 600 bash -c "
  [ -n \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $MAIN \
      -o jsonpath='{.status.backup.lastSnapshotURL}')\" ]"
SNAP_URL="$(q_field "$MAIN" '{.status.backup.lastSnapshotURL}')"
case "$SNAP_URL" in
  s3://backups/e2e-tuning/*) log "act G: snapshot landed at $SNAP_URL" ;;
  *) fail "act G: lastSnapshotURL is '$SNAP_URL', want s3://backups/e2e-tuning/..." ;;
esac

log "act G: founding $RESTORED from the snapshot with an explicit spec.tuning"
G_JSON="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $RESTORED
spec:
  members: $MEMBER_COUNT
  image: ${ETCD_IMAGE_V2}
  deliveredVersion: "${ETCD_DELIVERED_V2}"
  failureDomain: cluster
  endpoint:
    host: $(vip_host)
  restore:
    url: $SNAP_URL
    s3:
      region: $S3_REGION
      endpoint: $(s3_endpoint)
      credentials:
        name: $CRED_SECRET
  tuning:
    backendQuota: 4Gi
    snapshotCount: 5000
    raftTiming:
      heartbeatIntervalMillis: 150
      electionTimeoutMillis: 1500
    resources:
      cpuRequest: 400m
      memoryRequest: 1Gi
    tls:
      minVersion: VersionTLS12
      cipherSuites:
      - TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
EOF
)"
owned_register etcdcluster "$RESTORED" "$G_JSON"
RESTORED_NS="$(wait_fleet_ns "$QUORUM_NAMESPACE" "$RESTORED")"
wait_for "act G: SnapshotRestored=True (founding member restored)" 900 bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $RESTORED \
      -o jsonpath='{.status.conditions[?(@.type==\"SnapshotRestored\")].status}')\" = True ]"
wait_for "act G: $RESTORED healthy after the 1 -> 3 growth" 900 q_healthy "$RESTORED"
wait_for "act G: $RESTORED placement settled at spec.members" 900 \
  placement_settled "$QUORUM_NAMESPACE" "$RESTORED"
assert_placement "act G (after the re-grow)" "$QUORUM_NAMESPACE" "$RESTORED"
RESTORED_CERT="$(cert_dir_for "$RESTORED")"
wait_for "act G: 3 voters on $RESTORED (automatic 1 -> 3 learner growth)" 600 \
  voters_ok "$RESTORED_CERT" "$(restored_eps)" "$MEMBER_COUNT"

restored_write_ok() {
  etcd_client "$RESTORED_CERT" "$(restored_eps)" put tuning-post-restore "post-$$" >/dev/null 2>&1 &&
    [ "$(etcd_client "$RESTORED_CERT" "$(restored_eps)" get tuning-post-restore --print-value-only 2>/dev/null || true)" = "post-$$" ]
}
assert "act G: every snapshot sentinel is intact on the restored quorum" \
  sentinels_intact "$RESTORED_CERT" "$(restored_eps)"
assert "act G: a brand-new write lands on the restored quorum" restored_write_ok
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act G: restored $member runs the 4Gi quota it was declared with" \
    pod_has_arg "$plane" "$RESTORED_NS" "$member" "--quota-backend-bytes=4294967296"
  assert "act G: restored $member runs --snapshot-count=5000" \
    pod_has_arg "$plane" "$RESTORED_NS" "$member" "--snapshot-count=5000"
  assert "act G: restored $member runs the creation-time 150/1500 Raft pair" \
    bash -c "$(declare -f kctx pod_args pod_has_arg); pod_has_arg '$plane' '$RESTORED_NS' '$member' '--heartbeat-interval=150' &&
      pod_has_arg '$plane' '$RESTORED_NS' '$member' '--election-timeout=1500'"
  assert "act G: restored $member requests 400m CPU and 1Gi memory" \
    test "$(member_resources "$plane" "$RESTORED_NS" "$member")" = "400m 1Gi"
  assert "act G: restored $member carries the tightened TLS suite list" \
    pod_has_arg "$plane" "$RESTORED_NS" "$member" "--cipher-suites=TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
  assert "act G: restored $member's pod names the member priority class" \
    test "$(member_priority "$plane" "$RESTORED_NS" "$member")" = etcd-multicluster-member
  assert "act G: restored $member's observed identity is the declared one ($RESTORED_ID)" \
    member_hash_is "$plane" "$RESTORED_NS" "$member" "$RESTORED_ID"
done < <(placement_members "$QUORUM_NAMESPACE" "$RESTORED")
assert "act G: the 4Gi quota gauge is live on every restored endpoint" \
  quota_gauge_ok "$RESTORED_CERT" "$(restored_eps)" 4294967296

# ============================================================================
# Teardown: clean slate, whole fleet.
# ============================================================================
log "teardown: removing every suite quorum and the backup fixtures"
rm -rf "$MAIN_CERT" "$LEGACY_CERT" "$RESTORED_CERT"
# Only this run's own objects (UID-preconditioned deletes); the trap
# covers a mid-suite abort, so the teardown repeats the same calls
# harmlessly (a repeat delete of something gone is a no-op, and anything
# replaced under a fixture name is refused by the API).
owned_delete etcdcluster "$RESTORED" --wait=false
owned_delete etcdcluster "$LEGACY" --wait=false
owned_delete etcdcluster "$MAIN" --wait=false
for q in "$RESTORED" "$LEGACY" "$MAIN"; do
  wait_for "teardown: $q removed" "$CLEANUP_BUDGET_S" quorum_gone "$q"
done
for ns in "$RESTORED_NS" "$LEGACY_NS" "$MAIN_NS"; do
  wait_for "teardown: namespace $ns gone from every plane" "$CLEANUP_BUDGET_S" ns_gone_everywhere "$ns"
  clean_member_data "$ns"
done
owned_delete deployment "$S3MOCK_NAME"
owned_delete service "$S3MOCK_NAME"
owned_delete secret "$CRED_SECRET"
for dp in "${DATA_PLANES[@]}"; do
  assert "teardown: no PVCs remain on $dp" no_claims_on "$dp"
  assert "teardown: no PVs remain on $dp" no_volumes_on "$dp"
  assert "teardown: Dataplane $dp Ready" dp_status_is "$dp" Ready True
  assert "teardown: Dataplane $dp Available" dp_status_is "$dp" Available True
done
# A cleanup step that could not be verified is a failure, never a silent
# green: the suite cannot pass while something of its own may remain.
[ "$CLEANUP_ERRORS" = 0 ] \
  || fail "teardown: $CLEANUP_ERRORS cleanup step(s) incomplete or unverified — manual removal needed"

trap - EXIT
finish

#!/usr/bin/env bash
# AWS fleet e2e: tuning — the EKS port of #15's focused drill (ADR-0057;
# the kind drill is harness/e2e/tuning.sh). OPT-IN: it is NOT a
# merge-batch step (the merge-batch step list and count are unchanged);
# run it ALONE, as its own chain — `harness/aws/e2e/run.sh tuning`, or
# MCO_CHAIN_MODE=tuning under mco-suite-run / aws-verify-chain.sh; every
# other mode naming tuning is refused before any live work
# (harness/aws/e2e/chain-modes.sh) — as the focused tuning acceptance
# BESIDE the full merge-batch, never instead of it.
#
# What differs from kind, and why (the semantics, not the plumbing):
#   - Members are PVC-backed on the fleet's own data claim template
#     (aws/manifests/dataplane-volume-templates.yaml, gp3 on
#     MEMBER_STORAGE_CLASS). The kind drill re-stamps every Dataplane's
#     template for acts E/F; on EKS that template is STANDING FLEET
#     INFRASTRUCTURE, so this suite never writes a Dataplane (nor an
#     operator flag, StorageClass or PriorityClass). Acts E/F are
#     re-shaped onto the template the fleet already carries (read in the
#     preflight, T Gi) plus the per-quorum floor (ADR-0057 D6): fresh
#     baseline claims are born at 16Gi (twice the 8Gi quota), act F's
#     floor (T+2 Gi) sizes fresh claims above the template, act E enrolls
#     at T/2 (exactly twice over on the T claims) and its durable-removal
#     act meets the capacity refusal the baseline 8Gi raise earns on T.
#   - The stable client endpoint is the quorum's NLB (status.endpoint);
#     etcdctl runs from a per-quorum client pod in THIS RUN'S OWN client
#     namespace on CLIENT_DP over the Transit Gateway (update.sh's shape).
#   - The operand is the fleet ECR's composed index at the V1/V2 rungs,
#     digest-pinned, required to equal the committed cache's digests and
#     read back from ECR (both arches) before any write.
#
#   A   Fresh baseline: a 3-member quorum created with NO spec.tuning
#       stores nothing in spec, is stamped Baseline, and every READY VOTER
#       pod runs the resolved production baseline (canonical args,
#       300m/600Mi requests, no limits, the non-preempting member class,
#       Member.status.appliedConfigHash pinned to the live pod UID and
#       equal to the identity both operators derive), each member on a
#       Bound 16Gi claim it owns (D6: twice the 8Gi quota, above the
#       fleet template), and the 8 GiB quota gauge on every endpoint.
#   B   Same-image config-only roll (logLevel Debug + an explicit TLS 1.2
#       suite) under a continuous writer through the NLB, sampled for
#       SERIAL restart (never more than one unhealthy voter), writer
#       failures bounded per restart window, no lost writes.
#   C   Fail-closed guards before any rollout: C1 required curve
#       preferences refused at admission, also under a real
#       fieldValidation=Ignore server dry run; C2 quota reduction refused
#       (QuotaReductionRejected); C3 TLS lowering refused
#       (TLSDowngradeRejected); C4 a combined image V1->V2 + config roll
#       naming a class no plane carries refused (PriorityClassMissing)
#       before any voter moves, then the SAME target converges once the
#       class is fixed, still under the writer and the serial sampler.
#       Each DECLINED spec is reverted before any member rolled, and the
#       gate must clear within a fixed bound with no member disturbed —
#       a bounded revert of a refused change, NOT a rollback of a running
#       roll (see R* below).
#   D   Maintenance for real: 150 x 1 MiB keys written, deleted and
#       compacted until every voter is past BOTH fixed thresholds; the
#       hub-coordinated cycle is observed through a watch on
#       status.maintenance, proven established before the first write and
#       still running when the verdict is in, that records every
#       pending-list write in order (followers first, the Raft leader last —
#       judged against the leader read before the cycle, joined to the
#       member list by member ID, which must still lead in the same Raft
#       term after it) and real reclaim on every voter (each, by member ID,
#       against its own fragmented size read before the compaction); the
#       cycle must close clean. An ambiguous outcome — a
#       running cool-down OR a durable ambiguous claim
#       (status.maintenance.recovery present) — is a FAIL, and this suite
#       then holds every further disruptive act on the quorum until ACTUAL
#       recovery.
#   D2  The next update after maintenance: gated on actual recovery
#       (maintenance_verdict_json "settled": no recovery claim, no action
#       intent, no pending cycle, no running cool-down, the verdict
#       present and not active, healthy; then ready voters), then a
#       config-only roll converges serially.
#   E   Legacy opt-in and durable removal: a paused, seeded-legacy quorum
#       is stamped Legacy, bootstraps PVC-backed on the fleet template
#       (T Gi, member-owned) rendering legacy (2 GiB gauge, no tuning
#       flags); maintenance alone adopts nothing; one workload field
#       (backendQuota T/2) opts in, passes the capacity guard on the
#       actual bound claims, RETAINS each claim (same PVC UID) and the
#       data (raft member IDs unchanged, sentinels intact) through a serial
#       roll; clearing the workload fields never reverts to the legacy
#       render — the durable target is the baseline, whose 8Gi raise the
#       T claims cannot hold twice over (InsufficientCapacity, nobody
#       moves); re-declaring T/2 (a revert of the declined change, before
#       any member rolled) clears the block within a bound.
#   F   The per-quorum floor and the capacity guard on a fresh quorum: a
#       1Gi quorum with minimumDataVolumeSize T+2 binds (T+2)Gi claims
#       (above the template); raising the quota to 8Gi is refused before
#       any voter is disturbed (InsufficientCapacity).
#
# NOT RUN ON EKS (printed as NOTE lines at the start and the end — never a
# PASS; the evidence is owed elsewhere, named per act):
#   G   the restored 1 -> 3 quorum's effective settings: needs an S3
#       endpoint the control operator uploads to and the data-plane
#       restorer downloads from — the kind S3 mock image exists only in
#       the kind registry and its NodePort is not on the fleet's paths, and
#       real S3 needs the backup-lifecycle IAM policy on the control
#       operator's mgmt role (TESTING.md "Backup IAM", standing fleet IAM).
#       Evidence: kind `make e2e-tuning` act G.
#   E*  the kind E3/E4 exact shape (the full 8Gi baseline enrollment on
#       16Gi claims, then a no-roll removal): needs every Dataplane's
#       shared claim template re-stamped to >=16Gi (standing fleet
#       infrastructure). Evidence: kind act E.
#   M*  a FORCED ambiguous defrag (timeout/restart -> cool-down, every
#       other phase holding behind the unresolved intent until recovery),
#       an update held behind an IN-FLIGHT defrag dispatch, and a backup
#       overlapping maintenance: the dispatch lasts seconds and cannot be
#       held open without fault injection into the control operator on a
#       shared fleet, and no backup exists on EKS (see G). Evidence owed:
#       ADR-0057 Verification Tier 1 names control-operator envtest for
#       the maintenance cycle under a fake clock/RPC; this checkout does
#       not carry the operator modules, so that coverage is CLAIMED there,
#       not verified here. The suite's own gate refuses a durable
#       recovery claim, an action intent and a running cool-down (offline
#       battery), and the live D/D2 acts fail on any observed ambiguity.
#   R*  a rollback of a STALLED, RUNNING member roll (a roll that started,
#       wedged mid-quorum, and is reverted while a member is down): a
#       wedge needs fault injection into a member or the operator on a
#       shared fleet. The C2/C3/C4/E5 reverts are of DECLINED specs before
#       any member rolled and do not stand in for it. No live or envtest
#       evidence for it is verifiable from this checkout.
#
# Safety, before and during the run:
#   - A read-only preflight refuses BEFORE any write and before the
#     cleanup trap exists: any standing EtcdCluster in any namespace
#     (harness or foreign — this suite never sweeps a quorum or its data),
#     a fixture-name collision (its quorums, its probe, its client
#     namespace), a fleet that is not at the chain's zero state (stale
#     claims, volumes, NLBs), operators that are not ready, a served CRD
#     without #15's API, a Dataplane that is not Ready or does not carry
#     the fleet's one gp3 data template, a missing StorageClass or member
#     PriorityClass on any plane, the C4 class PRESENT on any plane, and
#     V1/V2 operand refs that are not digest-pinned, not the cache's
#     digests or not served by ECR with both arches.
#   - Every fixture is registered from its CREATE RESPONSE's UID; every
#     write to it carries that UID (metadata.uid in the merge patch —
#     the API server refuses a UID change as immutable; the one status
#     write re-reads the UID and pins the resourceVersion, because the
#     status strategy drops a pinned uid instead of refusing it) and every delete
#     is a raw DELETE with a DeleteOptions UID precondition, so an object
#     another actor replaced under the same name is refused by the API
#     server, never written or deleted. Both precondition mechanisms are
#     PROBED against this apiserver on a throwaway ConfigMap first.
#   - The shared objects the suite depends on (each Dataplane's identity
#     and claim template, each plane's StorageClass and member
#     PriorityClass) are snapshotted after the preflight and compared at
#     the tail: the suite wrote none of them, and a replaced UID or a
#     changed template is reported as a FAIL, never "restored" by a
#     write.
#   - The trap removes ONLY this run's registered fixtures; data is never
#     wiped by hand (claims go with their members, EBS volumes with their
#     claims; the tail's fail-closed zero-state assert waits for the
#     drains). Its chain (the standalone `tuning` mode) never sweeps
#     (run.sh sets BROAD_TEARDOWN=0 before installing its trap; no prefix
#     suite runs, harness/aws/e2e/chain-modes.sh): that trap only re-verifies the
#     zero state read-only, so a refused run, a pre-existing labelled
#     quorum, or a same-name successor created by another actor is left
#     exactly as found and the chain fails visibly.
#
# Offline regression: harness/aws-tuning-safety-test.sh (make lint) — the
# preflight refusals reach zero writes, no delete without a UID
# precondition, no fixture write without the UID, the shared-state
# comparison catches replaced UIDs, the maintenance gate refuses a
# recovery claim, an action intent, a cool-down or a pending cycle, the
# serial/claim/identity predicates, the chain wiring; and
# harness/aws-tuning-chain-test.sh, which runs the REAL run.sh, lib.sh and
# this suite's refusal/early-failure paths end to end against a stubbed
# fleet API (every non-standalone tuning mode refused before any live
# work, no sweep in the tuning chain, residue left as found, a truthful
# chain result; its green tuning path is a stand-in, never this suite's
# live acts).
#
# Preconditions: scripts/aws/registry.sh all and scripts/aws/deploy.sh all
# on this branch (the #15 CRDs and operators; the V1/V2 rungs in ECR),
# every Dataplane Ready, zero EtcdClusters of any label, the fleet at the
# chain's zero state (run it ALONE, after any other chain has finished
# green — harness/aws/e2e/chain-modes.sh).
#
# Budget: ~3-4 h (five config/image rolls, two fixed ten-minute
# maintenance cadences waited out, three quorum launches on PVC-backed
# members). Usage: tuning.sh (no arguments).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"

MAIN=eqo-tuning-main
LEGACY=eqo-tuning-legacy
CAP=eqo-tuning-cap
# shellcheck disable=SC2034 # read by the sourced lib's dump_state
NAME="$MAIN"
# shellcheck disable=SC2034 # read by the sourced lib's dump_state
PLANES=(dp1 dp2 dp3)
MEMBER_COUNT=3
FAILURE_DOMAIN="$(policy_arg "${FAILURE_DOMAIN:-cluster}")"
NLB="$(dirname "$0")/../../../scripts/aws/nlb.sh"
# This run's own client namespace on CLIENT_DP (never the shared
# eqo-e2e-client the other suites recreate): created, UID-registered and
# removed by this run only.
TUNING_CLIENT_NS=eqo-tuning-client
PROBE="eqo-tuning-uid-probe-$$"
MEMBER_CLASS=etcd-multicluster-member
# The class act C4 names and no plane may carry (the preflight proves it
# absent everywhere; this suite never creates or deletes a PriorityClass).
MISSING_CLASS=eqo-tuning-missing-class
TLS_SUITE=TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
GIB=1073741824
BASELINE_QUOTA_BYTES=8589934592
# A fresh baseline claim is twice the 8Gi production quota (D6).
BASELINE_CLAIM_GI=16
# Set by the preflight from the fleet's own template (never assumed).
TEMPLATE_GI=""
E_QUOTA_GI=""
F_FLOOR_GI=""
# The operand rungs as the fleet ECR serves them (images.env, sourced by
# lib.sh); checked against the cache digests in the preflight.
IMG_V1="${ECR_ETCD_IMAGE_V1:-}"
IMG_V2="${ECR_ETCD_IMAGE_V2:-}"
FRAG_PREFIX="tuning-frag-"
FRAG_COUNT=150
FRAG_BYTES=1048576
# Act D's one small write after the compaction, under its own key: not a
# sentinel, not under FRAG_PREFIX, not the post-cycle write's key.
COMPACT_COMMIT_KEY="tuning-compact-commit"
# The maintenance cadence is fixed at ten minutes (ADR-0057 D7): the wait
# budget covers one interval plus the cycle's serial passes.
MAINT_CHECK_BUDGET_S=1500
MAINT_CYCLE_BUDGET_S=900
# A refused change's revert must clear its gate within this bound.
GATE_BUDGET_S=240
ROLL_BUDGET_S=$((MEMBER_COUNT * (NODE_LAUNCH_S + 600)))
LAUNCH_BUDGET_S=$((5 * NODE_LAUNCH_S))

# --- the effective-configuration identity (VERBATIM from the kind drill;
# harness/aws-tuning-safety-test.sh fails if the two bodies drift) -----------
effective_identity() {
  local json suites=""
  if [ "${10}" != "-" ]; then
    suites=",\"tlsCipherSuites\":[$(printf '%s' "${10}" | tr ',' '\n' | sed 's/.*/"&"/' | paste -sd, -)]"
  fi
  json="$(printf '{"backendQuotaBytes":%s,"snapshotCount":%s,"heartbeatIntervalMillis":%s,"electionTimeoutMillis":%s,"cpuRequestMillis":%s,"memoryRequestBytes":%s,"cpuLimitMillis":0,"memoryLimitBytes":0,"priorityClassName":"%s","logLevel":"%s","metricsLevel":"Extensive","tlsMinVersion":"%s"%s}' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "$suites")"
  printf '%s' "$json" | sha256sum | cut -c1-16
}

# leader_last_samples_ok <file> — VERBATIM from the kind drill: every
# "<leader>;<pending csv>" sample with the leader present and >=2 pending
# voters has the leader LAST, and at least one such sample was recorded.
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
# leader_held <before> <after> — VERBATIM from the kind drill: both
# leader_term reads succeeded and are identical: the same voter led in the
# same Raft term at both reads, so no election ran in between (any
# leadership change, a flap back included, advances the term) and that
# voter led at every pending-list write the watch recorded in between.
leader_held() {
  [ -n "${1%% *}" ] && [ "${1#* }" != "$1" ] && [ -n "${1#* }" ] && [ "$1" = "$2" ]
}

# --- pure predicates over API/etcd JSON (offline-tested) ---------------------
# Every one fails closed: unreadable or unexpected input is never a pass.
pod_ready_json() { # <pod-json> — Running, Ready=True, not terminating
  printf '%s' "$1" | jq -e '.status.phase == "Running" and (.metadata.deletionTimestamp == null)
    and any(.status.conditions[]?; .type == "Ready" and .status == "True")' >/dev/null
}
voters_match_json() { # <member-list-json> <names, one per line> — exactly those voters, no learners
  printf '%s' "$1" | jq -e --arg names "$2" '
    ($names | split("\n") | map(select(length > 0)) | sort) as $want
    | ($want | length) > 0
    and ([.members[]? | select(.isLearner == true)] | length) == 0
    and ([.members[]?.name] | sort) == $want' >/dev/null
}
# quota_all_json reads etcd's own field: `etcdctl endpoint status -w json`
# reports the backend quota as Status.dbSizeQuota (etcd 3.6; the client
# pod runs the payload's own 3.6 etcdctl). A 3.5 etcdctl omits the field
# entirely, so an absent or non-numeric value is never a pass. Kept
# byte-identical to the kind drill's (harness/aws-tuning-safety-test.sh
# checks the drift).
quota_all_json() { # <endpoint-status-json> <want-bytes> — the live quota (Status.dbSizeQuota) on every endpoint
  printf '%s' "$1" | jq -e --argjson want "$2" \
    'length > 0 and all(.[]; (.Status.dbSizeQuota | type) == "number" and .Status.dbSizeQuota == $want)' >/dev/null
}
thresholds_json() { # <endpoint-status-json> <want> — EXACTLY <want> voters (distinct numeric member IDs,
  # numeric sizes), every one >= 100 MiB on disk AND >= 45% fragmented (rounded to .01); zero rows, a
  # lost or duplicated voter, or a non-number is never "every voter"
  printf '%s' "$1" | jq -e --argjson want "$2" 'type == "array" and length == $want
    and all(.[]; (.Status.header.member_id | type) == "number"
                 and (.Status.dbSize | type) == "number"
                 and (.Status.dbSizeInUse | type) == "number")
    and ([.[].Status.header.member_id] | unique | length) == $want
    and all(.[];
    .Status.dbSize >= 104857600
    and ((((.Status.dbSize - .Status.dbSizeInUse) / .Status.dbSize * 10000) | round) / 100) >= 45)' >/dev/null
}
# Byte-identical to the kind drill's (harness/aws-tuning-safety-test.sh
# checks the drift): act D's per-voter reads and the leader join. A voter
# is its etcd member ID (Status.header.member_id of the endpoint that
# answered), never a list position or a URL string.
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
claim_proven_json() { # <pvc-json> <class> <size> <member> — Bound on <class>, ACTUAL capacity <size>, controlled by the member
  printf '%s' "$1" | jq -e --arg class "$2" --arg size "$3" --arg member "$4" '
    .status.phase == "Bound"
    and .spec.storageClassName == $class
    and .status.capacity.storage == $size
    and any(.metadata.ownerReferences[]?; .kind == "Member" and .name == $member and .controller == true)' >/dev/null
}
template_gi_json() { # <dataplane-json> <class> — the template size in whole Gi iff the plane carries exactly the fleet's one data template
  printf '%s' "$1" | jq -er --arg class "$2" '
    (.spec.volumeClaimTemplates // []) as $t
    | if ($t | length) == 1 and $t[0].name == "data"
         and $t[0].spec.storageClassName == $class
         and (($t[0].spec.resources.requests.storage // "") | test("^[0-9]+Gi$"))
      then $t[0].spec.resources.requests.storage | rtrimstr("Gi") | tonumber
      else error("not the fleet data claim template shape") end'
}
dp_ready_json() { # <dataplane-json>
  printf '%s' "$1" | jq -e 'any(.status.conditions[]?; .type == "Ready" and .status == "True")' >/dev/null
}
# The API omits a false globalDefault: an absent key is the non-default
# shape. Kept byte-identical to the kind drill's.
priority_class_ok_json() { # <priorityclass-json> — non-global-default, PreemptNever (ADR-0057 D8)
  printf '%s' "$1" | jq -e '((.globalDefault // false) == false) and .preemptionPolicy == "Never"' >/dev/null
}
storage_class_ok_json() { # <storageclass-json> — the claim-binding shape members need (WaitForFirstConsumer)
  printf '%s' "$1" | jq -e '(.provisioner // "") != "" and .volumeBindingMode == "WaitForFirstConsumer"' >/dev/null
}
# maintenance_verdict_json <etcdcluster-json> <now-epoch> — prints
# "settled" (exit 0) or "unsettled: <reason>" (exit 1). Settled is ACTUAL
# recovery, the only state in which this suite starts another disruptive
# act on a quorum with maintenance. The status shapes it reads (ADR-0057
# D7, the combined API): status.maintenance.recovery is a POINTER —
# omitted or null is absent, and ANY other value is a durable ambiguous
# claim (an object) or malformed; status.maintenance.action is omitzero —
# omitted is the zero intent, and a PRESENT action is either configured
# (non-empty memberID: an in-flight intent) or malformed (present but not
# configured, null included). Both refuse, whatever their inner fields, so
# the refusal never depends on a field name this checkout cannot verify.
# Then: pendingMembers absent/null or an EMPTY array; cooldownUntil absent,
# empty, or a parsable time not in the future; exactly one MaintenanceDefrag
# condition with status False; exactly one QuorumHealthy, status True.
# A durable claim is NOT settled even when the cool-down expired, the
# pending list is empty and the quorum reports healthy. Unreadable input
# is unsettled.
maintenance_verdict_json() {
  local out
  out="$(printf '%s' "$1" | jq -r --argjson now "$2" '
    def ts: try fromdateiso8601 catch null;
    def conds(t): [(.status.conditions // [])[] | select(type == "object" and .type == t)];
    if type != "object" or (.status | type) != "object" then "unsettled: no readable status"
    else
      (.status.maintenance) as $m
      | if $m != null and ($m | type) != "object" then
          "unsettled: malformed status.maintenance (not an object)"
        elif ($m // {}) | (has("recovery") and .recovery != null) then
          (if ($m.recovery | type) == "object"
           then "unsettled: durable ambiguous claim (status.maintenance.recovery present)"
           else "unsettled: malformed status.maintenance.recovery" end)
        elif ($m // {}) | has("action") then
          (if ($m.action | type) == "object"
              and (($m.action.memberID // "") | type) == "string"
              and ($m.action.memberID // "") != ""
           then "unsettled: in-flight intent (status.maintenance.action configured for \($m.action.memberID))"
           else "unsettled: malformed status.maintenance.action (present but not configured)" end)
        elif (($m // {}).pendingMembers // null) as $p | ($p != null and ($p | type) != "array") then
          "unsettled: malformed status.maintenance.pendingMembers"
        elif ((($m // {}).pendingMembers // []) | length) > 0 then
          "unsettled: pending cycle"
        elif (($m // {}).cooldownUntil // null) as $c | ($c != null and ($c | type) != "string") then
          "unsettled: malformed status.maintenance.cooldownUntil"
        elif (($m // {}).cooldownUntil // "") as $c | ($c != "" and ($c | ts) == null) then
          "unsettled: unparsable status.maintenance.cooldownUntil"
        elif (($m // {}).cooldownUntil // "") as $c | ($c != "" and ($c | ts) > $now) then
          "unsettled: cool-down running"
        elif (conds("MaintenanceDefrag") | length) != 1 then
          "unsettled: MaintenanceDefrag condition missing or duplicated"
        elif conds("MaintenanceDefrag")[0].status != "False" then
          "unsettled: MaintenanceDefrag active"
        elif (conds("QuorumHealthy") | length) != 1 or conds("QuorumHealthy")[0].status != "True" then
          "unsettled: quorum not healthy"
        else "settled" end
    end' 2>/dev/null)" || out=""
  if [ -z "$out" ]; then out="unsettled: unreadable maintenance record"; fi
  printf '%s\n' "$out"
  [ "$out" = settled ]
}
maintenance_settled_json() { # <etcdcluster-json> <now-epoch> — the verdict, silent
  maintenance_verdict_json "$1" "$2" >/dev/null
}
# maintenance_ambiguous_json <etcdcluster-json> <now-epoch> — an ambiguous
# outcome is ON RECORD: a durable recovery claim (any non-null recovery) or
# a running cool-down (an unparsable cool-down counts: fail closed).
maintenance_ambiguous_json() {
  printf '%s' "$1" | jq -e --argjson now "$2" '
    (.status.maintenance // {}) as $m
    | ($m | type) == "object"
      and (($m.recovery != null)
           or (($m.cooldownUntil // "") as $c
               | $c != "" and (($c | try fromdateiso8601 catch infinite) > $now)))' >/dev/null
}
maintenance_cooling_json() { # <etcdcluster-json> <now-epoch> — an ambiguous outcome is cooling the quorum down
  printf '%s' "$1" | jq -e --argjson now "$2" '
    (.status.maintenance.cooldownUntil // "") as $c
    | $c != "" and (($c | try fromdateiso8601 catch infinite) > $now)' >/dev/null
}
last_check_after_json() { # <etcdcluster-json> <epoch> — status.maintenance.lastCheckTime at or after <epoch>
  printf '%s' "$1" | jq -e --argjson t0 "$2" \
    '((.status.maintenance.lastCheckTime // "") | try fromdateiso8601 catch -1) >= $t0' >/dev/null
}
# health_serial_ok <sample-file> <min-valid> — the serial-restart witness:
# at least <min-valid> readable samples, and never more than ONE unhealthy
# voter in any of them ("S <n> <unhealthy> <total>"; "S <n> ERR" lines
# are unreadable samples, never counted as healthy).
health_serial_ok() {
  awk -v min="$2" '$1 == "S" && $3 != "ERR" { n++; if ($3 + 0 > max) max = $3 + 0 }
    END { exit !(n >= min && max <= 1) }' "$1"
}
# same_identity <before> <after> — both snapshots complete (MEMBER_COUNT
# lines of "<member> <member-uid> <pod-uid>") and identical: a failed read
# leaves a field empty and can never pass as "unchanged".
same_identity() {
  [ "$1" = "$2" ] && awk -v want="$MEMBER_COUNT" 'NF != 3 { bad = 1 } END { exit (bad || NR != want) }' <<< "$1"
}
# claims_retained <before> <after> — the same claims (by PVC UID) on the
# same members, each still Bound and controlled by its member
# ("<member> <pvc-uid> <phase> <capacity> <controller>" lines).
claims_retained() {
  [ -n "$1" ] && [ "$(awk '{print $1, $2}' <<< "$1")" = "$(awk '{print $1, $2}' <<< "$2")" ] \
    && awk -v want="$MEMBER_COUNT" '$2 == "-" || $3 != "Bound" || $5 != $1 { bad = 1 } END { exit (bad || NR != want) }' <<< "$2"
}
merge_uid_json() { # <merge-patch-json> <uid> — the patch with metadata.uid pinned (the server-side owner check)
  printf '%s' "$1" | jq -ce --arg uid "$2" \
    'if type == "object" then . * {metadata: {uid: $uid}} else error("a merge patch must be a JSON object") end'
}

# --- read helpers ---------------------------------------------------------------
q_json() { kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o json; }
q_field() { # <quorum> <jsonpath>
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath="$2" 2>/dev/null || true
}
q_healthy() { [ "$(q_field "$1" '{.status.conditions[?(@.type=="QuorumHealthy")].status}')" = True ]; }
q_field_is() { [ "$(q_field "$1" "$2")" = "$3" ]; } # <quorum> <jsonpath> <want>
q_field_empty() { # <quorum> <jsonpath> — EMPTY on a readable object (a failed read is never "empty")
  local v
  v="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath="$2" 2>/dev/null)" || return 1
  [ -z "$v" ]
}
updating_is() { # <quorum> <status/reason>
  q_field_is "$1" '{.status.conditions[?(@.type=="Updating")].status}/{.status.conditions[?(@.type=="Updating")].reason}' "$2"
}
updating_reason_not() { # <quorum> <reason> — the Updating reason is READABLE and not <reason>
  # (a failed read is never "not refused")
  local v
  v="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="Updating")].reason}' 2>/dev/null)" || return 1
  [ "$v" != "$2" ]
}
placement_members_q() { # <quorum> — "<plane> <member>" per settled member
  kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" \
    -o jsonpath='{range .status.placement.current[*]}{.name} {.member}{"\n"}{end}'
}
fleet_id_ready() { [ -n "$(fleet_ns_of "$1")" ]; }
# Read helpers below: a FAILED read is never absence (--ignore-not-found
# answers a missing object with empty output and exit 0; an API, RBAC or
# connection error exits non-zero and the predicate reports "not yet").
quorum_gone() {
  local out
  out="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" --ignore-not-found -o name 2>/dev/null)" || return 1
  [ -z "$out" ]
}
ns_gone_everywhere() { # <namespace> — gone from every data plane
  local dp out
  [ -n "$1" ] || return 1
  for dp in "${DATA_PLANES[@]}"; do
    out="$(kc "$dp" get namespace "$1" --ignore-not-found -o name 2>/dev/null)" || return 1
    [ -z "$out" ] || return 1
  done
  return 0
}
maint_condition_present() { # <quorum> — the MaintenanceDefrag condition exists (the election ran)
  [ -n "$(q_field "$1" '{.status.conditions[?(@.type=="MaintenanceDefrag")].type}')" ]
}
maint_verdict_reported() { # <quorum> <cooldown-log> — the verdict is in (not active), or a cool-down was sampled
  [ -s "$2" ] || q_field_is "$1" '{.status.conditions[?(@.type=="MaintenanceDefrag")].status}' False
}
last_check_after() { # <quorum> <epoch>
  local j
  j="$(q_json "$1" 2>/dev/null)" || return 1
  last_check_after_json "$j" "$2"
}

# --- the client side: this run's own namespace on CLIENT_DP -----------------------
client_pod() { printf 'client-%s' "$1"; }
etcdc() { # <quorum> <etcdctl args...> — against the quorum's LIVE member endpoints (re-read every call)
  local q="$1" eps
  shift
  eps="$(q_field "$q" '{.status.endpoints[*]}')"
  [ -n "$eps" ] || return 1
  kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" exec "$(client_pod "$q")" -- /usr/bin/etcdctl \
    --endpoints="${eps// /,}" --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key "$@"
}
etcdc_stdin() { # <quorum> <etcdctl args...> — the same, with stdin streamed (a put's value)
  local q="$1" eps
  shift
  eps="$(q_field "$q" '{.status.endpoints[*]}')"
  [ -n "$eps" ] || return 1
  kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" exec -i "$(client_pod "$q")" -- /usr/bin/etcdctl \
    --endpoints="${eps// /,}" --cacert=/certs/ca.crt --cert=/certs/tls.crt --key=/certs/tls.key "$@"
}
create_client_ns() {
  local resp
  resp="$(kc "$CLIENT_DP" create -f - -o json <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $TUNING_CLIENT_NS
EOF
)"
  owned_register namespace "$TUNING_CLIENT_NS" "$resp" \
    || fail "the create response for namespace $TUNING_CLIENT_NS does not prove this run's ownership"
  wait_default_sa "$CLIENT_DP" "$TUNING_CLIENT_NS"
}
client_pod_for() { # <quorum> — its etcdctl pod (the quorum's own client certificate) in this run's namespace
  local q="$1" dir="$TMP/$1" k pod
  pod="$(client_pod "$q")"
  mkdir -p "$dir"
  for k in ca.crt tls.crt tls.key; do
    kc mgmt -n "$QUORUM_NAMESPACE" get secret "$q-client-tls" \
      -o jsonpath="{.data.${k//./\\.}}" | base64 -d > "$dir/$k"
    [ -s "$dir/$k" ] || fail "client secret $q-client-tls lacks $k"
  done
  kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" create secret generic "client-tls-$q" \
    --from-file="$dir/ca.crt" --from-file="$dir/tls.crt" --from-file="$dir/tls.key" >/dev/null
  kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" create -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
spec:
  terminationGracePeriodSeconds: 0
  containers:
  - name: etcdctl
    image: $IMG_V1
    command: ["/bin/sh", "-c", "sleep 86400"]
    volumeMounts:
    - {name: certs, mountPath: /certs, readOnly: true}
  volumes:
  - name: certs
    secret: {secretName: client-tls-$q}
YAML
  wait_for "client pod $pod Ready on $CLIENT_DP" "$((2 * NODE_LAUNCH_S))" \
    kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" wait --for=condition=Ready "pod/$pod" --timeout=5s
}

# --- live truth per member and per voter ------------------------------------------
pod_args_json() { # <plane> <ns> <member> — the etcd container's args (a JSON array)
  kc "$1" -n "$2" get pod "$3" -o jsonpath='{.spec.containers[?(@.name=="etcd")].args}'
}
pod_has_args() { # <plane> <ns> <member> <arg>... — the running etcd container carries every arg exactly
  local args a
  args="$(pod_args_json "$1" "$2" "$3" 2>/dev/null)" || return 1
  [ -n "$args" ] || return 1
  shift 3
  for a in "$@"; do
    printf '%s' "$args" | jq -e --arg a "$a" 'any(.[]; . == $a)' >/dev/null || return 1
  done
}
pod_lacks_prefix() { # <plane> <ns> <member> <prefix> — no arg starts with <prefix> (args must be readable)
  local args
  args="$(pod_args_json "$1" "$2" "$3" 2>/dev/null)" || return 1
  [ -n "$args" ] || return 1
  printf '%s' "$args" | jq -e --arg p "$4" 'all(.[]; startswith($p) | not)' >/dev/null
}
member_requests_are() { # <plane> <ns> <member> <cpu> <memory>
  [ "$(kc "$1" -n "$2" get pod "$3" \
    -o jsonpath='{.spec.containers[?(@.name=="etcd")].resources.requests.cpu} {.spec.containers[?(@.name=="etcd")].resources.requests.memory}' 2>/dev/null || true)" = "$4 $5" ]
}
member_no_limits() { # <plane> <ns> <member>
  local pod
  pod="$(kc "$1" -n "$2" get pod "$3" -o json 2>/dev/null)" || return 1
  printf '%s' "$pod" | jq -e '[.spec.containers[] | select(.name == "etcd")][0] | (.resources.limits // {}) == {}' >/dev/null
}
member_priority_is() { # <plane> <ns> <member> <class>
  [ "$(kc "$1" -n "$2" get pod "$3" -o jsonpath='{.spec.priorityClassName}' 2>/dev/null || true)" = "$4" ]
}
member_class_shape_ok() { # <plane>
  local pc
  pc="$(kc "$1" get priorityclass "$MEMBER_CLASS" -o json 2>/dev/null)" || return 1
  priority_class_ok_json "$pc"
}
member_hash_is() { # <plane> <ns> <member> <identity>
  [ "$(kc "$1" -n "$2" get member "$3" -o jsonpath='{.status.appliedConfigHash}' 2>/dev/null || true)" = "$4" ]
}
member_hash_live() { # <plane> <ns> <member> — the observed hash is present and pinned to the LIVE pod
  local mh poduid pu
  mh="$(kc "$1" -n "$2" get member "$3" -o jsonpath='{.status.appliedConfigHash}' 2>/dev/null || true)"
  poduid="$(kc "$1" -n "$2" get member "$3" -o jsonpath='{.status.podUID}' 2>/dev/null || true)"
  pu="$(kc "$1" -n "$2" get pod "$3" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  [ -n "$mh" ] && [ -n "$pu" ] && [ "$poduid" = "$pu" ]
}
member_no_effective_config() { # <plane> <ns> <member> (the Member must be readable)
  local m
  m="$(kc "$1" -n "$2" get member "$3" -o json 2>/dev/null)" || return 1
  printf '%s' "$m" | jq -e '.spec.effectiveConfig == null' >/dev/null
}
member_claim_proven() { # <plane> <ns> <member> <size>
  local pvc
  pvc="$(kc "$1" -n "$2" get pvc "$3-data" -o json 2>/dev/null)" || return 1
  claim_proven_json "$pvc" "$MEMBER_STORAGE_CLASS" "$4" "$3"
}
# ready_voters_ok <quorum> — the per-voter evidence base: every placed
# member's pod is Running+Ready and not terminating, and etcd itself lists
# exactly those members as voters (no learners).
ready_voters_ok() {
  local q="$1" ns plane member names="" pod ml
  ns="$(fleet_ns_of "$q")"
  [ -n "$ns" ] || return 1
  while read -r plane member; do
    [ -n "$member" ] || continue
    pod="$(kc "$plane" -n "$ns" get pod "$member" -o json 2>/dev/null)" || return 1
    pod_ready_json "$pod" || return 1
    names+="$member"$'\n'
  done < <(placement_members_q "$q")
  [ "$(printf '%s' "$names" | grep -c . || true)" = "$MEMBER_COUNT" ] || return 1
  ml="$(etcdc "$q" member list -w json 2>/dev/null)" || return 1
  voters_match_json "$ml" "$names"
}
quota_gauge_ok() { # <quorum> <want-bytes>
  local st
  st="$(etcdc "$1" endpoint status --cluster -w json 2>/dev/null)" || return 1
  quota_all_json "$st" "$2"
}
member_uids() { # <quorum> — "<member> <member-uid> <pod-uid>" per settled member, sorted
  local q="$1" ns plane member
  ns="$(fleet_ns_of "$q")"
  while read -r plane member; do
    [ -n "$member" ] || continue
    printf '%s %s %s\n' "$member" \
      "$(kc "$plane" -n "$ns" get member "$member" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)" \
      "$(kc "$plane" -n "$ns" get pod "$member" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  done < <(placement_members_q "$q") | sort
}
claims_snapshot() { # <quorum> — "<member> <pvc-uid> <phase> <capacity> <controller>" per settled member, sorted
  local q="$1" ns plane member j
  ns="$(fleet_ns_of "$q")"
  while read -r plane member; do
    [ -n "$member" ] || continue
    j="$(kc "$plane" -n "$ns" get pvc "$member-data" -o json 2>/dev/null)" || j='{}'
    printf '%s' "$j" | jq -r --arg m "$member" '"\($m) \(.metadata.uid // "-") \(.status.phase // "-") \(.status.capacity.storage // "-") \([.metadata.ownerReferences[]? | select(.kind == "Member" and .controller == true) | .name][0] // "-")"'
  done < <(placement_members_q "$q") | sort
}
raft_ids() { # <quorum> — the etcd member IDs, sorted, comma-joined ("" on a failed read)
  local ml
  ml="$(etcdc "$1" member list -w json 2>/dev/null)" || return 0
  printf '%s' "$ml" | jq -r '[.members[]?.ID | tostring] | sort | join(",")' 2>/dev/null || true
}

# --- sentinels ----------------------------------------------------------------------
declare -a SENT_KEYS=() SENT_VALS=()
for i in $(seq 1 12); do
  SENT_KEYS+=("tuning-sentinel-$i"); SENT_VALS+=("sentinel-$$-$i")
done
put_sentinels() { # <quorum>
  local idx
  for idx in "${!SENT_KEYS[@]}"; do
    etcdc "$1" put "${SENT_KEYS[$idx]}" "${SENT_VALS[$idx]}" >/dev/null
  done
}
sentinels_intact() { # <quorum>
  local idx got
  for idx in "${!SENT_KEYS[@]}"; do
    got="$(etcdc "$1" get "${SENT_KEYS[$idx]}" --print-value-only 2>/dev/null | tr -d '\r' || true)"
    [ "$got" = "${SENT_VALS[$idx]}" ] || return 1
  done
}

# --- the writer (update.sh's in-pod writer, in this run's namespace) ----------------
WRITER_ACTIVE=0
start_writer() { # <quorum> — puts a counter every 500ms through the quorum's NLB, per-op retries
  local q="$1" vip pod
  vip="$(quorum_endpoint "$q")"
  pod="$(client_pod "$q")"
  # shellcheck disable=SC2016 # expanded inside the client pod
  kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" exec -i "$pod" -- sh -c "cat > /tmp/w.sh" <<WSH
i=0
writes=0
failures=0
last=""
trap 'printf "done writes=%d failures=%d last=%s\n" "\$writes" "\$failures" "\$last" >> /tmp/w.log; exit 0' INT TERM
while :; do
  i=\$((i + 1))
  ok=0
  for _ in 1 2 3 4 5; do
    if /usr/bin/etcdctl --endpoints="$vip" --cacert=/certs/ca.crt \
        --cert=/certs/tls.crt --key=/certs/tls.key --command-timeout=5s \
        put counter "\$i" >/dev/null 2>&1; then
      ok=1; break
    fi
    sleep 2
  done
  if [ "\$ok" -eq 1 ]; then
    writes=\$((writes + 1))
    last="\$i"
  else
    failures=\$((failures + 1))
    printf 'write-failure counter=%d\n' "\$i" >> /tmp/w.log
  fi
  sleep 0.5
done
WSH
  kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" exec "$pod" -- sh -c \
    "nohup sh /tmp/w.sh >> /tmp/w.log 2>&1 & sleep 1; echo started" >/dev/null
  WRITER_ACTIVE=1
  log "[$q] writer started through $vip"
}
stop_writer() { # <quorum> — TERM; the in-pod trap appends the summary line
  kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" exec "$(client_pod "$1")" -- \
    pkill -f "/tmp/w.sh" >/dev/null 2>&1 || true
  sleep 1
  WRITER_ACTIVE=0
}
writer_failures() { # <quorum> — hard-failure count so far
  local v
  v="$(kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" exec "$(client_pod "$1")" -- \
        sh -c "grep -c write-failure /tmp/w.log 2>/dev/null || true" 2>/dev/null | tr -d '\r' || true)"
  printf '%s' "${v:-0}"
}
writer_summary() { # <quorum> <writes|failures|last>
  local line
  line="$(kc "$CLIENT_DP" -n "$TUNING_CLIENT_NS" exec "$(client_pod "$1")" -- \
        sh -c "grep '^done ' /tmp/w.log 2>/dev/null | tail -1" 2>/dev/null | tr -d '\r' || true)"
  printf '%s' "$line" | sed -n "s/^done .*$2=\([^ ]*\).*/\1/p"
}
writer_recovered() { # <quorum> <label> — the write path acknowledged a new write (bounded)
  local q="$1" label="$2" v0="" v deadline
  deadline=$(( $(date +%s) + 300 ))
  while :; do
    v="$(etcdc "$q" get counter --print-value-only 2>/dev/null | tr -d '\r' || true)"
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
assert_writer_bounded() { # <quorum> <label> <before-count> <windows> — 3 hard failures per restart window
  local q="$1" label="$2" before="$3" windows="$4" delta
  writer_recovered "$q" "$label"
  delta=$(( $(writer_failures "$q") - before ))
  assert "[$label] writer failures bounded (got $delta over $windows member-restart window(s))" \
    test "$delta" -le $((3 * windows))
}

# --- samplers -----------------------------------------------------------------------
HEALTH_PID=""
HEALTH_LOG=""
health_sampler_start() { # <quorum> — every ~2s: unhealthy voters / total, from etcd itself
  HEALTH_LOG="$(mktemp "$TMP/health-XXXXXX")"
  (
    n=0
    while :; do
      n=$((n + 1))
      out="$(etcdc "$1" endpoint health --cluster -w json 2>/dev/null || true)"
      v="$(printf '%s' "$out" | jq -r '"\([.[] | select(.health != true)] | length) \(length)"' 2>/dev/null || true)"
      if [ -n "$out" ] && [ -n "$v" ]; then
        printf 'S %d %s\n' "$n" "$v" >> "$HEALTH_LOG"
      else
        printf 'S %d ERR\n' "$n" >> "$HEALTH_LOG"
      fi
      sleep 2
    done
  ) &
  HEALTH_PID=$!
}
health_sampler_stop() {
  if [ -n "${HEALTH_PID:-}" ]; then
    kill "$HEALTH_PID" 2>/dev/null || true
    wait "$HEALTH_PID" 2>/dev/null || true
    HEALTH_PID=""
  fi
}
assert_serial() { # <label> — the roll restarted voters one at a time
  local label="$1" valid max
  valid="$(awk '$1 == "S" && $3 != "ERR"' "$HEALTH_LOG" | grep -c . || true)"
  max="$(awk '$1 == "S" && $3 != "ERR" && $3 + 0 > m { m = $3 + 0 } END { print m + 0 }' "$HEALTH_LOG")"
  assert "[$label] serial restart: never more than one unhealthy voter (max $max over $valid readable sample(s))" \
    health_serial_ok "$HEALTH_LOG" 5
}
# Act D's DefragStarted events, THIS quorum object's (the kind drill's
# design): a rerun founds a quorum under the same name, and the API server
# keeps events for an hour, so a by-name count also counts an earlier run's
# event and loses one when it expires. Every count is scoped to the
# object's UID, read once and fail-closed.
quorum_uid() { # <quorum> — the live object's UID; fails (prints nothing) on a failed
  # read, an empty UID, or a UID other than the one this run's create
  # response registered (owned_register): never another object's UID.
  local uid
  uid="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null)" || return 1
  [ -n "$uid" ] && [ "$uid" = "${OWNED[etcdcluster/$1]:-}" ] || return 1
  printf '%s\n' "$uid"
}
defrag_started_count() { # <quorum-uid> — DefragStarted events on THAT object ($MAIN by name
  # and by UID); a failed read, or no UID, fails — never "0 events"
  local out
  [ -n "${1:-}" ] || return 1
  out="$(kc mgmt -n "$QUORUM_NAMESPACE" get events \
    --field-selector "involvedObject.uid=$1,involvedObject.name=$MAIN,reason=DefragStarted" -o name 2>/dev/null)" || return 1
  grep -c . <<< "$out" || true
}
MAINT_PID=""
MAINT_WATCH_PID=""
MAINT_FIFO_DIR=""
MAINT_WATCH_STATE=""
leader_term() { # <quorum> — "<leader member name> <raft term>", both from ONE status read
  local status ml
  status="$(etcdc "$1" endpoint status --cluster -w json 2>/dev/null)" || return 1
  ml="$(etcdc "$1" member list -w json 2>/dev/null)" || return 1
  leader_term_json "$status" "$ml"
}
# The act D quorum watch (the kind drill's design). The cycle persists the
# pending list (every voter past the thresholds, followers first and the
# leader last) in its own status write at its start, and again, one voter
# shorter, before each defragmentation. A whole cycle can finish inside a
# second, far inside any poll interval, and the API events cannot carry the
# order (the EKS event channel drops repeats), so act D WATCHES the quorum
# object: kubectl's `get --watch -o json` prints the object once and then
# once per change, in resourceVersion order.
#
# maint_watch_reader <pending-log> <cooldown-log> <leader> [<live-marker>]
# — the watch's consumer: reads the JSON stream on stdin (pretty-printed
# objects back to back; a watch event's .object is unwrapped). For every
# object it appends "<leader>;<pending csv>" to <pending-log> when
# status.maintenance.pendingMembers is non-empty, and "C;<verdict>" to
# <cooldown-log> when an ambiguous outcome is on record, in arrival order.
# The first object it reads creates <live-marker>: the proof the watch is
# established (kubectl prints the object it watches from before any
# change). It ends at EOF (the watch stopped, or its connection dropped)
# and then creates <live-marker>.eof; a truncated last object ends the
# stream without a record, never with a guessed one.
maint_watch_reader() {
  local obj pend
  { jq --unbuffered -c 'if type == "object" and (.object | type) == "object" then .object else . end' 2>/dev/null || true; } \
    | while IFS= read -r obj; do
        if [ -n "${4:-}" ] && [ ! -e "$4" ]; then
          : > "$4"
        fi
        if maintenance_ambiguous_json "$obj" "$(date +%s)"; then
          printf 'C;%s\n' "$(maintenance_verdict_json "$obj" "$(date +%s)" || true)" >> "$2"
        fi
        pend="$(printf '%s' "$obj" | jq -r '[.status.maintenance.pendingMembers[]?.name] | join(",")' 2>/dev/null || true)"
        if [ -n "$pend" ]; then
          printf '%s;%s\n' "$3" "$pend" >> "$1"
        fi
      done
  if [ -n "${4:-}" ]; then
    : > "$4.eof"
  fi
}
# maint_watch_start <quorum> <leader> <pending-log> <cooldown-log> —
# kubectl's watch on <quorum> writes into a FIFO (under $TMP) that
# maint_watch_reader drains. This shell opens the FIFO read-write first (on
# Linux that never blocks), so neither background open waits on the other;
# each child and then this shell close that descriptor, leaving the watch
# the FIFO's only writer: the reader sees EOF the moment the watch exits.
# The watch is kc's own argv (lib.sh) with kubectl called directly, so the
# recorded PID is kubectl's: kc is a function, and `kc ... &` would record a
# subshell whose kill orphans the watch. The watch's stderr is kept beside
# the FIFO for maint_watch_stop's evidence line.
maint_watch_start() {
  local hold
  MAINT_WATCH_STATE=""
  MAINT_FIFO_DIR="$(mktemp -d "$TMP/maint-watch-XXXXXX")"
  mkfifo "$MAINT_FIFO_DIR/watch"
  exec {hold}<>"$MAINT_FIFO_DIR/watch"
  maint_watch_reader "$3" "$4" "$2" "$MAINT_FIFO_DIR/live" < "$MAINT_FIFO_DIR/watch" {hold}>&- &
  MAINT_PID=$!
  kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" -n "$QUORUM_NAMESPACE" get etcdcluster "$1" --watch -o json \
    > "$MAINT_FIFO_DIR/watch" 2> "$MAINT_FIFO_DIR/watch.err" {hold}>&- &
  MAINT_WATCH_PID=$!
  exec {hold}>&-
}
# maint_watch_live — the reader has read the watch's first object: the
# watch is established and every later status write reaches the records.
maint_watch_live() { [ -n "${MAINT_FIFO_DIR:-}" ] && [ -e "$MAINT_FIFO_DIR/live" ]; }
# maint_watch_stop — stop the watch and reap it, then reap the reader once
# it has drained what the watch already wrote (EOF), and remove the FIFO.
# Safe to call twice and from cleanup. The watch's exit status and the tail
# of its stderr go to the evidence log. A watch that had already ended
# before it was stopped (its connection dropped, or the server closed it:
# the reader saw EOF first, or the PID was already gone) is reported, and
# MAINT_WATCH_STATE is "complete" only for a watch that was established
# and still running when stopped — anything else is "incomplete", and the
# leader-last assertion fails however many records it holds.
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
# leader_last_trace_ok <samples-file> — VERBATIM from the kind drill: the
# watch covered the whole cycle (established before the fragmentation
# writes, still running after the cycle closed) AND its samples put the
# leader last.
leader_last_trace_ok() {
  [ "${MAINT_WATCH_STATE:-}" = complete ] && leader_last_samples_ok "$1"
}
maintenance_settled() { # <quorum>
  local j
  j="$(q_json "$1" 2>/dev/null)" || return 1
  maintenance_settled_json "$j" "$(date +%s)"
}
# wait_maintenance_recovered <quorum> <label> — the gate in front of every
# further disruptive act on a quorum with maintenance enabled: an
# ambiguous outcome (a running cool-down, a durable recovery claim) or an
# in-flight action is never waited out on a timer and never overlapped by
# this suite's next update; only ACTUAL recovery (maintenance_verdict_json
# "settled" + ready voters) opens it, within a bound derived from the
# record itself. A timeout stops the suite (wait_for fails it).
wait_maintenance_recovered() {
  local q="$1" label="$2" j now budget cool verdict
  j="$(q_json "$q")" || fail "[$label] cannot read $q — a read failure is never a recovered quorum"
  now="$(date +%s)"
  budget="$GATE_BUDGET_S"
  verdict="$(maintenance_verdict_json "$j" "$now")" || true
  if maintenance_cooling_json "$j" "$now"; then
    cool="$(printf '%s' "$j" | jq -r '.status.maintenance.cooldownUntil | try fromdateiso8601 catch empty' 2>/dev/null || true)"
    if [ -n "$cool" ]; then
      budget=$(( cool - now + MAINT_CYCLE_BUDGET_S ))
    else
      budget=$(( MAINT_CYCLE_BUDGET_S + GATE_BUDGET_S ))
    fi
    log "[$label] $q is cooling down after an ambiguous defrag ($verdict) — holding every further disruptive act until actual recovery (budget ${budget}s)"
  elif [ "$verdict" != settled ]; then
    budget=$(( MAINT_CYCLE_BUDGET_S + GATE_BUDGET_S ))
    log "[$label] $q is not settled ($verdict) — holding every further disruptive act until actual recovery (budget ${budget}s)"
  fi
  wait_for "[$label] $q maintenance settled (no recovery claim, no action intent, no pending cycle, no running cool-down, verdict not active, healthy)" \
    "$budget" maintenance_settled "$q"
  wait_for "[$label] $q ready voters after maintenance (actual recovery)" 180 ready_voters_ok "$q"
  assert "[$label] $q recovered before the next disruptive act (settled maintenance, every voter ready)" \
    ready_voters_ok "$q"
}

# rejected <description> <expected-substring> <command...> — PASS iff the
# command fails AND names the substring (update.sh's helper; counted).
rejected() {
  local desc="$1" want="$2"; shift 2
  local out=""
  if out="$("$@" 2>&1)"; then
    printf 'FAIL  %s (unexpectedly accepted)\n' "$desc"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  elif printf '%s' "$out" | grep -q "$want"; then
    printf 'PASS  %s\n' "$desc"
    E2E_PASSES=$((E2E_PASSES + 1))
  else
    printf 'FAIL  %s (denied without naming %q) — denial output: %s\n' "$desc" "$want" "$out"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}

# --- acceptance acts this suite does not run: NOTE lines, never a PASS ---------------
UNRUN=()
not_on_eks() { # <act> <why>
  UNRUN+=("$1")
  note "NOT RUN ON EKS — $1: $2"
}

# --- run ownership: create-response UIDs, UID-pinned writes, preconditioned deletes ----
declare -A OWNED=()      # "<kind>/<name>" -> the UID from this run's create response
CLEANUP_ERRORS=0
owned_register() { # <kind> <name> <create-response-json>
  local kind="$1" name="$2" resp="$3" uid rname rkind
  uid="$(printf '%s' "$resp" | jq -r '.metadata.uid // ""' 2>/dev/null)" || uid=""
  rname="$(printf '%s' "$resp" | jq -r '.metadata.name // ""' 2>/dev/null)" || rname=""
  rkind="$(printf '%s' "$resp" | jq -r '.kind // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]')" || rkind=""
  if [ -z "$uid" ] || [ "$rname" != "$name" ] || [ "$rkind" != "$kind" ]; then
    log "WARN: the create response for $kind $name does not prove this run's ownership (kind=${rkind:-none} name=${rname:-none} uid=${uid:-none}) — NOT registered, this run will never write or delete it"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  fi
  OWNED["$kind/$name"]="$uid"
}
raw_delete_target() { # <kind> <name> — "<cluster> <API path>" of the UID-preconditioned DELETE
  case "$1" in
    etcdcluster) printf 'mgmt /apis/etcd-multicluster.managed.openshift.io/v1alpha1/namespaces/%s/etcdclusters/%s' "$QUORUM_NAMESPACE" "$2" ;;
    configmap)   printf 'mgmt /api/v1/namespaces/%s/configmaps/%s' "$QUORUM_NAMESPACE" "$2" ;;
    namespace)   printf '%s /api/v1/namespaces/%s' "$CLIENT_DP" "$2" ;;
    *) printf 'raw_delete_target: unknown kind %s\n' "$1" >&2; return 1 ;;
  esac
}
owned_get_name() { # <kind> <name> — "<kind>/<name>" or "" (absent); non-zero on a read failure
  case "$1" in
    namespace) kc "$CLIENT_DP" get namespace "$2" --ignore-not-found -o name ;;
    *)         kc mgmt -n "$QUORUM_NAMESPACE" get "$1" "$2" --ignore-not-found -o name ;;
  esac
}
owned_wait_gone() { # <kind> <name> <budget-s> — a read failure fails the wait, never passes it
  local kind="$1" name="$2" out
  local deadline=$(( $(date +%s) + "$3" ))
  while :; do
    out="$(owned_get_name "$kind" "$name" 2>/dev/null)" || return 1
    if [ -z "$out" ]; then
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}
owned_delete() { # <kind> <name> [--wait=false] — fail-closed, counted; never a name-only delete
  local kind="$1" name="$2" target cluster path uid out rc
  shift 2
  local do_wait=1
  if [ "${1:-}" = "--wait=false" ]; then do_wait=0; fi
  uid="${OWNED[$kind/$name]:-}"
  if [ -z "$uid" ]; then
    log "WARN: cleanup: $kind $name was never registered from a create response — NOT deleted (never a name-only delete)"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  fi
  target="$(raw_delete_target "$kind" "$name")" || {
    log "WARN: cleanup: no raw DELETE path for $kind $name — NOT deleted"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  }
  cluster="${target%% *}"
  path="${target#* }"
  rc=0
  out="$(kc "$cluster" delete --raw "$path" -f - \
    <<<"$(printf '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"%s"}}' "$uid")" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    log "cleanup: removed this run's $kind $name (uid-preconditioned delete accepted)"
    if [ "$do_wait" = 0 ]; then
      return 0
    fi
    if owned_wait_gone "$kind" "$name" 300; then
      return 0
    fi
    log "WARN: cleanup: $kind $name still present (or unreadable) after the accepted delete — removal unverified"
    CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
    return 1
  fi
  if printf '%s' "$out" | grep -q 'NotFound'; then
    return 0
  fi
  if printf '%s' "$out" | grep -qiE 'Conflict|precondition'; then
    log "WARN: cleanup: $kind $name exists but is NOT this run's (the API refused the UID precondition) — NOT deleted"
  else
    log "WARN: cleanup: deleting $kind $name failed (API/RBAC error) — removal unverified, manual removal needed: $out"
  fi
  CLEANUP_ERRORS=$((CLEANUP_ERRORS + 1))
  return 1
}
# owned_patch <kind> <name> <merge-patch-json> [--subresource=status] —
# the ONLY write this suite issues to a fixture after creating it: refused
# client-side for an unregistered object, and carrying the registered UID
# so the API server refuses it (metadata.uid is immutable) when the object
# under the name is no longer this run's.
#
# A status-subresource write is different: the CRD status strategy copies
# the stored metadata over the incoming object, so a pinned uid there is
# silently DROPPED rather than refused. That path therefore reads the
# object, refuses unless its UID is the registered one, and pins the
# resourceVersion it read — the server refuses (409) a write against any
# later object, a replaced one included. A Conflict with the UID still
# ours (an operator status write raced it) is retried, bounded.
owned_patch() {
  local kind="$1" name="$2" uid patch cur cur_uid rv out tries=0
  uid="${OWNED[$kind/$name]:-}"
  if [ -z "$uid" ]; then
    printf 'owned_patch: %s %s was never registered from a create response — refusing to write it\n' "$kind" "$name" >&2
    return 1
  fi
  case "$kind" in
    etcdcluster|configmap) ;;
    *) printf 'owned_patch: %s is not a patchable fixture kind\n' "$kind" >&2; return 1 ;;
  esac
  patch="$(merge_uid_json "$3" "$uid")" || {
    printf 'owned_patch: the patch for %s %s is not a JSON object — refusing\n' "$kind" "$name" >&2
    return 1
  }
  case "${4:-}" in
    "") kc mgmt -n "$QUORUM_NAMESPACE" patch "$kind" "$name" --type=merge -p "$patch"; return ;;
    --subresource=status) ;;
    *) printf 'owned_patch: unsupported option %s\n' "$4" >&2; return 1 ;;
  esac
  while :; do
    tries=$((tries + 1))
    cur="$(kc mgmt -n "$QUORUM_NAMESPACE" get "$kind" "$name" -o json)" || {
      printf 'owned_patch: cannot read %s %s before its status write — refusing\n' "$kind" "$name" >&2
      return 1
    }
    cur_uid="$(printf '%s' "$cur" | jq -r '.metadata.uid // ""')"
    rv="$(printf '%s' "$cur" | jq -r '.metadata.resourceVersion // ""')"
    if [ "$cur_uid" != "$uid" ] || [ -z "$rv" ]; then
      printf 'owned_patch: %s %s is not this run'"'"'s object (uid %s, registered %s) — refusing its status write\n' \
        "$kind" "$name" "${cur_uid:-none}" "$uid" >&2
      return 1
    fi
    if out="$(kc mgmt -n "$QUORUM_NAMESPACE" patch "$kind" "$name" --type=merge --subresource=status \
        -p "$(printf '%s' "$patch" | jq -c --arg rv "$rv" '. * {metadata: {resourceVersion: $rv}}')" 2>&1)"; then
      printf '%s\n' "$out"
      return 0
    fi
    if ! printf '%s' "$out" | grep -qi 'conflict' || [ "$tries" -ge 5 ]; then
      printf '%s\n' "$out" >&2
      return 1
    fi
    sleep 1
  done
}

# retire_quorum <quorum> <plane-namespace> — this run's quorum goes once its
# acts are done (the suite's quorums stand one at a time on the shared
# fleet): UID-preconditioned delete, then the object, its plane
# namespaces and their claims are proven gone. Fails the run otherwise.
retire_quorum() {
  local q="$1" ns="$2"
  log "retiring this run's $q (uid-preconditioned delete)"
  owned_delete etcdcluster "$q" --wait=false || fail "cannot retire $q — see the cleanup warning above"
  wait_for "$q removed" 900 quorum_gone "$q"
  wait_for "plane namespace $ns gone from every plane (its claims with it)" 900 ns_gone_everywhere "$ns"
  unset 'OWNED[etcdcluster/'"$q"']'
}

# --- cleanup (safe in an EXIT trap; installed only after the preflight) --------------
TMP=""
cleanup() {
  local key pid
  # The act D watch first (its exit is the reader's EOF), then the reader.
  for pid in "${MAINT_WATCH_PID:-}" "${MAINT_PID:-}" "${HEALTH_PID:-}"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  if [ "${WRITER_ACTIVE:-0}" = 1 ]; then stop_writer "$MAIN" || true; fi
  if [ -n "${TMP:-}" ]; then rm -rf "$TMP" 2>/dev/null || true; fi
  # Only what this run registered, each step fail-closed and counted; one
  # failure never hides the rest. Never a name-keyed delete, never data.
  # Bounded (one non-waiting delete per fixture, no retry loop) and
  # idempotent: a removed (or already gone) fixture is forgotten, so a
  # second call issues nothing for it; a refused one stays registered and
  # counted, and is never retried by name.
  for key in $(printf '%s\n' "${!OWNED[@]}" | sort); do
    if owned_delete "${key%%/*}" "${key#*/}" --wait=false; then
      unset 'OWNED['"$key"']'
    fi
  done
  [ "$CLEANUP_ERRORS" = 0 ] || \
    log "WARN: cleanup: $CLEANUP_ERRORS step(s) incomplete or unverified — manual removal needed"
  return 0
}

# --- preflight: read-only, before ANY write and before the trap ------------------------
preflight_refuse_standing_quorums() {
  local standing
  standing="$(kc mgmt get etcdclusters -A -o name)" \
    || fail "cannot list EtcdClusters across the management cluster — a read failure is not an empty fleet"
  [ -z "$standing" ] || fail "refusing to run beside standing EtcdCluster(s): $(echo "$standing" | tr '\n' ' ') — this suite never sweeps a quorum or its data; run it alone once their owner has removed them (never delete one to make room)"
}
preflight_refuse_fixture_collisions() {
  local name out
  for name in "$MAIN" "$LEGACY" "$CAP"; do
    out="$(kc mgmt -n "$QUORUM_NAMESPACE" get etcdcluster "$name" --ignore-not-found -o name)" \
      || fail "cannot read EtcdCluster $name — a read failure is not an absence"
    [ -z "$out" ] || fail "refusing to run: EtcdCluster $name already exists — this suite never adopts or deletes a foreign object"
  done
  out="$(kc mgmt -n "$QUORUM_NAMESPACE" get configmap "$PROBE" --ignore-not-found -o name)" \
    || fail "cannot read ConfigMap $PROBE — a read failure is not an absence"
  [ -z "$out" ] || fail "refusing to run: ConfigMap $PROBE already exists"
  out="$(kc "$CLIENT_DP" get namespace "$TUNING_CLIENT_NS" --ignore-not-found -o name)" \
    || fail "cannot read namespace $TUNING_CLIENT_NS on $CLIENT_DP — a read failure is not an absence"
  [ -z "$out" ] || fail "refusing to run: namespace $TUNING_CLIENT_NS already exists on $CLIENT_DP (a leftover or another run) — this suite never adopts or deletes it"
}
preflight_shared_shape() { # sets TEMPLATE_GI from the fleet's own (uniform) data claim template
  local dp j t want_t=""
  case " ${DATA_PLANES[*]} " in
    *" $CLIENT_DP "*) ;;
    *) fail "CLIENT_DP $CLIENT_DP is not one of the fleet's data planes (${DATA_PLANES[*]})" ;;
  esac
  [ "${#DATA_PLANES[@]}" -ge "$MEMBER_COUNT" ] \
    || fail "the fleet has ${#DATA_PLANES[@]} data plane(s); the drill's quorums need $MEMBER_COUNT distinct planes"
  for dp in "${DATA_PLANES[@]}"; do
    j="$(kc mgmt get dataplane "$dp" -o json)" \
      || fail "cannot read Dataplane $dp — a read failure is never a ready plane"
    dp_ready_json "$j" || fail "Dataplane $dp is not Ready=True — the drill needs every plane standing"
    t="$(template_gi_json "$j" "$MEMBER_STORAGE_CLASS")" \
      || fail "Dataplane $dp does not carry the fleet's one data claim template on $MEMBER_STORAGE_CLASS sized in whole Gi (aws/manifests/dataplane-volume-templates.yaml) — this suite never writes a shared template; converge the fleet with scripts/aws/deploy.sh"
    if [ -z "$want_t" ]; then
      want_t="$t"
    elif [ "$t" != "$want_t" ]; then
      fail "Dataplanes disagree on the data claim template size (${want_t}Gi vs $dp's ${t}Gi) — refusing to reason about capacity on a mixed fleet"
    fi
    j="$(kc "$dp" get storageclass "$MEMBER_STORAGE_CLASS" -o json)" \
      || fail "StorageClass $MEMBER_STORAGE_CLASS is not readable on $dp (scripts/aws/deploy.sh applies it)"
    storage_class_ok_json "$j" \
      || fail "StorageClass $MEMBER_STORAGE_CLASS on $dp is not the WaitForFirstConsumer claim shape (aws/manifests/storage-class.yaml)"
    j="$(kc "$dp" get priorityclass "$MEMBER_CLASS" -o json)" \
      || fail "PriorityClass $MEMBER_CLASS is not readable on $dp (the member manifests install it, ADR-0057 D8)"
    priority_class_ok_json "$j" \
      || fail "PriorityClass $MEMBER_CLASS on $dp is a global default or preempting (ADR-0057 D8)"
    j="$(kc "$dp" get priorityclass "$MISSING_CLASS" --ignore-not-found -o name)" \
      || fail "cannot read PriorityClass $MISSING_CLASS on $dp — a read failure is not an absence"
    [ -z "$j" ] || fail "PriorityClass $MISSING_CLASS exists on $dp — act C4 needs it ABSENT on every plane; this suite never deletes it"
  done
  [ "$want_t" -ge 4 ] && [ "$want_t" -le 13 ] \
    || fail "the fleet's data claim template is ${want_t}Gi; the EKS acts need 4-13Gi (E enrolls at half of it, never below the 2Gi legacy default; F's floor of template+2Gi must stay below the 16Gi an 8Gi raise needs)"
  TEMPLATE_GI="$want_t"
}
preflight_api_surface() { # #15's API served on mgmt and every plane, operators ready
  local dp j
  j="$(kc mgmt get crd etcdclusters.etcd-multicluster.managed.openshift.io -o json)" \
    || fail "cannot read the EtcdCluster CRD on mgmt"
  printf '%s' "$j" | jq -e '[.spec.versions[] | select(.name == "v1alpha1")][0].schema.openAPIV3Schema.properties.spec.properties.tuning.properties.tls.properties.curvePreferences != null' >/dev/null \
    || fail "the served EtcdCluster CRD carries no spec.tuning (with tls.curvePreferences) — the fleet does not run #15's API: scripts/aws/registry.sh all + scripts/aws/deploy.sh all on this branch first"
  j="$(kc mgmt -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager -o json)" \
    || fail "cannot read the control operator Deployment on mgmt"
  printf '%s' "$j" | jq -e '(.status.readyReplicas // 0) >= 1 and (.status.readyReplicas // 0) == (.spec.replicas // 1)' >/dev/null \
    || fail "the control operator is not ready on mgmt"
  for dp in "${DATA_PLANES[@]}"; do
    j="$(kc "$dp" get crd members.etcd-multicluster.managed.openshift.io -o json)" \
      || fail "cannot read the Member CRD on $dp"
    printf '%s' "$j" | jq -e '[.spec.versions[] | select(.name == "v1alpha1")][0].schema.openAPIV3Schema.properties.spec.properties.effectiveConfig != null' >/dev/null \
      || fail "the Member CRD on $dp carries no spec.effectiveConfig — $dp does not run #15's member operator"
    j="$(kc "$dp" -n etcd-multicluster-member-operator get deployment etcd-multicluster-member-operator-controller-manager -o json)" \
      || fail "cannot read the member operator Deployment on $dp"
    printf '%s' "$j" | jq -e '(.status.readyReplicas // 0) >= 1 and (.status.readyReplicas // 0) == (.spec.replicas // 1)' >/dev/null \
      || fail "the member operator is not ready on $dp"
  done
}
preflight_images() { # the V1/V2 operand refs: digest-pinned, the cache's digests, served by ECR (both arches)
  local creds
  [[ "$IMG_V1" == *@sha256:* ]] || fail "ECR_ETCD_IMAGE_V1 ('$IMG_V1') is not digest-pinned — run scripts/aws/registry.sh all"
  [[ "$IMG_V2" == *@sha256:* ]] || fail "ECR_ETCD_IMAGE_V2 ('$IMG_V2') is not digest-pinned — run scripts/aws/registry.sh all"
  [ "${IMG_V1##*@}" = "$ETCD_IMAGE_V1_DIGEST" ] \
    || fail "images.env's V1 digest ${IMG_V1##*@} is not the committed cache's $ETCD_IMAGE_V1_DIGEST (delivered $ETCD_DELIVERED_V1) — re-run scripts/aws/registry.sh all"
  [ "${IMG_V2##*@}" = "$ETCD_IMAGE_V2_DIGEST" ] \
    || fail "images.env's V2 digest ${IMG_V2##*@} is not the committed cache's $ETCD_IMAGE_V2_DIGEST (delivered $ETCD_DELIVERED_V2) — re-run scripts/aws/registry.sh all"
  creds="AWS:$(awsx ecr get-login-password)"
  index_verify "${IMG_V1%@*}" "${IMG_V1##*@}" --creds "$creds" \
    || fail "ECR does not serve the V1 composed index ${IMG_V1##*@} with both arches — scripts/aws/registry.sh mirror"
  index_verify "${IMG_V2%@*}" "${IMG_V2##*@}" --creds "$creds" \
    || fail "ECR does not serve the V2 composed index ${IMG_V2##*@} with both arches — scripts/aws/registry.sh mirror"
  unset creds
}
# shared_snapshot — one line per shared object the suite depends on and
# NEVER writes: identity (UID) plus the compared value. Returns non-zero on
# any failed read (a partial snapshot is never a baseline).
shared_snapshot() {
  local dp j
  for dp in "${DATA_PLANES[@]}"; do
    j="$(kc mgmt get dataplane "$dp" -o json)" || return 1
    printf '%s' "$j" | jq -r --arg dp "$dp" '
      def canon: walk(if type == "object" then (to_entries | sort_by(.key) | from_entries) else . end);
      "dataplane \($dp) \(.metadata.uid // "-") \(.spec.volumeClaimTemplates | canon | tojson)"' || return 1
    j="$(kc "$dp" get storageclass "$MEMBER_STORAGE_CLASS" -o json)" || return 1
    printf '%s' "$j" | jq -r --arg dp "$dp" '"storageclass \($dp) \(.metadata.uid // "-")"' || return 1
    j="$(kc "$dp" get priorityclass "$MEMBER_CLASS" -o json)" || return 1
    printf '%s' "$j" | jq -r --arg dp "$dp" '"priorityclass \($dp) \(.metadata.uid // "-") \(.value // "-")"' || return 1
  done
}

# Everything below this line runs only when the suite is EXECUTED (the
# offline battery extracts the functions above and never runs it).
not_on_eks "G (restored 1 -> 3 effective settings)" \
  "needs an S3 endpoint both the control operator and the data-plane restorer reach: the kind S3 mock lives only in the kind registry, and real S3 needs the backup-lifecycle IAM policy on the control operator's mgmt role (standing fleet IAM) — evidence: kind make e2e-tuning act G"
not_on_eks "E* (full 8Gi baseline enrollment on 16Gi claims + no-roll removal)" \
  "needs every Dataplane's shared claim template re-stamped to >=16Gi (standing fleet infrastructure); this suite runs the template/2 enrollment and the refused baseline raise on the fleet's own claims — evidence: kind act E"
not_on_eks "M* (forced ambiguous defrag, an update held behind an in-flight dispatch, backup/maintenance overlap)" \
  "needs fault injection into the control operator's defrag dispatch on a shared fleet, and no backup exists on EKS; this suite FAILS on any observed cool-down or recovery claim and gates its own next update on actual recovery — evidence owed: control-operator envtest per ADR-0057 Tier 1 (claimed there, not verifiable from this checkout)"
not_on_eks "R* (rollback of a stalled, running member roll)" \
  "needs a roll wedged mid-quorum by fault injection into a member or the operator on a shared fleet; the C2/C3/C4/E5 reverts are of declined specs before any member rolled and do not stand in for it — no live or envtest evidence for it is verifiable from this checkout"

log "preflight (read-only): images, API surface, shared fleet shape, standing quorums, fixture names, fail-closed zero state"
preflight_images
preflight_api_surface
preflight_shared_shape
preflight_refuse_standing_quorums
preflight_refuse_fixture_collisions
_pre_failures="$E2E_FAILURES"
assert_fleet_zero_strict
[ "$E2E_FAILURES" -eq "$_pre_failures" ] \
  || fail "the fleet is not at the zero state, or a zero-state read failed (claims, volumes or pool NLBs left behind, or unreadable) — this suite never adopts or wipes residue; leave it as found and report it"
SHARED_BEFORE="$(shared_snapshot)" || fail "cannot snapshot the shared fleet objects — a partial read is never a baseline"
E_QUOTA_GI=$((TEMPLATE_GI / 2))
F_FLOOR_GI=$((TEMPLATE_GI + 2))
log "fleet data claim template: ${TEMPLATE_GI}Gi on $MEMBER_STORAGE_CLASS — act E enrolls at ${E_QUOTA_GI}Gi, act F's floor is ${F_FLOOR_GI}Gi, fresh baseline claims are ${BASELINE_CLAIM_GI}Gi"

BASELINE_ID="$(effective_identity "$BASELINE_QUOTA_BYTES" 10000 100 1000 300 629145600 "$MEMBER_CLASS" Normal VersionTLS12 -)"
TUNED_ID="$(effective_identity "$BASELINE_QUOTA_BYTES" 10000 100 1000 300 629145600 "$MEMBER_CLASS" Debug VersionTLS12 "$TLS_SUITE")"
TUNED2_ID="$(effective_identity "$BASELINE_QUOTA_BYTES" 10000 100 1000 300 629145600 "$MEMBER_CLASS" Normal VersionTLS12 "$TLS_SUITE")"
E_ID="$(effective_identity "$((E_QUOTA_GI * GIB))" 10000 100 1000 300 629145600 "$MEMBER_CLASS" Normal VersionTLS12 -)"

# Only now — the whole shape proven, nothing written — is the trap installed.
trap cleanup EXIT
TMP="$(mktemp -d)"

# Prove THIS kubectl against THIS apiserver enforces both precondition
# shapes before any real fixture exists: a raw DELETE naming a wrong UID
# and a merge patch pinning a wrong UID must both be REFUSED; the matching
# UID patch must be accepted. The probe is this run's own ConfigMap.
PROBE_JSON="$(kc mgmt -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $PROBE
data:
  probe: "$PROBE"
EOF
)"
owned_register configmap "$PROBE" "$PROBE_JSON" || fail "the UID probe's create response does not prove ownership"
MISMATCH_UID="${OWNED[configmap/$PROBE]%-*}-deliberately-mismatched-uid"
_probe_target="$(raw_delete_target configmap "$PROBE")"
if PROBE_OUT="$(kc mgmt delete --raw "${_probe_target#* }" -f - \
    <<<"$(printf '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"%s"}}' "$MISMATCH_UID")" 2>&1)"; then
  fail "a raw DELETE with a mismatched UID precondition was ACCEPTED — this kubectl does not send the DeleteOptions body; refusing to run"
fi
printf '%s' "$PROBE_OUT" | grep -qiE 'Conflict|precondition' \
  || fail "the mismatched-UID raw DELETE failed without citing the UID precondition (output: $PROBE_OUT); refusing to run"
if PROBE_OUT="$(kc mgmt -n "$QUORUM_NAMESPACE" patch configmap "$PROBE" --type=merge \
    -p "$(merge_uid_json '{"data":{"probe":"mismatch"}}' "$MISMATCH_UID")" 2>&1)"; then
  fail "a merge patch pinning a mismatched metadata.uid was ACCEPTED — this apiserver does not enforce the UID on writes; refusing to run"
fi
printf '%s' "$PROBE_OUT" | grep -qiE 'uid|immutable|precondition' \
  || fail "the mismatched-UID merge patch failed without citing the UID (output: $PROBE_OUT); refusing to run"
owned_patch configmap "$PROBE" '{"data":{"probe":"owned"}}' >/dev/null \
  || fail "the UID-pinned merge patch of this run's own probe was refused — owned writes cannot work here"
owned_delete configmap "$PROBE" || fail "the UID probe could not clean up after itself"
unset 'OWNED[configmap/'"$PROBE"']'

create_client_ns

# ============================================================================
# Act A: the fresh baseline quorum.
# ============================================================================
log "act A: founding $MAIN with NO spec.tuning (every omitted field resolves the production baseline)"
A_JSON="$(kc mgmt -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $MAIN
  namespace: $QUORUM_NAMESPACE
  labels:
    harness-quorum: "true"
spec:
  members: $MEMBER_COUNT
  image: $IMG_V1
  deliveredVersion: "$ETCD_DELIVERED_V1"
  failureDomain: $FAILURE_DOMAIN
  endpoint:
    provider: aws-nlb
EOF
)"
owned_register etcdcluster "$MAIN" "$A_JSON" || fail "act A: the create response for $MAIN does not prove ownership"
wait_for "act A: $MAIN fleet identity published" 300 fleet_id_ready "$MAIN"
MAIN_NS="$(fleet_ns_of "$MAIN")"
wait_for "act A: $MAIN healthy ($MEMBER_COUNT members)" "$LAUNCH_BUDGET_S" q_healthy "$MAIN"
wait_endpoint_ready 600 "$MAIN"
"$NLB" wait "$MAIN" >/dev/null
assert_placement "act A (baseline launch)" "$MAIN"
client_pod_for "$MAIN"
wait_for "act A: every placed member a ready voter of $MAIN" 300 ready_voters_ok "$MAIN"
assert "act A: $MEMBER_COUNT ready voter pods, etcd lists exactly them as voters, no learners" ready_voters_ok "$MAIN"

assert "act A: fresh admission stores NOTHING in spec.tuning (no stored schema defaults)" \
  q_field_empty "$MAIN" '{.spec.tuning}'
assert "act A: adoption stamped Baseline at first projection" \
  q_field_is "$MAIN" '{.status.tuning.adoption}' Baseline
assert "act A: appliedConfig.backendQuota is the baseline 8Gi" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.backendQuota}' 8Gi
assert "act A: appliedConfig.snapshotCount is 10000" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.snapshotCount}' 10000
assert "act A: appliedConfig carries the measured 100/1000 Raft pair" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.heartbeatIntervalMillis}/{.status.tuning.appliedConfig.electionTimeoutMillis}' 100/1000
assert "act A: appliedConfig requests are 300m/600Mi" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.cpuRequest}/{.status.tuning.appliedConfig.memoryRequest}' 300m/600Mi
assert "act A: appliedConfig.priorityClassName is $MEMBER_CLASS" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.priorityClassName}' "$MEMBER_CLASS"
assert "act A: appliedConfig TLS floor is VersionTLS12" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.tlsMinVersion}' VersionTLS12
assert "act A: appliedConfig carries no cipher-suite list" \
  q_field_empty "$MAIN" '{.status.tuning.appliedConfig.tlsCipherSuites[*]}'

while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act A: $member runs --quota-backend-bytes=$BASELINE_QUOTA_BYTES and --snapshot-count=10000" \
    pod_has_args "$plane" "$MAIN_NS" "$member" "--quota-backend-bytes=$BASELINE_QUOTA_BYTES" --snapshot-count=10000
  assert "act A: $member runs the measured 100/1000 Raft timing pair" \
    pod_has_args "$plane" "$MAIN_NS" "$member" --heartbeat-interval=100 --election-timeout=1000
  assert "act A: $member runs --log-level=info and --metrics=extensive" \
    pod_has_args "$plane" "$MAIN_NS" "$member" --log-level=info --metrics=extensive
  assert "act A: $member runs --tls-min-version=TLS1.2 (the TLS floor)" \
    pod_has_args "$plane" "$MAIN_NS" "$member" --tls-min-version=TLS1.2
  assert "act A: $member requests 300m CPU and 600Mi memory" \
    member_requests_are "$plane" "$MAIN_NS" "$member" 300m 600Mi
  assert "act A: $member carries no CPU/memory limits" member_no_limits "$plane" "$MAIN_NS" "$member"
  assert "act A: $member's pod names the $MEMBER_CLASS priority class" \
    member_priority_is "$plane" "$MAIN_NS" "$member" "$MEMBER_CLASS"
  assert "act A: the class on $plane is non-global-default and PreemptNever" member_class_shape_ok "$plane"
  assert "act A: $member's observed identity is the baseline ($BASELINE_ID)" \
    member_hash_is "$plane" "$MAIN_NS" "$member" "$BASELINE_ID"
  assert "act A: $member's observed identity is pinned to its live pod UID" \
    member_hash_live "$plane" "$MAIN_NS" "$member"
  assert "act A: $member is on a Bound ${BASELINE_CLAIM_GI}Gi $MEMBER_STORAGE_CLASS claim it owns (D6: twice the 8Gi quota, above the ${TEMPLATE_GI}Gi template)" \
    member_claim_proven "$plane" "$MAIN_NS" "$member" "${BASELINE_CLAIM_GI}Gi"
done < <(placement_members_q "$MAIN")
assert "act A: the live quota gauge is 8Gi on every endpoint" quota_gauge_ok "$MAIN" "$BASELINE_QUOTA_BYTES"
put_sentinels "$MAIN"
assert "act A: sentinel keys committed and read back" sentinels_intact "$MAIN"

# ============================================================================
# Act B: same-image config-only roll under the writer, sampled for serial
# restart.
# ============================================================================
log "act B: same-image config-only roll — logLevel Debug plus an explicit TLS 1.2 suite allowlist"
start_writer "$MAIN"
sleep 5 # a few acknowledged writes before the roll
B_WFAIL="$(writer_failures "$MAIN")"
B_CLAIMS="$(claims_snapshot "$MAIN")"
health_sampler_start "$MAIN"
owned_patch etcdcluster "$MAIN" \
  "{\"spec\":{\"tuning\":{\"logLevel\":\"Debug\",\"tls\":{\"minVersion\":\"VersionTLS12\",\"cipherSuites\":[\"$TLS_SUITE\"]}}}}" >/dev/null
wait_for "act B: appliedConfig advanced to Debug with the explicit suite list" "$ROLL_BUDGET_S" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.logLevel}/{.status.tuning.appliedConfig.tlsCipherSuites[0]}' "Debug/$TLS_SUITE"
wait_for "act B: $MAIN healthy after the roll" 900 q_healthy "$MAIN"
wait_for "act B: every placed member a ready voter again" 600 ready_voters_ok "$MAIN"
health_sampler_stop
assert_serial "act B"
assert "act B: the quota the members run is unchanged (the baseline 8Gi)" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.backendQuota}' 8Gi
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act B: $member runs --log-level=debug" pod_has_args "$plane" "$MAIN_NS" "$member" --log-level=debug
  assert "act B: $member runs --cipher-suites=$TLS_SUITE (tightened TLS)" \
    pod_has_args "$plane" "$MAIN_NS" "$member" "--cipher-suites=$TLS_SUITE"
  assert "act B: $member's observed identity is the tuned one ($TUNED_ID)" \
    member_hash_is "$plane" "$MAIN_NS" "$member" "$TUNED_ID"
  assert "act B: $member's observed identity is pinned to its live pod UID" \
    member_hash_live "$plane" "$MAIN_NS" "$member"
done < <(placement_members_q "$MAIN")
assert "act B: the quota gauge is still 8Gi on every endpoint" quota_gauge_ok "$MAIN" "$BASELINE_QUOTA_BYTES"
assert "act B: the client connects over the tightened TLS and every sentinel survives" sentinels_intact "$MAIN"
assert_writer_bounded "$MAIN" "act B" "$B_WFAIL" "$MEMBER_COUNT"
assert_placement "after act B (the config-only roll)" "$MAIN"
# Recorded, not gated: whether the config-only roll kept every claim (the
# gated retention witness is act E3, where the capacity guard's approval
# is only meaningful on retained claims).
if claims_retained "$B_CLAIMS" "$(claims_snapshot "$MAIN")"; then
  note "[act B] every member kept its data claim (same PVC UIDs) through the config-only roll"
else
  note "[act B] the claim set changed through the config-only roll (before: $(echo "$B_CLAIMS" | awk '{print $1 "=" $2}' | paste -sd' ' -)) — recorded, not gated here"
fi

# ============================================================================
# Act C: the fail-closed guards — every refusal BEFORE any rollout, each
# rolled back within a bound.
# ============================================================================
C_SNAP="$(member_uids "$MAIN")"
identity_unchanged() { same_identity "$C_SNAP" "$(member_uids "$MAIN")"; }
assert "C: the identity snapshot is complete ($MEMBER_COUNT members, member and pod UIDs)" same_identity "$C_SNAP" "$C_SNAP"

C1_TUNING_BEFORE="$(q_json "$MAIN" | jq -c '.spec.tuning')"
rejected "C1: a required TLS group preference (tls.curvePreferences) is rejected at admission" \
  "curvePreferences" \
  owned_patch etcdcluster "$MAIN" '{"spec":{"tuning":{"tls":{"curvePreferences":["X25519"]}}}}'
# The fieldValidation=Ignore witness is a real dry-run PUT of the live object
# with the curve preference added, through the explicit
# fieldValidation=Ignore&dryRun=All query. The PUT is an update, and a custom
# resource's update must carry metadata.resourceVersion (without it the API
# server answers 422 Invalid before admission). So the object is re-read and
# C1_OBJ rebuilt (uid and resourceVersion as read) immediately before EVERY
# attempt. A controller write between that read and the PUT is answered 409
# Conflict on this object (found live on EKS): refused before admission ran,
# so it is no verdict, and it is the ONLY answer retried — at most
# C1_ATTEMPTS attempts, no pause (each one starts from a fresh read). Any
# other answer, a 422 included, ends the loop and is judged by `rejected` as
# it stands. A Conflict on every attempt FAILS the witness with a message
# naming the exhausted Conflicts (it never cites the field, so it can never
# pass by exhaustion).
C1_ATTEMPTS=5
c1_ignore_put() { # the final attempt's answer on stdout, its status returned
  local attempt rc out="" C1_OBJ="$TMP/c1-ignore.json"
  for ((attempt = 1; attempt <= C1_ATTEMPTS; attempt++)); do
    if ! q_json "$MAIN" | jq '.spec.tuning.tls.curvePreferences = ["X25519"]' > "$C1_OBJ"; then
      printf 'C1: cannot read %s to build dry-run PUT attempt %s\n' "$MAIN" "$attempt"
      return 1
    fi
    rc=0
    out="$(kc mgmt replace --raw \
      "/apis/etcd-multicluster.managed.openshift.io/v1alpha1/namespaces/$QUORUM_NAMESPACE/etcdclusters/$MAIN?fieldValidation=Ignore&dryRun=All" \
      -f "$C1_OBJ" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] &&
       [[ "$out" == *"(Conflict): Operation cannot be fulfilled on etcdclusters.etcd-multicluster.managed.openshift.io \"$MAIN\":"* ]]; then
      continue
    fi
    printf '%s\n' "$out"
    return "$rc"
  done
  printf 'C1: all %s dry-run PUT attempts met a 409 Conflict on %s (the object changed between each read and its PUT) — admission never ran, no verdict; the last answer: %s\n' \
    "$C1_ATTEMPTS" "$MAIN" "$out"
  return 1
}
rejected "C1: the same refusal holds under fieldValidation=Ignore (a real server dry run, never a CLI flag)" \
  "curvePreferences" \
  c1_ignore_put
assert "C1: the stored spec.tuning is exactly what it was before the refused writes" \
  test "$C1_TUNING_BEFORE" = "$(q_json "$MAIN" | jq -c '.spec.tuning')"
assert "C1: the spec carries no curvePreferences after the refused writes" \
  q_field_empty "$MAIN" '{.spec.tuning.tls.curvePreferences[*]}'
assert "C1: no member moved for the refused policy" identity_unchanged

owned_patch etcdcluster "$MAIN" '{"spec":{"tuning":{"backendQuota":"4Gi"}}}' >/dev/null
wait_for "C2: the quota reduction is refused (Updating=False/QuotaReductionRejected)" 240 \
  updating_is "$MAIN" False/QuotaReductionRejected
assert "C2: the live members keep the 8Gi quota" quota_gauge_ok "$MAIN" "$BASELINE_QUOTA_BYTES"
assert "C2: no member was disturbed by the refused reduction" identity_unchanged
owned_patch etcdcluster "$MAIN" '{"spec":{"tuning":{"backendQuota":null}}}' >/dev/null
wait_for "C2: bounded revert of the declined spec (nothing rolled) — the gate clears within ${GATE_BUDGET_S}s" "$GATE_BUDGET_S" \
  updating_reason_not "$MAIN" QuotaReductionRejected
assert "C2: the revert moved nobody" identity_unchanged

owned_patch etcdcluster "$MAIN" '{"spec":{"tuning":{"tls":{"cipherSuites":null}}}}' >/dev/null
wait_for "C3: the TLS lowering is refused (Updating=False/TLSDowngradeRejected)" 240 \
  updating_is "$MAIN" False/TLSDowngradeRejected
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "C3: $member still runs the explicit suite list" \
    pod_has_args "$plane" "$MAIN_NS" "$member" "--cipher-suites=$TLS_SUITE"
done < <(placement_members_q "$MAIN")
assert "C3: no member was disturbed by the refused lowering" identity_unchanged
owned_patch etcdcluster "$MAIN" "{\"spec\":{\"tuning\":{\"tls\":{\"cipherSuites\":[\"$TLS_SUITE\"]}}}}" >/dev/null
wait_for "C3: bounded revert of the declined spec (nothing rolled) — the gate clears on the re-assertion within ${GATE_BUDGET_S}s" "$GATE_BUDGET_S" \
  updating_reason_not "$MAIN" TLSDowngradeRejected
assert "C3: the revert moved nobody" identity_unchanged

C_WFAIL="$(writer_failures "$MAIN")"
log "act C4: combined roll — image V1 -> V2, logLevel back to Normal, and a priority class no plane carries"
owned_patch etcdcluster "$MAIN" \
  "{\"spec\":{\"image\":\"$IMG_V2\",\"deliveredVersion\":\"$ETCD_DELIVERED_V2\",\"tuning\":{\"priorityClassName\":\"$MISSING_CLASS\",\"logLevel\":\"Normal\"}}}" >/dev/null
wait_for "C4: the combined roll is refused (Updating=False/PriorityClassMissing)" 240 \
  updating_is "$MAIN" False/PriorityClassMissing
assert "C4: appliedImage never advanced past the refused roll (still V1)" \
  q_field_is "$MAIN" '{.status.appliedImage}' "$IMG_V1"
assert "C4: no member was disturbed by the refused combined roll" identity_unchanged
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "C4: $member kept the tightened TLS through the refused roll" \
    pod_has_args "$plane" "$MAIN_NS" "$member" "--cipher-suites=$TLS_SUITE"
done < <(placement_members_q "$MAIN")

log "act C4: fixing the class — the SAME combined target must converge, serially, under the writer"
health_sampler_start "$MAIN"
owned_patch etcdcluster "$MAIN" "{\"spec\":{\"tuning\":{\"priorityClassName\":\"$MEMBER_CLASS\"}}}" >/dev/null
wait_for "C4: appliedImage and appliedVersion advanced to the V2 rung" "$ROLL_BUDGET_S" \
  q_field_is "$MAIN" '{.status.appliedImage} {.status.appliedVersion}' "$IMG_V2 $ETCD_DELIVERED_V2"
wait_for "C4: $MAIN healthy after the combined roll" 900 q_healthy "$MAIN"
wait_for "C4: every placed member a ready voter again" 600 ready_voters_ok "$MAIN"
health_sampler_stop
assert_serial "C4"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "C4: $member runs the V2 image" \
    test "$(kc "$plane" -n "$MAIN_NS" get pod "$member" -o jsonpath='{.spec.containers[?(@.name=="etcd")].image}' 2>/dev/null || true)" = "$IMG_V2"
  assert "C4: $member runs --log-level=info again" pod_has_args "$plane" "$MAIN_NS" "$member" --log-level=info
  assert "C4: $member kept the tightened TLS through the roll" \
    pod_has_args "$plane" "$MAIN_NS" "$member" "--cipher-suites=$TLS_SUITE"
  assert "C4: $member's observed identity is the converged one ($TUNED2_ID)" \
    member_hash_is "$plane" "$MAIN_NS" "$member" "$TUNED2_ID"
done < <(placement_members_q "$MAIN")
assert "C4: the quota gauge is still 8Gi on every endpoint" quota_gauge_ok "$MAIN" "$BASELINE_QUOTA_BYTES"
assert "C4: every sentinel survived the combined roll" sentinels_intact "$MAIN"
assert_writer_bounded "$MAIN" "C4" "$C_WFAIL" "$MEMBER_COUNT"
assert_placement "after C4 (the combined image+config roll)" "$MAIN"

stop_writer "$MAIN"
WRITES="$(writer_summary "$MAIN" writes)"
WFAILURES="$(writer_summary "$MAIN" failures)"
WLAST="$(writer_summary "$MAIN" last)"
log "writer finished: writes=${WRITES:-0} failures=${WFAILURES:-unknown} last=${WLAST:-?}"
assert "acts B+C: the writer made progress through both rolls (${WRITES:-0} writes)" test "${WRITES:-0}" -gt 20
FINAL_COUNTER="$(etcdc "$MAIN" get counter --print-value-only 2>/dev/null | tr -d '\r' || true)"
assert "acts B+C: no lost writes (counter '$FINAL_COUNTER' >= last acknowledged '${WLAST:-?}')" \
  test "${FINAL_COUNTER:-0}" -ge "${WLAST:-1}"

# ============================================================================
# Act D: maintenance for real — thresholds, leader-last order, reclaim, a
# clean close; an ambiguous outcome holds everything until recovery.
# ============================================================================
# Every baseline the act later compares against is read BEFORE anything
# can make the quorum eligible (the kind drill's order): the cadence tick
# lands anywhere, and the moment the compaction-commit write lands a cycle
# may start (and finish) before the next line runs.
#
# The recorded DefragStarted counts are THIS object's (its UID, read once):
# an earlier same-name quorum's event is never among them. An unreadable
# count is recorded as such, never as 0. The count is taken now, while no
# voter is past the thresholds, so an early cycle's event is after it.
D_MAIN_UID="$(quorum_uid "$MAIN")" \
  || fail "act D: cannot read the UID of $MAIN (or it is not the object this run created) — its DefragStarted events cannot be told from an earlier same-name quorum's"
D_EVENTS_BEFORE="$(defrag_started_count "$D_MAIN_UID")" || D_EVENTS_BEFORE=unreadable
# All act D reads are keyed by member ID over exactly $MEMBER_COUNT voters:
# a failed read, a lost or duplicated voter, or a non-numeric field fails.
voter_sizes() { local j; j="$(etcdc "$MAIN" endpoint status --cluster -w json 2>/dev/null)" || return 1; voter_sizes_json "$j" "$MEMBER_COUNT"; }
all_reclaimed() { local after; after="$(voter_sizes)" || return 1; voters_reclaimed_ok "$1" "$after" "$MEMBER_COUNT"; }
all_past_thresholds() { local j; j="$(etcdc "$MAIN" endpoint status --cluster -w json 2>/dev/null)" || return 1; thresholds_json "$j" "$MEMBER_COUNT"; }
# The eligibility wait also accepts a cycle that already reclaimed every
# voter against the fragmented baseline: only a defragmentation shrinks a
# voter's dbSize, and the operator defragments only voters past the
# thresholds, so a tick landing between the compaction-commit write and the
# first poll can never time the wait out.
all_past_thresholds_or_reclaimed() { all_past_thresholds || all_reclaimed "$1"; }
# The leader-last proof watches the quorum object for the whole act. The
# watch starts here and must be PROVEN established (the reader has read its
# first object) before the first fragmentation write — long before any
# voter can pass the thresholds, so no cycle can begin unobserved — and
# records every status write that carries a pending list (and any ambiguous
# outcome), in order (maint_watch_reader). A watch that ends before the
# verdict is in fails the leader-last assertion (leader_last_trace_ok),
# whatever it recorded. The leader is read ONCE here, with its Raft term,
# and again once the verdict is in: every sample is judged against this
# leader, and the act fails unless the same voter led in the same term at
# both reads (leader_held). A per-sample read would lag the very write it
# judges; an unchanged term proves no election ran in between, so this
# leader led at every recorded write.
D_LEADER_BEFORE="$(leader_term "$MAIN")" || D_LEADER_BEFORE=""
D_PENDING_LOG="$TMP/maint-pending"
D_COOL_LOG="$TMP/maint-cooldown"
: > "$D_PENDING_LOG"
: > "$D_COOL_LOG"
maint_watch_start "$MAIN" "${D_LEADER_BEFORE%% *}" "$D_PENDING_LOG" "$D_COOL_LOG"
wait_for "act D: the quorum watch is established (its first object observed)" 180 maint_watch_live
log "act D: writing $FRAG_COUNT x 1MiB fragmentation keys, then deleting and compacting them"
for i in $(seq 1 "$FRAG_COUNT"); do
  head -c "$FRAG_BYTES" /dev/zero | tr '\0' x | etcdc_stdin "$MAIN" put "${FRAG_PREFIX}$i" >/dev/null
done
etcdc "$MAIN" del --prefix "$FRAG_PREFIX" >/dev/null
# The reclaim baseline: every voter's FRAGMENTED on-disk size, keyed by
# member ID, read after the delete and BEFORE the compaction. Until the
# compaction every deleted revision is still retained (dbSizeInUse stays
# within a sliver of dbSize), so no voter can be past the 45% threshold and
# no cycle can have shrunk a
# voter yet — whatever any other writer does. A dbSize only ever shrinks by
# a defragmentation, so this is each voter's largest size of the act:
# "halved against it" can only be met by a real defragmentation of that
# voter, and an early cycle can no longer land BEFORE the baseline.
D_BEFORE_SIZES="$(voter_sizes)" \
  || fail "act D: cannot read every voter's fragmented dbSize (exactly $MEMBER_COUNT voters, keyed by member ID)"
FRAG_STATUS="$(etcdc "$MAIN" endpoint status --cluster -w json)"
FRAG_REV="$(printf '%s' "$FRAG_STATUS" | jq -r '.[0].Status.header.revision // empty')"
[ -n "$FRAG_REV" ] || fail "act D: could not read the quorum's current revision for compaction"
etcdc "$MAIN" compact "$FRAG_REV" >/dev/null
# The compaction frees its pages, but dbSizeInUse counts them free only once
# the backend commits a LATER write transaction: on this otherwise idle
# quorum (the act B/C writer is stopped) it would stay at the pre-compaction
# size and the >=45% threshold would never be met. One small write under
# its own key commits that transaction on every voter; a failed write stops
# the suite (set -e). D_T0 is taken just before it: no check can find the
# quorum eligible before this write, so the cycle's check is at or after it.
D_T0="$(date +%s)"
etcdc "$MAIN" put "$COMPACT_COMMIT_KEY" "compacted-$FRAG_REV" >/dev/null
wait_for "act D: every voter past BOTH thresholds (>=100MiB on disk, >=45% fragmented)" 300 \
  all_past_thresholds_or_reclaimed "$D_BEFORE_SIZES"
log "act D: every voter fragmented (dbSize by member ID: ${D_BEFORE_SIZES// /,}); waiting out the fixed 10-minute check cadence"
# The reclaim is the proof a defragmentation ran (only a defrag shrinks
# the backend file; this suite never issues one): no event count gates it
# (the EKS event channel drops repeated events, update.sh T1).
wait_for "act D: every voter reclaimed (each dbSize halved against its pre-cycle value)" \
  "$((MAINT_CHECK_BUDGET_S + MAINT_CYCLE_BUDGET_S))" all_reclaimed "$D_BEFORE_SIZES"
# Keep watching until the verdict settles (or a cool-down is recorded).
wait_for "act D: the cycle's verdict reported (MaintenanceDefrag not active, or a cool-down)" 300 \
  maint_verdict_reported "$MAIN" "$D_COOL_LOG"
# The cycle is over: every write it made is in the watch's stream. Stop the
# watch, drain the reader, then read the leader again.
maint_watch_stop
D_LEADER_AFTER="$(leader_term "$MAIN")" || D_LEADER_AFTER=""
assert "act D: no ambiguous defrag outcome (no cool-down and no durable recovery claim sampled during the cycle)" test ! -s "$D_COOL_LOG"
if [ -s "$D_COOL_LOG" ]; then
  log "act D: AMBIGUOUS defrag outcome — $(tail -1 "$D_COOL_LOG"); no further disruptive act on $MAIN until actual recovery"
fi
wait_maintenance_recovered "$MAIN" "act D"
assert "act D: the cycle closed clean (MaintenanceDefrag=False/Idle)" \
  q_field_is "$MAIN" '{.status.conditions[?(@.type=="MaintenanceDefrag")].status}/{.status.conditions[?(@.type=="MaintenanceDefrag")].reason}' False/Idle
assert "act D: the Raft leader held through the cycle (the same voter in the same term before and after it: ${D_LEADER_BEFORE:-unreadable} -> ${D_LEADER_AFTER:-unreadable})" \
  leader_held "$D_LEADER_BEFORE" "$D_LEADER_AFTER"
assert "act D: the pending list was observed with the Raft leader LAST (followers first)" \
  leader_last_trace_ok "$D_PENDING_LOG"
log "act D: recorded pending-voter samples: $(grep -c . "$D_PENDING_LOG" || true) (watch ${MAINT_WATCH_STATE:-never started})"
assert "act D: status.maintenance.lastCheckTime advanced past the fragmentation" \
  last_check_after "$MAIN" "$D_T0"
assert "act D: real reclaim on every endpoint (was ${D_BEFORE_SIZES// /,})" all_reclaimed "$D_BEFORE_SIZES"
assert "act D: every sentinel survived the defragmentation" sentinels_intact "$MAIN"
etcdc "$MAIN" put tuning-post-defrag "post-$$" >/dev/null
assert "act D: a brand-new write lands after the cycle" \
  test "$(etcdc "$MAIN" get tuning-post-defrag --print-value-only 2>/dev/null | tr -d '\r' || true)" = "post-$$"
D_EVENTS_AFTER="$(defrag_started_count "$D_MAIN_UID")" || D_EVENTS_AFTER=unreadable
note "[act D] DefragStarted events visible for $MAIN: before=$D_EVENTS_BEFORE after=$D_EVENTS_AFTER (recorded, not gated: the EKS event channel drops repeats)"

# ============================================================================
# Act D2: the next update after maintenance — gated on actual recovery.
# ============================================================================
wait_maintenance_recovered "$MAIN" "D2"
log "act D2: the next update after maintenance (logLevel Debug), admitted only after actual recovery"
health_sampler_start "$MAIN"
owned_patch etcdcluster "$MAIN" '{"spec":{"tuning":{"logLevel":"Debug"}}}' >/dev/null
wait_for "D2: appliedConfig advanced to Debug" "$ROLL_BUDGET_S" \
  q_field_is "$MAIN" '{.status.tuning.appliedConfig.logLevel}' Debug
wait_for "D2: $MAIN healthy after the roll" 900 q_healthy "$MAIN"
wait_for "D2: every placed member a ready voter again" 600 ready_voters_ok "$MAIN"
health_sampler_stop
assert_serial "D2"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "D2: $member runs --log-level=debug with the tightened TLS kept" \
    pod_has_args "$plane" "$MAIN_NS" "$member" --log-level=debug "--cipher-suites=$TLS_SUITE"
  assert "D2: $member's observed identity is $TUNED_ID" member_hash_is "$plane" "$MAIN_NS" "$member" "$TUNED_ID"
done < <(placement_members_q "$MAIN")
assert "D2: every sentinel survived the post-maintenance roll" sentinels_intact "$MAIN"
retire_quorum "$MAIN" "$MAIN_NS"

# ============================================================================
# Act E: legacy opt-in and durable removal, on the fleet's own claims.
# ============================================================================
log "act E: founding $LEGACY PAUSED, seeding durable projection proof, then unpausing (the conservative Legacy branch)"
E_JSON="$(kc mgmt -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $LEGACY
  namespace: $QUORUM_NAMESPACE
  labels:
    harness-quorum: "true"
  annotations:
    etcd-multicluster.managed.openshift.io/paused: "true"
spec:
  members: $MEMBER_COUNT
  image: $IMG_V1
  deliveredVersion: "$ETCD_DELIVERED_V1"
  failureDomain: $FAILURE_DOMAIN
  endpoint:
    provider: aws-nlb
EOF
)"
owned_register etcdcluster "$LEGACY" "$E_JSON" || fail "act E: the create response for $LEGACY does not prove ownership"
wait_for "act E: $LEGACY reports Paused=True" 180 \
  q_field_is "$LEGACY" '{.status.conditions[?(@.type=="Paused")].status}' True
# The durable proof an operator predating the tuning contract would have
# left behind: a known member (the kind drill's seed, on the fleet's first
# data plane). While paused nothing reconciles, so the seed survives to the
# first unpaused pass, where the discriminator is decided once from
# durable state.
owned_patch etcdcluster "$LEGACY" \
  "{\"status\":{\"knownMembers\":[{\"memberName\":\"$LEGACY-${DATA_PLANES[0]}\",\"dataPlane\":\"${DATA_PLANES[0]}\"}]}}" --subresource=status >/dev/null
owned_patch etcdcluster "$LEGACY" \
  '{"metadata":{"annotations":{"etcd-multicluster.managed.openshift.io/paused":null}}}' >/dev/null
wait_for "act E: $LEGACY stamped Legacy" 300 q_field_is "$LEGACY" '{.status.tuning.adoption}' Legacy
wait_for "act E: $LEGACY fleet identity published" 300 fleet_id_ready "$LEGACY"
LEGACY_NS="$(fleet_ns_of "$LEGACY")"
wait_for "act E: $LEGACY healthy on the legacy render" "$LAUNCH_BUDGET_S" q_healthy "$LEGACY"
wait_endpoint_ready 600 "$LEGACY"
assert_placement "act E (legacy bootstrap)" "$LEGACY"
client_pod_for "$LEGACY"
wait_for "act E: every placed member a ready voter of $LEGACY" 300 ready_voters_ok "$LEGACY"
assert "act E: $MEMBER_COUNT ready voter pods, no learners" ready_voters_ok "$LEGACY"
assert "act E: the legacy quorum carries no applied configuration" \
  q_field_empty "$LEGACY" '{.status.tuning.appliedConfig.backendQuota}'
assert "act E: maintenance is off for the unadopted legacy quorum (no MaintenanceDefrag condition)" \
  q_field_empty "$LEGACY" '{.status.conditions[?(@.type=="MaintenanceDefrag")]}'
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act E: legacy member $member carries NO effective configuration" \
    member_no_effective_config "$plane" "$LEGACY_NS" "$member"
  assert "act E: legacy member $member renders no quota flag" \
    pod_lacks_prefix "$plane" "$LEGACY_NS" "$member" --quota-backend-bytes
  assert "act E: legacy member $member renders no snapshot-count flag" \
    pod_lacks_prefix "$plane" "$LEGACY_NS" "$member" --snapshot-count
  assert "act E: legacy member $member is PVC-backed on a Bound ${TEMPLATE_GI}Gi claim it owns (the fleet template)" \
    member_claim_proven "$plane" "$LEGACY_NS" "$member" "${TEMPLATE_GI}Gi"
done < <(placement_members_q "$LEGACY")
assert "act E: the legacy binary default quota is live (2Gi gauge on every endpoint)" quota_gauge_ok "$LEGACY" 2147483648
put_sentinels "$LEGACY"
assert "act E: sentinels committed on $LEGACY" sentinels_intact "$LEGACY"

log "act E2: setting maintenance alone on the legacy quorum (adopts no workload)"
owned_patch etcdcluster "$LEGACY" '{"spec":{"tuning":{"maintenance":"Automatic"}}}' >/dev/null
wait_for "act E2: the MaintenanceDefrag condition exists (the election ran)" 300 \
  maint_condition_present "$LEGACY"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act E2: $member STILL renders legacy (maintenance adopted no workload)" \
    pod_lacks_prefix "$plane" "$LEGACY_NS" "$member" --quota-backend-bytes
done < <(placement_members_q "$LEGACY")
assert "act E2: no applied configuration appeared" q_field_empty "$LEGACY" '{.status.tuning.appliedConfig.backendQuota}'
assert "act E2: the legacy 2Gi gauge still stands" quota_gauge_ok "$LEGACY" 2147483648

wait_maintenance_recovered "$LEGACY" "E3"
log "act E3: opting in with one workload field (backendQuota ${E_QUOTA_GI}Gi) — the raise must pass on the actual ${TEMPLATE_GI}Gi bound claims and keep them"
E3_CLAIMS="$(claims_snapshot "$LEGACY")"
E3_IDS="$(raft_ids "$LEGACY")"
[ -n "$E3_IDS" ] || fail "act E3: cannot read $LEGACY's raft member IDs before the roll"
health_sampler_start "$LEGACY"
owned_patch etcdcluster "$LEGACY" "{\"spec\":{\"tuning\":{\"backendQuota\":\"${E_QUOTA_GI}Gi\"}}}" >/dev/null
wait_for "act E3: appliedConfig.backendQuota is ${E_QUOTA_GI}Gi after the roll" "$ROLL_BUDGET_S" \
  q_field_is "$LEGACY" '{.status.tuning.appliedConfig.backendQuota}' "${E_QUOTA_GI}Gi"
wait_for "act E3: $LEGACY healthy after the adoption roll" 900 q_healthy "$LEGACY"
wait_for "act E3: every placed member a ready voter again" 600 ready_voters_ok "$LEGACY"
health_sampler_stop
assert_serial "act E3"
assert "act E3: the raise was never refused for capacity (no InsufficientCapacity)" \
  updating_reason_not "$LEGACY" InsufficientCapacity
assert "act E3: the raise was never refused as unverifiable (no CapacityUnverified)" \
  updating_reason_not "$LEGACY" CapacityUnverified
assert "act E3: the adoption stamp never flips (still Legacy)" q_field_is "$LEGACY" '{.status.tuning.adoption}' Legacy
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act E3: $member now runs --quota-backend-bytes=$((E_QUOTA_GI * GIB))" \
    pod_has_args "$plane" "$LEGACY_NS" "$member" "--quota-backend-bytes=$((E_QUOTA_GI * GIB))"
  assert "act E3: $member's observed identity is the enrolled one ($E_ID)" \
    member_hash_is "$plane" "$LEGACY_NS" "$member" "$E_ID"
  assert "act E3: $member's claim is still Bound at ${TEMPLATE_GI}Gi and owned by its member" \
    member_claim_proven "$plane" "$LEGACY_NS" "$member" "${TEMPLATE_GI}Gi"
done < <(placement_members_q "$LEGACY")
assert "act E3: every member RETAINED its data claim through the roll (same PVC UIDs, Bound, member-owned)" \
  claims_retained "$E3_CLAIMS" "$(claims_snapshot "$LEGACY")"
assert "act E3: the data was retained (raft member IDs unchanged: $E3_IDS)" test "$E3_IDS" = "$(raft_ids "$LEGACY")"
assert "act E3: every sentinel survived the enrollment roll" sentinels_intact "$LEGACY"
assert "act E3: the live quota gauge is ${E_QUOTA_GI}Gi on every endpoint" quota_gauge_ok "$LEGACY" "$((E_QUOTA_GI * GIB))"

log "act E4: clearing the workload fields — never the legacy render again; the durable target is the baseline"
wait_maintenance_recovered "$LEGACY" "E4"
E4_SNAP="$(member_uids "$LEGACY")"
assert "act E4: the identity snapshot is complete" same_identity "$E4_SNAP" "$E4_SNAP"
owned_patch etcdcluster "$LEGACY" '{"spec":{"tuning":{"backendQuota":null}}}' >/dev/null
wait_for "act E4: the baseline 8Gi raise is refused on the ${TEMPLATE_GI}Gi claims (Updating=False/InsufficientCapacity)" 300 \
  updating_is "$LEGACY" False/InsufficientCapacity
assert "act E4: no member moved (identity stable)" same_identity "$E4_SNAP" "$(member_uids "$LEGACY")"
assert "act E4: the adoption stamp is still Legacy" q_field_is "$LEGACY" '{.status.tuning.adoption}' Legacy
assert "act E4: the applied configuration is intact (${E_QUOTA_GI}Gi — the durable proof of enrollment)" \
  q_field_is "$LEGACY" '{.status.tuning.appliedConfig.backendQuota}' "${E_QUOTA_GI}Gi"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act E4: $member still runs the enrolled quota flag (never reverted to the legacy render)" \
    pod_has_args "$plane" "$LEGACY_NS" "$member" "--quota-backend-bytes=$((E_QUOTA_GI * GIB))"
done < <(placement_members_q "$LEGACY")
assert "act E4: the ${E_QUOTA_GI}Gi gauge still stands" quota_gauge_ok "$LEGACY" "$((E_QUOTA_GI * GIB))"
assert "act E4: the quorum is healthy behind the refusal" q_healthy "$LEGACY"
owned_patch etcdcluster "$LEGACY" "{\"spec\":{\"tuning\":{\"backendQuota\":\"${E_QUOTA_GI}Gi\"}}}" >/dev/null
wait_for "act E5: bounded revert of the declined spec (nothing rolled) — re-declaring ${E_QUOTA_GI}Gi clears the block within ${GATE_BUDGET_S}s" "$GATE_BUDGET_S" \
  updating_reason_not "$LEGACY" InsufficientCapacity
assert "act E5: the revert moved nobody" same_identity "$E4_SNAP" "$(member_uids "$LEGACY")"
assert "act E5: the ${E_QUOTA_GI}Gi gauge still stands" quota_gauge_ok "$LEGACY" "$((E_QUOTA_GI * GIB))"
retire_quorum "$LEGACY" "$LEGACY_NS"

# ============================================================================
# Act F: the per-quorum floor and the capacity guard on a fresh quorum.
# ============================================================================
log "act F: founding $CAP at 1Gi with a ${F_FLOOR_GI}Gi floor (above the ${TEMPLATE_GI}Gi template)"
F_JSON="$(kc mgmt -n "$QUORUM_NAMESPACE" create -f - -o json <<EOF
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: $CAP
  namespace: $QUORUM_NAMESPACE
  labels:
    harness-quorum: "true"
spec:
  members: $MEMBER_COUNT
  image: $IMG_V1
  deliveredVersion: "$ETCD_DELIVERED_V1"
  failureDomain: $FAILURE_DOMAIN
  endpoint:
    provider: aws-nlb
  tuning:
    backendQuota: 1Gi
    minimumDataVolumeSize: ${F_FLOOR_GI}Gi
EOF
)"
owned_register etcdcluster "$CAP" "$F_JSON" || fail "act F: the create response for $CAP does not prove ownership"
wait_for "act F: $CAP fleet identity published" 300 fleet_id_ready "$CAP"
CAP_NS="$(fleet_ns_of "$CAP")"
wait_for "act F: $CAP healthy ($MEMBER_COUNT members, PVC-backed)" "$LAUNCH_BUDGET_S" q_healthy "$CAP"
wait_endpoint_ready 600 "$CAP"
assert_placement "act F (floor launch)" "$CAP"
client_pod_for "$CAP"
wait_for "act F: every placed member a ready voter of $CAP" 300 ready_voters_ok "$CAP"
while read -r plane member; do
  [ -n "$member" ] || continue
  assert "act F: $member is on a Bound ${F_FLOOR_GI}Gi claim it owns (the per-quorum floor, above the template — D6)" \
    member_claim_proven "$plane" "$CAP_NS" "$member" "${F_FLOOR_GI}Gi"
  assert "act F: $member runs the 1Gi quota it was created with" \
    pod_has_args "$plane" "$CAP_NS" "$member" "--quota-backend-bytes=$GIB"
done < <(placement_members_q "$CAP")
assert "act F: the 1Gi quota gauge is live on every endpoint" quota_gauge_ok "$CAP" "$GIB"
F_SNAP="$(member_uids "$CAP")"
assert "act F: the identity snapshot is complete" same_identity "$F_SNAP" "$F_SNAP"
log "act F: raising the quota to 8Gi — needs ${BASELINE_CLAIM_GI}Gi of BOUND capacity per member, the claims hold ${F_FLOOR_GI}Gi"
owned_patch etcdcluster "$CAP" '{"spec":{"tuning":{"backendQuota":"8Gi"}}}' >/dev/null
wait_for "act F: the raise is refused on bound capacity (Updating=False/InsufficientCapacity)" 300 \
  updating_is "$CAP" False/InsufficientCapacity
assert "act F: no member was disturbed by the refused raise" same_identity "$F_SNAP" "$(member_uids "$CAP")"
assert "act F: the live members keep the 1Gi gauge" quota_gauge_ok "$CAP" "$GIB"
assert "act F: $CAP stays healthy behind the refusal" q_healthy "$CAP"

# ============================================================================
# Teardown: only this run's own objects; the shared objects proven untouched.
# ============================================================================
log "teardown: removing this run's last quorum and its client namespace (UID-preconditioned deletes)"
retire_quorum "$CAP" "$CAP_NS"
if owned_delete namespace "$TUNING_CLIENT_NS"; then
  unset 'OWNED[namespace/'"$TUNING_CLIENT_NS"']'
fi
SHARED_AFTER="$(shared_snapshot)" || fail "teardown: cannot re-read the shared fleet objects"
assert "teardown: the shared fleet objects are untouched (Dataplane UIDs and claim templates, StorageClass and PriorityClass UIDs — none replaced, none written)" \
  test "$SHARED_BEFORE" = "$SHARED_AFTER"
if [ "$SHARED_BEFORE" != "$SHARED_AFTER" ]; then
  log "teardown: shared-object drift (reported, never restored by this suite): $(diff <(printf '%s\n' "$SHARED_BEFORE") <(printf '%s\n' "$SHARED_AFTER") | grep '^[<>]' | tr '\n' ' ' || true)"
fi
assert_fleet_zero_strict
[ "$CLEANUP_ERRORS" = 0 ] \
  || fail "teardown: $CLEANUP_ERRORS cleanup step(s) incomplete or unverified — manual removal needed"
trap - EXIT
rm -rf "$TMP"
note "acceptance acts NOT run by this suite (owed elsewhere, see the NOTE lines above): ${UNRUN[*]}"
finish

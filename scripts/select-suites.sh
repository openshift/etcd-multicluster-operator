#!/usr/bin/env bash
# scripts/select-suites.sh [--base <git-ref>] [--stdin] [--format markdown|env|targets]
#                         [--profile routine|branch|release]
#
# The mechanical half of the #49 suite-selection policy (#61): from the
# files a branch changed, in all three repositories, print which
# verification tiers are owed.
#
#   Tier 1  make gates — ALWAYS owed, every commit/branch: both
#           submodules' test/lint/api-lint plus the superproject's
#           lint/meta-test/image-gate.
#   Tier 2  the kind suites the change class requires, in producer
#           order (a suite's kind producers ride along), plus the
#           one-time witnesses the diff triggers.
#   Tier 3  once per merge batch: scripts/sop-control/aws-verify-chain.sh
#           --mode merge-batch, with targeted AWS suites reported separately.
#
# Input: changed files from git (superproject prefixed super:, the
# submodules member: / control:, against --base, default origin/main;
# committed-since-base plus uncommitted tracked changes), or with
# --stdin newline-separated repo-qualified paths (super:<p> member:<p>
# control:<p>; an unprefixed path is a superproject path) — the
# deterministic form harness/select-suites-test.sh uses.
#
# Formats: markdown (default, PR-ready), env (TIER1= TIER2_SUITES=
# TIER2_NOTE= WITNESSES= AWS_TOUCHING= TIER3= PROFILE= AWS_SUITES=) and
# targets (one `make ...` line: Tier 1 then the Tier 2 suites).
#
# shellcheck disable=SC2016 # the markdown backticks are literal
# Branch (default) uses the full hostPath + PVC fallback. Routine uses
# smoke plus matched suites. Release selects every suite and witness.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  echo "usage: $0 [--base <git-ref>] [--stdin] [--format markdown|env|targets] [--profile routine|branch|release]" >&2
  exit 2
}

BASE=origin/main
STDIN=0
FORMAT=markdown
PROFILE=branch
while [ $# -gt 0 ]; do
  case "$1" in
    --base)   [ $# -ge 2 ] || usage; BASE="$2"; shift 2 ;;
    --stdin)  STDIN=1; shift ;;
    --format) [ $# -ge 2 ] || usage; FORMAT="$2"; shift 2 ;;
    --profile) [ $# -ge 2 ] || usage; PROFILE="$2"; shift 2 ;;
    *) usage ;;
  esac
done
case "$FORMAT" in markdown|env|targets) ;; *) usage ;; esac
case "$PROFILE" in routine|branch|release) ;; *) usage ;; esac

# Kind suites in producer (topological) order: create -> admission ->
# scale -> readvertise -> consumer -> replace -> update -> destroy, then
# the standalone suites. e2e-availability and e2e-recovery (ADR-0052),
# e2e-backup (#6, ADR-0055) and e2e-tuning (#15, ADR-0057) are the
# self-contained drills, ordered before the other standalone suites but
# never part of the fallback set: they are owed by their change classes,
# not by every unrecognized diff.
ORDER=(e2e-create e2e-admission e2e-scale e2e-readvertise e2e-consumer
       e2e-replace e2e-update e2e-destroy e2e-availability e2e-recovery
       e2e-backup e2e-tuning e2e-multi e2e-pvc perf-smoke)
FULL_KIND=(e2e-create e2e-admission e2e-scale e2e-readvertise e2e-consumer
           e2e-replace e2e-update e2e-destroy e2e-pvc)
SMOKE_KIND=(e2e-create e2e-admission e2e-destroy)
LEAVES_CLUSTER1=(e2e-create e2e-admission e2e-scale e2e-readvertise
                 e2e-consumer e2e-replace e2e-update)
WITNESS_ORDER=(L0 W1 W2 readvertise-1voter failover perf)
AWS_ORDER=(smoke verify launch:one operate:one stop:one launch:three operate:three
           failover stop:three move multi readvertise samename pool update mixed-arch tuning)
AWS_FAILOVER=(launch:three operate:three failover stop:three)

NOTE_DOCS="none (docs/agent-infra only; covered by Tier-1 lint/skills-gate/portability-gate)"
NOTE_SKILLS="none (validated by Tier-1 skills-gate + guard-test; live SOP witness runs at Tier 3 when cloud scripts/SOPs change)"
NOTE_GATES="none (gate scripts only; covered by Tier-1 lint/meta-test/image-gate)"
TIER3_RULE="Runs once per merge batch via scripts/sop-control/aws-verify-chain.sh --mode merge-batch (plus full kind make e2e e2e-multi e2e-pvc)"
BACKUP_NOTE="Real S3/KMS backup and restore requires a separate live witness"
ROSA_NOTE="ROSA pilots require separate live verification"

declare -A SUITE=() WIT=() AWS_SUITE=() SEEN=()
AWS=0
NFILES=0
declare -A REPO_COUNT=([super]=0 [member]=0 [control]=0)

suites() { local s; for s in "$@"; do SUITE[$s]=1; done; }
wit()    { local w; for w in "$@"; do WIT[$w]=1; done; }
aws_suites() { local s; AWS=1; for s in "$@"; do AWS_SUITE[$s]=1; done; }

# rule_* — one change class each (#49 Needs 1 and 4)
rule_api()       { suites e2e-create e2e-admission e2e-update e2e-destroy; }
rule_placement() { suites e2e-create e2e-scale e2e-replace e2e-multi e2e-destroy; wit perf; }
rule_update()    { suites e2e-update e2e-pvc; wit L0 W1; }
rule_storage()   { suites e2e-create e2e-scale e2e-readvertise e2e-replace e2e-update \
                          e2e-destroy e2e-pvc; wit W1 W2 readvertise-1voter; }
rule_aws()       { suites e2e-create e2e-consumer e2e-multi e2e-destroy; aws_suites "$@"; }
rule_fallback() {
  if [ "$PROFILE" = routine ]; then
    suites "${SMOKE_KIND[@]}"
  else
    suites "${FULL_KIND[@]}"; wit L0 W1 W2
  fi
}

# kind_suite <name> — the harness/e2e/<name>.sh suite and its producers
kind_suite() {
  case "$1" in
    create)      suites e2e-create ;;
    admission)   suites e2e-create e2e-admission ;;
    scale)       suites e2e-create e2e-scale ;;
    readvertise) suites e2e-create e2e-scale e2e-readvertise; wit readvertise-1voter ;;
    consumer)    suites e2e-create e2e-scale e2e-consumer ;;
    replace)     suites e2e-create e2e-scale e2e-replace ;;
    update)      suites e2e-update; wit L0 ;;
    destroy)     suites e2e-create e2e-destroy ;;
    # ADR-0052 drills: self-contained, no producers (they sweep standing
    # quorums and found their own).
    availability) suites e2e-availability ;;
    recovery)      suites e2e-recovery ;;
    # The #6 backup/restore drill (ADR-0055): self-contained too — it
    # sweeps standing quorums, deploys its own S3 mock and founds its own
    # backup and restored quorums.
    backup)      suites e2e-backup ;;
    # The #15 tuning/maintenance drill (ADR-0057): self-contained and
    # fail-fast — it refuses a non-empty fleet (standing quorums
    # anywhere, fixture-name collisions, foreign plane templates) and
    # founds its own baseline, legacy, PVC-guard and restored quorums,
    # deploying its own S3 mock fixture (the backup drill's image) for
    # its restore act.
    tuning)      suites e2e-tuning ;;
    multi)       suites e2e-multi ;;
    pvc)         suites e2e-pvc; wit W1 ;;
    *)           return 1 ;;
  esac
}

# classify <repo> <path> — union every rule the path matches; a path
# nothing matches owes the fallback. Docs/skills/gate-only paths owe no
# kind suite and are recorded so the note can say why.
classify() {
  local repo="$1" p="$2" m=0 name
  NFILES=$((NFILES + 1))
  REPO_COUNT[$repo]=$((REPO_COUNT[$repo] + 1))

  case "$repo:$p" in
    super:member-operator|super:control-operator) NFILES=$((NFILES - 1)); REPO_COUNT[super]=$((REPO_COUNT[super] - 1)); return 0 ;; # gitlinks: the submodule diffs are read directly
  esac

  case "$repo" in
    super)
      case "$p" in
        docs/runbooks/quorum-loss-recovery.md)
          kind_suite recovery ;;
        AGENTS.md|CLAUDE.md|CONTRIBUTING.md|TESTING.md|REVIEW.md|DESIGN.md|README.md|docs/*|.agents/*|.claude/*|.github/*)
          SEEN[docs]=1 ;;
        skills/*|scripts/sop-control/*)
          SEEN[skills]=1 ;;
        scripts/select-suites.sh|harness/select-suites-test.sh)
          SEEN[gates]=1 ;;
        harness/e2e/consumer/*)
          kind_suite consumer ;;
        harness/e2e/backup/*)
          suites e2e-backup e2e-tuning ;;
        harness/e2e/*.sh)
          name="${p#harness/e2e/}"; name="${name%.sh}"
          kind_suite "$name" || rule_fallback ;;
        harness/perf/*)
          suites perf-smoke; wit perf ;;
        harness/aws/e2e/failover.sh)
          rule_aws "${AWS_FAILOVER[@]}"; wit failover ;;
        harness/aws/e2e/move.sh|harness/aws/e2e/multi.sh|harness/aws/e2e/readvertise.sh|harness/aws/e2e/samename.sh|harness/aws/e2e/pool.sh|harness/aws/e2e/update.sh|harness/aws/e2e/mixed-arch.sh|harness/aws/e2e/tuning.sh)
          name="${p##*/}"; rule_aws "${name%.sh}" ;;
        harness/aws/perf/*)
          rule_aws smoke verify; wit perf ;;
        harness/aws/*|scripts/aws/*|scripts/openshift/*|aws/*)
          rule_aws smoke verify ;;
        # The act-pair resolver and its committed cache (#71): the kind
        # update suite AND the AWS update suite consume them, and the ecr
        # publish target is AWS-touching — the full kind set plus the AWS flag.
        scripts/operand-pin.sh|scripts/act-pairs.sh|scripts/operand-pairs.cache.env)
          rule_fallback; kind_suite update; aws_suites update ;;
        harness/canary-verdict.sh)
          suites e2e-create; kind_suite update ;;
        harness/*/*) rule_fallback ;;
        harness/*.sh) SEEN[gates]=1 ;;
        *) rule_fallback ;;
      esac ;;
    member|control)
      case "$p" in
        *.md|docs/*) m=1; SEEN[docs]=1 ;;
      esac
      case "$p" in
        api/*|internal/webhook/*) m=1; rule_api ;;
      esac
      if [ "$repo" = member ]; then
        case "$p" in
          internal/*|pkg/*) m=1; rule_storage ;;
        esac
        # ADR-0057: the shared tuning surface (#15) — the single
        # resolution/validation/flag render and the effective-config
        # contract both operators and the webhook derive from — is
        # proven live by the tuning drill on top of its storage rules.
        case "$p" in
          pkg/effectiveconfig/*|api/v1alpha1/effective_config.go) m=1; suites e2e-tuning ;;
        esac
      else
        case "$p" in
          internal/controller/*placement*)
            m=1; rule_placement ;;
        esac
        # ADR-0052: the dataplane/zone selection surface carries the #59
        # probe verdicts new placements gate on; changing it owes the
        # availability drill.
        case "$p" in
          internal/controller/*dataplane*|internal/controller/*zone*)
            m=1; rule_placement; suites e2e-availability ;;
        esac
        # ADR-0052: the failure-response surface (#24 classifier, #31
        # backoff, #21 per-endpoint telemetry) owes both drills — the
        # availability acts exercise each mechanism and the recovery drill
        # executes the runbook they gate.
        case "$p" in
          internal/controller/*failure*|internal/controller/*backoff*|internal/controller/*health*)
            m=1; suites e2e-availability e2e-recovery ;;
        esac
        # ADR-0055 backup/restore surface (#6): the S3 client and its IAM
        # policy template, the backup/restore phases and the upload
        # subcommand are proven by the backup drill; the S3 client and
        # the policy template are AWS-touching besides.
        case "$p" in
          internal/awsbackup/*)
            m=1; suites e2e-backup; aws_suites verify; SEEN[real-backup]=1 ;;
          config/aws/iam/*nlb*)
            m=1; suites e2e-backup; rule_aws verify launch:one operate:one stop:one pool; wit failover ;;
          config/aws/iam/*)
            m=1; suites e2e-backup; rule_aws verify launch:one operate:one stop:one ;;
        esac
        case "$p" in
          config/aws/iam/*backup*) SEEN[real-backup]=1 ;;
        esac
        case "$p" in
          internal/controller/*backup*|internal/controller/*restore*|cmd/backup_upload*)
            m=1; suites e2e-backup ;;
        esac
        # ADR-0057: the tuning policy surface (#15) — the user-facing
        # policy and its resolution, the durable adoption discriminator,
        # the roll guards and the hub-coordinated defrag maintenance.
        # The guards ride the update engine, so tuning.go owes the
        # update suite beside its own drill.
        case "$p" in
          api/v1alpha1/tuning_types.go|api/v1alpha1/maintenance_types.go|internal/tuning/*) m=1; suites e2e-tuning ;;
          internal/controller/tuning.go) m=1; suites e2e-tuning e2e-update ;;
          internal/controller/maintenance.go) m=1; suites e2e-tuning ;;
        esac
        case "$p" in
          internal/controller/*update*|internal/controller/*version*|internal/controller/*drift*|internal/controller/*inplace*|internal/controller/canary*.go|internal/controller/classify*.go|internal/version/*)
            m=1; rule_update ;;
        esac
        case "$p" in
          internal/controller/*project*|internal/controller/*pvc*|internal/controller/*claim*)
            m=1; rule_storage ;;
        esac
        case "$p" in
          internal/endpoint/*|internal/awsnlb/*|internal/endpointalloc/*|internal/controller/awsnlb_provider*.go|internal/controller/endpoint*.go|internal/controller/tgb*.go)
            m=1; rule_aws verify "${AWS_FAILOVER[@]}" pool; wit failover ;;
          internal/awssts/*|internal/awsiam/*)
            m=1; rule_aws verify launch:one operate:one stop:one ;;
          internal/controller/scale*.go|internal/controller/replace_test.go|internal/controller/withdrawn_scale_test.go)
            m=1; suites e2e-create e2e-scale e2e-replace e2e-destroy ;;
          internal/controller/readvertise*.go)
            m=1; kind_suite readvertise; suites e2e-destroy ;;
          internal/controller/pki*.go)
            m=1; suites e2e-create e2e-admission e2e-consumer e2e-destroy ;;
          internal/controller/leadership*.go)
            m=1; suites e2e-create e2e-scale e2e-replace e2e-update e2e-destroy ;;
          internal/controller/fleet_identity*.go|internal/fleet/*)
            m=1; suites e2e-create e2e-multi e2e-destroy; aws_suites samename ;;
          internal/controller/status_merge*.go|internal/controller/held_observation*.go|internal/controller/status_persistence_test.go|internal/controller/post68_hold_observation_test.go)
            m=1; suites e2e-create e2e-availability e2e-recovery e2e-destroy ;;
          internal/controller/workflow*.go)
            m=1; suites e2e-create e2e-scale e2e-replace e2e-destroy e2e-availability e2e-recovery; rule_update ;;
          internal/fips/*)
            m=1; suites e2e-create e2e-destroy ;;
        esac
      fi
      if [ "$m" = 0 ]; then rule_fallback; fi ;;
  esac
  return 0
}

# --- collect the changed files -----------------------------------------------

# classify_stream <repo> — classify every line on stdin
classify_stream() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    classify "$1" "$line"
  done
}

# git_changed <repo-dir> — files changed since BASE plus uncommitted
# tracked changes; fails loudly when BASE does not resolve (a silent
# empty diff would read as "nothing owed")
git_changed() {
  local dir="$1"
  git -C "$dir" rev-parse --verify --quiet "$BASE^{commit}" >/dev/null \
    || { echo "select-suites: base '$BASE' does not resolve in ${dir#"$ROOT"} (fetch it, or pass --base)" >&2; return 1; }
  { git -C "$dir" diff --name-only "${BASE}...HEAD"
    git -C "$dir" diff --name-only HEAD; } | sort -u
}

if [ "$PROFILE" = release ]; then
  suites "${ORDER[@]}"
  wit "${WITNESS_ORDER[@]}"
  AWS=1
elif [ "$STDIN" = 1 ]; then
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      super:*)   classify super "${line#super:}" ;;
      member:*)  classify member "${line#member:}" ;;
      control:*) classify control "${line#control:}" ;;
      *)         classify super "$line" ;;
    esac
  done
else
  _super_diff="$(git_changed "$ROOT")"
  classify_stream super <<<"$_super_diff"
  if [ -e "$ROOT/member-operator/.git" ]; then
    _member_diff="$(git_changed "$ROOT/member-operator")"
    classify_stream member <<<"$_member_diff"
  fi
  if [ -e "$ROOT/control-operator/.git" ]; then
    _control_diff="$(git_changed "$ROOT/control-operator")"
    classify_stream control <<<"$_control_diff"
  fi
  unset _super_diff _member_diff _control_diff
fi

# --- assemble the answer -----------------------------------------------------

if [ "$PROFILE" = routine ] && [ "${#SUITE[@]}" -gt 0 ]; then
  suites "${SMOKE_KIND[@]}"
fi

# Tuning refuses a standing quorum. Destroy can consume cluster1 from
# any producer in the chain, including a standalone update run.
if [ -n "${SUITE[e2e-tuning]:-}" ]; then
  for s in "${LEAVES_CLUSTER1[@]}"; do
    if [ -n "${SUITE[$s]:-}" ]; then
      suites e2e-destroy
      break
    fi
  done
fi

TIER2=()
for s in "${ORDER[@]}"; do
  if [ -n "${SUITE[$s]:-}" ]; then TIER2+=("$s"); fi
done
WITNESSES=()
for w in "${WITNESS_ORDER[@]}"; do
  if [ -n "${WIT[$w]:-}" ]; then WITNESSES+=("$w"); fi
done
AWS_SUITES=()
if [ "$PROFILE" = release ]; then
  AWS_SUITES=(merge-batch tuning mixed-arch)
else
  for s in "${AWS_ORDER[@]}"; do
    if [ -n "${AWS_SUITE[$s]:-}" ]; then AWS_SUITES+=("$s"); fi
  done
fi

NOTE=""
if [ "${#TIER2[@]}" -eq 0 ]; then
  if [ "$NFILES" -eq 0 ]; then
    NOTE="none (no changed files vs $BASE)"
  elif [ -n "${SEEN[skills]:-}" ]; then
    NOTE="$NOTE_SKILLS"
  elif [ -n "${SEEN[gates]:-}" ]; then
    NOTE="$NOTE_GATES"
  else
    NOTE="$NOTE_DOCS"
  fi
fi

TIER1="make gates"
TIER1_DETAIL="standing: member-operator + control-operator test/lint/api-lint + superproject lint/meta-test/image-gate"
TIER3="$TIER3_RULE"
if [ "$PROFILE" = release ]; then
  TIER3="Release qualification via scripts/sop-control/aws-verify-chain.sh in separate modes: ${AWS_SUITES[*]}; $BACKUP_NOTE; $ROSA_NOTE"
elif [ -n "${SEEN[real-backup]:-}" ]; then
  TIER3+=". $BACKUP_NOTE"
fi

case "$FORMAT" in
  env)
    printf 'TIER1="%s"\n' "$TIER1"
    printf 'TIER2_SUITES="%s"\n' "${TIER2[*]:-}"
    printf 'TIER2_NOTE="%s"\n' "$NOTE"
    printf 'WITNESSES="%s"\n' "${WITNESSES[*]:-}"
    printf 'AWS_TOUCHING=%d\n' "$AWS"
    printf 'TIER3="%s"\n' "$TIER3"
    printf 'PROFILE="%s"\n' "$PROFILE"
    printf 'AWS_SUITES="%s"\n' "${AWS_SUITES[*]:-}"
    ;;
  targets)
    printf 'make gates%s\n' "${TIER2[*]:+ ${TIER2[*]}}"
    ;;
  markdown)
    printf '## Verification owed (scripts/select-suites.sh)\n\n'
    if [ "$PROFILE" != branch ]; then printf '**Profile:** `%s`\n\n' "$PROFILE"; fi
    if [ "$PROFILE" != release ]; then
      printf 'Changed files: %d (super %d, member %d, control %d)\n\n' \
        "$NFILES" "${REPO_COUNT[super]}" "${REPO_COUNT[member]}" "${REPO_COUNT[control]}"
    fi
    printf '**Tier 1 — every commit:** `%s` (%s)\n\n' "$TIER1" "$TIER1_DETAIL"
    tier2_scope="$PROFILE"
    [ "$PROFILE" != branch ] || tier2_scope="this branch"
    tier2_display="$NOTE"
    [ "${#TIER2[@]}" -eq 0 ] || printf -v tier2_display '`make %s`' "${TIER2[*]}"
    printf '**Tier 2 — kind suites (%s):** %s\n\n' "$tier2_scope" "$tier2_display"
    if [ "${#WITNESSES[@]}" -gt 0 ]; then
      printf '**One-time witnesses triggered:** %s\n\n' "${WITNESSES[*]}"
    else
      printf '**One-time witnesses triggered:** none\n\n'
    fi
    if [ "$AWS" = 1 ]; then
      printf '**aws-touching=true** — owes live AWS/ROSA verification at Tier 3.\n\n'
      printf '**AWS_SUITES:** `%s`\n\n' "${AWS_SUITES[*]}"
    fi
    printf '**Tier 3 — merge batch:** %s.\n' "$TIER3"
    ;;
esac

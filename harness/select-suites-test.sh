#!/usr/bin/env bash
# Table test for scripts/select-suites.sh (#49/#61): every case feeds
# repo-qualified paths on stdin (no git state) and asserts the selector's
# env-format answer — the classification rules (docs, skills, harness
# suites with their producers, API/webhook, placement, update, storage,
# AWS-touching, fallback) and the output formats. Bash only; runs inside
# the devcontainer (make lint).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELECT="$ROOT/scripts/select-suites.sh"

pass=0; failed=0

# sel <format> <path>... — the selector's stdout for the given paths
sel() {
  local fmt="$1"
  shift
  printf '%s\n' "$@" | bash "$SELECT" --stdin --format "$fmt" 2>&1
}

ok()  { pass=$((pass + 1)); }
bad() { failed=$((failed + 1)); printf 'select-suites-test: FAIL %s\n' "$1" >&2; }

# expect_line <label> <exact-line> <path>... — env output has this line
expect_line() {
  local label="$1" want="$2" out
  shift 2
  out="$(sel env "$@")"
  if grep -qxF -- "$want" <<<"$out"; then ok; else bad "$label: want [$want], got: $out"; fi
}

# expect_has <label> <var> <word> <path>... — the var's word list has the word
expect_has() {
  local label="$1" var="$2" word="$3" out val
  shift 3
  out="$(sel env "$@")"
  val="$(sed -n "s/^$var=\"\(.*\)\"\$/\1/p" <<<"$out")"
  case " $val " in *" $word "*) ok ;; *) bad "$label: $var lacks [$word]: $val" ;; esac
}

# expect_note <label> <substring> <path>... — the Tier-2 note contains it
expect_note() {
  local label="$1" want="$2" out
  shift 2
  out="$(sel env "$@")"
  if grep -qF -- "TIER2_NOTE=" <<<"$out" && grep -F -- "TIER2_NOTE=" <<<"$out" | grep -qF -- "$want"; then ok; else bad "$label: note lacks [$want]: $out"; fi
}

# expect_lacks <label> <var> <word> <path>...
expect_lacks() {
  local label="$1" var="$2" word="$3" out val
  shift 3
  out="$(sel env "$@")"
  val="$(sed -n "s/^$var=\"\(.*\)\"\$/\1/p" <<<"$out")"
  case " $val " in *" $word "*) bad "$label: $var has [$word]: $val" ;; *) ok ;; esac
}

FULL='TIER2_SUITES="e2e-create e2e-admission e2e-scale e2e-readvertise e2e-consumer e2e-replace e2e-update e2e-destroy e2e-pvc"'

# --- docs / agent infrastructure: no kind suite --------------------------------
expect_line "pure docs" 'TIER2_SUITES=""' 'super:docs/adr/0051.md'
expect_line "root docs" 'TIER2_SUITES=""' AGENTS.md CLAUDE.md CONTRIBUTING.md TESTING.md REVIEW.md DESIGN.md README.md
expect_line "agent infra" 'TIER2_SUITES=""' '.agents/x/y.md' '.claude/settings.json' '.github/ISSUE_TEMPLATE/bug.md'
expect_line "member docs" 'TIER2_SUITES=""' 'member:README.md' 'member:docs/notes.md'
expect_note "docs note names the covering gates" "docs/agent-infra" 'super:docs/adr/0051.md'
expect_lacks "docs trigger no AWS" AWS_TOUCHING 1 AGENTS.md
expect_line "docs are not AWS touching" 'AWS_TOUCHING=0' AGENTS.md

# --- skills and the control runner: validated by Tier 1 ------------------------
expect_line "skills only" 'TIER2_SUITES=""' 'skills/mco-suite-run/SKILL.md'
expect_line "sop-control only" 'TIER2_SUITES=""' 'scripts/sop-control/run.sh' 'scripts/sop-control/guard-test.sh'
expect_note "skills note names the covering gates" "skills-gate + guard-test" 'skills/mco-suite-run/SKILL.md'

# --- harness/e2e/<suite>.sh: the suite and its kind producers ------------------
expect_line "create.sh" 'TIER2_SUITES="e2e-create"' harness/e2e/create.sh
expect_line "admission.sh" 'TIER2_SUITES="e2e-create e2e-admission"' harness/e2e/admission.sh
expect_line "scale.sh" 'TIER2_SUITES="e2e-create e2e-scale"' harness/e2e/scale.sh
expect_line "readvertise.sh" 'TIER2_SUITES="e2e-create e2e-scale e2e-readvertise"' harness/e2e/readvertise.sh
expect_line "consumer.sh" 'TIER2_SUITES="e2e-create e2e-scale e2e-consumer"' harness/e2e/consumer.sh
expect_line "replace.sh" 'TIER2_SUITES="e2e-create e2e-scale e2e-replace"' harness/e2e/replace.sh
expect_line "destroy.sh" 'TIER2_SUITES="e2e-create e2e-destroy"' harness/e2e/destroy.sh
expect_line "update.sh is self-contained" 'TIER2_SUITES="e2e-update"' harness/e2e/update.sh
expect_line "multi.sh is self-contained" 'TIER2_SUITES="e2e-multi"' harness/e2e/multi.sh
expect_line "pvc.sh is self-contained" 'TIER2_SUITES="e2e-pvc"' harness/e2e/pvc.sh
expect_line "availability.sh is self-contained" 'TIER2_SUITES="e2e-availability"' harness/e2e/availability.sh
expect_line "recovery.sh is self-contained" 'TIER2_SUITES="e2e-recovery"' harness/e2e/recovery.sh
expect_line "backup.sh is self-contained" 'TIER2_SUITES="e2e-backup"' harness/e2e/backup.sh
expect_line "the s3mock owes the backup suite" 'TIER2_SUITES="e2e-backup"' harness/e2e/backup/s3mock/main.go
expect_line "the s3mock Containerfile owes the backup suite" 'TIER2_SUITES="e2e-backup"' harness/e2e/backup/s3mock/Containerfile

# --- tuning / maintenance surface (#15, ADR-0057) ------------------------------
expect_line "tuning.sh is self-contained" 'TIER2_SUITES="e2e-tuning"' harness/e2e/tuning.sh
expect_has  "the member effectiveconfig package owes the tuning drill" TIER2_SUITES e2e-tuning 'member:pkg/effectiveconfig/effectiveconfig.go'
expect_has  "the member effective-config API owes the tuning drill" TIER2_SUITES e2e-tuning 'member:api/v1alpha1/effective_config.go'
expect_has  "the control tuning API owes the tuning drill" TIER2_SUITES e2e-tuning 'control:api/v1alpha1/tuning_types.go'
expect_has  "the control maintenance API owes the tuning drill" TIER2_SUITES e2e-tuning 'control:api/v1alpha1/maintenance_types.go'
expect_line "the control tuning resolver owes the tuning drill" 'TIER2_SUITES="e2e-tuning"' 'control:internal/tuning/tuning.go'
expect_line "the control maintenance phase owes the tuning drill" 'TIER2_SUITES="e2e-tuning"' 'control:internal/controller/maintenance.go'
expect_line "the control tuning guards owe the update suite beside the drill" 'TIER2_SUITES="e2e-update e2e-tuning"' 'control:internal/controller/tuning.go'
expect_lacks "the tuning drill is not in the fallback set" TIER2_SUITES e2e-tuning 'control:cmd/main.go'

# --- backup / restore surface (#6, ADR-0055) ----------------------------------
expect_line "the S3 client owes the backup suite" 'TIER2_SUITES="e2e-backup"' 'control:internal/awsbackup/uploader.go'
expect_line "the S3 client is AWS touching" 'AWS_TOUCHING=1' 'control:internal/awsbackup/uploader.go'
expect_line "the backup phase owes the backup suite" 'TIER2_SUITES="e2e-backup"' 'control:internal/controller/backup.go'
expect_line "the restore phase owes the backup suite" 'TIER2_SUITES="e2e-backup"' 'control:internal/controller/restore.go'
expect_line "backup-upload owes the backup suite" 'TIER2_SUITES="e2e-backup"' 'control:cmd/backup_upload.go'
expect_line "the backup IAM template is AWS touching" 'AWS_TOUCHING=1' 'control:config/aws/iam/control-operator-backup.policy.json.tpl'
expect_has  "the backup IAM template owes the backup suite" TIER2_SUITES e2e-backup \
  'control:config/aws/iam/control-operator-backup.policy.json.tpl'

# --- availability / recovery drills (ADR-0052) ---------------------------------
expect_line "failure response owes both drills" \
  'TIER2_SUITES="e2e-availability e2e-recovery"' 'control:internal/controller/failure.go'
expect_has  "backoff owes the availability drill" TIER2_SUITES e2e-availability 'control:internal/controller/backoff.go'
expect_has  "health telemetry owes the recovery drill" TIER2_SUITES e2e-recovery 'control:internal/controller/health.go'
expect_line "dataplane/zone selection owes the availability drill" \
  'TIER2_SUITES="e2e-create e2e-scale e2e-replace e2e-destroy e2e-availability e2e-multi"' 'control:internal/controller/dataplane_selector.go'
expect_lacks "the drills are not in the fallback set" TIER2_SUITES e2e-recovery 'control:cmd/main.go'
expect_line "the shared suite lib owes everything" "$FULL" harness/e2e/lib.sh
expect_line "perf smoke" 'TIER2_SUITES="perf-smoke"' harness/perf/throughput-smoke.sh
expect_line "gate scripts only" 'TIER2_SUITES=""' harness/lint-pipelines.sh harness/select-suites-test.sh harness/tuning-safety-test.sh scripts/select-suites.sh

# --- API / webhook ---------------------------------------------------------------
expect_line "member API" 'TIER2_SUITES="e2e-create e2e-admission e2e-update e2e-destroy"' 'member:api/v1alpha1/member_types.go'
expect_line "control API" 'TIER2_SUITES="e2e-create e2e-admission e2e-update e2e-destroy"' 'control:api/v1alpha1/etcdcluster_types.go'
expect_has  "member webhook owes admission" TIER2_SUITES e2e-admission 'member:internal/webhook/v1/member_webhook.go'
expect_has  "control webhook owes admission" TIER2_SUITES e2e-admission 'control:internal/webhook/validate.go'

# --- placement / failure domain ----------------------------------------------------
expect_line "placement" 'TIER2_SUITES="e2e-create e2e-scale e2e-replace e2e-destroy e2e-multi"' 'control:internal/controller/placement.go'
expect_has  "dataplane selection" TIER2_SUITES e2e-multi 'control:internal/controller/dataplane_selector.go'
expect_has  "zone selection" TIER2_SUITES e2e-replace 'control:internal/controller/zone_spread.go'

# --- update / version / drift / in-place intent --------------------------------------
expect_has  "update owes e2e-update" TIER2_SUITES e2e-update 'control:internal/controller/update.go'
expect_has  "update owes e2e-pvc (W1)" TIER2_SUITES e2e-pvc 'control:internal/controller/update.go'
expect_has  "update witnesses L0" WITNESSES L0 'control:internal/controller/update.go'
expect_has  "update witnesses W1" WITNESSES W1 'control:internal/controller/update.go'
expect_line "update is only update+pvc" 'TIER2_SUITES="e2e-update e2e-pvc"' 'control:internal/controller/version_classifier.go'
expect_has  "drift" TIER2_SUITES e2e-update 'control:internal/controller/drift.go'
expect_has  "in-place intent" TIER2_SUITES e2e-update 'control:internal/controller/inplace_intent.go'

# --- storage / PVC / data hygiene / member pod template -------------------------------
expect_line "member internals" 'TIER2_SUITES="e2e-create e2e-scale e2e-readvertise e2e-replace e2e-update e2e-destroy e2e-pvc"' 'member:internal/controller/member_controller.go'
expect_has  "member pkg owes pvc" TIER2_SUITES e2e-pvc 'member:pkg/podtemplate/pod.go'
expect_has  "project/claim file owes pvc" TIER2_SUITES e2e-pvc 'control:internal/controller/project_member.go'
expect_has  "pvc file owes readvertise" TIER2_SUITES e2e-readvertise 'control:internal/controller/pvc_retention.go'
expect_has  "claim file witnesses W2" WITNESSES W2 'control:internal/controller/claim_template.go'
expect_has  "storage witnesses W1" WITNESSES W1 'member:internal/controller/member_controller.go'

# --- endpoint / IAM / AWS scripts: kind + aws-touching ----------------------------------
expect_line "IAM policy is AWS touching" 'AWS_TOUCHING=1' 'control:config/aws/iam/policy.json'
expect_line "IAM policy kind suites" 'TIER2_SUITES="e2e-create e2e-consumer e2e-destroy e2e-backup e2e-multi"' 'control:config/aws/iam/policy.json'
expect_line "endpoint tier is AWS touching" 'AWS_TOUCHING=1' 'control:internal/endpoint/nlb.go'
expect_line "scripts/aws is AWS touching" 'AWS_TOUCHING=1' scripts/aws/deploy.sh
expect_line "scripts/openshift is AWS touching" 'AWS_TOUCHING=1' scripts/openshift/deploy.sh
expect_line "harness/aws is AWS touching" 'AWS_TOUCHING=1' harness/aws/e2e/run.sh
expect_line "aws/ templates are AWS touching" 'AWS_TOUCHING=1' aws/roles/harness-runner.policy.json.tpl
expect_has  "failover witness on the endpoint tier" WITNESSES failover 'control:internal/endpoint/nlb.go'
# The act-pair resolver and its committed cache (#71) feed BOTH update suites.
expect_line "the act-pair resolver is AWS touching" 'AWS_TOUCHING=1' scripts/operand-pin.sh
expect_line "the act-pair resolver owes the full kind set" "$FULL" scripts/act-pairs.sh
expect_line "the committed pair cache is AWS touching" 'AWS_TOUCHING=1' scripts/operand-pairs.cache.env
expect_line "the mixed-arch witness is AWS touching" 'AWS_TOUCHING=1' harness/aws/e2e/mixed-arch.sh

# --- fallback: anything unclassified -------------------------------------------------------
expect_line "unknown control path" "$FULL" 'control:cmd/main.go'
expect_line "unknown member path" "$FULL" 'member:go.mod'
expect_line "unclassified control controller" "$FULL" 'control:internal/controller/etcdcluster_controller.go'
expect_line "Makefile" "$FULL" Makefile
expect_line "kind manifests" "$FULL" kind/clusters.yaml
expect_line "scripts/kind" "$FULL" scripts/kind/images.sh
expect_line "plain path is a superproject path" "$FULL" scripts/lib.sh

# --- unions, ordering, gitlinks -------------------------------------------------------------
expect_line "a doc change does not shrink a code change" "$FULL" AGENTS.md 'control:cmd/main.go'
expect_line "union keeps producer order" \
  'TIER2_SUITES="e2e-create e2e-admission e2e-scale e2e-replace e2e-update e2e-destroy e2e-multi e2e-pvc"' \
  harness/e2e/replace.sh 'member:api/x.go' 'control:internal/controller/placement.go' 'control:internal/controller/update.go'
expect_line "submodule gitlinks are not paths" 'TIER2_SUITES=""' member-operator control-operator
expect_note "no input owes nothing and says so" "no changed files"

# --- Tier 1 / Tier 3 are unconditional -------------------------------------------------------
expect_line "Tier 1 on docs" 'TIER1="make gates"' AGENTS.md
expect_line "Tier 1 on code" 'TIER1="make gates"' 'control:cmd/main.go'
expect_has  "Tier 3 cites the chain script" TIER3 scripts/sop-control/aws-verify-chain.sh AGENTS.md

# --- formats --------------------------------------------------------------------------------
out="$(sel targets harness/e2e/admission.sh)"
if [ "$out" = "make gates e2e-create e2e-admission" ]; then ok; else bad "targets format: $out"; fi
out="$(sel targets AGENTS.md)"
if [ "$out" = "make gates" ]; then ok; else bad "targets format, docs only: $out"; fi
out="$(sel markdown 'control:config/aws/iam/policy.json')"
for want in 'Tier 1' 'Tier 2' 'Tier 3' 'aws-touching=true' 'make gates' 'aws-verify-chain.sh --mode merge-batch'; do
  if grep -qF -- "$want" <<<"$out"; then ok; else bad "markdown lacks [$want]: $out"; fi
done
rc=0
printf '' | bash "$SELECT" --stdin --format bogus >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok; else bad "an unknown format must exit 2, got $rc"; fi
rc=0
printf '' | bash "$SELECT" --stdin --frob >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then ok; else bad "an unknown flag must exit 2, got $rc"; fi
rc=0
bash "$SELECT" --base refs/heads/does-not-exist-anywhere >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 1 ]; then ok; else bad "an unresolvable --base must fail closed with exit 1, got $rc"; fi

printf 'select-suites-test: %d/%d cases pass\n' "$pass" "$((pass + failed))"
[ "$failed" -eq 0 ] || exit 1

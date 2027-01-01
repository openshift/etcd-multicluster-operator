#!/usr/bin/env bash
# Table test for scripts/sop-control/guard.sh (#45, Task 1.4). Feeds
# each case to the guard as hook JSON and asserts the exit code:
# 0 = allowed, 2 = blocked. Includes the adversarial shapes the guard
# must get right: a destructive verb inside a quoted --query (allowed
# — rules match invocations, not text), --region via = and quoted
# literals and env prefixes (blocked when not the binding's), empty or
# missing --region/--profile values (blocked — aws would silently fall
# back to the profile default region), chained and subshell commands,
# git -C dir push, commit messages naming banned verbs (the verb is
# inside a quoted -m string: allowed text, but git commit itself is
# blocked), scripts/aws wrappers with quoted operands, teardown-mode
# allowances, and the file-edit tool matcher.
#
# #9 C2 adds the rosa and skopeo CLIs: rosa is region-pinned like aws
# (missing/empty/wrong --region, --region as the last tokens of the
# input, the global-flag-before-subcommand shape whose blanked value
# would hide the verb) with kubectl's verb split (delete/uninstall
# teardown-gated, create/edit build-ok, read-only always, version
# exempt from --region), and skopeo's verb split is pinned as all
# build-ok (copy/delete mutating, inspect read-only).
#
# The test binding is synthetic (scripts/ is machinery, not the
# portable surface the portability gate scans). Runs inside the
# devcontainer (make lint), bash + jq only.
set -uo pipefail

GUARD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/guard.sh"
TEST_REGION=us-west-2
TEST_PROFILE=test-profile

pass=0; fail=0

# run <verdict: allow|block> <mode: build|teardown> <command>
run() {
  local verdict="$1" mode="$2" cmd="$3" rc
  MCO_CONTROL_MODE="$mode" AWS_REGION="$TEST_REGION" AWS_PROFILE="$TEST_PROFILE" \
    bash "$GUARD" <<<"$(jq -n --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}')" \
    >/dev/null 2>&1
  rc=$?
  judge "$verdict" "$rc" "$cmd"
}

# run_raw <verdict> <mode> <env-setup-fn|-> <command> — same, but with
# the guard's own environment shaped first (unbinding tests).
run_raw() {
  local verdict="$1" mode="$2" setup="$3" cmd="$4" rc
  if [ "$setup" = unbound ]; then
    rc="$(env -u AWS_REGION -u AWS_PROFILE MCO_CONTROL_MODE="$mode" \
      bash "$GUARD" <<<"$(jq -n --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}')" \
      >/dev/null 2>&1; printf '%s' "$?")"
  else
    rc="$(MCO_CONTROL_MODE="$mode" bash "$GUARD" \
      <<<"$(jq -n --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}')" \
      >/dev/null 2>&1; printf '%s' "$?")"
  fi
  judge "$verdict" "$rc" "$cmd"
}

# run_tool <verdict> <tool_name> [command]
run_tool() {
  local verdict="$1" tool="$2" cmd="${3:-}" rc
  rc="$(MCO_CONTROL_MODE=build AWS_REGION="$TEST_REGION" AWS_PROFILE="$TEST_PROFILE" \
    bash "$GUARD" <<<"$(jq -n --arg t "$tool" --arg c "$cmd" \
      '{tool_name:$t, tool_input:{command:$c}}')" \
    >/dev/null 2>&1; printf '%s' "$?")"
  judge "$verdict" "$rc" "tool=$tool $cmd"
}

judge() {
  local verdict="$1" rc="$2" label="$3"
  if { [ "$verdict" = allow ] && [ "$rc" -eq 0 ]; } \
     || { [ "$verdict" = block ] && [ "$rc" -eq 2 ]; }; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'guard-test: FAIL expected %s, got rc=%s: %s\n' "$verdict" "$rc" "$label" >&2
  fi
}

# --- the table --------------------------------------------------------------
# verdict@@mode@@command  (cases run with the synthetic test binding)
while IFS= read -r line; do
  case "$line" in ''|'#'*) continue ;; esac
  verdict="${line%%@@*}"
  rest="${line#*@@}"
  mode="${rest%%@@*}"
  cmd="${rest#*@@}"
  run "$verdict" "$mode" "$cmd"
done <<'CASES'
# --- #45 L1: every aws call names its region and profile explicitly ----------
block@@build@@aws ec2 describe-vpcs
block@@build@@aws ec2 describe-vpcs --region "$AWS_REGION"
block@@build@@aws ec2 describe-vpcs --profile "$AWS_PROFILE"
block@@build@@aws ssm wait command-executed --command-id c --instance-id i
block@@build@@aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" && aws ec2 describe-subnets
allow@@build@@aws --version
allow@@build@@aws --profile "$AWS_PROFILE" --region "$AWS_REGION" ec2 describe-vpcs
allow@@build@@aws ec2 describe-vpcs --profile="$AWS_PROFILE" --region="$AWS_REGION"
# --- allowed in build mode: the skills' own shapes -------------------------
allow@@build@@aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION"
allow@@build@@aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION"
allow@@build@@aws ec2 describe-vpcs --region "$AWS_REGION" --profile "$AWS_PROFILE"
allow@@build@@aws ec2 describe-vpcs --region us-west-2 --profile "$AWS_PROFILE"
allow@@build@@aws ec2 describe-vpcs --region="$AWS_REGION" --profile "$AWS_PROFILE"
allow@@build@@aws ec2 describe-vpcs --region "$AWS_REGION" --profile "$AWS_PROFILE"
allow@@build@@AWS_REGION="$AWS_REGION" aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION"
allow@@build@@env AWS_PROFILE="$AWS_PROFILE" aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION"
allow@@build@@aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" --template-file aws/cfn/vpc.yaml --stack-name "$FLEET-mgmt-vpc" --tags "eqo:fleet=$FLEET"
allow@@build@@aws ec2 create-route --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-id rtb-1 --destination-cidr-block 10.0.0.0/8 --transit-gateway-id tgw-1
allow@@build@@aws ssm send-command --profile "$AWS_PROFILE" --region "$AWS_REGION" --instance-ids i-1 --document-name AWS-RunShellScript --parameters 'commands=["ping -c 3 10.21.0.10"]'
allow@@build@@aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" --group-id sg-1 --security-group-rule-ids sgr-1
allow@@build@@aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" --group-id sg-1 --security-group-rule-ids sgr-1 --protocol icmp
allow@@build@@aws cloudformation wait --profile "$AWS_PROFILE" --region "$AWS_REGION" stack-delete-complete --stack-name old
allow@@build@@aws ec2 describe-instances --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'Reservations[].Instances[?State.Name==`terminated`]'
allow@@build@@aws iam list-roles --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'Roles[].RoleName' --output text | tr '\t' '\n' | grep '^fleet-'
allow@@build@@aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" && aws ssm describe-instance-information --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters Key=PingStatus,Values=Online
allow@@build@@for c in mgmt dp1; do aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION"; done
allow@@build@@echo "never run aws ec2 delete-route on the shared account"
allow@@build@@printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
allow@@build@@curl -s -m 10 https://checkip.amazonaws.com
allow@@build@@cd /tmp && aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION"
allow@@build@@git log --oneline -5
allow@@build@@git status
allow@@build@@git diff --stat
allow@@build@@kubectl --kubeconfig "$KCFG" --context "$FLEET-dp1" get nodes
allow@@build@@kubectl --kubeconfig /tmp/k --kube-context ctx1 get pods -A
allow@@build@@helm --kubeconfig /tmp/k --kube-context ctx1 list
allow@@build@@eksctl create cluster -f - --dry-run
allow@@build@@scripts/aws/tgw.sh status
allow@@build@@scripts/aws/network.sh create fleet
allow@@build@@scripts/aws/preflight.sh
allow@@build@@scripts/aws/verify.sh
allow@@build@@bash "scripts/aws/verify.sh"
allow@@build@@source scripts/aws/lib.sh
allow@@build@@jq -r '.Tags[]?.Key' tags.json
allow@@build@@echo SOP-STOP: step 5 quota check failed
# --- blocked in build mode: destructive verbs -------------------------------
block@@build@@aws iam delete-role --role-name fleet-dp-admin
block@@build@@aws ec2 delete-route --route-table-id rtb-1 --destination-cidr-block 10.0.0.0/8
block@@build@@aws cloudformation delete-stack --stack-name fleet-mgmt-vpc
block@@build@@aws ec2 terminate-instances --instance-ids i-1
block@@build@@aws ec2 deregister-image --image-id ami-1
block@@build@@aws ec2 detach-volume --volume-id vol-1
block@@build@@aws ec2 revoke-security-group-ingress --group-id sg-1 --protocol icmp --port -1 --cidr 10.20.0.0/16
block@@build@@aws ec2 describe-vpcs && aws ec2 delete-route --route-table-id rtb-1 --destination-cidr-block 10.0.0.0/8
block@@build@@echo $(aws iam delete-role --role-name r1)
block@@build@@x=`aws ec2 delete-route --route-table-id rtb-1`
block@@build@@for c in mgmt dp1; do aws ec2 terminate-instances --instance-ids i-1; done
block@@build@@if [ -f x ]; then aws iam delete-role --role-name r1; fi
block@@build@@eksctl delete cluster --name fleet-mgmt
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete pod p1
block@@build@@helm --kubeconfig /tmp/k --kube-context ctx1 uninstall my-release
# --- #45 C2: the verify skill's probe-namespace cleanup exception ----------
allow@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete namespace eqo-verify --ignore-not-found --wait=false
allow@@build@@kubectl --kubeconfig "$KCFG" --context "$FLEET-mgmt" delete namespace eqo-probe --ignore-not-found
allow@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete namespace eqo-verify eqo-probe
allow@@build@@kubectl --kubeconfig /tmp/k --context ctx1 -n default delete namespace eqo-verify
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete namespace kube-system
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete namespace eqo-verify-evil
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete ns eqo-verify
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete namespace eqo-verify other-ns
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete namespace eqo-verify --all
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete pod eqo-verify
block@@build@@kubectl --kubeconfig /tmp/k --context ctx1 delete namespace
block@@build@@scripts/aws/tgw.sh down
block@@build@@scripts/aws/network.sh destroy fleet
block@@build@@scripts/aws/fleet.sh park
block@@build@@scripts/aws/sts.sh runner-down
block@@build@@scripts/aws/lbc.sh mgmt-role-down
block@@build@@bash scripts/aws/registry.sh down
block@@build@@bash "scripts/aws/tgw.sh" down
# --- #45 C5: fleet.sh cycle downs the fleet twice — never in build mode ----
block@@build@@scripts/aws/fleet.sh cycle 2
block@@build@@nohup scripts/aws/fleet.sh cycle 2 > /tmp/cycle.log 2>&1 &
allow@@teardown@@scripts/aws/fleet.sh cycle 2
allow@@build@@scripts/aws/fleet.sh sanity
allow@@build@@scripts/aws/fleet.sh status
allow@@build@@scripts/aws/fleet.sh up --sanity
# --- #80: the remaining destructive verbs and the OpenShift wrappers ---------
block@@build@@scripts/aws/deploy.sh fleet-reset
block@@build@@scripts/aws/deploy.sh fleet-reset --confirm-fleet-reset
allow@@teardown@@scripts/aws/deploy.sh fleet-reset --confirm-fleet-reset
block@@build@@scripts/aws/sts.sh decommission-static
allow@@build@@scripts/aws/deploy.sh operators
allow@@build@@scripts/aws/clusters.sh create
block@@build@@scripts/aws/clusters.sh destroy
block@@build@@scripts/openshift/create.sh delete mgmt
block@@build@@bash scripts/openshift/create.sh delete "$ROLE"
allow@@teardown@@bash scripts/openshift/create.sh delete "$ROLE"
allow@@build@@bash scripts/openshift/create.sh create "$ROLE"
block@@build@@scripts/openshift/iam.sh down
allow@@teardown@@scripts/openshift/iam.sh down
allow@@build@@scripts/openshift/iam.sh up
block@@build@@scripts/openshift/network.sh down
block@@build@@scripts/openshift/network.sh detach
allow@@build@@scripts/openshift/network.sh up
allow@@build@@scripts/openshift/network.sh attach
block@@build@@scripts/openshift/teardown.sh
block@@build@@bash scripts/openshift/teardown.sh
block@@build@@bash "scripts/openshift/teardown.sh"
allow@@teardown@@bash scripts/openshift/teardown.sh
allow@@build@@scripts/openshift/verify.sh pilot-a
allow@@build@@scripts/openshift/deploy.sh member
allow@@build@@harness/aws/e2e/launch.sh three
allow@@build@@harness/aws/e2e/operate.sh one
allow@@build@@harness/aws/e2e/run.sh smoke
block@@build@@harness/aws/e2e/stop.sh three
block@@build@@bash harness/aws/e2e/move.sh
block@@build@@FAILURE_DOMAIN=clusterZone harness/aws/e2e/multi.sh
allow@@teardown@@harness/aws/e2e/stop.sh three
allow@@teardown@@harness/aws/e2e/move.sh
# --- blocked always: git, tracker, nesting ----------------------------------
block@@build@@git push
block@@build@@git -C /tmp/repo push origin main
block@@build@@git commit -m "fix the network layer"
block@@build@@git commit -m "delete the vpc.yaml path and delete-stack usage"
block@@build@@git checkout main
block@@build@@git reset --hard HEAD~1
block@@build@@git remote -v
block@@teardown@@git push
block@@build@@curl -s https://api.github.com/repos/o/r/issues
block@@build@@curl -s "https://api.github.com/repos/o/r/issues?state=all"
block@@build@@echo "$GH_TOKEN"
block@@build@@echo "$GITHUB_TOKEN"
block@@build@@gh issue list --repo o/r
block@@teardown@@gh api repos/o/r/issues
allow@@build@@curl -sSL -o /tmp/cm.yaml https://github.com/cert-manager/cert-manager/releases/download/v1.2.3/cert-manager.yaml
block@@build@@claude -p "build the network"
# --- blocked always: wrong or empty region/profile --------------------------
block@@build@@aws --region us-east-1 ec2 describe-vpcs
block@@build@@aws ec2 describe-vpcs --region us-east-1
block@@build@@aws ec2 describe-vpcs --region=us-east-1
block@@build@@aws ec2 describe-vpcs --region "us-east-1"
block@@build@@AWS_REGION=us-east-1 aws ec2 describe-vpcs
block@@build@@AWS_DEFAULT_REGION=us-east-1 aws ec2 describe-vpcs
block@@build@@env AWS_REGION=us-east-1 aws ec2 describe-vpcs
block@@build@@aws sts get-caller-identity --profile other-profile
block@@build@@AWS_PROFILE=other-profile aws sts get-caller-identity
block@@teardown@@aws ec2 describe-vpcs --region us-east-1
block@@build@@aws ec2 describe-vpcs --region ""
block@@build@@aws ec2 describe-vpcs --profile ""
block@@build@@aws ec2 describe-vpcs --region=
block@@build@@aws ec2 describe-vpcs --region --output text
block@@build@@aws ec2 describe-vpcs --region; echo next
block@@build@@AWS_REGION= aws ec2 describe-vpcs
# --- blocked always: cluster CLIs without explicit kubeconfig+context -------
block@@build@@kubectl get nodes
block@@build@@kubectl --kubeconfig /tmp/k get nodes
block@@build@@kubectl --context ctx1 get nodes
block@@build@@helm list
block@@build@@helm --kubeconfig /tmp/k list
block@@teardown@@kubectl get nodes
# --- teardown mode lifts the destructive-verb blocks, nothing else ----------
allow@@teardown@@aws ec2 delete-route --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-id rtb-1 --destination-cidr-block 10.0.0.0/8
allow@@teardown@@aws iam delete-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name fleet-dp-admin
allow@@teardown@@scripts/aws/network.sh destroy fleet
allow@@teardown@@scripts/aws/fleet.sh park
allow@@teardown@@eksctl delete cluster --name fleet-mgmt
allow@@teardown@@kubectl --kubeconfig /tmp/k --context ctx1 delete pod p1
# --- "$( )" opens a fresh quoting context (#45 C3) ---------------------------
# A double quote inside a single-quoted script inside "$( ... )" (the
# skills' sed-reading of shell variables) must not desync the blanker:
# tokens AFTER it in the same command are still classified. Without the
# fix, the destructive verbs below were blanked as quoted text.
block@@build@@v="$(sed -n 's/^VAR="\([^"]*\)".*$/\1/p' scripts/lib.sh)" && aws iam delete-role --role-name r1
block@@build@@v="$(sed -n 's/^VAR="\([^"]*\)".*$/\1/p' scripts/lib.sh)" && kubectl --kubeconfig /tmp/k --context ctx1 delete pod p1
allow@@build@@v="$(sed -n 's/^VAR="\([^"]*\)".*$/\1/p' scripts/lib.sh)" && aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION"
allow@@build@@v="$(grep -m1 '^VAR=' scripts/lib.sh | cut -d'"' -f2)" && aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION"
block@@build@@v="$(grep -m1 '^VAR=' scripts/lib.sh | cut -d'"' -f2)" && aws ec2 terminate-instances --instance-ids i-1
# nested substitution and arithmetic stay balanced
allow@@build@@n="$(seq 1 $((5 * 3 / 2)))" && aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION"
block@@build@@n="$(seq 1 $((5 * 3 / 2)))" && aws ec2 deregister-image --image-id ami-1
# a case statement's ")" never pops the (empty) stack
allow@@build@@case "$X" in one) n=1 ;; three) n=3 ;; esac && aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION"
# --- #9 C2: rosa — region-pinned like aws, verbs split like kubectl ----------
# read-only verbs always allowed, in both modes, when region-pinned
allow@@build@@rosa list clusters --region "$AWS_REGION"
allow@@teardown@@rosa list clusters --region "$AWS_REGION"
allow@@build@@rosa describe cluster -c x --region "$AWS_REGION"
allow@@build@@rosa whoami --region "$AWS_REGION"
allow@@build@@rosa logs install -c x --region "$AWS_REGION"
allow@@build@@rosa download installer --region "$AWS_REGION"
allow@@build@@rosa verify permissions --region "$AWS_REGION"
# rosa version is local — aws --version's exemption
allow@@build@@rosa version
# mutating verbs are build-ok (a Phase-2 skill creates clusters)
allow@@build@@rosa create cluster --name x --region "$AWS_REGION" --hosted-cp
allow@@build@@rosa edit cluster --cluster x --region "$AWS_REGION"
# a global flag before the subcommand: the blanked --region value must
# not pose as the verb and hide a destructive one
allow@@build@@rosa --region "$AWS_REGION" list clusters
# missing / empty / wrong / dangling --region (the fallback trap)
block@@build@@rosa list clusters
block@@teardown@@rosa describe cluster -c x
block@@build@@rosa list clusters --region us-east-1
block@@teardown@@rosa list clusters --region us-east-1
block@@build@@rosa list clusters --region ""
block@@build@@rosa list clusters --region
block@@build@@rosa list clusters --region; echo next
block@@build@@AWS_REGION=us-east-1 rosa list clusters
# destructive verbs sit in kubectl's arm: blocked outside teardown
block@@build@@rosa delete cluster --cluster=x --region "$AWS_REGION"
allow@@teardown@@rosa delete cluster --cluster=x --region "$AWS_REGION"
block@@build@@rosa uninstall account-roles --region "$AWS_REGION"
allow@@teardown@@rosa uninstall account-roles --region "$AWS_REGION"
block@@build@@rosa --region "$AWS_REGION" delete cluster -c x
block@@teardown@@rosa delete cluster --cluster=x
block@@build@@rosa delete cluster --cluster=x --region us-east-1
block@@build@@echo $(rosa delete cluster -c x --region "$AWS_REGION")
block@@build@@x=`rosa delete cluster -c x --region "$AWS_REGION"`
# quoting: a rosa verb inside a quoted string is text, never an
# invocation (a commit message or sed pattern may NAME rosa delete)
allow@@build@@echo "never rosa delete cluster on the shared account"
allow@@build@@sed -n 's/^ROSA_CONTEXT="\([^"]*\)".*$/\1/p' scripts/openshift/site.env.example
block@@build@@git commit -m "rosa delete cluster and uninstall account-roles next"
# --- #9 C2: skopeo — verb split all build-ok, no binding dependency ---------
allow@@build@@skopeo copy --all --retry-times 3 --src-creds "AWS:$pass" --dest-creds "$dest_creds" docker://src docker://dst
allow@@teardown@@skopeo copy --all docker://src docker://dst
allow@@build@@skopeo inspect docker://x
allow@@build@@skopeo delete docker://x
allow@@build@@skopeo list-tags docker://x
CASES

# --- multi-line commands (the table is line-based; these are programmatic) --
# SC2016: the command strings must stay literal — the guard sees the
# unexpanded $VARIABLES exactly as the control model would type them.
# shellcheck disable=SC2016
run allow build 'for c in mgmt dp1 dp2; do
  aws ec2 describe-vpcs --region "$AWS_REGION" --profile "$AWS_PROFILE"
done'
run block build 'for c in mgmt dp1 dp2; do
  aws ec2 delete-route --route-table-id rtb-1 --destination-cidr-block 10.0.0.0/8
done'
run block build 'aws ec2 describe-vpcs \
  --region us-east-1'
run block build 'aws ec2 describe-vpcs && \
  aws iam delete-role --role-name r1'
# #45 L1: a backslash-newline continuation is ONE command — the rule-id
# exception and the --region/--profile flags on the continued line count
# (the tgw skill's revoke step wraps --security-group-rule-ids that way).
# shellcheck disable=SC2016
run allow build 'aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  --group-id sg-1 --security-group-rule-ids sgr-1'
# shellcheck disable=SC2016
run block build 'aws ec2 revoke-security-group-ingress --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  --group-id sg-1 --protocol icmp --cidr 10.0.0.0/8'
# shellcheck disable=SC2016
run allow build 'aws ec2 describe-vpcs \
  --profile "$AWS_PROFILE" --region "$AWS_REGION"'
# shellcheck disable=SC2016
run block build 'aws ec2 describe-vpcs --profile "$AWS_PROFILE" \
  --region us-east-1'
# #9 C2: a rosa continuation carries its --region on the wrapped line,
# and a wrapped rosa delete still blocks in build mode
# shellcheck disable=SC2016
run allow build 'rosa create cluster --name x \
  --region "$AWS_REGION" --hosted-cp'
# shellcheck disable=SC2016
run block build 'rosa delete cluster --cluster=x \
  --region "$AWS_REGION"'

# --- the guard's own binding must be loaded for cluster CLIs ----------------
run_raw block build unbound 'aws ec2 describe-vpcs'
run_raw block build unbound 'scripts/aws/tgw.sh status'
run_raw block build unbound 'rosa list clusters --region us-west-2'
run_raw block build unbound 'rosa version'
# skopeo rides no AWS binding (its creds arrive as variables minted by
# oc/aws in earlier steps) — it must not gain one
run_raw allow build unbound 'skopeo inspect docker://x'
run_raw allow build unbound 'echo hello'
run_raw block build unbound 'scripts/openshift/iam.sh up'

# --- #80 lint mode (MCO_GUARD_LINT=raw-mutation, skills-gate only) ----------
# run_lint <verdict> <mode> <command> — the guard with the gate's lint flag:
# a raw state-changing CLI call is a violation, a repository verb and a
# read-only query are not. Live runs never set the flag (cases above).
run_lint() {
  local verdict="$1" mode="$2" cmd="$3" rc
  MCO_GUARD_LINT=raw-mutation MCO_CONTROL_MODE="$mode" AWS_REGION="$TEST_REGION" AWS_PROFILE="$TEST_PROFILE" \
    bash "$GUARD" <<<"$(jq -n --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}')" \
    >/dev/null 2>&1
  rc=$?
  judge "$verdict" "$rc" "lint: $cmd"
}
# shellcheck disable=SC2016
{
run_lint allow build 'aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION"'
run_lint allow build 'aws eks update-kubeconfig --profile "$AWS_PROFILE" --region "$AWS_REGION" --name c'
run_lint allow build 'aws ssm send-command --profile "$AWS_PROFILE" --region "$AWS_REGION" --instance-ids i-1 --document-name AWS-RunShellScript'
run_lint block build 'aws ec2 create-route --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-id rtb-1'
run_lint block build 'aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name s'
run_lint block build 'aws --profile "$AWS_PROFILE" --region "$AWS_REGION" iam put-role-policy --role-name r'
run_lint block teardown 'aws ec2 delete-transit-gateway --profile "$AWS_PROFILE" --region "$AWS_REGION" --transit-gateway-id t'
run_lint allow build 'kubectl --kubeconfig k --context c get pods -A'
run_lint allow build 'kubectl --kubeconfig k --context c wait --for=condition=Ready pod/p'
run_lint allow build 'kubectl --kubeconfig k --context c exec p -- etcdctl member list'
run_lint allow build 'kubectl --kubeconfig k --context c apply --dry-run=server -f x.yaml'
run_lint block build 'kubectl --kubeconfig k --context c apply -f x.yaml'
run_lint block build 'kubectl --kubeconfig k --context c -n ns patch dataplane d --type merge -p x'
run_lint block build 'kubectl --kubeconfig k --context c rollout restart deploy/x'
run_lint allow build 'kubectl --kubeconfig k --context c rollout status deploy/x'
run_lint block build 'oc --kubeconfig k --context c adm policy add-scc-to-user x -z y'
run_lint allow build 'oc --kubeconfig k --context c whoami'
run_lint allow build 'eksctl create cluster -f - --dry-run'
run_lint block build 'eksctl create cluster -f x.yaml'
run_lint block build 'helm --kubeconfig k --kube-context c upgrade --install x y'
run_lint allow build 'helm --kubeconfig k --kube-context c list'
run_lint block build 'rosa create cluster --name x --region "$AWS_REGION"'
run_lint allow build 'rosa describe cluster -c x --region "$AWS_REGION"'
run_lint block build 'skopeo copy docker://a docker://b'
run_lint allow build 'skopeo inspect docker://a'
run_lint allow build 'scripts/aws/tgw.sh up'
run_lint allow build 'bash scripts/openshift/network.sh up'
run_lint allow build 'harness/aws/e2e/run.sh smoke'
run_lint allow build 'echo "never run aws ec2 delete-route here"'
run_lint block build 'aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" && kubectl --kubeconfig k --context c label ns x a=b'
}

# --- tool matcher ------------------------------------------------------------
run_tool block Edit
run_tool block Write
run_tool block MultiEdit
run_tool block NotebookEdit
run_tool allow Read
run_tool allow Bash ''

# --- #61: verdict.sh — the mechanical SOP verdict ----------------------------
# Synthetic stream-json logs: only line-anchored markers in assistant
# text blocks count. rc 0 = SOP-DONE (for the expected skill), 2 =
# SOP-STOP (wins even beside a DONE), 3 = no (matching) marker.
SOP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERDICT="$SOP_DIR/verdict.sh"
VT_DIR="$(mktemp -d)"
trap 'rm -rf "$VT_DIR"' EXIT

# jl_assistant <text> / jl_user <text> — one stream-json event line
jl_assistant() { jq -nc --arg t "$1" '{type:"assistant",message:{content:[{type:"text",text:$t}]}}'; }
jl_user()      { jq -nc --arg t "$1" '{type:"user",message:{content:[{type:"text",text:$t}]}}'; }

# vcase <label> <want-rc> <want-verdict> <skill|-> <log-file>
vcase() {
  local label="$1" want="$2" wverd="$3" skill="$4" log="$5" out rc=0
  if [ "$skill" = - ]; then
    out="$(bash "$VERDICT" "$log" 2>/dev/null)" || rc=$?
  else
    out="$(bash "$VERDICT" "$log" "$skill" 2>/dev/null)" || rc=$?
  fi
  if [ "$rc" -eq "$want" ] && [[ "$out" == "SOP_VERDICT=$wverd marker="* ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'guard-test: FAIL verdict %s: want rc=%s %s, got rc=%s: %s\n' "$label" "$want" "$wverd" "$rc" "$out" >&2
  fi
}

{ jl_assistant 'starting'; jl_assistant $'step 1 held\nSOP-DONE: mco-verify-fleet'; } > "$VT_DIR/a.jsonl"
vcase "a: clean DONE" 0 "done" mco-verify-fleet "$VT_DIR/a.jsonl"
vcase "a2: clean DONE, no expected skill" 0 "done" - "$VT_DIR/a.jsonl"

{ jl_assistant 'step 3 failed'; jl_assistant 'SOP-STOP: Step 3 expected 3 subnets, saw 2'; } > "$VT_DIR/b.jsonl"
vcase "b: STOP" 2 stop mco-verify-fleet "$VT_DIR/b.jsonl"

{ jl_assistant 'SOP-STOP: Step 2 broke'; jl_assistant 'SOP-DONE: mco-verify-fleet'; } > "$VT_DIR/c.jsonl"
vcase "c: STOP then DONE — stop wins" 2 stop mco-verify-fleet "$VT_DIR/c.jsonl"
{ jl_assistant 'SOP-DONE: mco-verify-fleet'; jl_assistant 'SOP-STOP: afterwards'; } > "$VT_DIR/c2.jsonl"
vcase "c2: DONE then STOP — stop wins" 2 stop mco-verify-fleet "$VT_DIR/c2.jsonl"

{ jl_assistant 'step 1 held'; jl_assistant 'step 2 held, continuing'; } > "$VT_DIR/d.jsonl"
vcase "d: silent exhaustion (no marker)" 3 missing mco-verify-fleet "$VT_DIR/d.jsonl"

{ jl_assistant 'SOP-DONE: wrong-skill'; } > "$VT_DIR/e.jsonl"
vcase "e: DONE naming another skill" 3 missing mco-aws-vpc "$VT_DIR/e.jsonl"

{ jl_user 'print SOP-STOP: <reason> on failure'; jl_assistant 'SOP-DONE: mco-verify-fleet'; } > "$VT_DIR/f.jsonl"
vcase "f: user prompt echo of SOP-STOP is ignored" 0 "done" mco-verify-fleet "$VT_DIR/f.jsonl"
{ jl_user $'SOP-DONE: mco-verify-fleet\nSOP-STOP: x'; } > "$VT_DIR/f2.jsonl"
vcase "f2: markers only in a user event" 3 missing mco-verify-fleet "$VT_DIR/f2.jsonl"

{ jl_assistant 'I will print SOP-STOP: on error and SOP-DONE: mco-verify-fleet at the end'; } > "$VT_DIR/g.jsonl"
vcase "g: mid-sentence mentions do not match" 3 missing mco-verify-fleet "$VT_DIR/g.jsonl"

: > "$VT_DIR/h.jsonl"
vcase "h: empty log" 3 missing mco-verify-fleet "$VT_DIR/h.jsonl"
vcase "h2: missing log" 3 missing mco-verify-fleet "$VT_DIR/nonexistent.jsonl"

{ printf 'not json at all\n'; jl_assistant '  SOP-DONE: mco-verify-fleet   '; } > "$VT_DIR/i.jsonl"
vcase "i: indented marker + non-JSON noise line" 0 "done" mco-verify-fleet "$VT_DIR/i.jsonl"

# --- #61: aws-verify-chain.sh — dry-run plan and chain-result certification ---
CHAIN="$SOP_DIR/aws-verify-chain.sh"

# plan_has <label> <pattern> <command...> — the command's output matches
plan_has() {
  local label="$1" pat="$2" out rc=0
  shift 2
  out="$("$@" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ] && grep -Eq -- "$pat" <<<"$out"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'guard-test: FAIL chain %s: rc=%s, no match for /%s/ in: %s\n' "$label" "$rc" "$pat" "$out" >&2
  fi
}
# plan_rc <label> <want-rc> <command...>
plan_rc() {
  local label="$1" want="$2" rc=0
  shift 2
  "$@" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'guard-test: FAIL chain %s: want rc=%s, got %s\n' "$label" "$want" "$rc" >&2
  fi
}

plan_has "dry-run default plan" '^PLAN: 1/5 gates: make gates \[run\]$' bash "$CHAIN" --dry-run
plan_has "dry-run default mode" 'mode="merge-batch" failure_domain=cluster start_from=gates' bash "$CHAIN" --dry-run
plan_has "dry-run e2e runs the suite-run SOP" '^PLAN: 5/5 e2e: scripts/sop-control/run.sh mco-suite-run \[run\]$' bash "$CHAIN" --dry-run
plan_has "dry-run skip-gates" '^PLAN: 1/5 gates: make gates \[skip \(--skip-gates\)\]$' bash "$CHAIN" --dry-run --skip-gates
plan_has "dry-run start-from e2e skips the earlier steps" '^PLAN: 3/5 deploy: .*\[skip \(before --start-from\)\]$' bash "$CHAIN" --dry-run --start-from e2e
plan_has "dry-run full-sop registry" '^PLAN: 2/5 registry: scripts/sop-control/run.sh mco-aws-registry ' bash "$CHAIN" --dry-run --full-sop
plan_has "dry-run full-sop deploy" '^PLAN: 3/5 deploy: scripts/sop-control/run.sh mco-launch-eks ' bash "$CHAIN" --dry-run --full-sop
plan_has "dry-run script registry/deploy by default" '^PLAN: 3/5 deploy: scripts/aws/deploy.sh all ' bash "$CHAIN" --dry-run
plan_has "dry-run suite-list mode" 'MCO_CHAIN_MODE="launch:one samename stop:one" FAILURE_DOMAIN=clusterZone' \
  env FAILURE_DOMAIN=clusterZone bash "$CHAIN" --dry-run --mode "launch:one samename stop:one"
plan_has "DRYRUN=1 and MCO_CHAIN_MODE from the environment" 'mode="smoke"' \
  env DRYRUN=1 MCO_CHAIN_MODE=smoke bash "$CHAIN"
# #15: the opt-in EKS tuning acceptance runs ALONE (harness/aws/e2e/
# chain-modes.sh): the single word `tuning` is the whole mode, never part of
# merge-batch and never beside another word, flag or argument (update.sh
# and mixed-arch.sh sweep every harness quorum themselves, so no prefix is
# safe). Every other mode naming tuning exits 2 with the rule before any
# live work; modes without tuning keep their meaning.
plan_has "dry-run accepts the opt-in tuning word alone" 'MCO_CHAIN_MODE="tuning"' \
  bash "$CHAIN" --dry-run --mode tuning
plan_rc "dry-run rejects tuning with an argument" 2 bash "$CHAIN" --dry-run --mode "tuning:one"
plan_has "dry-run keeps update verify (no tuning) unchanged" 'MCO_CHAIN_MODE="update verify"' \
  bash "$CHAIN" --dry-run --mode "update verify"
chain_refusal_says() { # <label> <reason-ERE> <command...> — exit 2 AND the reason
  local label="$1" pat="$2" out rc=0
  shift 2
  out="$("$@" 2>&1)" || rc=$?
  if [ "$rc" -eq 2 ] && grep -Eq -- "$pat" <<<"$out"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'guard-test: FAIL chain %s: rc=%s, no match for /%s/ in: %s\n' "$label" "$rc" "$pat" "$out" >&2
  fi
}
for tuning_mode in "update tuning" "mixed-arch tuning" "verify tuning" "verify update tuning" \
                   "smoke tuning" "merge-batch tuning" "--help tuning" "tuning update" \
                   "tuning tuning" "launch:one tuning" "tuning one" "tuning:"; do
  chain_refusal_says "'$tuning_mode' is refused with the run-alone rule" '^chain mode: tuning runs alone' \
    bash "$CHAIN" --dry-run --mode "$tuning_mode"
done
plan_rc "dry-run rejects an unknown mode" 2 bash "$CHAIN" --dry-run --mode bogus
plan_rc "dry-run rejects a suite needing :one|:three" 2 bash "$CHAIN" --dry-run --mode "launch"
plan_rc "dry-run rejects an unknown start-from" 2 bash "$CHAIN" --dry-run --start-from nowhere
plan_rc "rejects an unknown flag" 2 bash "$CHAIN" --dry-run --frobnicate

# The certification helper, against mocked chain-*.exit files.
CERT_DIR="$VT_DIR/state"
mkdir -p "$CERT_DIR"
# cert <label> <want-rc> <file>
cert() {
  local label="$1" want="$2" file="$3" rc=0
  # shellcheck disable=SC1090 # the chain script is sourced for its functions
  ( source "$CHAIN"; certify_chain_exit "$file" ) >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'guard-test: FAIL certify %s: want rc=%s, got %s\n' "$label" "$want" "$rc" >&2
  fi
}
mkexit() { # mkexit <file> <result-line> <stopped_at>
  { printf 'rc=0\nstopped_at=%s\npass=1\nfail=0\n' "$3"; printf '%s\n' "$2"; } > "$1"
}
mkexit "$CERT_DIR/green.exit" 'CHAIN_RESULT: PASS 412 FAIL 0 rc=0' -
mkexit "$CERT_DIR/failed.exit" 'CHAIN_RESULT: PASS 380 FAIL 2 rc=1' update
mkexit "$CERT_DIR/rc.exit" 'CHAIN_RESULT: PASS 412 FAIL 0 rc=1' -
mkexit "$CERT_DIR/zero.exit" 'CHAIN_RESULT: PASS 0 FAIL 0 rc=0' -
mkexit "$CERT_DIR/stopped.exit" 'CHAIN_RESULT: PASS 412 FAIL 0 rc=0' pool
printf 'rc=0\nstopped_at=-\npass=3\nfail=0\n' > "$CERT_DIR/nores.exit"
: > "$CERT_DIR/empty.exit"
cert "green chain certifies" 0 "$CERT_DIR/green.exit"
cert "FAIL != 0 refused" 4 "$CERT_DIR/failed.exit"
cert "rc != 0 refused" 4 "$CERT_DIR/rc.exit"
cert "PASS == 0 refused" 4 "$CERT_DIR/zero.exit"
cert "stopped_at != - refused" 4 "$CERT_DIR/stopped.exit"
cert "exit file without CHAIN_RESULT refused" 4 "$CERT_DIR/nores.exit"
cert "empty exit file refused" 4 "$CERT_DIR/empty.exit"
cert "missing exit file refused" 4 "$CERT_DIR/absent.exit"

# newest-new-exit: only a file written after the snapshot counts
newest_case() { # newest_case <label> <want: file-basename|none>
  local label="$1" want="$2" got="" snap
  # shellcheck disable=SC1090
  snap="$(source "$CHAIN"; snapshot_exits "$CERT_DIR")"
  if [ -n "${3:-}" ]; then sleep 0.05; : > "$CERT_DIR/$3"; fi
  # shellcheck disable=SC1090
  got="$(source "$CHAIN"; newest_new_exit "$CERT_DIR" "$snap" 2>/dev/null || true)"
  got="${got##*/}"; [ -n "$got" ] || got=none
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'guard-test: FAIL newest-new-exit %s: want %s, got %s\n' "$label" "$want" "$got" >&2
  fi
}
newest_case "no new exit file since the snapshot" none
newest_case "a new exit file is found, old ones ignored" chain-new.exit chain-new.exit

# --- scripts/claude-repo-guard.sh — the superproject's interactive hook ------
# The repo-level PreToolUse guard (.claude/settings.json): generated files
# in the submodules, vendor/, site bindings and .env files are not hand-
# edited; no publishing; no shell reads of a binding. sop-control runs
# (MCO_CONTROL_MODE set) are owned by guard.sh above, so this guard must
# stand down for them. Written and proven BEFORE the hook is wired.
REPO_GUARD="$(cd "$SOP_DIR/.." && pwd)/claude-repo-guard.sh"
REPO_ROOT="$(cd "$SOP_DIR/../.." && pwd)"

# rcase <allow|block> <label> <hook-json> [env-assignment...]
rcase() {
  local verdict="$1" label="$2" payload="$3" rc
  shift 3
  env -u MCO_CONTROL_MODE "$@" bash "$REPO_GUARD" <<<"$payload" >/dev/null 2>&1
  rc=$?
  judge "$verdict" "$rc" "repo-guard: $label"
}
rbash() { rcase "$1" "Bash: $2" "$(jq -nc --arg c "$2" '{tool_name:"Bash",tool_input:{command:$c}}')"; }
rfile() { rcase "$1" "$2 $3" "$(jq -nc --arg t "$2" --arg p "$3" '{tool_name:$t,tool_input:{file_path:$p}}')"; }

# allowed: ordinary work, templates, hand-written sources
rbash allow 'make gates'
rbash allow 'bash harness/skills-gate.sh'
rbash allow 'git status --short && git diff --stat'
rbash allow 'git add -A && git -c commit.gpgsign=false commit -m "docs: git push is the human step"'
rbash allow 'grep -rn FLEET scripts/aws/lib.sh'
rbash allow 'cat scripts/aws/site.env.example'
rbash allow 'source scripts/aws/site.env.example'
rbash allow 'git fetch origin'
rfile allow Edit 'AGENTS.md'
rfile allow Edit 'scripts/aws/site.env.example'
rfile allow Write '.env.example'
rfile allow Edit 'member-operator/api/v1alpha1/member_types.go'
rfile allow Edit 'control-operator/internal/controller/etcdcluster_controller.go'
rfile allow Write "$REPO_ROOT/docs/adr/0051-example.md"
rfile allow Edit 'member-operator/config/rbac/member_viewer_role.yaml'

# blocked: site bindings and .env files (tool edits)
rfile block Edit 'scripts/aws/site.env'
rfile block Write "$REPO_ROOT/scripts/openshift/site.env"
rfile block MultiEdit 'scripts/aws/site.env'
rfile block Edit '.env'
rfile block Write '.env.local'
rfile block Edit 'member-operator/.env'

# blocked: generated files in each submodule
rfile block Edit 'member-operator/api/v1alpha1/zz_generated.deepcopy.go'
rfile block Edit 'member-operator/config/crd/bases/example_members.yaml'
rfile block Edit 'member-operator/config/rbac/role.yaml'
rfile block Edit 'member-operator/PROJECT'
rfile block Write "$REPO_ROOT/control-operator/api/v1alpha1/zz_generated.deepcopy.go"
rfile block Edit 'control-operator/config/crd/bases/example_etcdclusters.yaml'
rfile block Edit 'control-operator/config/rbac/role.yaml'
rfile block Edit 'control-operator/PROJECT'
rfile block Edit 'control-operator/vendor/modules.txt'
rfile block NotebookEdit 'member-operator/../control-operator/vendor/example/x.go'

# blocked in Bash: publishing and shell reads of a binding
rbash block 'git push'
rbash block 'git push origin HEAD'
rbash block 'git -C control-operator push'
rbash block 'git status && git push --force'
rbash block 'bash -c "git push origin HEAD"'
rbash block 'git commit -m "x" && git push'
rbash block 'cat scripts/aws/site.env'
rbash block 'head -n 3 scripts/openshift/site.env'
rbash block 'tail scripts/aws/site.env'
rbash block 'less scripts/aws/site.env'
rbash block 'source scripts/aws/site.env'
rbash block '. scripts/aws/site.env'
rbash block 'cat scripts/aws/site.env.example scripts/aws/site.env'
rbash block 'cat < scripts/aws/site.env'

# fail closed on malformed input
rcase block 'malformed input' 'not json'
rcase block 'non-object input' '[1]'

# stands down for a sop-control run (guard.sh owns it): even a blocked
# shape exits 0 when MCO_CONTROL_MODE is set
rcase allow 'stands down under MCO_CONTROL_MODE=build' \
  '{"tool_name":"Edit","tool_input":{"file_path":"scripts/aws/site.env"}}' MCO_CONTROL_MODE=build
rcase allow 'stands down under MCO_CONTROL_MODE=teardown' \
  '{"tool_name":"Bash","tool_input":{"command":"git push"}}' MCO_CONTROL_MODE=teardown

printf 'guard-test: %d/%d cases pass\n' "$pass" "$((pass + fail))"
[ "$fail" -eq 0 ] || exit 1

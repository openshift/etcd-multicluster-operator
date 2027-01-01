---
name: mco-rosa-create
description: "Create the fleet's ROSA HCP clusters (Phase 2) with scripts/openshift/create.sh: preflight (read-only — CLI, login, headroom, the live version pin, quota, machine-CIDR freedom, keep-set), account-roles (the fleet's HCP account roles), operator-roles (the managed OIDC config + both role prefixes), then create <mgmt|dp> — the VPC + bastion stacks from the fleet's own vendored templates, rosa create cluster --hosted-cp with an amd64 machine pool (D7, a compute choice — nothing is cordoned), polled to ready, the cluster-admin oc login and the run-state record the hydrate seam reads — each followed by live read-backs (IAM roles, OIDC config, stacks, the record, clusterversion and nodes). Teardown runs create.sh delete <role> (cluster, role-prefixed IAM, stacks, a report-only residual sweep) and reads back create.sh status."
---

# ROSA cluster creation (Phase 2: created clusters, ADR-0047)

Creates the ROSA HCP clusters Phase 2 hydrates — one per ROLE: `mgmt`
(the fleet's ROSA control plane, the mgmt-optional shape's external
control cluster) and `dp` (a ROSA data plane). Unlike Phase 1 (attach a
standing, Red Hat-managed cluster), this skill CREATES the cluster and
records its identifiers as RUN STATE (`$AWS_STATE_DIR/rosa/cluster-<role>.env`
plus the `cluster.env` hydration pointer that
`scripts/openshift/lib.sh`'s seam reads when the OpenShift site
binding's `ROSA_CLUSTER_ID` is empty) — never as the binding. A hosted
cluster REQUIRES a pre-configured VPC, so `create.sh create` builds
each cluster's VPC from the SAME vendored templates the fleet's network
layer uses (`aws/cfn/vpc.yaml` + `bastion.yaml` in NAT-instance mode):
one egress EIP per cluster — exactly the subject of the network
layer's `publicAccessCidrs` append. The machine pool is amd64 (D7): a
compute choice, no longer an operand gate (#71) — the operand is the
composed amd64+arm64 index and nothing is cordoned anywhere; an arm64
pool for created clusters is #63's call.

Every mutation is a `create.sh` verb. The control guard demands
`--region "$AWS_REGION"` on every `rosa` call, and in rosa 1.2.68 only
`whoami`, `create oidc-config`, `create cluster` and `verify quota`
carry it — so the read-backs use `rosa whoami`/`rosa verify quota`,
IAM, CloudFormation and `oc`, never `rosa list`/`describe`.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms the AWS four-field printf plus the
  rosa login; the control runner loads them via `CLAUDE_ENV_FILE`, a
  human operator sources them once in their own shell). This skill
  runs BEFORE any OpenShift cluster exists — there is no OpenShift
  site binding to confirm yet.
- The ROLE parameter, `mgmt` or `dp` — which cluster this run creates
  (the control runner forwards `ROLE` from the operator's environment;
  a human sets it in their shell). `create.sh create|delete` fail
  closed on any other value.
- Shape values: `ROSA_MGMT_CIDR`/`ROSA_DP_CIDR`,
  `ROSA_COMPUTE_MACHINE_TYPE` (m7i.xlarge, the amd64 compute pin D7),
  `ROSA_COMPUTE_REPLICAS` (3 — a multiple of the private-subnet
  count), `ROSA_CREATE_TIMEOUT`/`ROSA_DELETE_TIMEOUT` (45 minutes
  each), `VPC_AZ_COUNT`, `VPC_SUBNET_BITS`, the VPC endpoint toggles
  and `BASTION_INSTANCE_TYPE` (`scripts/openshift/params.env`,
  `scripts/aws/params.env`).
- State: writes `$AWS_STATE_DIR/rosa/version` (preflight's live pin),
  `$AWS_STATE_DIR/rosa/oidc.env` (the managed OIDC config id +
  issuer), `$AWS_STATE_DIR/rosa/cluster-<role>.env` + `cluster.env`
  (the seam's record) and `$AWS_STATE_DIR/rosa/<role>-admin-creds`
  (600, the puller-token precedent). Consumes none.

## Preconditions

Steps 1–2 (preflight) ARE the precondition gate: rosa CLI present, OCM
login live, quota read and rosa's own quota verdict, version pinned
live, machine CIDRs free of foreign VPCs, the keep-set enumerated. A
failed precondition stops the skill before the first create; a quota
or OCM-cluster limit is an owner escalation, never a workaround.

## Procedure

### Step 0: confirm the binding and the rosa login
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    rosa whoami --region "$AWS_REGION"
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the OCM user
Success: all four AWS fields are non-empty, the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and the rosa line prints a user name — the rosa CLI is logged in to OCM (the account roles, the OIDC config and the cluster are created through it)
On failure: stop — the binding is not loaded (under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` from the repository root), or rosa is not logged in (run `rosa login` and re-run this step)
Idempotent: yes (read-only)

### Step 1: preflight — CLI, login, headroom, the live version pin, quota, CIDR freedom, the keep-set
Command:
    scripts/openshift/create.sh preflight
Expect: on stderr `[create.sh] AWS identity: <arn> (<region>)`, `[create.sh] rosa CLI: <version>`, `rosa login ok: …`, `clusters visible to this OCM organization: <n> …`, `version pinned: <version> (read live, recorded in …/rosa/version)`, `VPCs in <region>: <used> of quota <q> …`, `VPC EIPs in <region>: <used> of quota <q> …`, `mgmt: machine CIDR <ROSA_MGMT_CIDR> is free`, `dp: machine CIDR <ROSA_DP_CIDR> is free`, `keep-set: foreign VPCs in <region> (never touched by any verb):` with one indented line per foreign VPC, then `preflight ok`
Success: the run ends `preflight ok` — report the cluster count and the two quota lines (each created cluster adds one VPC and one bastion EIP); Step 2 re-reads the pin and the quota verdict
On failure: stop — `FAIL: no rosa CLI on PATH` (install it), `rosa is not logged in`, `rosa verify quota reports insufficient quota` (owner escalation), `no hosted-cp version available` (re-pinning is an owner decision) or `CIDR … already used by <vpc> (a foreign VPC)` (the owner re-plans the address space) is reported, never worked around
Idempotent: yes (read-only; the version file is rewritten from the live list)

### Step 2: read back the version pin and rosa's quota verdict
Command:
    sed -n 's/^ROSA_VERSION=//p' "$AWS_STATE_DIR/rosa/version"
    rosa verify quota --region "$AWS_REGION"
Expect: one version line (e.g. `4.x.y`); `rosa verify quota` then completes — rosa CLI 1.2.x prints nothing on success, and insufficient quota fails non-zero with rosa's quota message
Success: the pin is non-empty — READ from `rosa list versions --hosted-cp` (the DEFAULT row, else the newest), never assumed — and the command block exits 0 (the silent rc=0 IS rosa's quota-ok verdict)
On failure: stop — report the empty pin or rosa's quota message
Idempotent: yes (read-only)

### Step 3: create the fleet's rosa account roles
Command:
    scripts/openshift/create.sh account-roles
Expect: on stderr `[create.sh] account roles under prefix <fleet> already exist`, or rosa's role-creation output then `account roles created (prefix <fleet>, hosted-cp policies)`; last `account roles verified: <fleet>-{Installer,Support,ControlPlane,Worker}-Role` (the log's name list predates HCP — Step 4 reads the three real names)
Success: the run ends with the `verified` line and no `FAIL:` line; Step 4 reads the roles back from IAM
On failure: stop — `FAIL: account role <fleet>-HCP-ROSA-<x> is missing` means a partial or foreign set under the prefix: never adopted, report it
Idempotent: yes (an existing prefix is verified and reused)

### Step 4: read back the three HCP account roles by lookup
Command:
    for r in Installer Support Worker; do
      aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-HCP-ROSA-$r-Role" --query 'Role.Arn' --output text
    done
Expect: three ARNs `arn:aws:iam::<account>:role/…<fleet>-HCP-ROSA-<Installer|Support|Worker>-Role`
Success: all three resolve — `rosa create account-roles --hosted-cp` names them `<prefix>-HCP-ROSA-*` and creates no ControlPlane role (HCP's control plane is Red Hat-managed; found live 2026-11-27). The prefix is `$FLEET`, so repeated fleets in one account never collide; `create.sh` resolves these ARNs by the same LOOKUP, never by string composition
On failure: stop — report the missing role
Idempotent: yes (read-only)

### Step 5: create the managed OIDC config and the operator roles
Command:
    scripts/openshift/create.sh operator-roles
Expect: on stderr `[create.sh] oidc config <id> already recorded (issuer <url>)` or `managed oidc config <id> created (issuer <url>) — shared by every fleet cluster`, then for each of `mgmt` and `dp` `<role>: operator roles created (prefix <fleet>-rosa-<role>)` (or `… already exist`)
Success: the run ends with the `dp:` operator-roles line and no `FAIL:` line; Step 6 reads the config and both prefixes back
On failure: stop — `FAIL: cannot resolve the installer role ARN` means Step 3 did not complete; otherwise report rosa's error verbatim
Idempotent: yes (a recorded config and an existing prefix are reused)

### Step 6: read back the OIDC config record and both operator-role prefixes
Command:
    sed -n 's/^ROSA_OIDC_[A-Z_]*=//p' "$AWS_STATE_DIR/rosa/oidc.env"
    for r in mgmt dp; do
      printf '%s: %s\n' "$r" "$(aws iam list-roles --profile "$AWS_PROFILE" --region "$AWS_REGION" --query "length(Roles[?starts_with(RoleName,'$FLEET-rosa-$r')])" --output text)"
    done
Expect: the OIDC config id, then its issuer URL (`https://…`), then `mgmt: <n>` and `dp: <n>`
Success: both oidc.env fields are non-empty and both counts are non-zero — one managed OIDC config shared by the fleet's clusters (the standing cluster's D3 shape), one `$FLEET`-composed operator-role prefix per role
On failure: stop — report the empty field or the zero prefix
Idempotent: yes (read-only)

### Step 7: create the role's VPC, bastion and hosted cluster, wait for ready, log in and record it
Command:
    scripts/openshift/create.sh create "$ROLE"
Expect: on stderr `[create.sh] <role>: deploying <fleet>-rosa-<role>-vpc (<cidr>)`, `<role>: deploying <fleet>-rosa-<role>-bastion (NAT instance for rtb-…)`, then `<role>: creating cluster <fleet>-rosa-<role> (<version>, m7i.xlarge x3)` + `… created (provisioning started)` (or `… already ready — converging the state record`, or `… is <state> — waiting for it`), `<role>: cluster <name> ready`, `<role>: node SG sg-…`, `<role>: oc context <ctx> (cluster-admin)`, `<role>: state recorded (…/cluster-<role>.env; hydration pointer …/cluster.env)`, last `<role>: cluster <name> ready — hydrate with the layer sequence (mco-rosa-hydrate)`. LONG: a hosted install runs ~30–40 minutes (the verb polls to a 45-minute budget, then allows the admin login up to 10 more) — give this call the 60-minute timeout
Success: the run ends with the `ready — hydrate` line; Steps 8–9 prove the stacks, the record and the live cluster by independent read-backs
On failure: if the call times out or the session drops, re-run this step — the verb resumes (idempotent by cluster name: a live cluster is waited for, a ready one only re-recorded, the cached admin creds reused). `FAIL: unknown role` → stop (ROLE unset or not mgmt|dp). `FAIL: <role>: cluster <name> is in state error` or `… not ready after 2700s` → escalate: `SOP-ESCALATE: <fleet>-rosa-<role> install failed or overran — report its state and rosa logs install; never delete-and-recreate`. A stack `ROLLBACK_*` → stop and report the stack events; never delete the stack yourself
Idempotent: yes (stacks deploy with --no-fail-on-empty-changeset; the cluster is created only when absent)

### Step 8: read back the role's two stacks and its status row
Command:
    scripts/openshift/create.sh status
    aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0],Tags[?Key=='eqo:fleet'].Value | [0]]" --output text
    aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-bastion" --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='BastionPublicIp'].OutputValue | [0],Tags[?Key=='eqo:fleet'].Value | [0]]" --output text
Expect: the status table (`ROLE VPC VPC-STACK BASTION-STACK CLUSTER RECORD`, one row per role, then the hydration-pointer and pin lines on stderr), then `CREATE_COMPLETE vpc-… <fleet>` (or `UPDATE_COMPLETE`), then `CREATE_COMPLETE <public-ip> <fleet>`
Success: the role's row reads `CLUSTER ready` and `recorded`; both stacks are COMPLETE and tagged `eqo:fleet=$FLEET`; the VPC has its `vpc-` id and the bastion its ONE stable egress IP — what the network layer's `publicAccessCidrs` append allowlists (the record's `ROSA_BASTION_EIP`)
On failure: stop — report the stack status; never delete or retry a stack yourself
Idempotent: yes (read-only)

### Step 9: read back the record and the live cluster
Command:
    rec="$AWS_STATE_DIR/rosa/cluster-$ROLE.env"
    for v in ROSA_CLUSTER_ID ROSA_CLUSTER_NAME ROSA_ROLE ROSA_CONTEXT ROSA_API ROSA_INFRA_ID ROSA_VPC ROSA_NODE_SG ROSA_BASTION_EIP ROSA_OIDC_ISSUER ROSA_VERSION; do printf '%s=%s\n' "$v" "$(sed -n "s/^$v=//p" "$rec")"; done
    printf 'pointer role: %s\n' "$(sed -n 's/^ROSA_ROLE=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    ctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$rec")"
    oc --kubeconfig "$HOME/.kube/config" --context "$ctx" whoami
    oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get clusterversion version -o jsonpath='{.status.desired.version}{"\n"}'
    out=""
    for _ in $(seq 1 20); do
      out="$(oc --kubeconfig "$HOME/.kube/config" --context "$ctx" get nodes -o jsonpath='{range .items[*]}{.metadata.labels.node\.kubernetes\.io/instance-type} {.status.nodeInfo.architecture}{"\n"}{end}')"
      [ "$(printf '%s' "$out" | grep -c . || true)" -ge 3 ] && break
      sleep 30
    done
    printf '%s\n' "$out"
Expect: eleven `ROSA_<FIELD>=<value>` lines, `pointer role: <role>`, the cluster-admin user name, the cluster version, then three `m7i.xlarge amd64` lines (HCP machine-pool nodes register minutes after rosa reports the cluster ready; the loop waits up to 10 minutes for the pool and exits as soon as it is complete)
Success: EVERY record field is non-empty and `ROSA_ROLE`/the pointer name `$ROLE`; the recorded context answers as the break-glass cluster-admin (credentials cached 600 at `$AWS_STATE_DIR/rosa/$ROLE-admin-creds`); the live version equals `ROSA_VERSION` (Step 2's pin); and the compute is the D7 amd64 pool, three m7i.xlarge workers over the VPC's three private subnets. HCP quirks the verb already handles: no `Infra ID` field (derived from the API URL's first label), the node SG named `<cluster-id>-default-sg` and the worker tag keyed by the cluster id
On failure: stop — an empty field or a non-answering context is a record defect: re-run Step 7 (it re-records a ready cluster); a login that never activated within the verb's 600 s window is an environment blip — re-run Step 7; fewer than three node lines after the 10-minute wait is a provisioning problem, not a retry — report `rosa describe machinepool` output for the cluster
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

Deletes exactly the role's objects: the cluster, ITS operator-role
prefix, the two stacks (bastion first — it owns the NAT routes), and —
only when no `$FLEET-rosa-*` cluster remains — the shared account roles
and the managed OIDC config. The residual sweep the verb prints is
report-only. Run `mco-rosa-teardown` first: a created cluster's VPC
cannot delete under a live TGW attachment.

### Step 10: delete the role's cluster, IAM and stacks
Command:
    scripts/openshift/create.sh delete "$ROLE"
Expect: rosa's uninstall watch, then on stderr `[create.sh] <role>: cluster <name> deleted` (or `… already absent`), `<role>: operator roles under <fleet>-rosa-<role> deleted` (or `no operator roles …`), `<role>: deleting <fleet>-rosa-<role>-bastion`, `<role>: deleting <fleet>-rosa-<role>-vpc`, the residual-sweep lines (or `<role>: VPC stack gone — no residuals reachable`), the shared-IAM line (`a <fleet>-rosa-* cluster still stands — account roles and the oidc config stay`, the account-role and oidc-config deletions, or `no fleet cluster remains and the shared IAM is already gone (…) — nothing shared to delete` on a resume), then `<role>: delete done`. LONG: the uninstall runs about as long as the install (45-minute budget) plus the stack deletes — give this call the 60-minute timeout
Success: the run ends `delete done`; Step 11 reads the role's row and record back
On failure: if the call times out, re-run this step — the verb resumes (an absent cluster, roles or stacks are skipped). `FAIL: <role>: a stack did not delete cleanly` → escalate: `SOP-ESCALATE: <fleet>-rosa-<role> stack delete blocked — the residual sweep above lists the cluster-owned residuals for the owner`. A cluster not gone within its budget → stop and report its state
Idempotent: yes (absent objects are skipped)

### Step 11: read back the role's footprint (gone)
Command:
    scripts/openshift/create.sh status
    aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo NONE
    aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-bastion" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo NONE
    if [ -f "$AWS_STATE_DIR/rosa/cluster-$ROLE.env" ]; then echo "RECORD-PRESENT"; else echo "record gone"; fi
Expect: the status table (`ROLE VPC VPC-STACK BASTION-STACK CLUSTER RECORD`, one row per role), then `NONE` (or `DELETE_COMPLETE`) twice, then `record gone`
Success: the role's row reads `CLUSTER absent`, stack columns `NONE` or `deleted`, record `-`; both stacks read `NONE`/`DELETE_COMPLETE`; the record is gone (and the hydration pointer, when it pointed at this role) — only `$FLEET`-prefixed IAM was touched, never a pattern delete
On failure: stop — report the row
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after Step 9 (or Step 11 in
teardown mode):

- Step 0: `rosa whoami` names the OCM user.
- Step 2: `$AWS_STATE_DIR/rosa/version` holds the live-read pin; the
  quota read-back exits 0 (rosa 1.2.x is silent on success).
- Step 4: the three `$FLEET-HCP-ROSA-*` account roles resolve in IAM
  (`--controlplane-iam-role-arn` is never passed: classic-only, and
  HCP has no customer ControlPlane role).
- Step 6: `$AWS_STATE_DIR/rosa/oidc.env` holds the config id and
  issuer; both operator-role prefixes count non-zero.
- Step 8: both stacks `CREATE_COMPLETE`/`UPDATE_COMPLETE` with their
  outputs and the `eqo:fleet` tag.
- Step 9: every record field non-empty; the recorded context answers
  `oc whoami`; clusterversion equals the pin; three amd64 m7i.xlarge
  workers. `scripts/openshift/create.sh status` shows the role's row
  `CLUSTER ready` with `recorded`.
- After teardown (Step 11): the role's row reads `absent` with stack
  columns `NONE` or `deleted`, and the record is gone.

## Failure taxonomy

- **product defect** — n/a at this layer (nothing of the system under
  test runs on a fresh cluster yet).
- **harness-shape defect** — a machine CIDR occupied by a foreign VPC
  (the owner re-plans the address space, never overlaps it); a
  FOREIGN or partial IAM set under the fleet's prefix (stop, never
  adopt); a read-back that disagrees with what `create.sh` logged.
  Stop; report the step and the value.
- **flake** — OCM/API transients during creation. Re-run the verb
  step once (every verb is idempotent by name), then stop.
- **environment blip** — expired AWS credentials or rosa login
  (Step 0); an OCM cluster limit (owner escalation — report Step 1's
  count); an unavailable version (re-pinning is an owner decision); an
  install that errors or overruns the 45-minute budget (report the
  state and `rosa logs install` — never delete-and-recreate as a
  workaround); quota limits (owner escalation — report Step 1's quota
  lines).

The executor may fix nothing outside this skill's blast radius; the
created cluster, its VPC and its IAM are report-then-escalate on any
failure the idempotent re-run does not clear.

## Blast radius

- Creates: ONE CFN VPC stack + ONE CFN bastion stack per role
  (`$FLEET-rosa-<role>-vpc`/`-bastion`, tagged `eqo:fleet=$FLEET` and
  `eqo:openshift=dp0-rosa`), ONE hosted cluster per role
  (`$FLEET-rosa-<role>`) with its Red Hat-managed control plane, the
  fleet's three `$FLEET-HCP-ROSA-*` account roles (shared), ONE managed
  OIDC config (shared), one operator-role set per `$FLEET-rosa-<role>`
  prefix (both prefixes on the first `operator-roles` run), the
  break-glass cluster-admin user, and the state files under
  `$AWS_STATE_DIR/rosa/`.
- Never touches: any VPC, stack, cluster, role or OIDC config outside
  the `$FLEET`-composed names above; the standing, Red Hat-managed
  cluster and its `rosa-vpc`/`bastion` CFN stacks; the keep-set
  Step 1 enumerates (foreign VPCs are reported, never touched); the
  fleet's own EKS clusters, stacks and TGW.
- Teardown deletes exactly the role's cluster, ITS operator-role
  prefix, its two stacks — plus the shared account roles and OIDC
  config only when no `$FLEET-rosa-*` cluster remains. Never a
  pattern delete; cluster-owned residuals (SGs, private zones) are
  swept and REPORTED for the owner, never deleted by a verb.

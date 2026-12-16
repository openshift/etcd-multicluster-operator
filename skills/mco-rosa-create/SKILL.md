---
name: mco-rosa-create
description: "Create the fleet's ROSA HCP clusters with the rosa CLI (Phase 2): read-only preflight (CLI, login, headroom, live version pin, quota, CIDR freedom, keep-set), the fleet account roles, the managed OIDC config + operator roles, then per role (mgmt|dp) the VPC + bastion stacks from the fleet's own vendored templates and rosa create cluster --hosted-cp with an amd64 machine pool (D7, a compute choice — nothing is cordoned), polled to ready, the cluster-admin oc login and the run-state record the hydrate seam reads. Delete (cluster, role-prefixed IAM, the stacks, a report-only residual sweep) is the teardown procedure. CI equivalent: scripts/openshift/create.sh."
---

# ROSA cluster creation (Phase 2: created clusters, ADR-0047)

Creates the ROSA HCP clusters Phase 2 hydrates — one per ROLE:
`mgmt` (the fleet's ROSA control plane, the mgmt-optional shape's
external control cluster) and `dp` (a ROSA data plane). Unlike Phase 1
(attach a standing, Red Hat-managed cluster), this skill CREATES the
cluster and then records its identifiers as RUN STATE
(`$AWS_STATE_DIR/rosa/cluster-<role>.env` plus the `cluster.env`
hydration pointer `scripts/openshift/lib.sh`'s seam reads when the
OpenShift site binding's `ROSA_CLUSTER_ID` is empty) — never as the
binding. A hosted cluster REQUIRES a pre-configured VPC (rosa 1.2.68's
own validation rejects `rosa create cluster --hosted-cp` without
`--subnet-ids`), so each cluster's VPC comes from the SAME vendored
templates the fleet's own network layer uses (`aws/cfn/vpc.yaml` +
`bastion.yaml` in NAT-instance mode): one egress EIP per cluster —
exactly the subject of the network layer's `publicAccessCidrs` append.
The machine pool is amd64 (D7): a compute choice, no longer an operand
gate (#71) — the operand is the composed amd64+arm64 index and nothing
is cordoned anywhere; an arm64 pool for created clusters is #63's call.

**Where raw commands end and the script begins.** Every mutating step
below is a RAW `aws`/`rosa` command wherever the control guard allows
it. The guard demands `--region "$AWS_REGION"` on every `rosa`
invocation, and in rosa 1.2.68 only `whoami`, `create oidc-config`,
`create cluster` and `verify quota` carry that flag — `account-roles`,
`operator-roles`, `list`, `describe`, `admin` and the delete verbs take
no `--region` at all (they run under the binding's exported
`AWS_REGION`). Those steps therefore invoke
`scripts/openshift/create.sh <verb>`, whose CI-equivalent line names
the exact rosa command it runs; the raw form is quoted there, not in
the Command block, so the control model can execute every step as
written.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms the AWS four-field printf plus the
  rosa login; the control runner loads them via `CLAUDE_ENV_FILE`, a
  human operator sources them once in their own shell). This skill
  runs BEFORE any OpenShift cluster exists — there is no OpenShift
  site binding to confirm yet.
- The ROLE parameter, `mgmt` or `dp` — which cluster this run creates.
  Set `ROLE=mgmt` (or `ROLE=dp`) in the shell that runs the steps;
  every step re-reads `$ROLE` and fails closed when it is neither.
- Shape values it relies on: `ROSA_MGMT_CIDR`/`ROSA_DP_CIDR`,
  `ROSA_COMPUTE_MACHINE_TYPE` (m7i.xlarge, the amd64 compute pin D7),
  `ROSA_COMPUTE_REPLICAS` (3 — a multiple of the private-subnet
  count), `VPC_AZ_COUNT`, `VPC_SUBNET_BITS`,
  `VPC_ENABLE_SSM_ENDPOINTS`, `VPC_ENABLE_ECR_ENDPOINTS`,
  `BASTION_INSTANCE_TYPE`, all from the checked-in shapes
  (`scripts/openshift/params.env`, `scripts/aws/params.env`).
- State: writes `$AWS_STATE_DIR/rosa/version` (preflight's live pin),
  `$AWS_STATE_DIR/rosa/oidc.env` (the managed OIDC config id + issuer),
  `$AWS_STATE_DIR/rosa/cluster-<role>.env` + `cluster.env` (the seam's
  record) and `$AWS_STATE_DIR/rosa/<role>-admin-creds` (600, the
  puller-token precedent). Consumes none.

## Preconditions

The preflight step group inside Procedure (Steps 1–4) IS the
precondition gate: rosa CLI present, OCM login live, quota read,
version pinned live, machine CIDRs free, the keep-set enumerated. A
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
CI equivalent: `scripts/openshift/create.sh preflight` (its rosa version + whoami checks)

### Step 1: prove the rosa CLI
Command:
    rosa version
Expect: one line naming the CLI version, e.g. a `1.2.x` line
Success: a version line prints — the CLI is on PATH; the flags this skill uses are grounded in 1.2.68's own flag inventory, so a much older CLI is a stop, not a retry
On failure: stop — install the rosa CLI and re-run this step
Idempotent: yes (read-only, no account)
CI equivalent: `scripts/openshift/create.sh preflight` (its version check)

### Step 2: read the VPC/EIP quota for the machine CIDR's needs (report only)
Command:
    echo "VPCs: $(aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'length(Vpcs)' --output text) of $(aws service-quotas get-service-quota --profile "$AWS_PROFILE" --region "$AWS_REGION" --service-code vpc --quota-code L-F678F1CE --query 'Quota.Value' --output text)"
    echo "VPC EIPs: $(aws ec2 describe-addresses --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'length(Addresses)' --output text) of $(aws service-quotas get-service-quota --profile "$AWS_PROFILE" --region "$AWS_REGION" --service-code ec2 --quota-code L-0263D0A3 --query 'Quota.Value' --output text)"
Expect: two lines, each `<kind>: <used> of <quota>`
Success: both quotas read — each created cluster adds one VPC and one bastion EIP; a limit is an owner escalation, never a workaround (report the two lines)
On failure: stop — a quota read failure means the credentials or service-quotas access are broken; report the error
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/create.sh preflight` (its quota reads)

### Step 3: preflight — headroom, the live version pin, CIDR freedom, the keep-set
Command:
    bash scripts/openshift/create.sh preflight
Expect: the script's log lines: the rosa CLI version, the login, the cluster count, `version pinned: <version> (read live, ...)`, the two quota lines, `mgmt: machine CIDR ... is free` and `dp: ...`, the keep-set's foreign-VPC list, then `preflight ok`
Success: the run ends `preflight ok` AND `$AWS_STATE_DIR/rosa/version` records a non-empty `ROSA_VERSION=<version>` — the pin was READ from `rosa list versions --hosted-cp` (the DEFAULT row, else the newest), never assumed; re-read it with `sed -n 's/^ROSA_VERSION=//p' "$AWS_STATE_DIR/rosa/version"`
On failure: stop — an insufficient quota (rosa verify quota's verdict), an unavailable version (re-pinning is an owner decision) or an occupied machine CIDR (the owner re-plans the address space) is reported, never worked around
Idempotent: yes (read-only)
CI equivalent: this step IS the CI verb

### Step 4: create the fleet's rosa account roles (idempotent)
Command:
    bash scripts/openshift/create.sh account-roles
Expect: either `account roles under prefix $FLEET already exist` or rosa's role-creation output ending `account roles created (prefix $FLEET, hosted-cp policies)`, then `account roles verified: $FLEET-{Installer,Support,ControlPlane,Worker}-Role`
Success: re-read one role back — `aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-HCP-ROSA-Installer-Role" --query 'Role.RoleName' --output text` prints the name — the THREE `$FLEET-HCP-ROSA-*` roles exist (Installer, Support, Worker: `rosa create account-roles --hosted-cp` names them `<prefix>-HCP-ROSA-*` and creates no ControlPlane role — HCP's control plane is Red Hat-managed; found live 2026-11-27. The prefix from `$FLEET`, so repeated fleets in one account never collide; a FOREIGN pre-existing set under the prefix is a stop, never adopted)
On failure: stop — report the rosa error; the raw form is `rosa create account-roles --mode auto --prefix "$FLEET" --hosted-cp --yes` (no `--region` flag exists on this verb — it runs under the binding's exported AWS_REGION)
Idempotent: yes (an existing prefix is verified and reused)
CI equivalent: `scripts/openshift/create.sh account-roles` (running `rosa create account-roles --mode auto --prefix "$FLEET" --hosted-cp --yes`)

### Step 5: create the managed OIDC config and the operator roles (idempotent)
Command:
    bash scripts/openshift/create.sh operator-roles
Expect: either `oidc config <id> already recorded` or `managed oidc config <id> created (issuer <issuer-url>) — shared by every fleet cluster`, then per role `mgmt: operator roles ... created` (or `already exist`) and the same for `dp`
Success: `$AWS_STATE_DIR/rosa/oidc.env` records both fields (re-read with `sed -n 's/^ROSA_OIDC_CONFIG_ID=//p' "$AWS_STATE_DIR/rosa/oidc.env"`), and the raw IAM read-back answers non-zero — `aws iam list-roles --profile "$AWS_PROFILE" --region "$AWS_REGION" --query "Roles[?starts_with(RoleName,'$FLEET-rosa-$ROLE')] | length(@)" --output text` — the managed OIDC config matches the standing cluster's D3 shape, and the role's operator-role prefix is `$FLEET`-composed so repeated fleets never collide
On failure: stop — report the rosa error; the raw forms are `rosa create oidc-config --managed --mode auto --yes --region "$AWS_REGION" -o json` and `rosa create operator-roles --mode auto --prefix "$FLEET-rosa-$ROLE" --hosted-cp --oidc-config-id <id> --role-arn "$INSTALLER_ROLE_ARN" --yes (resolve the account installer role ARN by LOOKUP — `aws iam get-role <FLEET>-HCP-ROSA-Installer-Role --query Role.Arn` — never compose it by string: a hand-composed ARN put the resource separator wrong and rosa rejected it with ERR invalid ARN: arn: not enough sections, found live 2026-11-27)` (the operator-roles verb carries no `--region` flag; --role-arn — the ACCOUNT installer role — is MANDATORY in rosa 1.2.68's prefix flow, found live 2026-11-27: ERR role-arn is mandatory for prefix param flow)
Idempotent: yes (a recorded config and an existing prefix are reused)
CI equivalent: `scripts/openshift/create.sh operator-roles`

### Step 6: deploy the role's VPC stack (the fleet's own template)
Command:
    case "$ROLE" in
      mgmt) cidr="10.10.0.0/16" ;;
      dp)   cidr="10.11.0.0/16" ;;
      *) echo "ROLE must be mgmt or dp" >&2; exit 1 ;;
    esac
    aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --no-fail-on-empty-changeset \
      --template-file aws/cfn/vpc.yaml --stack-name "$FLEET-rosa-$ROLE-vpc" \
      --tags "eqo:fleet=$FLEET" "eqo:openshift=dp0-rosa" \
      --parameter-overrides \
        "VpcCidr=$cidr" \
        "AvailabilityZoneCount=$VPC_AZ_COUNT" \
        "SubnetBits=$VPC_SUBNET_BITS" \
        EnableNatGateways=false EnableS3Endpoint=true \
        "EnableSsmEndpoints=$VPC_ENABLE_SSM_ENDPOINTS" \
        "EnableEcrEndpoints=$VPC_ENABLE_ECR_ENDPOINTS"
Expect: `Successfully created/updated stack` (first run, a few minutes) or `No changes to deploy` (re-run)
Success: the stack `$FLEET-rosa-$ROLE-vpc` is COMPLETE with a `vpc-` id — re-read it with `aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query "Stacks[0].[StackStatus,Outputs[?OutputKey=='VpcId'].OutputValue | [0]]" --output text`
On failure: stop — a failed deploy leaves the stack in `ROLLBACK_*`; report the stack events, do NOT delete or retry the stack yourself; a CIDR-clash failure means a foreign VPC owns the /16 — the owner re-plans the address space
Idempotent: yes (`--no-fail-on-empty-changeset`)
CI equivalent: `scripts/openshift/create.sh create $ROLE` (its VPC half — the same parameters)

### Step 7: deploy the role's bastion stack (NAT instance, one EIP)
Command:
    vpc_id="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" --output text)"
    pub="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query "Stacks[0].Outputs[?OutputKey=='PublicSubnetIds'].OutputValue" --output text | cut -d, -f1)"
    rtbs="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query "Stacks[0].Outputs[?OutputKey=='PrivateRouteTableIds'].OutputValue" --output text | tr ',' '\n' | sed 's/^.*=//' | paste -sd, -)"
    aws cloudformation deploy --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --no-fail-on-empty-changeset \
      --template-file aws/cfn/bastion.yaml --stack-name "$FLEET-rosa-$ROLE-bastion" \
      --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND \
      --tags "eqo:fleet=$FLEET" "eqo:openshift=dp0-rosa" \
      --parameter-overrides \
        "Name=$FLEET-rosa-$ROLE-bastion" \
        "InstanceType=$BASTION_INSTANCE_TYPE" \
        "VpcId=$vpc_id" "PublicSubnet=$pub" \
        EnableNat=true "VpcCidr=$(aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --vpc-ids "$vpc_id" --query 'Vpcs[0].CidrBlock' --output text)" \
        "PrivateRouteTableIds=$rtbs"
Expect: `Successfully created/updated stack` (or `No changes to deploy`)
Success: the stack's `BastionPublicIp` output is a stable public IP — re-read it with `aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-bastion" --query "Stacks[0].Outputs[?OutputKey=='BastionPublicIp'].OutputValue" --output text` — this ONE egress IP is what the network layer's `publicAccessCidrs` append will allowlist (the layer's `ROSA_BASTION_EIP`)
On failure: stop — report the stack events; do NOT delete or retry the stack yourself
Idempotent: yes (`--no-fail-on-empty-changeset`)
CI equivalent: `scripts/openshift/create.sh create $ROLE` (its bastion half)

### Step 8: create the hosted cluster
Command:
    case "$ROLE" in
      mgmt) cidr="10.10.0.0/16" ;;
      dp)   cidr="10.11.0.0/16" ;;
      *) echo "ROLE must be mgmt or dp" >&2; exit 1 ;;
    esac
    version="$(sed -n 's/^ROSA_VERSION=//p' "$AWS_STATE_DIR/rosa/version")"
    oidc="$(sed -n 's/^ROSA_OIDC_CONFIG_ID=//p' "$AWS_STATE_DIR/rosa/oidc.env")"
    pub="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query "Stacks[0].Outputs[?OutputKey=='PublicSubnetIds'].OutputValue" --output text)"
    priv="$(aws cloudformation describe-stacks --profile "$AWS_PROFILE" --region "$AWS_REGION" --stack-name "$FLEET-rosa-$ROLE-vpc" --query "Stacks[0].Outputs[?OutputKey=='PrivateSubnetIds'].OutputValue" --output text)"
    INSTALLER_ROLE_ARN="$(aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-HCP-ROSA-Installer-Role" --query Role.Arn --output text)"
    SUPPORT_ROLE_ARN="$(aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-HCP-ROSA-Support-Role" --query Role.Arn --output text)"
    WORKER_ROLE_ARN="$(aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-HCP-ROSA-Worker-Role" --query Role.Arn --output text)"
    if rosa describe cluster --cluster "$FLEET-rosa-$ROLE" --region "$AWS_REGION" >/dev/null 2>&1; then
      rosa describe cluster --cluster "$FLEET-rosa-$ROLE" --region "$AWS_REGION"
    else
      rosa create cluster --hosted-cp \
        --cluster-name "$FLEET-rosa-$ROLE" \
        --region "$AWS_REGION" \
        --version "$version" \
        --machine-cidr "$cidr" \
        --compute-machine-type "m7i.xlarge" \
        --replicas 3 \
        --subnet-ids "$pub,$priv" \
        --operator-roles-prefix "$FLEET-rosa-$ROLE" \
        --oidc-config-id "$oidc" \
        --role-arn "$INSTALLER_ROLE_ARN" \
        --support-role-arn "$SUPPORT_ROLE_ARN" \
        --worker-iam-role-arn "$WORKER_ROLE_ARN" \
        --mode auto --yes
    fi
Expect: either `Cluster '$FLEET-rosa-$ROLE' has been created.` followed by the CLI's initial cluster description, or (on an idempotent re-run) the existing cluster description (`State:` is `waiting`, `validating`, `pending`, `installing`, or `ready`; `API URL:` may still be empty until the hosted control plane finishes provisioning in Step 9)
Success: the printed description names `$FLEET-rosa-$ROLE`, a non-empty `ID`, `OpenShift Version` equal to the pinned `$version`, and a non-`error` live state (`waiting`, `validating`, `pending`, `installing`, or `ready` — `API URL` on `openshiftapps.com` populates during Step 9's install wait, not at creation return). The amd64 machine pool (D7, m7i.xlarge x3 over the VPC's three private subnets) and the public endpoint are the created shape; the hosted control plane is multi-AZ by construction (rosa 1.2.68 deprecates `--multi-az` for hosted clusters)
On failure: stop — report the rosa error verbatim (an OCM cluster limit is an owner escalation; a version-unavailable error means re-pinning is an owner decision; do not delete and retry)
Idempotent: yes (an existing cluster prints its live description and proceeds to Step 9's wait; a fresh name creates with the three `$FLEET-HCP-ROSA-*` account-role ARNs resolved by IAM lookup)
CI equivalent: `scripts/openshift/create.sh create $ROLE` (its cluster half — the same flags)

### Step 9: wait for ready, log in, and record the state (the seam's input)
Command:
    bash scripts/openshift/create.sh create "$ROLE"
Expect: per the script's logs: `cluster ... already ready` or the install wait (~30-40 minutes, budgeted 45), then the node-SG line, the oc context line, and `state recorded (.../cluster-$ROLE.env; hydration pointer .../cluster.env)`
Success: EVERY field of `$AWS_STATE_DIR/rosa/cluster.env` is non-empty (HCP has NO `Infra ID` field in rosa describe — text or JSON — found live 2026-11-27; the infra name is DERIVED from the API URL's first label, `api.<infra>.<domain>`, which HCP worker names carry too: `<infra>-workers-*`. Likewise the node SG is named `<cluster-id>-default-sg` on HCP, not `<infra>-default-sg`, and the worker tag key is `kubernetes.io/cluster/<cluster-id>`, not the infra name — the derivations try both shapes) — re-read them with `for v in ROSA_CLUSTER_ID ROSA_CONTEXT ROSA_API ROSA_INFRA_ID ROSA_VPC ROSA_NODE_SG ROSA_BASTION_EIP ROSA_OIDC_ISSUER; do printf '%s=%s\n' "$v" "$(sed -n "s/^$v=//p" "$AWS_STATE_DIR/rosa/cluster.env")"; done` — and the recorded oc context answers: `oc --kubeconfig "$HOME/.kube/config" --context "$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")" whoami` prints a user name (the break-glass cluster-admin; its credentials are cached 600 at `$AWS_STATE_DIR/rosa/$ROLE-admin-creds`, the puller-token precedent)
On failure: stop — an install that errors or exceeds the budget is reported with its state, never delete-and-recreated as a workaround; a login that never activates within its 600s retry window is an environment blip (re-run this step — it is idempotent and re-uses the cached credentials)
Idempotent: yes (an existing cluster in any live state is converged — waited for, never duplicated; a ready cluster only re-records)
CI equivalent: this step IS the CI verb's second half

### Teardown (run ONLY with --mode teardown)

Deletes exactly the role's objects: the cluster, ITS operator-role
prefix, the two stacks, and — only when no `$FLEET-rosa-*` cluster
remains — the shared account roles and the managed OIDC config. The
raw verbs (`rosa delete cluster|operator-roles|account-roles|oidc-config`)
carry no `--region` flag in rosa 1.2.68, so the step rides the script;
the residual sweep it prints is report-only.

### Step 10: delete the role's cluster, IAM and stacks
Command:
    bash scripts/openshift/create.sh delete "$ROLE"
Expect: the uninstall watch (a similar span to the install), then per the script's logs: the operator-role deletion, the two stack deletions, the residual sweep lines (or `VPC stack gone — no residuals reachable`), the shared-IAM decision line, and `delete done`
Success: `bash scripts/openshift/create.sh status` shows the role's row with `CLUSTER absent` and its stack columns `NONE` or `deleted` (CloudFormation keeps deleted stacks visible as `DELETE_COMPLETE` for a while — the script normalizes it), and the state record `$AWS_STATE_DIR/rosa/cluster-$ROLE.env` is gone (the hydration pointer too, when it pointed at this role) — only `$FLEET`-prefixed IAM was touched, never a pattern delete; cluster-owned residuals the sweep lists are the owner's to clear, never a verb's
On failure: stop — a cluster that will not delete within its budget is reported with its state; a stack that did not delete cleanly is reported with the sweep (the owner clears the HyperShift residuals blocking it)
Idempotent: yes (an absent cluster, roles or stacks are skipped)
CI equivalent: this step IS the CI verb

## Verification

The converged end state, re-queried after Step 9 (or after Step 10 in
teardown mode):

- Step 0/1: the binding answers and `rosa whoami` names the OCM user.
- Step 3: `$AWS_STATE_DIR/rosa/version` holds the live-read pin.
- Steps 4–5: `$FLEET-HCP-ROSA-Installer-Role` resolves in IAM (its ARN, plus Support/Worker, resolved BY LOOKUP — `aws iam get-role --query Role.Arn` — never string-composed; `--controlplane-iam-role-arn` is NEVER passed: classic-instances-only, and HCP has no customer ControlPlane role — found live 2026-11-27 when `rosa create cluster` failed NoSuchEntity on the classic `$FLEET-Installer-Role` name); the role's
  operator-role prefix answers a non-zero `iam list-roles` count;
  `$AWS_STATE_DIR/rosa/oidc.env` holds the config id.
- Steps 6–7: both stacks read `CREATE_COMPLETE`/`UPDATE_COMPLETE` with
  their outputs (`VpcId`, subnet IDs, `BastionPublicIp`).
- Step 9: `bash scripts/openshift/create.sh status` shows the role's
  row `CLUSTER ready` with `record` set; every field of
  `$AWS_STATE_DIR/rosa/cluster.env` is non-empty; the recorded oc
  context answers `oc whoami`.
- After teardown: the role's row reads `absent` with stack columns
  `NONE` or `deleted`, and the record is gone.

`scripts/openshift/create.sh status` re-run must print the same rows.

## Failure taxonomy

- **product defect** — n/a at this layer (nothing of the system under
  test runs on a fresh cluster yet).
- **harness-shape defect** — a machine CIDR occupied by a foreign VPC
  (the owner re-plans the address space, never overlaps it); a FOREIGN
  pre-existing IAM set under the fleet's prefix (stop, never adopt);
  a skill step that disagrees with `create.sh`. Stop; report the step
  and the value.
- **flake** — OCM/API transients during creation. Retry the step once
  (Step 9 is idempotent by cluster name), then stop.
- **environment blip** — expired AWS credentials or rosa login
  (Steps 0/2); an OCM cluster limit (owner escalation, report the
  Step 3 count); an unavailable version (re-pinning is an owner
  decision); an install that errors or exceeds the ~40-minute budget
  (report the state and `rosa logs install` output — never
  delete-and-recreate as a workaround); quota limits (owner
  escalation, report the Step 2 lines).

The executor may fix nothing outside this skill's blast radius; the
created cluster, its VPC and its IAM are report-then-escalate on any
failure the idempotent re-run does not clear.

## Blast radius

- Creates: ONE CFN VPC stack + ONE CFN bastion stack per role
  (`$FLEET-rosa-<role>-vpc`/`-bastion`, tagged `eqo:fleet=$FLEET` and
  `eqo:openshift=dp0-rosa`), ONE hosted cluster per role
  (`$FLEET-rosa-<role>`) with its Red Hat-managed control plane, the
  fleet's four `$FLEET-`prefixed account roles (shared), ONE managed
  OIDC config (shared), one operator-role set per
  `$FLEET-rosa-<role>` prefix, the break-glass cluster-admin user,
  and five state files under `$AWS_STATE_DIR/rosa/`.
- Never touches: any VPC, stack, cluster, role or OIDC config outside
  the `$FLEET`-composed names above; the standing, Red Hat-managed
  cluster and its `rosa-vpc`/`bastion` CFN stacks; the keep-set
  Step 3 enumerates (foreign VPCs in the region are reported,
  never touched); the fleet's own EKS clusters, stacks and TGW.
- Teardown deletes exactly the role's cluster, ITS operator-role
  prefix, its two stacks — plus the shared account roles and OIDC
  config only when no `$FLEET-rosa-*` cluster remains. Never a
  pattern delete; cluster-owned residuals (SGs, private zones) are
  swept and REPORTED for the owner, never deleted by a verb.

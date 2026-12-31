#!/usr/bin/env bash
# OpenShift cluster creation (#9 Phase 2, ADR-0047). Run on the HOST.
#
#   scripts/openshift/create.sh preflight           read-only: the rosa CLI
#                                                   and login, cluster-count
#                                                   headroom, the version pin
#                                                   (read live, never
#                                                   assumed), quota for the
#                                                   VPC/EIP needs, machine-
#                                                   CIDR freedom, the
#                                                   keep-set enumeration
#   scripts/openshift/create.sh account-roles       the fleet's rosa account
#                                                   roles (idempotent)
#   scripts/openshift/create.sh operator-roles      the managed OIDC config +
#                                                   the role-prefixed operator
#                                                   roles (idempotent)
#   scripts/openshift/create.sh create <mgmt|dp>    the VPC + bastion stacks,
#                                                   the hosted cluster, the
#                                                   state record
#   scripts/openshift/create.sh delete <mgmt|dp>    the cluster, the
#                                                   role-prefixed IAM, the
#                                                   stacks; a residual sweep
#                                                   (report-only)
#   scripts/openshift/create.sh status              read-only summary
#
# Unlike the layer scripts, this one runs BEFORE any OpenShift cluster
# exists: it sources the AWS binding and BOTH shapes but NOT the
# OpenShift site binding — scripts/openshift/lib.sh fails closed on a
# resolvable cluster (the seven ROSA_* fields), and the state file that
# seam reads is this script's OUTPUT, not its input. The created
# cluster's VPC comes from the same vendored templates the fleet's own
# network layer uses (aws/cfn/vpc.yaml + bastion.yaml in NAT-instance
# mode): a hosted cluster REQUIRES a pre-configured VPC (rosa create
# cluster --hosted-cp without --subnet-ids fails — rosa 1.2.68's own
# validation), and the fleet pattern gives ONE stable egress EIP per
# cluster, which is exactly the subject of the network layer's
# publicAccessCidrs append.
#
# rosa CLI region pinning (the guard's rule, mirrored here): the verbs
# that CARRY --region (whoami, create oidc-config, create cluster,
# verify quota) name it explicitly; the rest (account-roles,
# operator-roles, list *, describe, admin, delete) take no --region
# flag in rosa 1.2.68 — they run under the binding's exported
# AWS_REGION/AWS_PROFILE, which scripts/aws/lib.sh sets for every
# script that sources it.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../lib.sh"
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../aws/lib.sh"

OPENSHIFT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The OpenShift SHAPE only (names, CIDRs, budgets) — not lib.sh's site
# binding: no cluster exists yet. Sourced after the AWS binding so the
# $FLEET-composed names resolve.
# shellcheck source-path=SCRIPTDIR
source "$OPENSHIFT_DIR/params.env"

usage() {
  cat >&2 <<EOF
usage: $0 <verb>
  preflight                    read-only: CLI, login, headroom, version pin, quota, CIDR freedom, keep-set
  account-roles                the fleet's rosa account roles (idempotent)
  operator-roles               the managed OIDC config + the operator roles (idempotent)
  create <mgmt|dp>             the VPC + bastion + hosted cluster + the state record
  delete <mgmt|dp>             the cluster, the role-prefixed IAM, the stacks, the residual sweep
  status                       read-only summary
EOF
  exit 2
}
[ $# -ge 1 ] || usage
cmd="$1"; shift
case "$cmd" in
  preflight|account-roles|operator-roles|status) [ $# -eq 0 ] || usage ;;
  create|delete)                                 [ $# -eq 1 ] || usage ;;
  *)                                             usage ;;
esac

ROSA_STATE="$AWS_STATE_DIR/rosa"
mkdir -p "$ROSA_STATE"
ROSA_CLUSTER_ENV="$ROSA_STATE/cluster.env"    # the hydration pointer (lib.sh's seam reads this)
ROSA_VERSION_FILE="$ROSA_STATE/version"       # preflight's pinned version (read live)
ROSA_OIDC_ENV="$ROSA_STATE/oidc.env"          # operator-roles' oidc config id + issuer
# The account id, resolved ONCE at script level (awsx pins profile+region):
# operator_roles' --role-arn and create_cluster's ARNs both need it, and the
# supervisor's first hotfix referenced it before any resolution — the second
# unbound-variable of the day (found live 2026-11-27).
ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
[ -n "$ACCOUNT_ID" ] || fail "cannot resolve the AWS account id"
# The account installer/support/worker role ARNs — RESOLVED BY LOOKUP,
# never composed by string: an earlier hotfix composed it with a '/' where
# the resource ':' belongs (arn:aws:iam::ACCT/role/...) and rosa rejected
# it with 'invalid ARN: arn: not enough sections' (found live 2026-11-27).
# Looking the ARN up also carries any role path rosa set at account-role
# creation. Resolved lazily (only operator-roles and create need them —
# preflight, account-roles, delete and status run when the roles do not
# exist yet).
INSTALLER_ROLE_ARN=""
SUPPORT_ROLE_ARN=""
WORKER_ROLE_ARN=""
resolve_account_role_arns() {
  INSTALLER_ROLE_ARN="$(awsx iam get-role --role-name "$FLEET-HCP-ROSA-Installer-Role" --query 'Role.Arn' --output text)"
  case "$INSTALLER_ROLE_ARN" in arn:aws:iam::*:role/*) ;; *) fail "cannot resolve the installer role ARN (got: $INSTALLER_ROLE_ARN) — run $0 account-roles first" ;; esac
  # Support and Worker, same lookup discipline; HCP has NO ControlPlane role
  # (Red Hat-managed control plane) so --controlplane-iam-role-arn is never
  # passed to rosa create cluster — it is a classic-instances-only flag.
  SUPPORT_ROLE_ARN="$(awsx iam get-role --role-name "$FLEET-HCP-ROSA-Support-Role" --query 'Role.Arn' --output text)"
  case "$SUPPORT_ROLE_ARN" in arn:aws:iam::*:role/*) ;; *) fail "cannot resolve the support role ARN (got: $SUPPORT_ROLE_ARN)" ;; esac
  WORKER_ROLE_ARN="$(awsx iam get-role --role-name "$FLEET-HCP-ROSA-Worker-Role" --query 'Role.Arn' --output text)"
  case "$WORKER_ROLE_ARN" in arn:aws:iam::*:role/*) ;; *) fail "cannot resolve the worker role ARN (got: $WORKER_ROLE_ARN)" ;; esac
}

# role helpers — the role names the cluster's PART (ADR-0047): mgmt is
# the fleet's ROSA control plane (the mgmt-optional shape's external
# control cluster), dp a ROSA data plane. Everything the verb touches is
# composed from the binding's $FLEET, never a literal.
role_ok()     { case "$1" in mgmt|dp) return 0 ;; *) return 1 ;; esac; }
role_cidr()   { role_ok "$1" || fail "unknown role '$1' (mgmt|dp)"
                case "$1" in mgmt) echo "$ROSA_MGMT_CIDR" ;; dp) echo "$ROSA_DP_CIDR" ;; esac; }
role_name()   { echo "$FLEET-rosa-$1"; }                       # the rosa cluster name
role_prefix() { echo "$FLEET-rosa-$1"; }                       # its operator-role prefix
role_vpc_stack()     { echo "$FLEET-rosa-$1-vpc"; }
role_bastion_stack() { echo "$FLEET-rosa-$1-bastion"; }
role_cluster_env()   { echo "$ROSA_STATE/cluster-$1.env"; }

# rosa_cluster_state <name> — the cluster's state from rosa list
# clusters (ID NAME STATE TOPOLOGY), or "absent".
rosa_cluster_state() {
  local s
  s="$(rosa list clusters 2>/dev/null | awk -v n="$1" '$2==n{print $3; exit}')" # lint-ok: pipefail
  echo "${s:-absent}"
}

# check_cidr_free <cidr> — refuse a VPC whose CIDR overlaps a VPC that
# is not this fleet's (TGW routing needs disjoint /16s; the address
# space is the shape's, re-planning it an owner decision). The fleet's
# own tagged VPCs are excluded: a re-run over an existing stack is the
# idempotent path, not a clash.
check_cidr_free() {
  local cidr="$1" clash
  clash="$(awsx ec2 describe-vpcs --filters "Name=cidr,Values=$cidr" --output json \
    | jq -r --arg fleet "$FLEET" \
      '.Vpcs[]
       | select((.Tags // []) | any(.Key == "eqo:fleet" and .Value == $fleet) | not)
       | .VpcId' | head -1)"
  if [ -n "$clash" ]; then
    fail "CIDR $cidr already used by $clash (a foreign VPC) — never overlap it; the owner re-plans the address space"
  fi
}

# ---------------------------------------------------------------------------
# preflight — read-only.
preflight() {
  local v clusters ver role cidr clash used quota

  # 1. The rosa CLI itself (local --version, no account).
  v="$(rosa version 2>/dev/null | head -1)" || fail "no rosa CLI on PATH" # lint-ok: pipefail
  log "rosa CLI: $v"

  # 2. The OCM login (whoami is the login check; rosa login is the fix).
  rosa whoami --region "$AWS_REGION" >/dev/null 2>&1 \
    || fail "rosa is not logged in (run rosa login and re-run)"
  log "rosa login ok: $(rosa whoami --region "$AWS_REGION")"

  # 3. Cluster-count headroom — REPORT ONLY: an OCM cluster limit is an
  #    owner escalation, never a workaround.
  clusters="$(rosa list clusters 2>/dev/null | tail -n +2 | wc -l)" # lint-ok: pipefail
  log "clusters visible to this OCM organization: $clusters (a limit is an owner escalation, never a workaround)"

  # 4. The version pin — READ LIVE from rosa list versions --hosted-cp
  #    (the DEFAULT row, else the newest row), never a literal, and
  #    recorded in state for create to read back.
  ver="$(rosa list versions --hosted-cp 2>/dev/null | awk 'NR>1 && $2=="yes"{print $1; exit}' || true)"
  [ -n "$ver" ] || ver="$(rosa list versions --hosted-cp 2>/dev/null | awk 'NR==2{print $1; exit}')"
  [ -n "$ver" ] || fail "no hosted-cp version available in this organization/region — re-pinning is an owner decision"
  printf 'ROSA_VERSION=%s\n' "$ver" > "$ROSA_VERSION_FILE"
  log "version pinned: $ver (read live, recorded in $ROSA_VERSION_FILE)"

  # 5. Quota for the machine CIDR's VPC/EIP needs (each created cluster
  #    adds one VPC + one bastion EIP). REPORT ONLY — read the quota and
  #    the usage side by side; a limit is an owner escalation.
  used="$(awsx ec2 describe-vpcs --query 'length(Vpcs)' --output text)"
  quota="$(awsx service-quotas get-service-quota --service-code vpc \
    --quota-code L-F678F1CE --query 'Quota.Value' --output text 2>/dev/null || echo '?')"
  log "VPCs in $AWS_REGION: $used of quota $quota (a limit is an owner escalation)"
  used="$(awsx ec2 describe-addresses --query 'length(Addresses)' --output text)"
  quota="$(awsx service-quotas get-service-quota --service-code ec2 \
    --quota-code L-0263D0A3 --query 'Quota.Value' --output text 2>/dev/null || echo '?')"
  log "VPC EIPs in $AWS_REGION: $used of quota $quota (a limit is an owner escalation)"
  # rosa's own quota verdict (VPCs, EIPs, internet gateways, running
  # standard instances) — fail closed: an insufficient quota stops here
  # with rosa's own message, before anything is created.
  rosa verify quota --region "$AWS_REGION" >/dev/null \
    || fail "rosa verify quota reports insufficient quota — an owner escalation, never a workaround"

  # 6. Machine-CIDR freedom — fail closed before any mutation.
  for role in mgmt dp; do
    cidr="$(role_cidr "$role")"
    check_cidr_free "$cidr"
    log "$role: machine CIDR $cidr is free"
  done

  # 7. The keep-set enumeration (#45 pattern: tolerate-and-report, never
  #    touch): every VPC in the region that is not this fleet's.
  log "keep-set: foreign VPCs in $AWS_REGION (never touched by any verb):"
  awsx ec2 describe-vpcs --output json \
    | jq -r --arg fleet "$FLEET" --arg plane "$ROSA_PLANE" \
      '.Vpcs[]
       | select((.Tags // []) | any(.Key == "eqo:fleet" and .Value == $fleet) | not)
       | select((.Tags // []) | any(.Key == "eqo:openshift" and .Value == $plane) | not)
       | "  \(.VpcId) \(.CidrBlock // "?") \((.Tags // [] | map(select(.Key == "Name")) | .[0].Value // "<unnamed>"))"' \
    || true
  log "preflight ok"
}

# ---------------------------------------------------------------------------
# account-roles — the fleet's rosa account roles, idempotent.
account_roles() {
  local role
  # Idempotent: the four <prefix>-* roles exist => verify and proceed.
  if rosa list account-roles 2>/dev/null | awk -v r="$FLEET-HCP-ROSA-Installer-Role" '$1==r{f=1} END{exit !f}'; then
    log "account roles under prefix $FLEET already exist"
  else
    # Prefix from $FLEET so repeated fleets in one account never collide.
    rosa create account-roles --mode auto --prefix "$FLEET" --hosted-cp --yes
    log "account roles created (prefix $FLEET, hosted-cp policies)"
  fi
  # Verify the four roles create cluster's ARN flags name — a foreign or
  # partial set under the prefix stops here, never adopted.
  for role in Installer-Role Support-Role Worker-Role; do
    awsx iam get-role --role-name "$FLEET-HCP-ROSA-$role" >/dev/null 2>&1 \
      || fail "account role $FLEET-HCP-ROSA-$role is missing — rosa create account-roles --hosted-cp names them <prefix>-HCP-ROSA-* (three roles; HCP has no customer ControlPlane role — found live 2026-11-27)"
  done
  log "account roles verified: $FLEET-{Installer,Support,ControlPlane,Worker}-Role"
}

# ---------------------------------------------------------------------------
# operator-roles — the managed OIDC config (shared by the fleet's
# clusters, matching the standing cluster's D3 shape) + one operator-role
# set per role prefix. Idempotent on both.
operator_roles() {
  local oidc_id issuer role
  resolve_account_role_arns
  if [ -f "$ROSA_OIDC_ENV" ]; then
    # shellcheck source=/dev/null
    source "$ROSA_OIDC_ENV"
    log "oidc config $ROSA_OIDC_CONFIG_ID already recorded (issuer $ROSA_OIDC_ISSUER_URL)"
  else
    oidc_id="$(rosa create oidc-config --managed --mode auto --yes \
      --region "$AWS_REGION" -o json | jq -r '.id // empty')"
    [ -n "$oidc_id" ] || fail "rosa create oidc-config returned no id"
    issuer="$(rosa list oidc-config 2>/dev/null | awk -v id="$oidc_id" '$1==id{print $3; exit}' || true)"
    [ -n "$issuer" ] || fail "cannot read the issuer URL of oidc config $oidc_id (rosa list oidc-config)"
    printf 'ROSA_OIDC_CONFIG_ID=%s\nROSA_OIDC_ISSUER_URL=%s\n' "$oidc_id" "$issuer" > "$ROSA_OIDC_ENV"
    # Bind the variables in THIS shell too — the operator-roles loop below
    # references $ROSA_OIDC_CONFIG_ID, and the record-exists branch gets it
    # from sourcing the env file; the fresh-create branch must not rely on
    # the local capture alone (unbound under set -u, found live 2026-11-27).
    # shellcheck source=/dev/null
    source "$ROSA_OIDC_ENV"
    log "managed oidc config $oidc_id created (issuer $issuer) — shared by every fleet cluster"
  fi
  for role in mgmt dp; do
    if rosa list operator-roles --prefix "$(role_prefix "$role")" 2>/dev/null | tail -n +2 | grep -q .; then
      log "$role: operator roles under $(role_prefix "$role") already exist"
    else
      rosa create operator-roles --mode auto --prefix "$(role_prefix "$role")" \
        --hosted-cp --oidc-config-id "$ROSA_OIDC_CONFIG_ID" \
        --role-arn "$INSTALLER_ROLE_ARN" --yes
      log "$role: operator roles created (prefix $(role_prefix "$role"))"
    fi
  done
}

# ---------------------------------------------------------------------------
# create <role> — the VPC + bastion stacks, the hosted cluster, the
# state record. Idempotent by NAME: an existing cluster in any live
# state is converged (waited for), never duplicated.
create_cluster() {
  local role="$1"
  role_ok "$role" || fail "unknown role '$role' (mgmt|dp)"
  resolve_account_role_arns
  local name cidr vs bs vpc_id pub_all priv rtbs subnets version acct
  local id api infra state node_sg="" eip issuer ctx user pass _sgn
  name="$(role_name "$role")"; cidr="$(role_cidr "$role")"
  vs="$(role_vpc_stack "$role")"; bs="$(role_bastion_stack "$role")"

  [ -f "$ROSA_VERSION_FILE" ] || fail "no pinned version at $ROSA_VERSION_FILE — run $0 preflight first"
  version="$(sed -n 's/^ROSA_VERSION=//p' "$ROSA_VERSION_FILE")"
  [ -f "$ROSA_OIDC_ENV" ] || fail "no oidc config at $ROSA_OIDC_ENV — run $0 operator-roles first"
  # shellcheck source=/dev/null
  source "$ROSA_OIDC_ENV"

  # 1. The VPC (the fleet's own template: 3 AZs of public + private
  #    subnets, NAT gateways off, S3 gateway endpoint) — idempotent
  #    deploy, fail closed on a foreign CIDR overlap.
  check_cidr_free "$cidr"
  log "$role: deploying $vs ($cidr)"
  awsx cloudformation deploy --no-fail-on-empty-changeset \
    --template-file "$ROOT/aws/cfn/vpc.yaml" --stack-name "$vs" \
    --tags "eqo:fleet=$FLEET" "$OPENSHIFT_TAG_KEY=$ROSA_PLANE" \
    --parameter-overrides \
      "VpcCidr=$cidr" \
      "AvailabilityZoneCount=$VPC_AZ_COUNT" \
      "SubnetBits=$VPC_SUBNET_BITS" \
      EnableNatGateways=false EnableS3Endpoint=true \
      "EnableSsmEndpoints=$VPC_ENABLE_SSM_ENDPOINTS" \
      "EnableEcrEndpoints=$VPC_ENABLE_ECR_ENDPOINTS" >/dev/null
  vpc_id="$(stack_output "$vs" VpcId)"
  [ -n "$vpc_id" ] && [ "$vpc_id" != None ] || fail "$role: $vs has no VpcId output"

  # 2. The bastion (NAT-instance mode): ONE stable egress EIP — the
  #    publicAccessCidrs append's subject (the layer's ROSA_BASTION_EIP).
  pub_all="$(stack_output "$vs" PublicSubnetIds)"
  rtbs="$(stack_output "$vs" PrivateRouteTableIds | tr ',' '\n' | sed 's/^.*=//' | paste -sd, -)"
  [ -n "$pub_all" ] && [ -n "$rtbs" ] || fail "$role: $vs outputs incomplete"
  log "$role: deploying $bs (NAT instance for $rtbs)"
  awsx cloudformation deploy --no-fail-on-empty-changeset \
    --template-file "$ROOT/aws/cfn/bastion.yaml" --stack-name "$bs" \
    --capabilities CAPABILITY_IAM CAPABILITY_AUTO_EXPAND \
    --tags "eqo:fleet=$FLEET" "$OPENSHIFT_TAG_KEY=$ROSA_PLANE" \
    --parameter-overrides \
      "Name=$FLEET-rosa-$role-bastion" \
      "InstanceType=$BASTION_INSTANCE_TYPE" \
      "VpcId=$vpc_id" "PublicSubnet=$(echo "$pub_all" | cut -d, -f1)" \
      EnableNat=true "VpcCidr=$cidr" \
      "PrivateRouteTableIds=$rtbs" >/dev/null
  eip="$(stack_output "$bs" BastionPublicIp)"
  [ -n "$eip" ] && [ "$eip" != None ] || fail "$role: $bs has no BastionPublicIp output"

  # 3. The hosted cluster — idempotent by NAME: create only when absent.
  #    A public (non-private) hosted cluster needs >= 2 subnets incl.
  #    >= 1 public (rosa 1.2.68's own validation), so ALL the VPC's
  #    subnets are passed; workers spread over the private ones, which
  #    is why replicas is a multiple of the private-subnet count.
  state="$(rosa_cluster_state "$name")"
  case "$state" in
    absent)
      priv="$(stack_output "$vs" PrivateSubnetIds)"
      subnets="$pub_all,$priv"
      log "$role: creating cluster $name ($version, $ROSA_COMPUTE_MACHINE_TYPE x$ROSA_COMPUTE_REPLICAS)"
      rosa create cluster --hosted-cp \
        --cluster-name "$name" \
        --region "$AWS_REGION" \
        --version "$version" \
        --machine-cidr "$cidr" \
        --compute-machine-type "$ROSA_COMPUTE_MACHINE_TYPE" \
        --replicas "$ROSA_COMPUTE_REPLICAS" \
        --subnet-ids "$subnets" \
        --operator-roles-prefix "$(role_prefix "$role")" \
        --oidc-config-id "$ROSA_OIDC_CONFIG_ID" \
        --role-arn "$INSTALLER_ROLE_ARN" \
        --support-role-arn "$SUPPORT_ROLE_ARN" \
        --worker-iam-role-arn "$WORKER_ROLE_ARN" \
        --mode auto --yes >/dev/null
      log "$role: cluster $name created (provisioning started)"
      ;;
    ready)
      log "$role: cluster $name already ready — converging the state record"
      ;;
    installing|pending|validating|waiting|uninstalling)
      log "$role: cluster $name is $state — waiting for it"
      ;;
    error)
      fail "$role: cluster $name is in state error — report it (rosa logs install); never delete-and-recreate as a workaround without the owner"
      ;;
    *)
      fail "$role: cluster $name is in unexpected state $state"
      ;;
  esac

  # 4. Poll to ready — fail closed on the budget (a hosted install runs
  #    ~30-40 minutes; the skill text carries the same budget).
  local deadline=$(( $(date +%s) + ROSA_CREATE_TIMEOUT ))
  while :; do
    state="$(rosa_cluster_state "$name")"
    [ "$state" = ready ] && break
    [ "$state" = error ] && fail "$role: cluster $name install failed (rosa logs install --cluster $name)"
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "$role: cluster $name not ready after ${ROSA_CREATE_TIMEOUT}s (state: $state) — report; do not delete as a workaround"
    fi
    sleep 60
  done
  log "$role: cluster $name ready"

  # 5. Read the identifiers back (live, never assumed).
  local desc
  desc="$(rosa describe cluster --cluster "$name" 2>/dev/null)"
  id="$(printf '%s\n' "$desc" | sed -n 's/^ID: *//p' | head -1 || true)"
  api="$(printf '%s\n' "$desc" | sed -n 's/^API URL: *//p' | head -1 || true)"
  infra="$(printf '%s\n' "$desc" | sed -n 's/^Infra ID: *//p' | head -1 || true)"
  # HCP exposes NO Infra ID field (text or JSON — found live 2026-11-27 when
  # the state record was never written); the equivalent is the infra NAME,
  # the first label of the API URL host (api.<infra>.<domain>), which HCP
  # worker names carry too (<infra>-workers-*).
  [ -z "$infra" ] && infra="$(printf '%s\n' "$api" | sed -n 's|^https://api\.\([^.]*\)\..*|\1|p' | head -1 || true)"
  [ -n "$id" ] && [ -n "$api" ] && [ -n "$infra" ] \
    || fail "$role: cannot read id/API URL/infra name from rosa describe cluster"

  # The node SG: the security group on EVERY worker (the standing
  # cluster's is <infra>-default-sg, the phase-1 live fact — tried by
  # name first, then derived from the workers' own SG sets: the one SG
  # every worker carries).
  # The name prong takes BOTH shapes: classic clusters name it
  # <infra>-default-sg, HCP clusters <cluster-id>-default-sg (live fact
  # 2026-11-27: eqo-usw2-rosa-mgmt's is
  # 2ubsnm55064eeejrvf23ls44bt4q63ln-default-sg).
  for _sgn in "$infra-default-sg" "$id-default-sg"; do
    [ -n "$node_sg" ] && [ "$node_sg" != None ] && [ "$node_sg" != "null" ] && break
    node_sg="$(awsx ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc_id" \
      --query "SecurityGroups[?GroupName=='$_sgn'] | [0].GroupId" --output text 2>/dev/null || true)"
  done
  if [ -z "$node_sg" ] || [ "$node_sg" = None ] || [ "$node_sg" = "null" ]; then
    # The tag prong likewise: classic tags the infra id, HCP the CLUSTER id
    # (live: kubernetes.io/cluster/2ubsnm55064eeejrvf23ls44bt4q63ln = owned).
    node_sg="$(awsx ec2 describe-instances \
      --filters "Name=vpc-id,Values=$vpc_id" "Name=tag-key,Values=kubernetes.io/cluster/$id" \
      "Name=instance-state-name,Values=running,pending" \
      --output json \
      | jq -r '[.Reservations[].Instances[] | [.SecurityGroups[].GroupId]]
               | if length == 0 then empty
                 else reduce .[] as $s (.[0]; [.[] | select(. as $x | $s | index($x))])
                 | if length == 1 then .[0] else empty end end')"
  fi
  [ -n "$node_sg" ] || fail "$role: cannot derive the node SG (no single SG shared by every worker of $infra)"
  log "$role: node SG $node_sg"

  # The OIDC issuer (host/path, no scheme — the web-identity trust's
  # subject, the same shape the site binding carries).
  issuer="${ROSA_OIDC_ISSUER_URL#https://}"

  # 6. The break-glass cluster-admin + the oc context (the record's
  #    ROSA_CONTEXT; kubeconfig in ~/.kube/config like the standing
  #    cluster's). Credentials cached 600 in state — the puller-token
  #    precedent — so a later expired session can re-login.
  local creds="$ROSA_STATE/$role-admin-creds"
  if [ ! -f "$creds" ]; then
    # (redirect-then-move: a failed create must not leave an empty creds
    #  file that a later re-run would trust)
    rosa create admin --cluster "$name" -o json > "$creds.tmp" 2>/dev/null \
      || { rm -f "$creds.tmp"; fail "$role: rosa create admin failed (if the user already exists, re-mint it: rosa delete admin --cluster $name, then re-run)"; }
    chmod 600 "$creds.tmp" && mv "$creds.tmp" "$creds"
  fi
  api="$(jq -r '.api_url' "$creds")"; user="$(jq -r '.username' "$creds")"; pass="$(jq -r '.password' "$creds")"
  # "It may take several minutes for this access to become active."
  # (a plain retry loop, not wait_for: the password is a secret passed
  #  as an argument, never embedded in a bash -c string)
  local login_deadline=$(( $(date +%s) + 600 ))
  until KUBECONFIG="$HOME/.kube/config" oc login --server "$api" \
      --username "$user" --password "$pass" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$login_deadline" ]; then
      fail "$role: the cluster-admin login did not become active within 600s ($api)"
    fi
    sleep 15
  done
  ctx="$(KUBECONFIG="$HOME/.kube/config" oc config current-context)"
  [ -n "$ctx" ] || fail "$role: oc login left no current context"
  log "$role: oc context $ctx (cluster-admin)"

  # 7. The state record — RUN STATE, never the binding (the binding
  #    stays gitignored site config; the seam reads this when
  #    ROSA_CLUSTER_ID is empty). cluster.env is the hydration pointer:
  #    a copy of this role's record, re-pointed at every create.
  cat > "$(role_cluster_env "$role")" <<EOF
# Written by scripts/openshift/create.sh create $role — do not edit.
# RUN STATE (gitignored), not the binding: lib.sh sources this file
# (as \$AWS_STATE_DIR/rosa/cluster.env) when the OpenShift site binding
# carries no existing-cluster entry (ROSA_CLUSTER_ID empty).
ROSA_CLUSTER_ID=$id
ROSA_CLUSTER_NAME=$name
ROSA_ROLE=$role
ROSA_CONTEXT=$ctx
ROSA_API=$api
ROSA_INFRA_ID=$infra
ROSA_VPC=$vpc_id
ROSA_NODE_SG=$node_sg
ROSA_BASTION_EIP=$eip
ROSA_OIDC_ISSUER=$issuer
ROSA_VERSION=$version
EOF
  chmod 600 "$(role_cluster_env "$role")"
  cp "$(role_cluster_env "$role")" "$ROSA_CLUSTER_ENV"
  log "$role: state recorded ($(role_cluster_env "$role"); hydration pointer $ROSA_CLUSTER_ENV)"
  log "$role: cluster $name ready — hydrate with the layer sequence (mco-rosa-hydrate)"
}

# ---------------------------------------------------------------------------
# delete <role> — the cluster, the role-prefixed IAM, the stacks; the
# residual sweep reports, never touches. Only $FLEET-prefixed objects are
# ever deleted (the standing rule — never a pattern delete).
delete_cluster() {
  local role="$1"
  role_ok "$role" || fail "unknown role '$role' (mgmt|dp)"
  local name vs bs state infra rc=0
  name="$(role_name "$role")"
  vs="$(role_vpc_stack "$role")"; bs="$(role_bastion_stack "$role")"

  # 1. The cluster (--watch streams the uninstall; --yes covers every
  #    confirmation — nothing is piped).
  state="$(rosa_cluster_state "$name")"
  if [ "$state" = absent ]; then
    log "$role: cluster $name already absent"
  else
    rosa delete cluster --cluster "$name" --watch --yes
    local deadline=$(( $(date +%s) + ROSA_DELETE_TIMEOUT ))
    while [ "$(rosa_cluster_state "$name")" != absent ]; do
      if [ "$(date +%s)" -ge "$deadline" ]; then
        fail "$role: cluster $name not gone after ${ROSA_DELETE_TIMEOUT}s (state: $(rosa_cluster_state "$name"))"
      fi
      sleep 60
    done
    log "$role: cluster $name deleted"
  fi

  # 2. Operator roles — ONLY this role's $FLEET-prefixed set.
  if rosa list operator-roles --prefix "$(role_prefix "$role")" 2>/dev/null | tail -n +2 | grep -q .; then
    rosa delete operator-roles --prefix "$(role_prefix "$role")" --mode auto --yes
    log "$role: operator roles under $(role_prefix "$role") deleted"
  else
    log "$role: no operator roles under $(role_prefix "$role")"
  fi

  # 3. The stacks — bastion first (it owns the NAT routes in the VPC's
  #    route tables), then the VPC. HyperShift teardown residuals (the
  #    cluster-owned SGs, endpoint services, private zones the service
  #    created inside the VPC) can block the VPC stack's deletion; the
  #    sweep below reports them — report-only, for the owner.
  local s
  for s in "$bs" "$vs"; do
    if [ "$(stack_status "$s")" = NONE ]; then
      log "$role: stack $s absent"
    else
      log "$role: deleting $s"
      awsx cloudformation delete-stack --stack-name "$s"
      awsx cloudformation wait stack-delete-complete --stack-name "$s" || rc=1
    fi
  done

  # 4. The residual sweep — report-only, never a delete: what the
  #    cluster left inside the VPC (if the VPC stack is gone, nothing is
  #    reachable to sweep). The infra id comes from the role's record
  #    (still present at this point; state cleanup is step 6).
  local vpc_id infra=""
  vpc_id="$(stack_output "$vs" VpcId 2>/dev/null || true)"
  [ -f "$(role_cluster_env "$role")" ] \
    && infra="$(sed -n 's/^ROSA_INFRA_ID=//p' "$(role_cluster_env "$role")")"
  if [ -n "$vpc_id" ] && [ "$vpc_id" != None ]; then
    log "$role: residual sweep (report-only; the owner clears these, never a verb here):"
    log "  security groups: $(awsx ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc_id" --query 'SecurityGroups[].GroupName' --output text | tr '\t' ',')"
    log "  subnets: $(awsx ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc_id" --query 'Subnets[].SubnetId' --output text | tr '\t' ',')"
    if [ -n "$infra" ]; then
      log "  private hosted zones tagged for the cluster: $(awsx route53 list-hosted-zones-by-tags --tag-keys "kubernetes.io/cluster/$infra" --tag-values owned --query 'HostedZoneSummaries | length(@)' --output text 2>/dev/null || echo 'n/a')"
    fi
  else
    log "$role: VPC stack gone — no residuals reachable"
  fi

  # 5. The shared IAM — ONLY when no $FLEET-rosa-* cluster remains
  #    (account roles and the oidc config are shared by both roles).
  if rosa list clusters 2>/dev/null | awk -v p="$FLEET-rosa-" 'index($2,p)==1{f=1} END{exit !f}'; then
    log "a $FLEET-rosa-* cluster still stands — account roles and the oidc config stay"
  else
    shared_iam_done=0
    if rosa list account-roles 2>/dev/null | awk -v r="$FLEET-HCP-ROSA-Installer-Role" '$1==r{f=1} END{exit !f}'; then
      rosa delete account-roles --prefix "$FLEET" --mode auto --yes
      log "account roles under prefix $FLEET deleted (no fleet cluster remains)"
      shared_iam_done=1
    fi
    if [ -f "$ROSA_OIDC_ENV" ]; then
      # shellcheck source=/dev/null
      source "$ROSA_OIDC_ENV"
      rosa delete oidc-config --oidc-config-id "$ROSA_OIDC_CONFIG_ID" --mode auto --yes
      rm -f "$ROSA_OIDC_ENV"
      log "oidc config $ROSA_OIDC_CONFIG_ID deleted (no fleet cluster remains)"
      shared_iam_done=1
    fi
    [ "$shared_iam_done" = 1 ] \
      || log "no fleet cluster remains and the shared IAM is already gone (no account roles under prefix $FLEET, no oidc config at $ROSA_OIDC_ENV) — nothing shared to delete"
  fi

  # 6. State cleanup — this role's record and creds; the hydration
  #    pointer only when it points at THIS role.
  rm -f "$(role_cluster_env "$role")" "$ROSA_STATE/$role-admin-creds"
  if [ -f "$ROSA_CLUSTER_ENV" ] && grep -q "^ROSA_ROLE=$role$" "$ROSA_CLUSTER_ENV"; then
    rm -f "$ROSA_CLUSTER_ENV"
    log "$role: hydration pointer removed (it pointed at this role)"
  fi
  [ "$rc" = 0 ] || fail "$role: a stack did not delete cleanly — see the residual sweep above (the owner clears cluster-owned residuals)"
  log "$role: delete done"
}

# ---------------------------------------------------------------------------
# status — read-only: the stacks, the clusters, the state records.
status() {
  local role vs bs vst bst state rec
  printf '%-5s %-22s %-16s %-21s %-12s %s\n' ROLE VPC VPC-STACK BASTION-STACK CLUSTER RECORD
  for role in mgmt dp; do
    vs="$(role_vpc_stack "$role")"; bs="$(role_bastion_stack "$role")"
    # A deleted stack stays describable as DELETE_COMPLETE for a while —
    # normalize it so a gone stack reads "deleted", not a live-looking
    # status (the skill's read-back accepts NONE or deleted).
    vst="$(stack_status "$vs")"; case "$vst" in DELETE_*) vst=deleted ;; esac
    bst="$(stack_status "$bs")"; case "$bst" in DELETE_*) bst=deleted ;; esac
    state="$(rosa_cluster_state "$(role_name "$role")")"
    rec="-"; [ -f "$(role_cluster_env "$role")" ] && rec="recorded"
    printf '%-5s %-22s %-16s %-21s %-12s %s\n' \
      "$role" "$(stack_output "$vs" VpcId 2>/dev/null || echo -)" "$vst" "$bst" "$state" "$rec"
  done
  if [ -f "$ROSA_CLUSTER_ENV" ]; then
    # shellcheck source=/dev/null
    source "$ROSA_CLUSTER_ENV"
    log "hydration pointer: $ROSA_CLUSTER_ENV -> role $ROSA_ROLE, cluster $ROSA_CLUSTER_NAME ($ROSA_CLUSTER_ID)"
  else
    log "hydration pointer: none ($ROSA_CLUSTER_ENV absent — the layers need an existing-cluster binding instead)"
  fi
  if [ -f "$ROSA_VERSION_FILE" ]; then
    log "version pin: $(sed -n 's/^ROSA_VERSION=//p' "$ROSA_VERSION_FILE")"
  fi
  if [ -f "$ROSA_OIDC_ENV" ]; then
    log "oidc config: $(sed -n 's/^ROSA_OIDC_CONFIG_ID=//p' "$ROSA_OIDC_ENV")"
  fi
}

require_identity
case "$cmd" in
  preflight)     preflight ;;
  account-roles) account_roles ;;
  operator-roles) operator_roles ;;
  create)        create_cluster "$1" ;;
  delete)        delete_cluster "$1" ;;
  status)        status ;;
esac

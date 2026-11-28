#!/usr/bin/env bash
# STS assume-role data-plane access (#18, ADR-0035). Run on the HOST.
#
# The control operator reaches each EKS data plane with AWS identity, not
# a static ServiceAccount token: its mgmt IRSA role
# (eqo-mgmt-control-operator, ADR-0031 D5) assumes one data-plane
# administration role per fleet (<fleet>-dp-admin), and an EKS access
# entry on each plane maps that role to the Kubernetes group
# etcd-multicluster-control. The member-operator repo owns the matching
# ClusterRole and group binding; this script applies them per plane.
#
# MGMT-OPTIONAL (D2a, ADR-0047): when the shape has no EKS control
# member, the control identity lives on the EXTERNAL control cluster
# (phase-1 part B proved the pattern: web-identity trust on the ROSA
# cluster's OIDC provider). This script then keeps the dp-admin role,
# the per-plane access entries and the control RBAC, and renders the
# dp-admin trust EMPTY — the OpenShift layer (scripts/openshift/iam.sh)
# appends the external control role to it; the mgmt-policy verb and the
# mgmt-side steps skip themselves with a pointer.
#
#   mgmt IRSA role --sts:AssumeRole--> <fleet>-dp-admin
#     --EKS access entry (STANDARD, group etcd-multicluster-control)-->
#     ClusterRole etcd-multicluster-control
#
# The dp-admin role carries no Kubernetes power of its own: its AWS policy
# is eks:DescribeCluster on the fleet's clusters (endpoint + CA, and the
# registered subnets) plus ec2:DescribeSubnets (subnet -> zone, #8).
# Kubernetes permission comes exclusively from the access
# entry -> group -> ClusterRole chain (ADR-0035 D2/D3).
#
# Verbs:
#   scripts/aws/sts.sh up [plane...]       dp-admin role + trust/policy,
#                                          one access entry per plane, the
#                                          control ClusterRole/binding on
#                                          every plane (default: every data
#                                          plane)
#   scripts/aws/sts.sh mgmt-policy         inline sts-assume-role policy on
#                                          the existing control-operator mgmt
#                                          IRSA role (lbc.sh mgmt-role). Run
#                                          after that role exists.
#   scripts/aws/sts.sh decommission-static [plane...]
#                                          remove the retired static control
#                                          identity: the quorum-control
#                                          ServiceAccount/ClusterRole/binding
#                                          and its token Secret per plane, and
#                                          the <dp>-kubeconfig Secret on mgmt.
#                                          AUTH PLUMBING ONLY — never the
#                                          control RBAC, STS resources, or any
#                                          EtcdCluster/Dataplane/Member. Safe
#                                          to re-run, and absences are skipped.
#   scripts/aws/sts.sh down [plane...]     delete the access entries and the
#                                          dp-admin role (the mgmt policy is
#                                          left in place; render first)
#   scripts/aws/sts.sh status              role, trust pin, access entries,
#                                          control RBAC and mgmt policy
#   scripts/aws/sts.sh runner-up            create the environment
#                                          harness-runner role (#45, D4)
#                                          from aws/roles/ templates and
#                                          print the ~/.aws/config profile
#                                          stanza for it
#   scripts/aws/sts.sh runner-down          delete the harness-runner role
#   scripts/aws/sts.sh runner-render        the runner role's documents and
#                                          commands, offline
#   scripts/aws/sts.sh render [plane...]   print the trust/policy documents
#                                          and commands, changing nothing;
#                                          works offline (set AWS_ACCOUNT_ID
#                                          and OIDC_PROVIDER_ARN for exact
#                                          output)
#
# Generated trust/policy documents are written under the binding's state
# dir (sts/) for audit; they are run state, never checked in. The IAM
# documents themselves are versioned templates (#45, R3), rendered by
# scripts/aws/iam-render.sh: the product roles live in the submodules
# (control-operator/config/aws/iam/, member-operator/config/aws/) and
# the environment harness-runner role in aws/roles/.
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/../lib.sh"     # log, fail
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"        # awsx, cluster params
set -euo pipefail

usage() {
  cat >&2 <<EOF
usage: $0 up|down|render|decommission-static [plane...]
       $0 mgmt-policy
       $0 runner-up|runner-down|runner-render
       $0 status
planes: every data plane in the shape (default: all of them)
EOF
  exit 2
}
[ $# -ge 1 ] || usage
CMD="$1"; shift
case "$CMD" in
  up|down|render|decommission-static) ;;
  mgmt-policy|status|runner-up|runner-down|runner-render) [ $# -eq 0 ] || usage ;;
  *) usage ;;
esac

# Default to every data plane, in fleet order.
PLANES=("$@")
if [ ${#PLANES[@]} -eq 0 ]; then
  for c in "${AWS_CLUSTERS[@]}"; do
    if is_data_plane "$c"; then PLANES+=("$c"); fi
  done
fi
for plane in "${PLANES[@]}"; do
  known_cluster "$plane" || fail "unknown cluster '$plane' (known: ${AWS_CLUSTERS[*]})"
  is_data_plane "$plane" \
    || fail "'$plane' is not a data plane — STS access targets the data planes; the control plane keeps its own identity"
done

KCFG="$AWS_STATE_DIR/kubeconfig"
DOCS_DIR="$AWS_STATE_DIR/sts"
CONTROL_NS="etcd-multicluster-operator"
CONTROL_SA="etcd-multicluster-operator-controller-manager"
# The retired static control identity (#7/ADR-0014), removed by
# decommission-static once STS access is in place.
QUORUM_SA="quorum-control"
# The control operator's EKS IRSA role, created by lbc.sh mgmt-role
# (lbc.sh's mgmt_role_name) on the shape's control-plane member. This
# script only adds a policy to it. On a mgmt-optional shape the member
# does not exist: the name keeps its conventional form so the absence
# paths (down/status) report it cleanly, and every verb that needs the
# role skips itself.
MGMT_ROLE="$FLEET-${MGMT_CLUSTER:-mgmt}-control-operator"
DP_ADMIN_POLICY="etcd-dataplane-admin"
MGMT_POLICY="sts-assume-role"
# The environment harness-runner role (#45, D4): the identity the final
# e2e chain runs under; least privilege per aws/roles/harness-runner.*.
RUNNER_ROLE="$FLEET-harness-runner"
RUNNER_POLICY="harness-runner"
DRY=0
ACCOUNT_ID=""
# Versioned IAM templates (#45, R3): the product documents live in the
# submodules, the environment ones beside the fleet's other AWS
# artifacts. iam-render.sh substitutes the closed placeholder set.
IAM_RENDER="$AWS_DIR/iam-render.sh"
TPL_CONTROL="$ROOT/control-operator/config/aws/iam"
TPL_ROLES="$ROOT/aws/roles"

cluster_name()   { echo "$FLEET-$1"; }
ctx_name()       { echo "$FLEET-$1"; }
dp_admin_name()  { echo "$DP_ADMIN_ROLE"; }
mgmt_role_name() { echo "$MGMT_ROLE"; }
iam_role_arn()   { printf 'arn:aws:iam::%s:role/%s' "$ACCOUNT_ID" "$1"; }

# show <command...> — print a command without running it (render mode)
show() { printf '+ %s\n' "$*"; }

# run <command...> — execute, or print when rendering
run() {
  if [ "$DRY" = 1 ]; then show "$@"; else "$@"; fi
}

# aws_run <aws args...> — same, but rendering prints the fully pinned CLI
aws_run() {
  if [ "$DRY" = 1 ]; then
    show aws --profile "$AWS_PROFILE" --region "$AWS_REGION" "$@"
  else
    awsx "$@"
  fi
}

# kc <cluster> <kubectl args...> — kubectl against one fleet cluster
kc() {
  local c="$1"; shift
  if [ "$DRY" = 1 ]; then
    show kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$c")" "$@"
  else
    kubectl --kubeconfig "$KCFG" --context "$(ctx_name "$c")" "$@"
  fi
}

# kc_del <cluster> <namespace|""> <kind> <name> — delete an object when it
# exists, one log line either way. Never a list or --all delete: only the
# exact harness-created names are touched, so a shared fleet is safe.
kc_del() {
  local c="$1" ns="$2" kind="$3" name="$4"
  local -a args=(--kubeconfig "$KCFG" --context "$(ctx_name "$c")")
  [ -z "$ns" ] || args+=(-n "$ns")
  if [ "$DRY" = 1 ]; then
    show kubectl "${args[@]}" delete "$kind" "$name" --ignore-not-found
    return 0
  fi
  if kubectl "${args[@]}" get "$kind" "$name" >/dev/null 2>&1; then
    kubectl "${args[@]}" delete "$kind" "$name" --ignore-not-found >/dev/null
    log "$c: removed $kind $name${ns:+ (namespace $ns)}"
  else
    log "$c: no $kind $name${ns:+ (namespace $ns)}"
  fi
}

# oidc_provider_arn <cluster> — the cluster's IAM OIDC provider ARN.
# Needs DescribeCluster; render mode stays offline, so an unresolved
# provider prints a placeholder and OIDC_PROVIDER_ARN can supply it.
oidc_provider_arn() {
  local c="$1" issuer id
  if [ "$DRY" = 1 ] && [ -z "${OIDC_PROVIDER_ARN:-}" ]; then
    log "render: OIDC provider not resolved offline; set OIDC_PROVIDER_ARN to print the exact trust document"
    printf '<mgmt-oidc-provider-arn>'
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    printf '%s' "$OIDC_PROVIDER_ARN"
    return 0
  fi
  issuer="$(awsx eks describe-cluster --name "$(cluster_name "$c")" \
    --query 'cluster.identity.oidc.issuer' --output text)"
  [ -n "$issuer" ] && [ "$issuer" != None ] \
    || fail "$(cluster_name "$c"): no OIDC issuer — is the cluster ACTIVE?"
  id="${issuer##*/}"
  printf 'arn:aws:iam::%s:oidc-provider/oidc.eks.%s.amazonaws.com/id/%s' \
    "$ACCOUNT_ID" "$AWS_REGION" "$id"
}

# oidc_issuer_key <provider-arn> — the trust condition key: the provider
# ARN after oidc-provider/ (or the render-mode placeholder when the
# provider is one).
oidc_issuer_key() {
  case "$1" in
    *oidc-provider/*) printf '%s' "${1##*oidc-provider/}" ;;
    *)                printf '%s' '<oidc-issuer-key>' ;;
  esac
}

# dp_admin_trust_text — the dp-admin role's trust document, rendered from
# the versioned template (#45, R3). Two statements, one identity
# (ADR-0035 D1): the edge the operator actually uses (sts:AssumeRole
# from the mgmt IRSA role, whose own trust is pinned to the control
# subject) and the D10 pin shape (the mgmt OIDC provider with the exact
# control-operator subject, so the identity is stated, not implied by a
# role name).
dp_admin_trust_text() {
  local sub="$1" provider="$2"
  "$IAM_RENDER" "$TPL_CONTROL/dataplane-admin.trust.json.tpl" \
    "CONTROL_ROLE_ARN=$(iam_role_arn "$(mgmt_role_name)")" \
    "OIDC_PROVIDER_ARN=$provider" \
    "OIDC_ISSUER=$(oidc_issuer_key "$provider")" \
    "CONTROL_SERVICE_ACCOUNT_SUBJECT=$sub"
}

# dp_admin_policy_text <plane...> — D2: endpoint/CA discovery, plus (#8,
# ADR-0036) ec2:DescribeSubnets so the control operator can resolve each
# plane's registered subnets (DescribeCluster resourcesVpcConfig) to their
# availability zones and hydrate Dataplane.status.zones. One policy
# listing every fleet cluster ARN (single role for the fleet). EC2
# Describe* calls support no resource-level scoping, so that statement
# is Resource "*". The template's DATAPLANE_CLUSTER_ARNS slot expands
# into the JSON array built here — laid out with the statement's own
# indentation, so the rendered document is byte-identical to the
# pre-template heredoc (a value the Go reference renderer accepts too:
# it only requires the list to unmarshal as an array of strings).
dp_admin_policy_text() {
  local c arns
  arns="$(printf '%s\n' "$@" | jq -R -s -r \
    --arg region "$AWS_REGION" --arg account "$ACCOUNT_ID" --arg prefix "$FLEET" \
    'split("\n")[:-1]
     | map("arn:aws:eks:" + $region + ":" + $account + ":cluster/" + $prefix + "-" + .)
     | "[\n" + (map("        \"" + . + "\"") | join(",\n")) + "\n      ]"')"
  "$IAM_RENDER" "$TPL_CONTROL/dataplane-admin.policy.json.tpl" \
    "DATAPLANE_CLUSTER_ARNS=$arns"
}

# mgmt_policy_text — sts:AssumeRole on the dp-admin role, attached to the
# control operator's existing mgmt IRSA role. It does not touch that
# role's NLB policy (lbc.sh owns nlb-lifecycle).
mgmt_policy_text() {
  "$IAM_RENDER" "$TPL_CONTROL/control-operator-assume-dataplane.policy.json.tpl" \
    "DATAPLANE_ADMIN_ROLE_ARN=$(iam_role_arn "$(dp_admin_name)")"
}

# check_json <file> — the generated documents must parse; a broken heredoc
# would otherwise only fail at AWS.
check_json() {
  python3 -m json.tool "$1" >/dev/null || fail "generated JSON is invalid: $1"
}

# ensure_oidc <cluster> — associate the IAM OIDC provider (eksctl is
# idempotent; lbc.sh mgmt-role also ensures it, and either may run first)
ensure_oidc() {
  if [ "$DRY" = 1 ]; then
    show eksctl utils associate-iam-oidc-provider --cluster "$(cluster_name "$1")" \
      --region "$AWS_REGION" --profile "$AWS_PROFILE" --approve
  else
    eksctlx utils associate-iam-oidc-provider --cluster "$(cluster_name "$1")" --approve
  fi
}

# ensure_role <role> <trust-file> <policy-name> <policy-file> — converge
# the role and its inline policy (idempotent put-role-policy), as lbc.sh
ensure_role() {
  local role="$1" trust="$2" policy="$3" policy_doc="$4"
  if [ "$DRY" = 1 ]; then
    show aws --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      iam create-role --role-name "$role" \
      --assume-role-policy-document "file://$trust" \
      --tags Key=fleet,Value="$FLEET"
  elif awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
    log "IAM role $role exists; converging trust + policy"
    awsx_iam_principal_retry iam update-assume-role-policy --role-name "$role" \
      --policy-document "file://$trust"
  else
    awsx_iam_principal_retry iam create-role --role-name "$role" \
      --assume-role-policy-document "file://$trust" \
      --tags Key=fleet,Value="$FLEET"
  fi
  aws_run iam put-role-policy --role-name "$role" \
    --policy-name "$policy" --policy-document "file://$policy_doc"
}

# ensure_access_entry <plane> <role-arn> — STANDARD entry mapping the
# dp-admin role to the control group. Check-then-create: rerun-safe.
ensure_access_entry() {
  local c="$1" arn="$2"
  if [ "$DRY" = 1 ]; then
    show aws --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      eks create-access-entry --cluster-name "$(cluster_name "$c")" \
      --principal-arn "$arn" --type STANDARD \
      --username "$CONTROL_K8S_GROUP" \
      --kubernetes-groups "$CONTROL_K8S_GROUP"
  elif awsx eks describe-access-entry --cluster-name "$(cluster_name "$c")" \
      --principal-arn "$arn" >/dev/null 2>&1; then
    log "$c: access entry for $arn exists"
  else
    # A freshly created IAM role is not immediately visible to EKS access
    # entry validation (InvalidParameterException: invalid principal) —
    # IAM eventual consistency. Retry briefly before failing (#18 rollout,
    # observed 2026-11-11: first attempt <1s after role creation failed,
    # immediate manual retry succeeded).
    local attempt out
    for attempt in 1 2 3 4 5; do
      if out="$(awsx eks create-access-entry --cluster-name "$(cluster_name "$c")" \
        --principal-arn "$arn" --type STANDARD \
        --username "$CONTROL_K8S_GROUP" \
        --kubernetes-groups "$CONTROL_K8S_GROUP" 2>&1)"; then
        log "$c: access entry $arn -> group $CONTROL_K8S_GROUP"
        return 0
      fi
      case "$out" in
        *InvalidParameterException*) sleep $((attempt * 5)) ;;
        *) printf '%s\n' "$out" >&2; return 1 ;;
      esac
    done
    printf '%s\n' "$out" >&2
    return 1
  fi
}

# apply_control_rbac <plane> — the member-operator repo owns the control
# ClusterRole and its group binding; apply them to this plane. The
# submodule must carry the files (member-operator#18).
apply_control_rbac() {
  local c="$1"
  local role="$ROOT/member-operator/config/rbac/control_role.yaml"
  local binding="$ROOT/member-operator/config/rbac/control_role_binding.yaml"
  [ -f "$role" ] && [ -f "$binding" ] \
    || fail "member-operator control RBAC missing ($role) — bump the member-operator submodule"
  if [ "$DRY" = 1 ]; then
    kc "$c" apply -f "$role" -f "$binding"
  else
    kc "$c" apply -f "$role" -f "$binding" >/dev/null
  fi
}

# decommission_static_plane <plane> — remove the retired static control
# identity from one plane and from mgmt (#18, ADR-0035). AUTH PLUMBING
# ONLY: never the control ClusterRole/binding, the STS role/entries, or
# any EtcdCluster/Dataplane/Member. Absent objects are reported, not
# failed, so this is safe to re-run and on a shared fleet.
decommission_static_plane() {
  local c="$1"
  kc_del "$c" "$QUORUM_NAMESPACE" serviceaccount "$QUORUM_SA"
  kc_del "$c" ""                   clusterrole "$QUORUM_SA"
  kc_del "$c" ""                   clusterrolebinding "$QUORUM_SA"
  kc_del "$c" "$QUORUM_NAMESPACE" secret "quorum-control-token"
  # On the control plane, the kubeconfig Secret the control operator
  # used for this plane — a mgmt-optional shape has no EKS control
  # member to hold one.
  if has_mgmt; then
    kc_del "$MGMT_CLUSTER" "$QUORUM_NAMESPACE" secret "$c-kubeconfig"
  fi
}

decommission_static() {
  [ "$DRY" = 1 ] || [ -f "$KCFG" ] \
    || fail "no fleet kubeconfig at $KCFG — run clusters.sh kubeconfig first"
  if [ "$DRY" = 1 ]; then
    printf '\n## decommission: static control identity (ADR-0014 -> ADR-0035)\n'
  fi
  local c
  for c in "${PLANES[@]}"; do
    decommission_static_plane "$c"
  done
  [ "$DRY" = 1 ] || log "static control identity removed (${PLANES[*]})"
}

up() {
  [ "$DRY" = 1 ] || [ -f "$KCFG" ] \
    || fail "no fleet kubeconfig at $KCFG — run clusters.sh kubeconfig first"
  local role trust_doc policy_doc provider sub arn trust_text policy_text c
  role="$(dp_admin_name)"
  trust_doc="$DOCS_DIR/dp-admin-trust.json"
  policy_doc="$DOCS_DIR/dp-admin-describe.json"
  sub="system:serviceaccount:$CONTROL_NS:$CONTROL_SA"
  arn="$(iam_role_arn "$role")"

  if has_mgmt; then
    provider="$(oidc_provider_arn "$MGMT_CLUSTER")"
    trust_text="$(dp_admin_trust_text "$sub" "$provider")"
  else
    # MgMt-optional shape (D2a, ADR-0047): no EKS control member, so the
    # dp-admin trust starts with NO EKS-side control identity — a MARKED
    # PLACEHOLDER statement (account-root principal, Sid
    # PlaceholderUntilControlIdentity). IAM rejects a role whose trust
    # Statement list is empty (MalformedPolicyDocument: Statement is
    # empty — found live by the first mgmt-less identity run, #9), and
    # EKS access entries cannot reference a role that does not exist
    # (InvalidParameterException: invalid principal), so the role must
    # be created HERE, before any principal exists. The account-root
    # principal still requires iam:AssumeRole on the caller, and the
    # OpenShift layer (scripts/openshift/iam.sh) DROPS the marked
    # placeholder when it appends the external control cluster's role —
    # the same append phase 1 part B proved live on the mixed trust —
    # leaving the final trust holding real control identities only.
    trust_text="$(jq -n --arg acct "$ACCOUNT_ID" \
      '{Version: "2012-10-17", Statement: [{Sid: "PlaceholderUntilControlIdentity",
        Effect: "Allow", Principal: {AWS: ("arn:aws:iam::" + $acct + ":root")},
        Action: "sts:AssumeRole"}]}')"
  fi
  policy_text="$(dp_admin_policy_text "${PLANES[@]}")"

  if [ "$DRY" = 1 ]; then
    printf '\n## dp-admin: trust policy (%s)\n%s\n' "$role" "$trust_text"
    printf '\n## dp-admin: DescribeCluster policy\n%s\n' "$policy_text"
    printf '\n## dp-admin: commands\n'
  else
    printf '%s\n' "$trust_text" > "$trust_doc"
    printf '%s\n' "$policy_text" > "$policy_doc"
    check_json "$trust_doc"
    check_json "$policy_doc"
  fi

  if has_mgmt; then
    log "$MGMT_CLUSTER: OIDC association for the dp-admin trust"
    ensure_oidc "$MGMT_CLUSTER"
  else
    log "no EKS control member in this shape — dp-admin trust carries no EKS-side identity; the external control cluster's role is appended by the OpenShift layer (scripts/openshift/iam.sh)"
  fi
  ensure_role "$role" "$trust_doc" "$DP_ADMIN_POLICY" "$policy_doc"

  for c in "${PLANES[@]}"; do
    ensure_access_entry "$c" "$arn"
    apply_control_rbac "$c"
    [ "$DRY" = 1 ] || log "$c: control RBAC ($CONTROL_K8S_GROUP) applied"
  done
}

mgmt_policy() {
  local doc_text doc arn
  if ! has_mgmt; then
    log "no EKS control member in this shape — no mgmt assume policy to attach; the external control cluster's role carries the grant (scripts/openshift/iam.sh)"
    return 0
  fi
  arn="$(iam_role_arn "$(dp_admin_name)")"
  doc="$DOCS_DIR/mgmt-$MGMT_POLICY.json"
  doc_text="$(mgmt_policy_text)"

  if [ "$DRY" = 1 ]; then
    printf '\n## mgmt: %s inline policy on %s\n%s\n' \
      "$MGMT_POLICY" "$(mgmt_role_name)" "$doc_text"
    printf '\n## mgmt: commands\n'
  else
    awsx iam get-role --role-name "$(mgmt_role_name)" >/dev/null 2>&1 \
      || fail "no IAM role $(mgmt_role_name) — run scripts/aws/lbc.sh mgmt-role first"
    printf '%s\n' "$doc_text" > "$doc"
    check_json "$doc"
  fi
  aws_run iam put-role-policy --role-name "$(mgmt_role_name)" \
    --policy-name "$MGMT_POLICY" --policy-document "file://$doc"
  [ "$DRY" = 1 ] || log "mgmt: $(mgmt_role_name) may now assume $arn"
}

# runner_up — create the environment harness-runner role (#45, D4) from
# the versioned templates in aws/roles/, and print the ~/.aws/config
# profile stanza the final e2e chain runs under (L4). The role is
# account-root-trusting; the profile assumes it from the binding's own
# profile via source_profile.
runner_up() {
  local role trust_doc policy_doc trust_text policy_text
  role="$RUNNER_ROLE"
  trust_doc="$DOCS_DIR/harness-runner-trust.json"
  policy_doc="$DOCS_DIR/harness-runner-policy.json"
  trust_text="$("$IAM_RENDER" "$TPL_ROLES/harness-runner.trust.json.tpl" \
    "ACCOUNT_ID=$ACCOUNT_ID")"
  policy_text="$("$IAM_RENDER" "$TPL_ROLES/harness-runner.policy.json.tpl" \
    "AWS_REGION=$AWS_REGION" "ACCOUNT_ID=$ACCOUNT_ID" \
    "RESOURCE_PREFIX=$FLEET" "ECR_REPOSITORY_PREFIX=$ECR_PREFIX")"

  if [ "$DRY" = 1 ]; then
    printf '\n## runner: trust policy (%s)\n%s\n' "$role" "$trust_text"
    printf '\n## runner: fleet-operations policy\n%s\n' "$policy_text"
    printf '\n## runner: commands\n'
  else
    printf '%s\n' "$trust_text" > "$trust_doc"
    printf '%s\n' "$policy_text" > "$policy_doc"
    check_json "$trust_doc"
    check_json "$policy_doc"
  fi

  ensure_role "$role" "$trust_doc" "$RUNNER_POLICY" "$policy_doc"
  # The chain drives every cluster with kubectl: without an access entry
  # the runner cannot authenticate to any of them, and a kubeconfig
  # minted under the build profile would silently stand in for it (#45
  # L4). Cluster-admin on the fleet's own clusters is the runner's scope.
  local c arn="arn:aws:iam::$ACCOUNT_ID:role/$role"
  for c in "${AWS_CLUSTERS[@]}"; do
    if [ "$DRY" != 1 ] && awsx eks describe-access-entry --cluster-name "$(cluster_name "$c")" \
        --principal-arn "$arn" >/dev/null 2>&1; then
      log "$c: runner access entry exists"
    else
      aws_run eks create-access-entry --cluster-name "$(cluster_name "$c")" \
        --principal-arn "$arn" --type STANDARD
    fi
    aws_run eks associate-access-policy --cluster-name "$(cluster_name "$c")" \
      --principal-arn "$arn" \
      --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
      --access-scope type=cluster
  done
  printf '\n## runner: ~/.aws/config profile stanza (final e2e runs under it, #45 L4)\n'
  cat <<EOF
[profile $role]
role_arn = arn:aws:iam::$ACCOUNT_ID:role/$role
source_profile = $AWS_PROFILE
EOF
  [ "$DRY" = 1 ] || log "runner: $role ready; add the stanza above to ~/.aws/config to use it"
}

# runner_down — remove the harness-runner role and its inline policy.
# Nothing else depends on it; the profile stanza in ~/.aws/config is the
# user's own to remove.
runner_down() {
  local role
  role="$RUNNER_ROLE"
  local c arn="arn:aws:iam::$ACCOUNT_ID:role/$role"
  for c in "${AWS_CLUSTERS[@]}"; do
    if [ "$DRY" = 1 ] || awsx eks describe-access-entry --cluster-name "$(cluster_name "$c")" \
        --principal-arn "$arn" >/dev/null 2>&1; then
      aws_run eks delete-access-entry --cluster-name "$(cluster_name "$c")" --principal-arn "$arn"
    fi
  done
  if [ "$DRY" = 1 ] || awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
    aws_run iam delete-role-policy --role-name "$role" \
      --policy-name "$RUNNER_POLICY"
    aws_run iam delete-role --role-name "$role"
    log "IAM role $role removed"
  else
    log "no IAM role $role"
  fi
}

# runner_render — the offline render of the runner role's documents and
# commands (mirrors `render`, which stays the dp-admin/mgmt render; the
# DRY switch is set with `render` in the mode case below).
runner_render() {
  runner_up
}

# control_rbac_present <plane> — ClusterRole and group binding applied
control_rbac_present() {
  kc "$1" get clusterrole "$CONTROL_K8S_GROUP" >/dev/null 2>&1 \
    && kc "$1" get clusterrolebinding "$CONTROL_K8S_GROUP" >/dev/null 2>&1
}

# trust_pinned — the live dp-admin trust names the control operator's
# ServiceAccount subject through the mgmt OIDC provider (D1's pin)
trust_pinned() {
  local role="$1" raw doc
  raw="$(awsx iam get-role --role-name "$role" \
    --query 'Role.AssumeRolePolicyDocument' --output text 2>/dev/null || true)"
  [ -n "$raw" ] || return 1
  doc="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]))' \
    "$raw" 2>/dev/null || true)"
  case "$doc" in
    *"system:serviceaccount:$CONTROL_NS:$CONTROL_SA"*oidc-provider*) return 0 ;;
    *) return 1 ;;
  esac
}

down() {
  log "down: deleting access entries and the dp-admin role (render first to inspect)"
  local arn c role
  arn="$(iam_role_arn "$(dp_admin_name)")"
  for c in "${PLANES[@]}"; do
    if [ "$DRY" = 1 ] || awsx eks describe-access-entry \
        --cluster-name "$(cluster_name "$c")" --principal-arn "$arn" >/dev/null 2>&1; then
      aws_run eks delete-access-entry --cluster-name "$(cluster_name "$c")" \
        --principal-arn "$arn"
      log "$c: access entry removed"
    else
      log "$c: no access entry for $arn"
    fi
  done
  role="$(dp_admin_name)"
  if [ "$DRY" = 1 ] || awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
    aws_run iam delete-role-policy --role-name "$role" \
      --policy-name "$DP_ADMIN_POLICY"
    aws_run iam delete-role --role-name "$role"
    log "IAM role $role removed"
  else
    log "no IAM role $role"
  fi
  if has_mgmt; then
    log "$MGMT_CLUSTER $MGMT_POLICY policy left in place (it names $arn; delete it explicitly if the fleet is retired)"
  else
    log "no EKS control member — no $MGMT_POLICY policy exists (the external control cluster's grant is the OpenShift layer's)"
  fi
}

status() {
  [ -f "$KCFG" ] || fail "no fleet kubeconfig at $KCFG — run clusters.sh kubeconfig first"
  local role arn entry rbac c ann policy
  role="$(dp_admin_name)"
  arn="$(iam_role_arn "$role")"
  printf '%-5s %-12s %-12s\n' PLANE ACCESS-ENTRY CONTROL-RBAC
  for c in "${PLANES[@]}"; do
    if awsx eks describe-access-entry --cluster-name "$(cluster_name "$c")" \
        --principal-arn "$arn" >/dev/null 2>&1; then entry=present; else entry=missing; fi
    if control_rbac_present "$c"; then rbac=present; else rbac=missing; fi
    printf '%-5s %-12s %-12s\n' "$c" "$entry" "$rbac"
  done
  if awsx iam get-role --role-name "$role" >/dev/null 2>&1; then
    if trust_pinned "$role"; then printf '%-5s %s (trust pinned)\n' role "$role"
    else printf '%-5s %s (trust NOT pinned)\n' role "$role"; fi
  else
    printf '%-5s %s (missing)\n' role "$role"
  fi
  if has_mgmt; then
    if awsx iam get-role-policy --role-name "$(mgmt_role_name)" \
        --policy-name "$MGMT_POLICY" >/dev/null 2>&1; then
      policy=present
    else
      policy=missing
    fi
    ann="$(kc "$MGMT_CLUSTER" -n "$CONTROL_NS" get serviceaccount "$CONTROL_SA" \
      -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null || true)"
    printf '%-5s %-12s %s (SA %s)\n' "$MGMT_CLUSTER" "$policy" "$(mgmt_role_name)" "${ann:-unannotated}"
  else
    printf '%-5s %-12s %s\n' control - "no EKS control member in this shape (the external control cluster's identity is the OpenShift layer's)"
  fi
}

case "$CMD" in
  render|runner-render) DRY=1 ;;
esac

if [ "$DRY" = 1 ]; then
  ACCOUNT_ID="${AWS_ACCOUNT_ID:-<ACCOUNT_ID>}"
  log "render: offline (ACCOUNT_ID=$ACCOUNT_ID; set AWS_ACCOUNT_ID/OIDC_PROVIDER_ARN for exact output)"
else
  # Prerequisites for the verbs that touch AWS/eksctl; render prints only.
  for bin in aws eksctl; do
    command -v "$bin" >/dev/null 2>&1 \
      || fail "$bin is required by this script — install it (brew install $bin) and re-run"
  done
  require_identity
  ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
  [ -n "$ACCOUNT_ID" ] || fail "could not resolve the AWS account id"
fi
mkdir -p "$DOCS_DIR"

case "$CMD" in
  up)                  up ;;
  down)                down ;;
  mgmt-policy)         mgmt_policy ;;
  decommission-static) decommission_static ;;
  runner-up)           runner_up ;;
  runner-down)         runner_down ;;
  runner-render)       runner_render ;;
  status)              status ;;
  render)              up; mgmt_policy; decommission_static ;;
  *)                   usage ;;
esac

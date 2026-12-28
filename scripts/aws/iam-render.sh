#!/usr/bin/env bash
# Render one IAM template (#45, R3/D4). Run anywhere (host or devcontainer):
# bash + jq only — no envsubst, no site binding, no AWS calls.
#
#   scripts/aws/iam-render.sh <template> [VAR=value...]
#
# Semantics mirror control-operator/internal/awsiam (the reference):
#   - every ${VAR} in the template must come from the closed set below
#     (an unknown placeholder is an error, value or not);
#   - the bare string value "${DATAPLANE_CLUSTER_ARNS}" expands into a
#     JSON array of strings (validated before substitution);
#   - one forward substitution pass, so a value that itself contains
#     ${...} is never re-expanded (envsubst behaves the same way);
#   - a placeholder with no value is an error;
#   - the rendered document must be valid JSON.
#
# The substituted TEXT is printed unchanged (jq only validates): rendered
# documents keep the template's formatting, so a template converted from
# a heredoc renders byte-identically to the heredoc it replaced.
#
# The closed set: the placeholders of the product contract
# (control-operator/config/aws/iam/README.md — including the #6 backup
# policy's BACKUP_BUCKET_ARN and BACKUP_KMS_KEY_ARN, site-neutral: the
# bucket and the key are binding values, never literals) plus the ones
# the fleet superproject's own templates need — CLUSTER_NAME and
# DATAPLANE_ADMIN_ROLE_ARN (member-operator's EKS access entry),
# LBC_SERVICE_ACCOUNT_SUBJECT (the plane LBC trust) and
# ECR_REPOSITORY_PREFIX (the harness-runner policy).
# shellcheck disable=SC2034
CLOSED_SET="AWS_REGION ACCOUNT_ID RESOURCE_PREFIX NLB_NAME OIDC_PROVIDER_ARN \
OIDC_ISSUER CONTROL_SERVICE_ACCOUNT_SUBJECT LBC_SERVICE_ACCOUNT_SUBJECT \
CONTROL_ROLE_ARN DATAPLANE_ADMIN_ROLE_ARN DATAPLANE_CLUSTER_ARNS CLUSTER_NAME \
ECR_REPOSITORY_PREFIX BACKUP_BUCKET_ARN BACKUP_KMS_KEY_ARN"

set -euo pipefail

usage() {
  cat >&2 <<EOF
usage: $0 <template> [VAR=value...]
  renders the IAM template with the given placeholder values (stdout)
  every \${VAR} must be in the closed set; DATAPLANE_CLUSTER_ARNS is a
  JSON array of ARNs that replaces its bare string slot
EOF
  exit 2
}
[ $# -ge 1 ] || usage
template="$1"; shift

fail() { printf 'iam-render: %s\n' "$*" >&2; exit 1; }

[ -f "$template" ] || fail "no such template: $template"

declare -A VARS=()
for arg in "$@"; do
  case "$arg" in
    [A-Z_]*=*)
      name="${arg%%=*}"
      case " $CLOSED_SET " in
        *" $name "*) VARS["$name"]="${arg#*=}" ;;
        *) fail "VAR '$name' is not a placeholder of the closed set" ;;
      esac
      ;;
    *) fail "not a VAR=value argument: $arg" ;;
  esac
done

doc="$(cat "$template")"

# The DATAPLANE_CLUSTER_ARNS slot: the bare string value the templates
# write it as, replaced by the JSON array text before the pass (the
# reference renderer does the same, in the same order).
if [ -n "${VARS[DATAPLANE_CLUSTER_ARNS]+x}" ]; then
  list="${VARS[DATAPLANE_CLUSTER_ARNS]}"
  printf '%s' "$list" | jq -e 'type == "array" and all(.[]; type == "string")' \
    >/dev/null 2>&1 \
    || fail 'DATAPLANE_CLUSTER_ARNS must be a JSON array of strings'
  # shellcheck disable=SC2016 # the slot is the literal text, quotes and all
  slot='"${DATAPLANE_CLUSTER_ARNS}"'
  doc="${doc//"$slot"/$list}"
fi

# One forward pass over ${VAR} references: each match is consumed before
# its value is appended, so a substituted value is never re-scanned.
out=""
unknown=""
missing=""
while [[ "$doc" =~ \$\{([A-Za-z0-9_]+)\} ]]; do
  ref="${BASH_REMATCH[0]}"
  name="${BASH_REMATCH[1]}"
  out+="${doc%%"$ref"*}"
  doc="${doc#*"$ref"}"
  case " $CLOSED_SET " in
    *" $name "*) ;;
    *) unknown+="${name} " ;;
  esac
  if [ -n "${VARS[$name]+x}" ]; then
    out+="${VARS[$name]}"
  else
    # Keep the reference in place so a later rerun could pinpoint it.
    out+="$ref"
    missing+="${name} "
  fi
done
out+="$doc"

[ -z "$unknown" ] || fail "placeholder(s) outside the closed set: $unknown"
[ -z "$missing" ] || fail "no value for placeholder(s): $missing"
printf '%s\n' "$out" | jq -e . >/dev/null \
  || fail "rendered document is not valid JSON: $template"
printf '%s\n' "$out"

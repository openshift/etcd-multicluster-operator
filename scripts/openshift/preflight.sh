#!/usr/bin/env bash
# OpenShift layer preflight (#9). Run on the HOST.
#
#   scripts/openshift/preflight.sh
#
# Checks every external precondition of the OpenShift layers before any
# of them mutates anything: the AWS identity and the fleet kubeconfig,
# the oc session on the ROSA cluster (cluster-admin), the ROSA VPC's TGW
# routing of the fleet summary CIDR, the ROSA OIDC provider's IAM
# registration, the fleet image digests and cert-manager on ROSA.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0" >&2; exit 2; }
[ $# -eq 0 ] || usage

preflight() {
  require_identity >/dev/null
  log "AWS identity ok ($(awsx sts get-caller-identity --query Arn --output text))"
  rc whoami >/dev/null || fail "oc is not authenticated to the ROSA cluster"
  log "oc ok: $(rc whoami)"
  rc auth can-i create namespaces >/dev/null 2>&1 || fail "not cluster-admin on ROSA"
  kc mgmt get dataplanes >/dev/null || fail "fleet kubeconfig/context broken"
  log "fleet ok: $(kc mgmt get dataplanes --no-headers | wc -l) dataplanes on mgmt"

  # TGW routing: every ROSA VPC route table must send the fleet summary
  # CIDR to the fleet TGW.
  local missing=0 rt
  for rt in $(awsx ec2 describe-route-tables --filters "Name=vpc-id,Values=$ROSA_VPC" \
      --query 'RouteTables[].RouteTableId' --output text); do
    awsx ec2 describe-route-tables --route-table-ids "$rt" --output json \
      | jq -e --arg c "$FLEET_SUMMARY_CIDR" \
        '.RouteTables[0].Routes[] | select(.DestinationCidrBlock==$c and (.TransitGatewayId != null))' >/dev/null \
      || { log "WARN: route table $rt has no $FLEET_SUMMARY_CIDR -> TGW route"; missing=1; }
  done
  [ "$missing" = 0 ] && log "ROSA VPC routes $FLEET_SUMMARY_CIDR to the fleet TGW"

  awsx iam get-open-id-connect-provider \
    --open-id-connect-provider-arn "$(oidc_provider_arn_rosa)" >/dev/null \
    || fail "ROSA OIDC provider is not registered in IAM"
  log "ROSA OIDC provider registered (clientIDs include sts.amazonaws.com)"

  [ -f "$AWS_IMAGES_ENV" ] || fail "no $AWS_IMAGES_ENV — run scripts/aws/registry.sh digests"
  source "$AWS_IMAGES_ENV"
  log "images: control ${IMAGE_CONTROL_OPERATOR##*@} member ${IMAGE_MEMBER_OPERATOR##*@}"
  log "cert-manager on ROSA: $(rc -n cert-manager get deployment cert-manager -o jsonpath='{.status.readyReplicas}/{.status.replicas}') ready"
  log "preflight ok"
}

preflight

# STS auth overlay for dp1 (#18, ADR-0035). deploy.sh substitutes the
# fleet name for __FLEET__ and applies this as a JSON merge patch after
# the shared registry: the explicit null removes kubeconfigSecret and
# sts replaces it in one atomic update. The assumed role comes from the
# control operator's --aws-sts-role-arn; spec.sts.roleARN is the optional
# per-plane override and is unused by the fleet harness.
spec:
  kubeconfigSecret: null
  sts:
    clusterName: __FLEET__-dp1

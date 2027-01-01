#!/usr/bin/env python3
"""Render digest-pinned OpenShift / ROSA HCP OLM install manifests pointing at
the unified etcd-multicluster-operator File-Based Catalog.

Usage:
  python3 hack/render-rosa-install.py VERSION CATALOG_IMAGE@sha256:... [OUT_DIR]

Writes:
  - <OUT_DIR>/rosa-control-olm-install.yaml  (ROSA HCP management cluster)
  - <OUT_DIR>/rosa-member-olm-install.yaml   (ROSA HCP data-plane cluster)
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CONTROL_NAMESPACE = "etcd-multicluster-operator"
MEMBER_NAMESPACE = "etcd-multicluster-member-operator"
CATALOG_NAME = "etcd-multicluster-catalog"
CHANNEL = "alpha"


def main():
    if len(sys.argv) not in (3, 4):
        sys.exit("usage: render-rosa-install.py VERSION CATALOG_IMAGE@sha256:... [OUT_DIR]")

    version = sys.argv[1].lstrip("v")
    catalog_ref = sys.argv[2]
    out_dir = pathlib.Path(sys.argv[3]) if len(sys.argv) == 4 else ROOT / "dist"

    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?", version):
        sys.exit(f"invalid semver version: {version}")
    if "@sha256:" not in catalog_ref:
        sys.exit(f"catalog image must be digest-pinned: {catalog_ref}")

    out_dir.mkdir(parents=True, exist_ok=True)

    control_manifest = f"""# etcd-multicluster-control-operator v{version} — ROSA HCP OLM install manifest
#
# Target: ROSA HCP management cluster
# Prerequisites:
#   1. cert-manager Operator for Red Hat OpenShift installed (for etcd leaf certs)
#   2. ROSA OIDC IAM role created trusting:
#        sub: system:serviceaccount:{CONTROL_NAMESPACE}:etcd-multicluster-operator-controller-manager
#        aud: sts.amazonaws.com
#   3. Replace the REPLACE_ME values under Subscription.spec.config.env before applying
#      (or omit AWS_NLB_* when using the external VIP endpoint provider).
apiVersion: v1
kind: Namespace
metadata:
  name: {CONTROL_NAMESPACE}
  labels:
    app.kubernetes.io/part-of: etcd-multicluster-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: etcd-multicluster-control-all
  namespace: {CONTROL_NAMESPACE}
spec: {{}}
---
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: {CATALOG_NAME}
  namespace: {CONTROL_NAMESPACE}
  annotations:
    openshift.io/required-scc: restricted-v2
spec:
  displayName: etcd Multicluster Operators
  publisher: Red Hat
  sourceType: grpc
  image: {catalog_ref}
  grpcPodConfig:
    securityContextConfig: restricted
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: etcd-multicluster-control-operator
  namespace: {CONTROL_NAMESPACE}
spec:
  channel: {CHANNEL}
  installPlanApproval: Manual
  name: etcd-multicluster-control-operator
  source: {CATALOG_NAME}
  sourceNamespace: {CONTROL_NAMESPACE}
  startingCSV: etcd-multicluster-control-operator.v{version}
  config:
    env:
      # ROSA HCP STS web identity (the CSV Deployment pre-mounts /var/run/secrets/tokens/aws-token)
      - name: AWS_ROLE_ARN
        value: "arn:aws:iam::REPLACE_ACCOUNT_ID:role/REPLACE_CONTROL_ROLE"
      - name: AWS_WEB_IDENTITY_TOKEN_FILE
        value: "/var/run/secrets/tokens/aws-token"
      - name: AWS_REGION
        value: "us-east-2"
      - name: AWS_STS_ROLE_ARN
        value: "arn:aws:iam::REPLACE_ACCOUNT_ID:role/REPLACE_DP_ADMIN_ROLE"
      # Operator-owned NLB pool (omit these three when using external VIP endpoints only)
      - name: AWS_NLB_NAME
        value: "REPLACE_FLEET-vip"
      - name: AWS_NLB_VPC_ID
        value: "vpc-REPLACE_ME"
      - name: AWS_NLB_SUBNETS
        value: "subnet-REPLACE_A,subnet-REPLACE_B,subnet-REPLACE_C"
      # Fleet throughput defaults
      - name: MAX_CONCURRENT_RECONCILES
        value: "8"
      - name: DATAPLANE_QPS
        value: "50"
      - name: DATAPLANE_BURST
        value: "100"
"""

    member_manifest = f"""# etcd-multicluster-member-operator v{version} — ROSA HCP OLM install manifest
#
# Target: ROSA HCP data-plane cluster (cloud-IAM-free, no cert-manager required)
# Post-install: bind your management cluster's control identity to the bundled
#   ClusterRole/etcd-multicluster-control.
apiVersion: v1
kind: Namespace
metadata:
  name: {MEMBER_NAMESPACE}
  labels:
    app.kubernetes.io/part-of: etcd-multicluster-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: etcd-multicluster-member-all
  namespace: {MEMBER_NAMESPACE}
spec: {{}}
---
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: {CATALOG_NAME}
  namespace: {MEMBER_NAMESPACE}
  annotations:
    openshift.io/required-scc: restricted-v2
spec:
  displayName: etcd Multicluster Operators
  publisher: Red Hat
  sourceType: grpc
  image: {catalog_ref}
  grpcPodConfig:
    securityContextConfig: restricted
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: etcd-multicluster-member-operator
  namespace: {MEMBER_NAMESPACE}
spec:
  channel: {CHANNEL}
  installPlanApproval: Manual
  name: etcd-multicluster-member-operator
  source: {CATALOG_NAME}
  sourceNamespace: {MEMBER_NAMESPACE}
  startingCSV: etcd-multicluster-member-operator.v{version}
"""

    ctrl_out = out_dir / "rosa-control-olm-install.yaml"
    mem_out = out_dir / "rosa-member-olm-install.yaml"
    ctrl_out.write_text(control_manifest)
    mem_out.write_text(member_manifest)
    print(f"Wrote ROSA HCP OLM install manifests:\n  - {ctrl_out}\n  - {mem_out}")


if __name__ == "__main__":
    main()

# Installing on ROSA HCP via OLM

This guide installs `etcd-multicluster-control-operator` (management cluster) and
`etcd-multicluster-member-operator` (data-plane clusters) on **Red Hat OpenShift
Service on AWS with Hosted Control Planes (ROSA HCP)** from the unified
File-Based Catalog (`ghcr.io/openshift/etcd-multicluster-operator-catalog`).

Both operators are published as separate `registry+v1` OLM packages inside one
`CatalogSource`, so a data-plane cluster stays completely cloud-IAM-free and
requires no cert-manager installation.

---

## 1. Data-Plane Cluster (`etcd-multicluster-member-operator`)

No AWS IAM role and no cert-manager installation are required on data-plane
clusters.

1. Apply the release manifest (or render locally via `make rosa-install-manifests`):

   ```bash
   oc apply -f rosa-member-olm-install.yaml
   ```

2. Wait for the `CatalogSource` to report `READY`:

   ```bash
   oc -n etcd-multicluster-member-operator get catalogsource etcd-multicluster-catalog \
     -o jsonpath='{.status.connectionState.lastObservedState}{"\n"}'
   ```

3. Review and approve the `Manual` `InstallPlan`:

   ```bash
   oc -n etcd-multicluster-member-operator get installplan
   # Inspect permissions before approving:
   oc -n etcd-multicluster-member-operator get installplan <plan-name> -o yaml
   oc -n etcd-multicluster-member-operator patch installplan <plan-name> \
     --type merge -p '{"spec":{"approved":true}}'
   ```

4. Verify the CSV, webhook, PriorityClass, and remote control ClusterRole:

   ```bash
   oc -n etcd-multicluster-member-operator get csv,deploy,pods
   oc get priorityclass etcd-multicluster-member
   oc get clusterrole etcd-multicluster-control
   ```

5. Bind your management cluster's control identity to `ClusterRole/etcd-multicluster-control`
   (EKS access entry on EKS data planes, or kubeconfig SA binding on ROSA data
   planes per ADR-0047).

---

## 2. Management Cluster (`etcd-multicluster-control-operator`)

### Prerequisites

1. **cert-manager:** Install **cert-manager Operator for Red Hat OpenShift**
   (`openshift-cert-manager-operator` from `redhat-operators`) so the control
   operator can issue per-quorum etcd leaf certificates (`cert-manager.io/v1`
   `Issuer` and `Certificate`). *(The operator's own admission webhooks are
   managed directly by OLM via `webhookdefinitions` and do not require
   cert-manager.)*
2. **ROSA OIDC STS IAM Role:** Create the control IAM role trusting your ROSA HCP
   cluster's OIDC provider for:
   - Subject (`sub`): `system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager`
   - Audience (`aud`): `sts.amazonaws.com`

   Grant it `sts:AssumeRole` on your fleet's `dp-admin` role and (when using the
   `aws-nlb` endpoint provider) the NLB pool policy from
   `control-operator/config/aws/iam/` (or `scripts/openshift/iam.sh up`).

### Install

1. Download or render `rosa-control-olm-install.yaml` and fill in the
   `REPLACE_*` values under `Subscription.spec.config.env`:
   - `AWS_ROLE_ARN` — ARN of the ROSA OIDC control role created above
   - `AWS_WEB_IDENTITY_TOKEN_FILE` — `/var/run/secrets/tokens/aws-token` (volume
     is pre-mounted by the CSV Deployment)
   - `AWS_REGION` — AWS region of your fleet
   - `AWS_STS_ROLE_ARN` — ARN of the data-plane admin role assumed per EKS plane
   - `AWS_NLB_NAME`, `AWS_NLB_VPC_ID`, `AWS_NLB_SUBNETS` — omit if using external
     VIP endpoints only

2. Apply the manifest, wait for `CatalogSource` `READY`, and review & approve the
   `Manual` `InstallPlan`:

   ```bash
   oc apply -f rosa-control-olm-install.yaml
   oc -n etcd-multicluster-operator get installplan
   oc -n etcd-multicluster-operator patch installplan <plan-name> \
     --type merge -p '{"spec":{"approved":true}}'
   ```

3. Verify the operator is Running under `restricted-v2` with FIPS 140-3 active:

   ```bash
   oc -n etcd-multicluster-operator get csv,deploy,pods
   oc -n etcd-multicluster-operator logs deploy/etcd-multicluster-operator-controller-manager | grep -i fips
   ```

4. Register your `Dataplane` resources (using `gp3-csi` `volumeClaimTemplates` on
   ROSA planes) and confirm `Available=True/Operational` and `Ready=True`:

   ```bash
   oc get dataplanes -o wide
   ```

---

## 3. Upgrades

Because `installPlanApproval: Manual` is set by default, pointing the
`CatalogSource` at a newer digest-pinned `etcd-multicluster-operator-catalog`
image surfaces a new `InstallPlan` with the `replaces` upgrade edge from the
previous CSV. Review and approve each `InstallPlan` independently per cluster.
`Subscription.spec.config.env` values are preserved across OLM upgrades.

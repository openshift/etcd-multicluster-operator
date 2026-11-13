# OpenShift (ROSA HCP) ad-hoc PoC — #9 scope probe

Branch `9-openshift-poc`. This is deliberately **not** work item #9: no
suite port, no OLM packaging, no operator-code changes. It answers two
questions with live evidence and records everything that had to change.

## What runs where

- **Part A — ROSA as a data plane.** The ROSA HCP cluster
  (`api.dev.dyee.p3.openshiftapps.com`, us-east-2, same AWS account as the
  fleet, VPC `10.0.0.0/16` attached to the fleet Transit Gateway) registers
  as `Dataplane/rosa` on the EKS mgmt cluster and hosts a **1-member
  quorum** (`rosa-one`) managed from mgmt, on a `gp3-csi` PVC, fronted by
  the harness HAProxy VIP running on ROSA (provider `external`).
- **Part B — control on ROSA.** The control operator runs **on ROSA** and
  places a **3-member quorum** (`rosa-b-three`) on the EKS planes dp1-3
  through the **real `sts` auth profile** (web identity via the ROSA OIDC
  provider → assume `eqo-dp-admin` → the planes' existing EKS access
  entries), with its own operator-owned NLB endpoint (`eqo-rosa-vip`,
  provider `aws-nlb`) — a *separate* NLB from the fleet's `eqo-vip`, because
  two control operators must never co-own one NLB.

Run on the host: `harness/openshift/rosa.sh <verb>` (see usage). State lands
in `harness/state/rosa/` (gitignored).

## What needed to change (the accounting)

| # | Change | Where | Kind | Notes |
|---|--------|-------|------|-------|
| 1 | ROSA node SG ingress: tcp/2379 + tcp/30000-32767 from the mgmt VPC | AWS, additive | infra | Mirrors the fleet's own NodePort-range rule; narrower (mgmt VPC only, not 10/8). |
| 2 | EKS `publicAccessCidrs` on dp1-4: append the ROSA VPC's bastion EIP | AWS, additive | infra | Same mechanism the fleet uses for cluster-to-cluster API access (clusters.sh adds fleet bastion EIPs). |
| 3 | Images copied ECR → ROSA internal registry (`skopeo copy --all`) + docker-registry pull secret per namespace | ROSA | infra | ROSA nodes cannot pull from the fleet ECR (no node-role credentials). The internal-registry copy keeps the same images; a 90-day SA token fronts the pull secret. |
| 4 | Registry `defaultRoute` enabled | ROSA, additive | infra | Needed for the host-side `skopeo` push; reverted at teardown. |
| 5 | `dp-rbac.yaml` (the kind profile's control identity: SA + ClusterRole + long-lived token Secret) applied on ROSA; kubeconfig Secret on mgmt | both | profile | **The PoC's one real deviation**: mgmt→ROSA uses the `kubeconfigSecret` profile because OpenShift has no EKS access entries. Long-lived SA tokens are the kind profile's documented harness posture (ADR-0014), not a product answer for OpenShift. |
| 6 | IAM role `eqo-rosa-control`: web-identity trust on the ROSA OIDC provider (already registered by ROSA with `sts.amazonaws.com` audience) + `sts:AssumeRole` on `eqo-dp-admin` + the NLB lifecycle policy scoped to `eqo-rosa-vip` | AWS, additive | identity | IRSA's mechanism transplanted to OpenShift: projected SA token + `AWS_ROLE_ARN`/`AWS_WEB_IDENTITY_TOKEN_FILE`. No static credentials anywhere. |
| 7 | `eqo-dp-admin` trust: appended a second statement allowing `eqo-rosa-control` | AWS, additive | identity | The mgmt IRSA pin (sts.sh `trust_pinned`) is preserved verbatim; teardown removes only the appended statement. |
| 8 | Control-operator Deployment patches: AWS flags (`--aws-region`, `--aws-sts-role-arn`, `--aws-nlb-*` for `eqo-rosa-vip`) + projected token volume + web-identity env | ROSA, kustomize overlay | deploy | Same overlay pattern as `harness/aws/deploy.sh`; zero operator-code changes. |
| 9 | VIP (`harness/vip/deployment.yaml` render): nodeSelector/tolerations dropped, internal-registry image, `hostnetwork-v2` SCC granted to the namespace default SA | ROSA | deploy | The kind VIP shape on OpenShift. |
| 10 | Member pod admits under the default `restricted-v2` SCC (no custom SCC, no `anyuid`) | — | **no change** | The PVC-backed member pod carries no securityContext and needs none on OpenShift: PSA on new namespaces is audit/warn only, and the SCC assigns UID/fsGroup. The hostPath cleaner (root + hostPath) never runs on PVC-backed members. |

**Operator code changes: none.** Both operators run the exact `main` images
the fleet runs (`control 2fe040d5`, `member 36f6343f`), so no rebuild was
needed and the EKS fleet's standing deployment is untouched.

## Gaps found (recorded for #9, not solved here)

- **mgmt→ROSA auth**: kubeconfigSecret + long-lived SA token (see #5). The
  product answer for OpenShift planes is an operator-side STS/OIDC profile
  or short-lived credential projection — #9 scope.
- **Endpoint tier on OpenShift planes**: the `aws-nlb` provider needs a
  Load Balancer Controller on the plane to reconcile TargetGroupBindings;
  none runs on ROSA, so part A uses `provider: external` + the harness
  HAProxy VIP. An LBC-on-ROSA (or a provider that registers pod-IP targets
  directly) is #9 scope.
- **Member pod securityContext**: absent; admitted under restricted-v2 with
  warnings only. A product hardening pass should set
  `seccompProfile: RuntimeDefault` (+ `runAsNonRoot`) explicitly so
  PSA-`enforce: restricted` namespaces work — one-line member-operator
  change, deliberately not made in this PoC branch.
- **ROSA HCP is mixed-arch** (arm64 + amd64 workers). All fleet images are
  multi-arch, so member placement is arch-agnostic; nothing to change, but
  #9's suite matrix should include it.

## Kind / EKS regression

All changes are additive under `harness/openshift/`; no existing harness
file, manifest, Makefile target or operator source is modified, so the kind
and EKS profiles are unchanged by construction. Verified by:
- kind: `make e2e` (full gate) on the devcontainer — see below for results.
- EKS: `e2e/launch.sh one` → `verify.sh` → `stop.sh one` on the fleet from
  this branch — see below for results.

## Results

**Verify battery: 25 passed, 0 failed** (`rosa.sh verify`, 2026-11-12).

- **Part A** — `Dataplane/rosa` Ready on mgmt (kubeconfigSecret profile);
  `EtcdCluster/rosa-one` all conditions True (PKIReady Issued, MembersReady,
  PlacementVerified DistinctPlanes, EndpointReady VIPReachable,
  QuorumHealthy Healthy); member pod Running on an amd64 worker under the
  default **restricted-v2** SCC (no custom SCC, no anyuid), data on a
  Bound `gp3-csi` 8Gi PVC, no hostPath volume, `spec.advertisement`
  adopted (10.0.82.252 / ip-10-0-82-252), Service `externalTrafficPolicy:
  Local`; consumer `etcdctl endpoint health` from an mgmt pod through the
  VIP: `is healthy ... 11.8ms`.
- **Part B** — control-operator Running on ROSA (FIPS build, web identity
  to `eqo-rosa-control`); `Dataplane/dp1-4` Ready on ROSA through the
  **sts profile**; `EtcdCluster/rosa-b-three` (dp1-3) all conditions True
  (EndpointReady TargetsHealthy) with a Bound `etcd-gp3` PVC per member;
  the PoC NLB `eqo-rosa-vip` exists separately from the fleet `eqo-vip`;
  consumer `etcdctl endpoint health --cluster` from a ROSA pod through
  the NLB: all three members healthy (10.5–14.1ms).

**Timeline note:** part A went green in one pass after four harness-only
fixes (see the commit message for the list); part B's quorum was recreated
once because the first ROSA-side Dataplane CRs omitted the gp3
volumeClaimTemplates (members landed hostPath-backed — a harness omission,
not a product gap; the fleet's mgmt-side Dataplanes carry the templates).

### Kind / EKS regression

- **Diff discipline:** `git diff origin/main` is empty except
  `harness/openshift/` (4 files, 1176 insertions); no existing harness
  file, manifest, Makefile target or operator source is modified, and the
  submodule pointers are main's. The kind and EKS profiles cannot see this
  branch's changes by construction.
- **kind:** `make DEV_NAME=eqo-dev e2e` on this branch (2026-11-12):
  **all suites green, exit 0** — the gate's own terminal line
  (`e2e: all suites green`); the saved output tail alone carries 154 PASS /
  0 FAIL assertion lines and the target is fail-fast.
- **EKS:** `e2e/launch.sh one` → `verify.sh` → `stop.sh one` on the fleet
  from this branch (operators unchanged, images `control 2fe040d5` /
  `member 36f6343f`), 2026-11-12: **25/0, 70 PASS/0 FAIL, 10/0** — 105
  assertions, zero failures.
- **Teardown verified from the live APIs:** no `eqo.io/rosa-poc` namespaces,
  CRDs, Dataplane `rosa`, `rosa-kubeconfig` secret or EtcdClusters left;
  `eqo-rosa-vip` NLB gone; SG rules and `publicAccessCidrs` entries
  reverted; `eqo-rosa-control` role deleted; the appended `eqo-dp-admin`
  trust statement removed; the arm64 node uncordoned; no orphan
  `available` EBS volumes tagged for PVCs.

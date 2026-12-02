# ADR-0035: STS assume-role data-plane access — EKS access entries, no static service accounts

- **Status:** Accepted
- **Date:** 2026-11-11
- **Supersedes in part:**
  - [ADR-0001](0001-hub-and-spoke-outbound-agents.md) — for cloud data
    planes the outbound agent gateway is retired in favour of AWS-native
    identity (this ADR). The NAT'd on-prem transport ADR-0001 was written
    for remains open, owned by #22.
  - [ADR-0014](0014-mvp-hub-member-communications.md) — the static
    `quorum-control` ServiceAccount token and per-data-plane kubeconfig
    Secret are replaced for AWS data planes by STS assume-role (D1–D8).
    The kind/dev profile keeps the kubeconfig path unchanged.

## Context

ADR-0014's MVP transport gives the control operator a long-lived
ServiceAccount token per data plane, packaged as a kubeconfig Secret on
the management cluster. It was sized for the kind harness and named the
outbound agent gateway (ADR-0001) as the target state. Two facts retire
that direction for cloud data planes:

- **AWS supplies the identity.** The fleet's data planes are EKS Auto Mode
  clusters (1.37, `scripts/aws/params.env`, moved from `harness/aws/`
  by #45's layout split). Auto Mode always uses EKS
  access entries and cannot disable them; the `aws-auth` ConfigMap is
  only optionally enabled. Access entries are therefore the only
  mechanism that maps an AWS principal to a Kubernetes identity.
- **The control operator already has an AWS identity.** ADR-0031 D5 gives
  it an IRSA role on mgmt (`lbc.sh mgmt-role`), pinned to the exact
  ServiceAccount subject. Extending that identity with an assume-role
  edge is smaller than any agent protocol, and the network path already
  exists: every data-plane security group admits 443 from
  `FLEET_SUMMARY_CIDR` over the Transit Gateway.

Verified mechanisms (at source, 2026-11-11) the decision rests on:

| # | Claim |
|---|---|
| V1 | `aws eks create-access-entry --cluster-name <c> --principal-arn <role> --type STANDARD --username <u> --kubernetes-groups <g>` maps an IAM principal to Kubernetes username + groups. Auto Mode requires access entries. |
| V2 | An EKS bearer token is a presigned STS `GetCallerIdentity` URL with the `k8s-aws-v1.` prefix; it lives 15 minutes and presigning is a local SigV4 operation (no network call). The cluster name must be signed in the `x-k8s-aws-id` header (aws-iam-authenticator v0.7.24, `pkg/token/token.go`). |
| V3 | `stscreds.NewAssumeRoleProvider(sts.NewFromConfig(cfg), roleARN, opts)` assumes a role from the default credential chain; `control-operator/internal/awsnlb/client_sdk.go` already uses it under ADR-0031 D10's directional trust. |
| V4 | `eks:DescribeCluster` supports cluster resource-level scoping (`arn:aws:eks:<region>:<account>:cluster/<name>`), so the assumed role's AWS policy can be limited to its plane's cluster. |

## Decision

**D1 — The trust edge is directional: the mgmt IRSA identity assumes a
data-plane administration role.** One role per fleet in the dev
(single-account) shape — `<fleet>-dp-admin` — whose trust policy pins the
control operator's identity: the mgmt IRSA role as the `sts:AssumeRole`
principal (the edge the operator actually uses) and the mgmt OIDC
provider with the exact `system:serviceaccount:etcd-multicluster-operator:etcd-multicluster-operator-controller-manager`
subject as an `sts:AssumeRoleWithWebIdentity` pin. Both statements name
the same identity. No role on the data-plane side ever trusts a
management principal in reverse (ADR-0031 D10).

The role is **operator configuration, not a required Dataplane field**.
The `--aws-sts-role-arn` flag (a full role ARN) is the default role for
every `sts` Dataplane the instance reconciles: one control host per
region and environment level owns one known role for all its planes.
`Dataplane.spec.sts.roleARN` is an **optional per-plane override** — the
escape hatch for multiple hubs, because Dataplanes are cluster-scoped
and every operator instance on the management cluster watches them; a
flag configures one instance, while a spec field is shared by all of
them. This mirrors ADR-0031 D10's `--aws-nlb-assume-role-arn`. The
operator fails fast at startup when an `sts` Dataplane has neither a
per-plane `roleARN` nor the flag, exactly as it does for a missing
region (`--aws-region`). The production account split is therefore a
deployment parameter first and a per-plane override second, never a
second architecture.

**D2 — The dp-admin role carries no Kubernetes power of its own.** Its
AWS policy is `eks:DescribeCluster` on the fleet's cluster ARNs only —
enough to resolve the API endpoint and CA. Kubernetes permission comes
exclusively from the access entry → group → ClusterRole chain (D3).

**D3 — Kubernetes identity is an EKS access entry.** Each data plane gets
one `STANDARD` access entry whose principal is the dp-admin role, whose
Kubernetes username and group are `etcd-multicluster-control`. The
member-operator repo owns the matching `ClusterRole` and group-bound
`ClusterRoleBinding` (`config/rbac/control_role*.yaml`); the harness
applies them to every plane. The rules are the inventory of what the
control operator does on a data plane — Members, TargetGroupBindings,
namespaces, nodes, canary pods and coordinated drift-roll pod deletions,
and PKI Secrets — and no more. (Corrected 2026-12-02 by
[ADR-0050](0050-member-data-hygiene-and-crash-safe-inplace-intent.md), #4: the
control operator never created cleaner pods; its `pods` rule covers the #44
etcd-version canaries and the #48 drift-roll deletions only.)

**D4 — `Dataplane.spec` gains a mutable auth union.** `kubeconfigSecret`
(kind/dev) XOR `sts {clusterName, roleARN?, region?}`. `clusterName` is
required; `roleARN` and `region` are optional and fall back to the
operator's `--aws-sts-role-arn` and `--aws-region` flags (D1, D5). The
validating webhook enforces exactly-one-of and rejects a set-but-empty
field; the CRD requires at least one auth member. Auth fields are
mutable: switching transport rebuilds the data-plane client only;
members are untouched.

**D5 — The operator owns endpoint discovery and client construction.**
For an `sts` Dataplane the control operator assumes the role, calls
`DescribeCluster` for the endpoint and CA (cached ~15 minutes), and mints
a fresh presigned `GetCallerIdentity` bearer token per request through a
`RoundTripper`. Dataplane specs stay small, and
endpoint changes self-heal. Tokens are short-lived by construction.

**D6 — The harness never writes kubeconfig material for AWS.** `sts.sh`
owns IAM/trust, access entries, the mgmt `sts:AssumeRole` policy and the
control RBAC application; `deploy.sh` patches each Dataplane onto the
STS profile. `dp-rbac.yaml`'s ServiceAccount, token Secret and the
`<dp>-kubeconfig` Secrets stop being created.

**D7 — kind is unchanged.** The kind harness keeps the `kubeconfigSecret`
profile and `harness/manifests/dp-rbac.yaml`; the shared Dataplane
registry stays the kind shape and the AWS fleet overlays `spec.sts` on
top, the same way ADR-0032 overlays volume templates.

**D8 — Multi-hub scales by role, not by code.** Each controlling hub is
configured with its own `--aws-sts-role-arn` and gets its own dp-admin
role and access entry per data plane; nothing in the design assumes a
single hub (ADR-0009). A hub that needs a different role for one plane
sets `spec.sts.roleARN` on that Dataplane (D1).

## Consequences

+ Data-plane credentials are short-lived STS sessions refreshed by the
  SDK; no long-lived service-account token exists in AWS.
+ The management cluster stores no kubeconfig material for AWS data
  planes, and the data planes carry no control ServiceAccount.
+ The permission is the identity: AWS policy covers endpoint discovery
  and nothing else, while Kubernetes RBAC is one audited ClusterRole.
+ Endpoint and CA changes self-heal from `DescribeCluster`; there is no
  kubeconfig artifact to regenerate by hand.
+ The dev fleet keeps one account; the operator flag and the optional
  per-plane `roleARN` make the split-account production topology a
  deployment parameter.
− The design assumes AWS-side identity. A non-EKS or NAT'd on-prem data
  plane still needs a transport; that residual is owned by #22.
− The operator now depends on `eks:DescribeCluster`, and access-entry
  CRUD lives outside the cluster (harness scripts, or a future
  controller). Throttling is bounded by the 15-minute cache.
− `Member` CRs on data planes are still unguarded by a validating webhook
  (ADR-0018's consequence). The assumed role is the sole writer, which
  preserves rather than improves that posture; the admission question
  stays open under #18.
− IAM and access-entry changes are not reconciled by the operator; the
  AWS harness applies them, and `verify.sh` asserts the posture.

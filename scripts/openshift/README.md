# scripts/openshift — OpenShift (ROSA) layer

The OpenShift layers of #9: attach an existing ROSA HCP cluster to the
AWS test fleet and run both directions through it — the ROSA cluster as
a **data plane** under the EKS mgmt (part A) and the **control operator
on ROSA** driving the EKS data planes over real STS (part B). These
scripts run on the **host**, not in the devcontainer, on top of the AWS
fleet layers in [`scripts/aws/`](../aws/).

**Bindings (#45, D2).** Two gitignored bindings stack: the AWS fleet
binding (`scripts/aws/site.env`: profile, region, fleet) and, on top of
it, the OpenShift site binding (`site.env` here: the EXISTING cluster's
identifiers — context, API, infra id, VPC, node SG, bastion EIP, OIDC
issuer; `site.env.example` documents the shape,
`MCO_OPENSHIFT_SITE_ENV` redirects). The checked-in `params.env` is
only the layer's *shape*: object names and label keys. `lib.sh` sources
kind lib → AWS lib → OpenShift binding → OpenShift shape, failing
closed on every binding field. Run state is keyed by the AWS binding at
`$AWS_STATE_DIR/rosa` (rendered overlays, tokens, image refs), so a
second fleet or a second ROSA cluster never collides.

**The hydrate seam (#9 Phase 2).** The site binding's `ROSA_CLUSTER_ID`
selects the mode: SET — the seven fields describe a standing,
Red Hat-managed cluster (Phase 1's attach shape); EMPTY — there is no
existing cluster and the same seven fields come from RUN STATE instead:
`create.sh create <role>` writes `$AWS_STATE_DIR/rosa/cluster-<role>.env`
(cluster id, API URL, VPC, node SG, bastion EIP, OIDC issuer, the oc
context) and points `cluster.env` (the file `lib.sh` sources when
`ROSA_CLUSTER_ID` is empty) at it. One path either way — the layer
scripts and skills are the same, only the field source differs;
`create.sh` itself sources the AWS binding and both shapes but NOT the
OpenShift site binding (no cluster exists yet — the state file the seam
reads is its output, not its input).

**The control record + the control-plane target (#9 C3c, the mixed
fleet).** One binding may carry TWO created clusters: the ACTIVE record
(`cluster.env`, the seam's) defines the MEMBER side — the member
operator, the VIP, that cluster's network and images — while the
CONTROL record (`cluster-mgmt.env`, `lib.sh`'s `control_record()`/`
control_field()`, read by sed, never sourced) names the cluster the
fleet's control plane lives on. The control-plane TARGET resolves the
way `scripts/aws/deploy.sh` resolves its own (D2a, ADR-0047 — a
parameter, never a fork): `CONTROL_PLANE_CTX` (an external control
cluster's context in the caller's own kubeconfig), else the shape's
EKS control member (phase 1 — `kcc()` then issues the exact kubectl
invocation `kc mgmt` did, byte-identical), else the control record's
context. `kcc()` is the client; `mgmt_cond_true` reads through it; the
control role's OIDC issuer and the node-SG opening's CIDR come from the
control side, never the active member record's (a member plane is
IAM-free). `lib.sh`'s `puller_token()` verifies the cached puller token
against the cluster it is used on and re-mints it when the OTHER
record's was cached (one token file per binding, two clusters).

**Labels.** Every object these scripts create carries
`eqo.io/openshift=<plane>` (k8s label — a colon is invalid in a k8s label
key); AWS objects additionally carry the tag `eqo:openshift=<plane>` and the
fleet's `eqo:fleet` tag. Teardown scopes to these, never to name
patterns.

**Operate the layer via `skills/`.** The `mco-rosa-*` catalog entries
arrive with #9's skills chunk, one per layer, versioned with the code
(a change to a verb here updates its skill in the same pull request). Until then
the scripts are the interface.

| Script | What it owns |
|---|---|
| `create.sh` | Phase 2 cluster creation (runs BEFORE any cluster exists — sources the AWS binding + both shapes, not the site binding): `preflight` (rosa CLI/login, cluster-count headroom, the version pin read live, VPC/EIP quota, machine-CIDR freedom, the keep-set), `account-roles` / `operator-roles` (the fleet's rosa IAM + the managed OIDC config, idempotent), `create <mgmt\|dp>` (the VPC + bastion stacks from the fleet's own vendored templates — a hosted cluster REQUIRES a pre-configured VPC, and the fleet pattern gives the one egress EIP the network layer's allowlist append needs — then `rosa create cluster --hosted-cp`, amd64 machine pool (D7, a compute choice — nothing is cordoned), poll to ready, `rosa create admin` + oc login, and the state record `cluster-<role>.env` + the `cluster.env` hydration pointer), `delete <mgmt\|dp>` (the cluster, the role-prefixed IAM, the stacks, a report-only residual sweep), `status` |
| `preflight.sh` | read-only pre-flight: AWS identity, the oc session (cluster-admin), the fleet kubeconfig, the ROSA VPC's summary-CIDR→TGW routing, the ROSA OIDC provider's IAM registration, the fleet image digests, cert-manager on ROSA |
| `network.sh` | `attach`/`detach`: the ROSA VPC on the fleet TGW (delegated to the fleet's tgw layer — one path, any VPC ID attaches the same way); `up`/`down`: the additive node-SG ingress (the mgmt VPC CIDR only, derived from the fleet shape) and the EKS `publicAccessCidrs` append/remove of the ROSA bastion EIP |
| `images.sh` | the fleet ECR images copied into the ROSA internal registry (skopeo `--all --preserve-digests`, `--dest-creds` from the oc token; the operand is the composed index under the same digest, and a stale single-arch imagestream is deleted and re-copied), the puller SA + per-namespace pull secrets, `verify` read-back of the imagestreams |
| `iam.sh` | `up`: the control operator's AWS role (web-identity trust on the CONTROL side's OIDC provider — the standing cluster's or the control record's, never the active member record's — plus the sts and NLB-lifecycle inline policies) and the dp-admin trust append; `down`: the reversal — only the appended statement removed, the mgmt IRSA pin preserved verbatim |
| `deploy.sh` | `cert-manager`: the pinned upstream manifest (`CERT_MANAGER_VERSION`, the same one the kind and EKS layers apply — preflight reads back its object names) on the ACTIVE record's cluster, before either operator (the webhooks and the member certificate issuance need it; the namespace/CRDs are unlabelled upstream infrastructure, so teardown's label sweep leaves them); part A: member-operator on ROSA + `Dataplane/<plane>` on the control-plane target (the EKS control member, `CONTROL_PLANE_CTX`, or the control record; kubeconfigSecret profile — the recorded deviation, OpenShift has no EKS access entries); part B: control-operator on the control side's ROSA cluster (projected SA token → the control role → dp-admin → the planes' access entries) + the sts-profile Dataplanes in the fleet's gp3 shape; `vip up\|down\|sync`: the HAProxy VIP (part A's external endpoint tier; `sync` reads the quorum inventory through the control-plane target) |
| `verify.sh` | the assertion battery for both parts (Dataplane/EtcdCluster conditions, member pods, PVCs, SCC posture, the NLB pool, consumer `etcdctl endpoint health` through both endpoint tiers) and the two pilot quorums: `pilot-a` (1 member on the ROSA plane, external VIP), `pilot-b` (3 members on the fleet's first three planes, `aws-nlb`) |
| `teardown.sh` | label-scoped reversal of everything above (delegating to the layer `down` verbs the way the fleet lifecycle composes its layers), leaving the ROSA cluster standing and clean |

**Blast radius.** Only `eqo.io/openshift`-labelled objects and the IAM
objects carrying the layer's tags. The ROSA cluster, its Red
Hat-managed route tables and node-SG rules, the managed NLB and the
`rosa-vpc`/`bastion` CFN stacks are never touched by the ATTACH layers
(`create.sh` owns the `$FLEET-rosa-<role>-vpc`/`-bastion` stacks it
creates, and its `delete` removes exactly those); the control
operator's NLB pool is its own, never the fleet's (two operators must
not co-own one NLB).

## PoC provenance (historical)

This layer is the `9-openshift-poc` PoC tooling migrated (#9's #45
hand-off note), split into layer scripts and re-bound to the site
binding model. The PoC ran both parts green on the standing ROSA `dev`
cluster (verify battery **25 passed, 0 failed**, 2026-11-12) with zero
operator-code changes, and was fully torn down. What the PoC had to
change around the stock fleet harness:

| # | Change | Where | Kind | Notes |
|---|--------|-------|------|-------|
| 1 | ROSA node SG ingress: tcp/2379 + the NodePort range from the mgmt VPC | AWS, additive | infra | Mirrors the fleet's own NodePort-range rule; narrower (mgmt VPC only, not the summary CIDR). |
| 2 | EKS `publicAccessCidrs` on the data planes: append the ROSA VPC's bastion EIP | AWS, additive | infra | Same mechanism the fleet uses for cluster-to-cluster API access. |
| 3 | Images copied ECR → ROSA internal registry (`skopeo copy --all`) + docker-registry pull secret per namespace | ROSA | infra | ROSA nodes cannot pull from the fleet ECR (no node-role credentials). The internal-registry copy keeps the same images; a 90-day SA token fronts the pull secret. |
| 4 | Registry `defaultRoute` enabled | ROSA, additive | infra | Needed for the host-side `skopeo` push; reverted at teardown. |
| 5 | `dp-rbac.yaml` (the kind profile's control identity: SA + ClusterRole + long-lived token Secret) applied on ROSA; kubeconfig Secret on mgmt | both | profile | **The one real deviation**: mgmt→ROSA uses the `kubeconfigSecret` profile because OpenShift has no EKS access entries. Long-lived SA tokens are the kind profile's documented harness posture (ADR-0014), not a product answer for OpenShift. |
| 6 | The control operator's AWS role: web-identity trust on the ROSA OIDC provider + `sts:AssumeRole` on dp-admin + the NLB lifecycle policy scoped to its own pool | AWS, additive | identity | IRSA's mechanism transplanted to OpenShift: projected SA token + `AWS_ROLE_ARN`/`AWS_WEB_IDENTITY_TOKEN_FILE`. No static credentials anywhere. |
| 7 | dp-admin trust: appended a second statement allowing the ROSA control role | AWS, additive | identity | The mgmt IRSA pin is preserved verbatim; teardown removes only the appended statement. |
| 8 | Control-operator Deployment patches: AWS flags (`--aws-region`, `--aws-sts-role-arn`, `--aws-nlb-*`) + projected token volume + web-identity env | ROSA, kustomize overlay | deploy | Same overlay pattern as the fleet's deploy layer; zero operator-code changes. |
| 9 | VIP render: nodeSelector/tolerations dropped, internal-registry image, `hostnetwork-v2` SCC granted to the namespace default SA | ROSA | deploy | The kind VIP shape on OpenShift. |
| 10 | Member pod admits under the default `restricted-v2` SCC (no custom SCC, no `anyuid`) | — | **no change** | The PVC-backed member pod carries no securityContext and needs none on OpenShift: PSA on new namespaces is audit/warn only, and the SCC assigns UID/fsGroup. No cleaner pod exists: stale data is wiped by the member pod's own `wipe-stale-data` init container, scoped to its claim, with no securityContext (ADR-0050, #4). |

**Operator code changes: none.** Both operators ran the exact `main`
images the fleet runs, so no rebuild was needed and the EKS fleet's
standing deployment was untouched; kind and EKS regressions stayed
green by construction (all changes additive under this directory).

## Gaps recorded for #9 (not solved here)

- **mgmt→ROSA auth**: kubeconfigSecret + long-lived SA token (row 5).
  The product answer for OpenShift planes is an operator-side
  STS/OIDC profile or short-lived credential projection — #9 scope.
- **Endpoint tier on OpenShift planes**: the `aws-nlb` provider needs a
  Load Balancer Controller on the plane to reconcile
  TargetGroupBindings; none runs on ROSA, so part A uses
  `provider: external` + the harness HAProxy VIP. An LBC-on-ROSA (or a
  provider that registers pod-IP targets directly) is #9 scope.
- **Member pod securityContext**: absent; admitted under restricted-v2
  with warnings only. A product hardening pass should set
  `seccompProfile: RuntimeDefault` (+ `runAsNonRoot`) explicitly so
  PSA-`enforce: restricted` namespaces work — a one-line
  member-operator change, deliberately not made here.
- **ROSA HCP mixed-arch**: nothing is cordoned (#71). The operand is
  the composed amd64+arm64 index (the internal-registry copy keeps the
  ECR rung's digest) and the first-party images are multi-arch, so pilot
  A ASSERTS that the member plane's operand index serves both arches
  instead of steering pods off arm64 workers. Teardown still uncordons
  a `cordoned-nodes` list left by a pre-#71 run. Created clusters keep
  the amd64 machine pool (D7) as a compute choice, not an operand gate.

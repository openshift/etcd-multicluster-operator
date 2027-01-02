# ADR-0061: OLM Packaging, Operator Icons, Dependabot, and ROSA HCP Distribution

- **Status:** Accepted
- **Date:** 2027-01-01
- **Work items:** Packaging & distribution for ROSA HCP; CI/release workflow follow-on tracked in `#64`.

## Context

The project has two independent Go operators (`etcd-multicluster-control-operator`
for the management cluster and `etcd-multicluster-member-operator` for each
data-plane cluster) coordinated by the `etcd-multicluster-operator` superproject.
Until now, OpenShift/ROSA HCP launches deployed both operators via kustomize
overlays and imperative scripts (`scripts/openshift/deploy.sh`), with no OLM
`registry+v1` bundles, no File-Based Catalog (FBC), no repository/OperatorHub
icons, and no Dependabot automation. Additionally, `control-operator` consumed
`member-operator` via a local `replace => ../member-operator` directive plus a
committed `vendor/` tree, which prevents standalone Go tooling (including
Dependabot `gomod`) from running inside `openshift/etcd-multicluster-control-operator`.

## Decision

1. **Two distinct `registry+v1` OLM packages behind one unified superproject FBC:**
   - `etcd-multicluster-member-operator` produces its own FIPS 140-3 multi-arch
     manager image (`ghcr.io/openshift/etcd-multicluster-member-operator`) and
     multi-arch `registry+v1` bundle (`-bundle`), bundling the `Member` CRD,
     `PriorityClass/etcd-multicluster-member`, `ClusterRole/etcd-multicluster-control`,
     metrics `NetworkPolicy`, and OLM `webhookdefinitions`. Data planes remain
     cloud-IAM-free and cert-manager-free.
   - `etcd-multicluster-control-operator` produces its own FIPS 140-3 multi-arch
     manager image (`ghcr.io/openshift/etcd-multicluster-control-operator`) and
     multi-arch `registry+v1` bundle (`-bundle`), bundling `EtcdCluster` and
     `Dataplane` CRDs, metrics/webhook `NetworkPolicy` objects, OLM
     `webhookdefinitions`, and a pre-mounted projected `sts.amazonaws.com`
     `ServiceAccountToken` volume for ROSA HCP STS web identity.
   - `etcd-multicluster-operator` (superproject) owns the single unified
     multi-package FBC catalog (`ghcr.io/openshift/etcd-multicluster-operator-catalog`)
     containing both packages in channel `alpha` (`hack/build-fleet-catalog.py`),
     plus ROSA HCP OLM install manifests (`hack/render-rosa-install.py`). No
     per-submodule standalone FBC catalogs are published.
   - CSV provider and support attribution is `Red Hat`, with
     `Stephen Cuppett <scuppett@redhat.com>` as maintainer; each operator repo
     also carries `config/community/ci.yaml` (`updateGraph: semver-mode`) for
     future `community-operators-prod` submission.

2. **SDK-free bundle & catalog generation with three operator adaptations for OLM on ROSA HCP:**
   - **`member-operator/cmd/main.go`:** When `--webhook-cert-path` is supplied
     (OLM `webhookdefinitions` mounts `/apiserver.local.config/certificates/apiserver.{crt,key}`),
     skip self-managed `WebhookCerts` while keeping `SetupMemberWebhookWithManager`
     registered. Plain kustomize/kind/EKS installs omit `--webhook-cert-path` and
     retain self-managed PKI unchanged.
   - **`control-operator/cmd/main.go`:** Add typed environment-variable fallbacks
     for operational CLI flags (`AWS_REGION`, `AWS_STS_ROLE_ARN`, `AWS_NLB_*`,
     `WATCH_NAMESPACE`, `ENDPOINT_PORT_RANGE`, `MAX_CONCURRENT_RECONCILES`,
     `DATAPLANE_QPS`, `DATAPLANE_BURST`, `AUTO_REPLACE_MODE`) with explicit CLI
     flags taking precedence and malformed numeric env vars failing closed, so
     ROSA HCP `Subscription.spec.config.env` declaratively configures the operator
     across OLM upgrades.
   - **`control-operator/internal/controller/dataplane_controller.go`:** Accept
     both `etcd-multicluster-member-operator-webhook-service` (kustomize) and
     `etcd-multicluster-member-operator-controller-manager-service` (Classic OLM's
     generated `<deployment>-service` name) in the operational webhook
     `EndpointSlice` probe.
   - **SCC and memory posture:** Both CSV Deployments set
     `openshift.io/required-scc: restricted-v2`, `runAsNonRoot: true`, omit
     `runAsUser`, ship `256Mi` memory requests with no limits (ADR-0047
     busy-cluster OOM finding), and keep CSV `permissions` restricted to
     `coordination.k8s.io/leases` and `""/events` (never `secrets`) because
     Classic OLM promotes `permissions` cluster-wide under `AllNamespaces`.

3. **Artwork and OperatorHub icons:**
   - Each repository stores its full-resolution `2048x2048` logo as
     `*-icon-original.png`, a scaled `112x112` 8-bit colormap `PNG8` (`<= 10 KiB`)
     `*-icon.png` floated in `README.md` and embedded in CSV `spec.icon` and
     `opm init --icon`, and a `1280x640` `docs/assets/social-preview.png` for
     GitHub Open Graph previews.

4. **Standalone Go modules and Dependabot:**
   - Retire `control-operator`'s local `replace => ../member-operator` and
     committed `vendor/` tree in favor of a real module dependency on
     `github.com/openshift/etcd-multicluster-member-operator` (local multi-repo
     hacking uses a gitignored `go.work`).
   - Enable weekly grouped `.github/dependabot.yml` across all three repos
     (holding `k8s.io/*` and `go.etcd.io/*` minor/major upgrades intentional),
     with daily `gitsubmodule` updates on the superproject as the interim
     zero-Actions pointer-advancement mechanism.
   - GitHub Actions workflows (Tier-1 PR gates, Dependabot auto-approve/merge,
     instant `repository_dispatch` submodule advancement, and native
     `ubuntu-latest` + `ubuntu-24.04-arm` CGO FIPS release pipelines) are held on
     `#64` until `openshift` org Actions vs. Prow policy is finalized; runnable
     local `Makefile` targets serve packaging in the interim.

## Consequences

- **Positive:** One `CatalogSource` exposes both operators with icons in ROSA HCP
  OperatorHub while preserving strict separation between management and
  cloud-IAM-free data-plane clusters; `control-operator` builds cleanly
  standalone and works with Dependabot `gomod`; zero throwaway packaging code
  when `#64` wires automated releases.
- **Trade-offs / limitations:** Classic OLM `webhookdefinitions` is used today
  (ROSA HCP's production OperatorHub engine); OLM v1 `ClusterExtension` webhook
  packaging will be a bundle-only update once OLM v1 webhook support matures,
  since both operator binaries already accept `--webhook-cert-path`. Until `#64`
  enables Actions, multi-arch `arm64` FIPS builds from an `x86_64` host use
  Podman QEMU emulation and submodule pointer updates run daily via Dependabot
  rather than instantaneously on merge.

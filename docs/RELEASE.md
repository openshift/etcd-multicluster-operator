# Releasing & OLM Packaging

This project ships five digest-pinned multi-arch (`linux/amd64`, `linux/arm64`)
container artifacts under `ghcr.io/openshift/`:

| Repository | Artifact | Image |
|---|---|---|
| `member-operator` | FIPS Manager | `ghcr.io/openshift/etcd-multicluster-member-operator:vX.Y.Z` |
| `member-operator` | OLM Bundle (`registry+v1`) | `ghcr.io/openshift/etcd-multicluster-member-operator-bundle:vX.Y.Z` |
| `control-operator` | FIPS Manager | `ghcr.io/openshift/etcd-multicluster-control-operator:vX.Y.Z` |
| `control-operator` | OLM Bundle (`registry+v1`) | `ghcr.io/openshift/etcd-multicluster-control-operator-bundle:vX.Y.Z` |
| `etcd-multicluster-operator` | Unified Multi-Package FBC | `ghcr.io/openshift/etcd-multicluster-operator-catalog:vX.Y.Z` |

Automated CI/release workflows are tracked in `#64`. Until `#64` lands, run the
reproducible `Makefile` targets below in strict dependency order.

---

## Release Order

### 1. `etcd-multicluster-member-operator`

```bash
cd member-operator
make test lint api-lint
# Build & push multi-arch FIPS manager image, recording digest:
podman manifest create ghcr.io/openshift/etcd-multicluster-member-operator:v0.1.0
podman build --platform linux/amd64,linux/arm64 \
  --manifest ghcr.io/openshift/etcd-multicluster-member-operator:v0.1.0 .
podman manifest push --all --digestfile dist/manager.digest \
  ghcr.io/openshift/etcd-multicluster-member-operator:v0.1.0

MEMBER_IMG="ghcr.io/openshift/etcd-multicluster-member-operator@$(cat dist/manager.digest)"
make bundle VERSION=0.1.0 IMG="$MEMBER_IMG"
make bundle-build VERSION=0.1.0
podman manifest push --all --digestfile dist/bundle.digest \
  ghcr.io/openshift/etcd-multicluster-member-operator-bundle:v0.1.0
```

### 2. `etcd-multicluster-control-operator`

```bash
cd control-operator
make test lint api-lint
podman manifest create ghcr.io/openshift/etcd-multicluster-control-operator:v0.1.0
podman build --platform linux/amd64,linux/arm64 \
  --manifest ghcr.io/openshift/etcd-multicluster-control-operator:v0.1.0 .
podman manifest push --all --digestfile dist/manager.digest \
  ghcr.io/openshift/etcd-multicluster-control-operator:v0.1.0

CONTROL_IMG="ghcr.io/openshift/etcd-multicluster-control-operator@$(cat dist/manager.digest)"
make bundle VERSION=0.1.0 IMG="$CONTROL_IMG"
make bundle-build VERSION=0.1.0
podman manifest push --all --digestfile dist/bundle.digest \
  ghcr.io/openshift/etcd-multicluster-control-operator-bundle:v0.1.0
```

### 3. `etcd-multicluster-operator` (Unified Multi-Package FBC)

```bash
CONTROL_BUNDLE="ghcr.io/openshift/etcd-multicluster-control-operator-bundle@$(cat control-operator/dist/bundle.digest)"
MEMBER_BUNDLE="ghcr.io/openshift/etcd-multicluster-member-operator-bundle@$(cat member-operator/dist/bundle.digest)"

make catalog VERSION=0.1.0 CONTROL_BUNDLE_REF="$CONTROL_BUNDLE" MEMBER_BUNDLE_REF="$MEMBER_BUNDLE"
make catalog-build VERSION=0.1.0
podman manifest push --all --digestfile dist/catalog.digest \
  ghcr.io/openshift/etcd-multicluster-operator-catalog:v0.1.0

CATALOG_REF="ghcr.io/openshift/etcd-multicluster-operator-catalog@$(cat dist/catalog.digest)"
make rosa-install-manifests VERSION=0.1.0 CATALOG_REF="$CATALOG_REF"
```

### 4. First-Publish GHCR Visibility Checklist

Newly pushed GHCR packages default to **Private**. Before testing anonymous
pulls from ROSA HCP, verify all five packages are **Public** under the
`openshift` org package settings:
- `etcd-multicluster-member-operator`
- `etcd-multicluster-member-operator-bundle`
- `etcd-multicluster-control-operator`
- `etcd-multicluster-control-operator-bundle`
- `etcd-multicluster-operator-catalog`

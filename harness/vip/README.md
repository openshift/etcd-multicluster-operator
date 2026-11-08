# VIP — the kind-harness L4 endpoint

The VIP is the local stand-in for an internal NLB with `ip` targets
(ADR-0010/0022): one stable address fronting every quorum member, so a
consumer (kube-apiserver) points at `status.endpoint` and never at
individual members. On kind it is a `hostNetwork` HAProxy deployment on
the mgmt node, in TCP mode with TCP health checks; client mTLS passes
straight through (ADR-0003) — the VIP never terminates TLS.

## Image

Built in-harness (`make images`, `harness/images.sh`) and pushed to the
local kind registry as `kind-registry:5000/etcd-quorum-vip:dev`, like
every other component image.

- **Base**: `registry.access.redhat.com/ubi9/ubi@sha256:1963e00991088221a3405be7eb315a3dbc0be0f1f7440f0bd537d481cf33c83e`
  — official Red Hat UBI9, digest-pinned.
- **HAProxy**: installed with `dnf install -y haproxy` from the public
  UBI9 appstream — `haproxy-2.8.14-3.el9_8.2.x86_64` (official Red Hat
  RPM; needs no entitlement certificates).
- **User**: `65532` (non-root). Verified as this uid: HAProxy binds
  `:22379` (unprivileged port), reads the ConfigMap-mounted config
  (default mount mode 0644), creates its stats socket and pidfile under
  `/tmp`, and performs graceful `-sf` reloads — old master drains and
  exits while the new master keeps the listener serving. HAProxy's own
  `-p` pidfile option is a no-op in foreground (`-db`) mode, so the
  container loop tracks master pids itself.

### Why not `registry.access.redhat.com/ubi9/haproxy-2.6`

Red Hat publishes no standalone UBI HAProxy container. That repository
(and the `ubi9/haproxy-2.4` fallback) do not exist — the registry returns
`Repo not found` for both while itself being healthy (`ubi9/ubi-minimal`
resolves; probed 2026-11-08). The UBI9 image set is `ubi9`, `ubi9-init`,
`ubi9-micro`, `ubi9-minimal` plus language runtimes. The HAProxy
containers Red Hat does ship (e.g. `rhosp-rhel9/openstack-haproxy`,
`rhceph/rhceph-haproxy-rhel8`) live on the authenticated
`registry.redhat.io` and are catalog-labeled product components not meant
for individual installation. The harness therefore builds its own VIP
image from an official Red Hat base and Red Hat RPM — the same pattern
the operand and operator images already use.

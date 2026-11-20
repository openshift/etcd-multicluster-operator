# VIP — the kind-harness L4 endpoint

The VIP is the local stand-in for an internal NLB with `ip` targets
(ADR-0010/0022/0030): one stable address for the whole fleet, with one
listener port per quorum, so a consumer (kube-apiserver) points at
`status.endpoint` and never at individual members. On kind it is one
shared `hostNetwork` HAProxy deployment on the mgmt node, in TCP mode
with TCP health checks; client mTLS passes straight through (ADR-0003) —
the VIP never terminates TLS.

**kind is unchanged by ADR-0031.** The control operator's `aws-nlb`
endpoint provider is the AWS profile's implementation of this same tier:
the operator owns the fleet NLB, per-quorum target groups and listeners,
and `TargetGroupBinding`s drive the planes' Load Balancer Controllers.
Kind keeps `provider: external` and this HAProxy VIP — it is still the
local stand-in, and the `external` path is untouched.

## Shape

- A pod, not a podman container on the kind network: a podman container
  would get a dynamic IP and `podman -p` publishes on the host, not on a
  kind node — there would be no stable address for `spec.endpoint.host`
  or a certificate SAN. The `hostNetwork` deployment on the mgmt node
  binds the node's IP, which is stable and reachable from every cluster.
  This deliberately deviates from ADR-0010's durability rule (never
  exclusively in a management cluster) because the mgmt node is the only
  shared node on a single-host harness; the EKS profile implements that
  rule as a dedicated, cluster-less VIP VPC (ADR-0031 D9), and the kind
  suite compensates by drilling VIP death and recovery.
- **One deployment, one section pair per quorum.** `vip.sh` sweeps every
  live `EtcdCluster` in every namespace and renders a `frontend`/`backend`
  pair for each quorum whose published `status.endpoint` is on the VIP
  host: the bind port is the one in that URL. No quorum declares a port
  (#36, ADR-0043) — the control operator picks each from its
  `--endpoint-port-range` (kind: `22379-22428`, set in
  `kustomize/control-operator/patch-manager-args.yaml`; production
  profiles use `2379-2428`) and publishes it, so neighbouring quorums
  cannot collide and a freed port is reused. A quorum with no published
  endpoint yet is skipped until the next watch cycle. An `external` VIP
  owner (this one, an IaC NLB, HAProxy) reads the port from
  `status.endpoint` instead of declaring it.
- **Backends are dynamic member endpoints.** Each backend is a member's
  advertised client URL, `nodeIP:<nodePort>` where the NodePort was
  assigned by the plane's API server (ADR-0030). The VIP is port-agnostic
  by construction: it parses host and port from `status.endpoints`.
- L4 TCP passthrough with `option tcp-check` health checks. A plain TCP
  connect is the same check an NLB performs; a member that answers TCP
  but cannot serve is a known blackhole risk, absorbed by client
  reconnect and measured by the consumer suite rather than papered over.
- A member failing two 1s checks is marked down (~2s) and its
  established sessions are reset (`on-marked-down shutdown-sessions`,
  HAProxy 2.8), so a client pinned to it reconnects and is redispatched
  to a healthy member. Without the reset, `timeout server 3600s` means
  HAProxy never notices a dead pinned connection and a consumer rides
  the dead backend through the whole member restart — measured as a
  ~6.9s unready stretch in #17's rolling-update act before the fix.
- The config lives in a ConfigMap mounted at `/etc/haproxy`; the
  container watches its checksum and reloads with `haproxy -sf` (the new
  master inherits the listening sockets while the old drains), so a
  retarget never drops any listener. ConfigMap→file propagation is
  kubelet-bound (up to ~1 minute on kind); the harness-side watch loop
  (`vip.sh watch`) applies a new ConfigMap within 3s of any quorum's
  `status.endpoints` changing.

## Files

- `Containerfile` — the image (see below).
- `haproxy.cfg.tpl` — the HAProxy config: an `__SECTIONS__` placeholder
  where `vip.sh` renders one frontend/backend pair per quorum; the single
  source of the config.
- `configmap.yaml.tpl` — ConfigMap wrapper; `vip.sh` injects the
  rendered config as `__HAPROXY_CFG__`.
- `deployment.yaml` — the shared fleet-level `hostNetwork` deployment
  pinned to the mgmt node, running the reload loop.
- `vip.sh` — the controller: `up | down | status | apply | watch`.
  `apply` renders ONE ConfigMap from every live quorum's
  `status.endpoints` (the way a target-group controller retargets an NLB)
  and skips no-op applies; `watch` runs `apply` every 3s, pidfile-guarded
  against double starts. Run inside the devcontainer (`make vip-up` /
  `vip-down` / `vip-status`); `scripts/kind/deploy.sh` brings it up and starts
  the watch loop, `scripts/kind/clusters.sh destroy` stops it.

## Image

Built in-harness (`make images`, `scripts/kind/images.sh`) and pushed to the
local kind registry as `kind-registry:5000/etcd-quorum-vip:dev`, like
every other component image.

- **Base**: `registry.access.redhat.com/ubi9/ubi@sha256:1963e00991088221a3405be7eb315a3dbc0be0f1f7440f0bd537d481cf33c83e`
  — official Red Hat UBI9, digest-pinned.
- **HAProxy**: installed with `dnf install -y haproxy` from the public
  UBI9 appstream — `haproxy-2.8.14-3.el9_8.2.x86_64` (official Red Hat
  RPM; needs no entitlement certificates).
- **User**: `65532` (non-root). Verified as this uid: HAProxy binds the
  listener ports (unprivileged: the operator's 22379-22428 range),
  reads the ConfigMap-mounted config (default mount mode 0644), creates
  its stats socket and pidfile under `/tmp`, and performs graceful `-sf`
  reloads — old master drains and exits while the new master keeps every
  listener serving. HAProxy's own `-p` pidfile option is a no-op in
  foreground (`-db`) mode, so the container loop tracks master pids
  itself.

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

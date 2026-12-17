---
name: mco-launch-kind
description: "Bring up the kind lab in the devcontainer: make dev-up (the container, proven to run THIS checkout), verify-env (tool parity), clusters-up (five kind clusters on rootless podman + the local registry), registry-up, images (operators, VIP, oracle and the operand respins pushed by digest) and deploy (cert-manager, both operators, Dataplanes, the HAProxy VIP and its watch loop), every step with a read-back. Carries the reset rule (a CRD shape change means clusters-down/up, never a reuse) and the kind-AWS parity checklist in references/parity.md. CI equivalent: the Makefile's kind targets."
---

# Launch the kind lab (devcontainer, clusters, registry, images, deploy)

The local lab: five kind clusters (`mgmt` + `dp1`–`dp4`) on rootless
podman, a local registry, and the system under test deployed from
locally built images — the environment every kind gate and suite runs
against. Everything cluster-facing runs INSIDE the devcontainer
(`eqo-dev`) through the Makefile's `in-dev` wrapper; the host only
needs rootless podman with its user socket active. The kind fleet is
also the parity reference for the AWS fleet — what differs and what
must never drift is [`references/parity.md`](references/parity.md).

CI equivalent: the Makefile targets this skill walks
(`dev-up`, `verify-env`, `clusters-up`, `registry-up`, `images`,
`deploy`).

## Inputs

- No AWS binding: kind needs none. Step 0 confirms the devcontainer
  instead (the contract extension in `skills/README.md`).
- The repository checkout with both submodules initialized
  (`make images` builds from `control-operator/` and
  `member-operator/`).
- Host prerequisites: rootless podman with the user socket
  (`systemctl --user enable --now podman.socket`); the socket is
  bind-mounted into the devcontainer, which drives podman through it.

## Preconditions

The devcontainer must run THIS checkout (Step 0 proves the bind mount —
a container created from another checkout keeps executing that tree
while `make` reads the current one, and gates go green for code you are
not looking at). A devcontainer recreated after the kind clusters
existed starts UNATTACHED from the kind network: every cluster call
then fails with `dial tcp <kind-ip>:6443: i/o timeout` and reads like a
dead cluster — `make clusters-up` re-attaches it (clusters.sh does it
at create time).

## Procedure

### Step 0: confirm the devcontainer runs THIS checkout
Command:
    podman container inspect eqo-dev --format '{{.State.Status}} {{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' | head -2
Expect: `running` on the first line, then the host path the container bind-mounts at /workspaces/etcd-multicluster-operator
Success: the devcontainer is running and its bind-mount source is this checkout's path — every later step executes this tree
On failure: stop — run `make dev-down dev-up` from THIS checkout and re-run this step
Idempotent: yes (read-only)
CI equivalent: the Makefile's `dev-up` dependency on every target

### Step 1: ensure the devcontainer is up
Command:
    make dev-up
Expect: either `eqo-dev started (socket: <path>)` or `eqo-dev already running`
Success: the container exists and runs (the target builds the image when absent — cached layers make this fast — and is a no-op when the container is up)
On failure: stop — a build failure names the missing layer prerequisite; a socket failure means the user podman socket is not active (see Inputs)
Idempotent: yes (explicitly)
CI equivalent: `make dev-up`

### Step 2: verify the tool parity
Command:
    make verify-env
Expect: PASS lines for podman (socket reachable, rootless, version), kind, kubectl, kubebuilder, go, etcdctl, git, jq, make
Success: every tool answers inside the devcontainer, and podman is rootless through the mounted socket — the lab's whole toolchain is present before anything is created
On failure: stop — rebuild the devcontainer (`make dev-down dev-up`) when a tool is missing; the toolset is baked at build time, so a plain restart reuses the old image and fails identically
Idempotent: yes (read-only checks)
CI equivalent: `make verify-env`

### Step 3: create the kind clusters and the local registry
Command:
    make clusters-up
Expect: per cluster `cluster <c> already exists` or the kind create output, the kubeconfig fixup lines (`<c> apiserver -> https://<ip>:6443`), registry start (first run only) and containerd pinning lines, ending `all clusters ready: mgmt dp1 dp2 dp3 dp4`
Success: `make clusters-status` (the next command) reports every cluster healthy — the target creates the five clusters from the checked-in template, rewrites each kubeconfig to its node IP (reachable from the devcontainer once attached to the kind network), starts the registry ON the kind network (rootless podman's pasta default cannot join bridge networks — a registry found off-network is recreated), and pins `kind-registry` in every node's `/etc/hosts` and containerd config
On failure: stop — report the failing cluster's kind output; a cluster stuck creating usually means the kind network or the podman socket (re-run Step 2)
Idempotent: yes (existing clusters and the running registry are no-ops)
CI equivalent: `make clusters-up`

### Step 4: read back the clusters' health
Command:
    make clusters-status
Expect: the `kind get clusters` list (mgmt dp1 dp2 dp3 dp4) and per cluster `<c>: healthy (apiserver <ip>:6443)` or `<c>: NOT reachable`
Success: all five clusters are listed and healthy — the kubeconfig state file (`state/kubeconfig`) carries the five `kind-*` contexts the deploy and the suites use
On failure: stop — a NOT-reachable cluster after a fresh `clusters-up` is the devcontainer's kind-network attachment (see Preconditions); after a host reboot it is the whole fleet on new IPs: `make clusters-down` then re-run Step 3, and re-run Step 5 before Step 6 (the recreated registry is empty)
Idempotent: yes (read-only)
CI equivalent: `make clusters-status`

### Step 5: ensure the registry, publish the ladder's composed indexes and the images
Command:
    make registry-up
    for n in V0 V1 V2; do
      ver="$(sed -n "s/^ETCD_DELIVERED_${n}=\"\([0-9.]*\)\".*$/\1/p" scripts/lib.sh)"
      bash scripts/operand-pin.sh publish "$ver" --target kind-registry --offline | grep -E '^(publish\.|operand\.source)'
    done
    # the committed act-pair chain's rungs (the update suite's offline fallback chain, #71)
    for ver in $(sed -n 's/^rung\.[a-z0-9]*\.version=//p' scripts/operand-pairs.cache.env); do
      bash scripts/operand-pin.sh publish "$ver" --target kind-registry --offline | grep -E '^(publish\.|operand\.source)'
    done
    make images
Expect: registry-up's pinning lines (or the already-attached no-op); per ladder rung and per rung of the committed act-pair chain `operand.source=cache` and `publish.verified=digest-equal,archs=amd64,arm64` (the host-side compose-and-publish of the rung's two official payload components into the registry's `etcd-payload` repo, read back after the push); then, from `make images`, per image a build and `pushed kind-registry:5000/<image>:dev` line, the ladder lines (`rung <X.Y> (<X.Y.Z>) ... already in the registry (both arches read back)`) and the respin lines (`respinned sha256:<digest> (digest preserved, both arches read back)`, or `respin <digest> already published` on a re-run). Add `--platform linux/amd64,linux/arm64` to `scripts/kind/images.sh <operators|vip|oracle>` to build a first-party image as a multi-arch list (read back per arch; the arm64 Go builds run under qemu and take 10-30 minutes per module); the default stays the host-native single image
Success: every component logs `pushed kind-registry:5000/<image>:dev`, the ladder rungs are served whole by the registry, and the respin lines carry the SAME digests as the ladder pins in `scripts/lib.sh` (the update suite's synthetic rungs) — a later `podman exec eqo-dev skopeo inspect --tls-verify=false docker://kind-registry:5000/<image>:dev | jq -r .Digest` answers a digest for each (the operators and VIP, and the oracle); the update suite's act pairs are a separate host-side step, `make update-pairs` (it RESOLVES the replace / patch / delivered-only pairs from the update graphs, publishes each rung and writes `state/operand-pairs.env`; `OPERAND_PIN_OFFLINE=1 make update-pairs` uses the committed cache and the suite then says `source=CACHE`) — run it, then `make respin` (the respin references for the RESOLVED rungs; the respins `make images` publishes cover the cache's rungs only), before `make warm-ladder` and `e2e-update`, which fails closed without a fresh file; the operand itself is NOT built: the ladder rungs are COMPOSED amd64+arm64 indexes of the official OpenShift payload etcd (#71), published once per registry life, and the respins copy them (the amd64 kind nodes pick the amd64 child). The publish needs the OpenShift pull secret, a PRIVATE HOST FILE (`OCP_PULL_SECRET_FILE`, default `$HOME/.docker/openshift.json`; console.redhat.com → Pull Secret; never commit it) — which is why the loop runs on the host; `make images` skips rungs the registry already serves, so the devcontainer never needs the file
On failure: stop — a build failure names the submodule (`git submodule update --init`); a push failure is the registry's network attachment (Step 3); a missing pull secret or a stale cached pin (`composing the cached components gives ... not the cached index`) fails the publish loudly — obtain the secret, or escalate the stale cache (refreshing it is an owner decision); never run `make images` concurrently with an AWS `registry.sh build` (the multi-arch base tags race in local storage)
Idempotent: yes (pushes overwrite `:dev`; respins skip already-published digests)
CI equivalent: `make images`

### Step 6: deploy the system under test
Command:
    make deploy
Expect: cert-manager install/ready lines, per plane the quorum-control identity and kubeconfig Secret, both operators' rollout and webhook-CA waits, `Dataplanes dp1 dp2 dp3 dp4 registered and Ready`, and the VIP lines (`cluster1 rendered ...`, `VIP watch loop started (pid <n>)` — or `already running (pid <n>)` on a re-run)
Success: the operators, RBAC, Dataplanes and the VIP are all live — the next step reads them back; the deploy restarts the operators even on an unchanged manifest (the `:dev` tag is mutable, and `imagePullPolicy: Always` only matters when a pod starts)
On failure: stop — a webhook-CA wait timing out means the operator cannot publish its own CA (read its pod's log for `forbidden`/`no such host`/x509 before anything else); report the failing wait
Idempotent: yes (every step converges; the VIP watch loop is detected and reused)
CI equivalent: `make deploy`

### Step 7: read back the deployed lab
Command:
    podman exec -w /workspaces/etcd-multicluster-operator eqo-dev \
      kubectl --kubeconfig /workspaces/etcd-multicluster-operator/state/kubeconfig --context kind-mgmt \
      -n etcd-multicluster-operator get deployment etcd-multicluster-operator-controller-manager \
      -o jsonpath='control operator: {.status.readyReplicas}/{.status.replicas}{"\n"}'
    for c in dp1 dp2 dp3 dp4; do
      podman exec -w /workspaces/etcd-multicluster-operator eqo-dev \
        kubectl --kubeconfig /workspaces/etcd-multicluster-operator/state/kubeconfig --context "kind-$c" \
        -n etcd-multicluster-member-operator get deployment etcd-multicluster-member-operator-controller-manager \
        -o jsonpath="$c member operator: {.status.readyReplicas}/{.status.replicas}{\"\\n\"}"
    done
    podman exec -w /workspaces/etcd-multicluster-operator eqo-dev \
      kubectl --kubeconfig /workspaces/etcd-multicluster-operator/state/kubeconfig --context kind-mgmt \
      get dataplanes -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{" "}{end}{"\n"}'
Expect: `control operator: 1/1`, one `member operator: 1/1` line per plane, and one line listing `<dp>=True` per Dataplane
Success: every operator Deployment reports ready and every Dataplane reports `Ready=True` — the lab is ready for the gates and suites (`make e2e`, `make meta-test`, `make fips-check`)
On failure: stop — report the deployment and its pod's logs
Idempotent: yes (read-only)
CI equivalent: the suites' own preconditions (they fail fast on the same rows)

### Teardown (run ONLY with --mode teardown): reset and take-down

Two destructive procedures. The **reset** is the CRD-shape rule: when a
branch adds or removes a spec field, reusing the standing fleet leaves
a stale CRD that hides the change — the fleet is rebuilt, not patched.
The **take-down** removes the lab entirely.

### Step 8: reset the fleet (a CRD shape change)
Command:
    make clusters-down
    make clusters-up
    make images
    make deploy
Expect: clusters-down's `clusters, registry and network removed`, then the full Step 3–6 sequence over again
Success: a brand-new fleet on the new CRDs (the registry is recreated empty, which is why `make images` re-runs) — the reset is a teardown, not a migration: nothing is converted or patched, the API surface is rebuilt from this branch
On failure: stop — as Steps 3–6
Idempotent: yes (every step converges)
CI equivalent: the memoir's kind-reset rule (no single target wraps the four)

### Step 9: take the lab down
Command:
    make clusters-down
Expect: `clusters, registry and network removed` (the VIP watch loop is stopped before the clusters it watches go, and its state dropped)
Success: no kind cluster, no registry container, no kind network remain (`podman ps -a` shows none of them) — the devcontainer itself stays (Step 0 of the next bring-up reuses it)
On failure: stop — report what `kind get clusters` still lists
Idempotent: yes
CI equivalent: `make clusters-down`

## Verification

The converged end state, re-queried after the last step:

- Step 4: all five clusters healthy on their node IPs.
- Step 5: every component image inspectable in the local registry, the
  ladder's composed indexes served whole (both arches) under the pinned
  digests, the respin digests equal to the ladder pins.
- Step 7: control operator `1/1`, member operators `1/1` on dp1–dp4,
  every Dataplane `Ready=True`, and (from Step 6's output) both
  webhooks' CA bundles injected and the VIP watch loop running.
- In teardown mode: after the reset, Steps 4–7 hold on the new fleet;
  after the take-down, no kind resource remains.

## Failure taxonomy

- **harness-shape defect** — a manifest, template or Makefile target
  disagreeing with the checkout (a missing submodule, a render that
  fails). Stop; report the step and the artifact.
- **environment blip** — the devcontainer stale-mounted or unattached
  from the kind network (Step 0 / Preconditions), the podman socket
  down, the fleet on stale IPs after a host reboot (`dial tcp`/`no
  route to host` on every context: clusters-down/up, then re-publish
  the images — the recreated registry is empty), or the host kernel's
  per-user keyring quota exhausted — container starts fail with
  `OCI runtime create failed: … unable to create session key: disk
  quota exceeded` while every cluster answers as healthy (rootless
  podman takes one session keyring per container and the default
  `kernel.keys.maxkeys` is 200, so pods fail to create containers
  under peak load and recover as other containers exit — which reads
  exactly like a product flake). Check
  `grep "^$(id -u):" /proc/key-users` (a count at `n/200` is the
  verdict), and raise the quota before re-running:
  `sudo sysctl kernel.keys.maxkeys=1000 kernel.keys.maxbytes=200000`,
  persisted under `/etc/sysctl.d/`. Fix the environment
  and re-run the step; every step is idempotent.
- **product defect** — an operator crash-looping or a webhook never
  getting its CA on a freshly deployed lab. Escalate with the pod's
  logs; run the local gates (`mco-local-gates`) before reporting.

## Blast radius

- Creates: the `eqo-dev` devcontainer, the `kind` podman network, five
  kind cluster containers, the `kind-registry` container, images in
  local storage and the registry, and every Kubernetes object the
  deploy applies (cert-manager, operators, RBAC, Dataplanes, the VIP)
  — all inside rootless podman on this workstation.
- Teardown mode: the reset destroys and rebuilds the five clusters and
  the registry (all quorum state with them); the take-down removes the
  clusters, the registry and the kind network. Nothing outside the
  workstation is touched.
- Never touches: AWS (no binding exists in this skill), the host's
  `~/.kube/config` (the lab's kubeconfig is the workspace's
  `state/kubeconfig`), or any other podman resource.

# etcd-multicluster-operator — MVP harness entrypoints (ADR-0013).
#
# The devcontainer (eqo-dev) is the canonical environment: targets that
# touch clusters or run suites execute INSIDE it via podman exec. The host
# has tool parity for fast iteration, but `make e2e` from a clean state is
# expected to run from the devcontainer path.

# Recipes run under bash with -e and pipefail (#1): a command piped into
# a filter (the M10 masking shape) fails the target instead of taking the
# filter's exit status. .ONESHELL stays off — recipes are single-line and
# it would change error attribution.
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

DEV_IMAGE := eqo-dev
DEV_NAME  := eqo-dev
DEV_WORK  := /workspaces/etcd-multicluster-operator
PODMAN    ?= podman
DEV_NET   := eqo
PROFILE   ?= branch

# Host uid/gid and podman socket are dynamic (rootless, per-user runtime dir)
DEV_UID := $(shell id -u)
DEV_GID := $(shell id -g)
PODMAN_SOCKET := $(shell $(PODMAN) info --format '{{.Host.RemoteSocket.Path}}' 2>/dev/null \
                 || echo "$(XDG_RUNTIME_DIR)/podman/podman.sock")

# Kubeconfig state lives in the workspace (survives devcontainer recreation)
KUBECONFIG := $(DEV_WORK)/state/kubeconfig

# Run a command inside the devcontainer (creates it if needed).
# NB: `podman container inspect` — plain `inspect` also matches images.
#
# CAUTION — two ways an in-dev result lies about the tree you are editing:
#   1. The container runs the tree it was CREATED from ($(DEV_WORK) is a bind
#      mount of the path this Makefile sat at then). Re-checkout or move the
#      repo and the container keeps executing the OLD tree while make reads
#      the new one — gates go green or red for code you are not looking at.
#      Check: podman inspect $(DEV_NAME) --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}'
#      then confirm a marker you just added is visible inside; if not,
#      `make dev-down dev-up` from the checkout you actually mean.
#   2. A freshly created container is NOT on the kind network — clusters.sh
#      attaches it. Until then every in-dev cluster call fails with
#      "dial tcp <kind-ip>:6443: i/o timeout", which reads like a dead
#      cluster. Fix: podman network connect kind $(DEV_NAME) (or re-run
#      `make clusters-up`, which does it).
define in-dev
$(PODMAN) container inspect $(DEV_NAME) >/dev/null 2>&1 || $(PODMAN) start $(DEV_NAME) >/dev/null 2>&1 || true; \
$(PODMAN) exec -w $(DEV_WORK) -e DEV_CONTAINER_NAME=$(DEV_NAME) -e KUBECONFIG=$(KUBECONFIG) $(DEV_NAME)
endef

.PHONY: dev-build dev-up dev-exec dev-down verify-env clusters-up clusters-down \
        clusters-status registry-up images deploy vip-up vip-down vip-status \
        e2e-create e2e-admission e2e-update e2e-scale e2e-readvertise e2e-consumer e2e-replace e2e-destroy e2e-multi e2e-pvc \
        e2e-availability e2e-recovery e2e-backup e2e-tuning \
        fips-check e2e-smoke e2e-functional e2e-release \
        perf-smoke lint meta-test image-gate gates verify-plan update-pairs respin warm-ladder e2e clean

dev-build:
	$(PODMAN) build --build-arg DEV_UID=$(DEV_UID) --build-arg DEV_GID=$(DEV_GID) \
	  -t $(DEV_IMAGE) .devcontainer

dev-up: dev-build
	@$(PODMAN) network inspect $(DEV_NET) >/dev/null 2>&1 || $(PODMAN) network create $(DEV_NET)
	@if ! $(PODMAN) container inspect $(DEV_NAME) >/dev/null 2>&1; then \
	  $(PODMAN) run -d --name $(DEV_NAME) \
	    --userns=keep-id --security-opt label=disable \
	    --network $(DEV_NET) \
	    -v $(PODMAN_SOCKET):/podman/podman.sock \
	    -v $(CURDIR):$(DEV_WORK) \
	    -w $(DEV_WORK) -e DEV_CONTAINER_NAME=$(DEV_NAME) -e KUBECONFIG=$(KUBECONFIG) \
	    $(DEV_IMAGE) >/dev/null \
	  && echo "$(DEV_NAME) started (socket: $(PODMAN_SOCKET))"; \
	else \
	  $(PODMAN) start $(DEV_NAME) >/dev/null 2>&1 || true; \
	  echo "$(DEV_NAME) already running"; \
	fi

dev-exec: dev-up
	@$(PODMAN) exec -it -w $(DEV_WORK) -e DEV_CONTAINER_NAME=$(DEV_NAME) -e KUBECONFIG=$(KUBECONFIG) $(DEV_NAME) bash

dev-down:
	$(PODMAN) rm -f $(DEV_NAME) >/dev/null 2>&1 || true

verify-env: dev-up
	@$(call in-dev) scripts/kind/verify-env.sh

clusters-up: dev-up
	@$(call in-dev) scripts/kind/clusters.sh create
	@$(call in-dev) scripts/kind/registry.sh up

clusters-down: dev-up
	@$(call in-dev) scripts/kind/clusters.sh destroy

clusters-status: dev-up
	@$(call in-dev) scripts/kind/clusters.sh status

registry-up: dev-up
	@$(call in-dev) scripts/kind/registry.sh up

images: dev-up
	@$(call in-dev) scripts/kind/images.sh all

# Resolve the update suite's ACT PAIRS (#71) on the HOST — the Cincinnati
# graph, the OpenShift pull secret and qemu live here, not in the
# devcontainer: `operand-pin.sh pairs` picks the replace / patch /
# delivered-only pairs from the graph edges, measures etcd on every release,
# publishes each rung's composed index to the kind registry and writes
# state/operand-pairs.env (the file the update suite and warm-ladder read,
# at most OPERAND_PAIRS_MAX_AGE_H old). OPERAND_PIN_OFFLINE=1 resolves from
# the committed last-resolved CACHE instead — the file and the suite's
# output then say so; a cache run never passes for a fresh resolution.
# Needs registry-up (the local registry on the host loopback). Follow with
# `make respin` (the respin references for the resolved rungs).
update-pairs:
	@scripts/operand-pin.sh pairs --publish kind-registry --out state/operand-pairs.env >/dev/null

# Publish the respin references for the RESOLVED pairs
# (state/operand-pairs.env): the same rung digests under the respin
# repository the update suite's synthetic acts move onto. Run AFTER
# `make update-pairs`: `make images` run before it respins the committed
# cache's rungs, not the resolved ones, and e2e-update fails closed. No pull
# secret needed (the rungs are already in the registry); in-dev, like the
# other registry targets.
respin: dev-up
	@$(call in-dev) scripts/kind/registry.sh respin

# Pre-pull the update ladder rungs (V1 on dp3, V2 on every data plane) so the
# update suite never hits a cold registry pull and its CanaryTimedOut budget
# (#49): the refs are composed-index digests, the amd64 nodes pull the amd64
# child (#71). Reads the resolved pairs (make update-pairs) when
# state/operand-pairs.env exists, else the committed cache's rungs. Needs
# clusters-up and the ladder in the registry (make images); does not
# rebuild anything.
warm-ladder: dev-up
	@$(call in-dev) scripts/kind/images.sh warm-ladder

deploy: dev-up
	@$(call in-dev) scripts/kind/deploy.sh all

vip-up: dev-up
	@$(call in-dev) scripts/kind/vip.sh up

vip-down: dev-up
	@$(call in-dev) scripts/kind/vip.sh down

vip-status: dev-up
	@$(call in-dev) scripts/kind/vip.sh status

e2e-create: dev-up
	@$(call in-dev) harness/e2e/create.sh

# Admission suite (#41, ADR-0037): the member operator's validating webhook
# denies in-place corruption of a projected Member (image, dataDir, a
# cleared advertisement) and admits control's own writes (re-publish,
# re-advertise, delete). Needs the healthy cluster1 e2e-create leaves.
e2e-admission: dev-up
	@$(call in-dev) harness/e2e/admission.sh

e2e-scale: dev-up
	@$(call in-dev) harness/e2e/scale.sh

# Re-advertise suite (#8, ADR-0036): restarts a member plane's node so it
# returns with a new IP and asserts the member re-advertises on it without
# replacement, the peer SAN check on. Needs the 3-member quorum scale leaves.
e2e-readvertise: dev-up
	@$(call in-dev) harness/e2e/readvertise.sh

e2e-consumer: dev-up
	@$(call in-dev) harness/e2e/consumer.sh

e2e-replace: dev-up
	@$(call in-dev) harness/e2e/replace.sh

# Update suite (#42, ADR-0038/0039): rolls cluster1 up the OCP payload etcd
# ladder through BOTH update mechanics — patch-level moves restart
# members in place on retained data (member IDs unchanged); minor and
# major moves replace them join-first ON THEIR OWN PLANES (member IDs
# changed, -a/-b suffix flipped, status.placement unmoved) — under a
# continuous writer, with the gap-path evacuation (S1: a Dataplane
# deletion re-selects and evacuates), the conservative-wins witnesses
# (R1 on a single voter, R3 on three members — every member replaced,
# never re-classified in place between replacements) and the admission
# matrix (including dataplanes absent from the served CRD schema). Its
# replace / patch / delivered-only pairs are RESOLVED from the update graphs
# (make update-pairs, host-side) and it fails closed without them.
# Self-contained (re-creates cluster1 at the chain's bottom rung) and needs
# the respin references `make images` publishes. Runs after e2e-replace:
# both suites read placement
# from live status, and this one leaves cluster1 at the ladder top for
# destroy.sh.
e2e-update: dev-up
	@$(call in-dev) harness/e2e/update.sh

e2e-destroy: dev-up
	@$(call in-dev) harness/e2e/destroy.sh

# Multi-quorum suite (#5, ADR-0030): K quorums on the shared planes and
# the shared VIP. Self-contained (creates and removes its own quorums);
# needs the harness control operator's uncapped density, which the
# harness overlay sets. Run after (or instead of) the single-quorum chain.
e2e-multi: dev-up
	@$(call in-dev) harness/e2e/multi.sh

# PVC suite (#13, ADR-0032): cluster1 on real claims from kind's
# local-path provisioner. Self-contained (patches the Dataplanes for the
# run and removes the patch at teardown); the kind registry stays
# template-free, so it is run separately from the hostPath chain, like
# e2e-multi.
e2e-pvc: dev-up
	@$(call in-dev) harness/e2e/pvc.sh

# Availability suite (#59/#24/#31, ADR-0052): a FREE plane's member
# operator scaled to 0 flips Dataplane Available=False immediately while
# the debounced Ready holds (no placement churn), new placements avoid the
# impaired plane, and restoring the operator goes green again; a frozen
# member drives auto-replacement SuggestOnly (suggests, mutates nothing)
# then Enabled (same-plane replacement, writer durable); the control
# operator log shows bounded unhealthy-cluster retry pacing. Self-contained
# (creates and removes its own quorums), standalone like e2e-multi/e2e-pvc.
e2e-availability: dev-up
	@$(call in-dev) harness/e2e/availability.sh

# Recovery drill (#21, ADR-0052, release-blocking): deliberately lose 2 of
# 3 members (node containers stopped), assert QuorumLost=True with
# per-survivor raft telemetry and the automatic response stood down
# (PausedQuorumLost), then execute docs/runbooks/quorum-loss-recovery.md
# verbatim — pause, one-shot --force-new-cluster on the survivor's own
# data, restore, unpause, learner re-grow — and prove the sentinel keys
# survive and new writes succeed. Self-contained.
e2e-recovery: dev-up
	@$(call in-dev) harness/e2e/recovery.sh

# Backup/restore suite (#6, ADR-0055, release-blocking): the in-cluster
# S3 mock plus two acts — scheduled S3 snapshot Jobs on the management
# cluster with on-demand trigger and retention pruning, then a
# creation-time s3:// presigned restore onto a brand-new quorum that
# grows 1 -> 3 to full HA with every sentinel key intact, the
# --bump-revision floor carried, and zero SigV4 material in pod logs,
# conditions or events. Self-contained (sweeps standing quorums and
# founds its own); standalone like e2e-availability/e2e-recovery. Needs
# the s3mock image `make images` publishes.
e2e-backup: dev-up
	@$(call in-dev) harness/e2e/backup.sh

# Tuning drill (#15, ADR-0057): the focused HyperShift-parity drill —
# fresh baseline admission and live settings (args, requests, priority
# class, identity hash, quota gauge), a same-image config-only roll and
# a combined image+config roll under a writer, the fail-closed guards
# (required curve preferences — including under an explicit
# fieldValidation=Ignore server dry run — quota reduction, TLS lowering,
# missing priority class, insufficient bound capacity), real
# hub-coordinated defragmentation past the fixed thresholds (followers
# first, leader last, real reclaim), legacy opt-in/durable removal on a
# seeded-legacy PVC-backed quorum whose proven claims carry the
# production 8 GiB enrollment, and effective container settings on a
# restored 1 -> 3 quorum. Self-contained and FAIL-FAST: a read-only
# preflight refuses to run beside any standing EtcdCluster, any object
# already carrying one of its fixture names, or any Dataplane carrying a
# data claim template it did not set — never sweeping a foreign quorum
# or its data — and removes only the UID-registered fixtures it created
# (the offline regression battery is harness/tuning-safety-test.sh, run
# by make lint). Needs the s3mock image `make images` publishes;
# standalone like e2e-availability/e2e-recovery/e2e-backup. Budget
# ~90-120 minutes: the maintenance cadence is fixed, the drill waits it
# out.
e2e-tuning: dev-up
	@$(call in-dev) harness/e2e/tuning.sh

# Throughput smoke (#43, #55; ADR-0044, ADR-0059). Eight one-member quorums
# roll through two in-place respin waves and a replace-class wave by default.
# Needs the cached V0/V1 rungs and V0 respin published by `make images`.
# Set SMOKE_REPLACE_WAVE=0 to run only the in-place waves.
perf-smoke: dev-up
	@$(call in-dev) env SMOKE_REPLACE_WAVE="$${SMOKE_REPLACE_WAVE:-1}" harness/perf/throughput-smoke.sh

lint: dev-up
	@$(call in-dev) harness/lint-pipelines.sh
	@$(call in-dev) harness/path-gate.sh
	@$(call in-dev) harness/iam-neutrality.sh
	@$(call in-dev) harness/portability-gate.sh
	@$(call in-dev) harness/zero-state-gate.sh
	@$(call in-dev) harness/skills-gate.sh
	@$(call in-dev) scripts/sop-control/guard-test.sh
	@$(call in-dev) .agents/agents/code-chunk/guard-test.sh
	@$(call in-dev) harness/select-suites-test.sh
	@$(call in-dev) harness/tuning-safety-test.sh
	@$(call in-dev) bash harness/aws-tuning-safety-test.sh
	@$(call in-dev) bash harness/aws-tuning-chain-test.sh
	@$(call in-dev) bash harness/update-canary-wait-test.sh

meta-test: dev-up
	@$(call in-dev) harness/meta-test.sh

# Image gate (#16): fails on any non-Red-Hat registry or upstream etcd
# image reference in the harness, manifests or code. Runs before the
# suites.
image-gate: dev-up
	@$(call in-dev) harness/image-gate.sh

# FIPS gate (#14, ADR-0033): every operator pod must report Go's FIPS
# 140-3 mode active in its own startup log. Runs after the operators are
# deployed and before the suites.
fips-check: dev-up
	@$(call in-dev) harness/fips-check.sh

# Tier 1 of the #49 verification cadence (#61): the standing gates, owed on
# EVERY commit and branch. Both submodules run unconditionally, whichever
# repository visibly changed: a sibling operator consumes naming schemes as
# admission invariants without naming them in code, so "the other repo needs
# no change" is a claim these gates test, not assume.
gates: dev-up
	@$(call in-dev) make -C member-operator test lint api-lint
	@$(call in-dev) make -C control-operator test lint api-lint
	@$(MAKE) lint meta-test image-gate

# Tier 2 of the cadence: print the suites and witnesses for the selected profile.
verify-plan: dev-up
	@$(call in-dev) scripts/select-suites.sh --profile "$(PROFILE)"

e2e: lint meta-test image-gate fips-check e2e-create e2e-admission e2e-scale e2e-readvertise e2e-consumer e2e-replace e2e-update e2e-destroy
	@echo "e2e: all suites green"

# Fast routine kind smoke (~8–10 min on a warm lab).
e2e-smoke:
	@$(MAKE) -j1 fips-check e2e-create e2e-admission e2e-destroy

# Consumer-facing functional pass (~20 min on a warm lab).
e2e-functional:
	@$(MAKE) -j1 fips-check e2e-create e2e-admission e2e-scale e2e-consumer e2e-destroy

# All 15 kind suites. The e2e chain runs FIPS and destroys cluster1
# before the standalone drills, including tuning's empty-fleet preflight.
e2e-release:
	@$(MAKE) -j1 e2e e2e-availability e2e-recovery e2e-backup e2e-tuning e2e-multi e2e-pvc perf-smoke

clean: clusters-down dev-down
	rm -rf e2e-artifacts

# Unified OLM File-Based Catalog & ROSA HCP install manifests (ADR-0061)
VERSION ?= 0.1.0
CONTAINER_TOOL ?= podman
CATALOG_IMG ?= ghcr.io/openshift/etcd-multicluster-operator-catalog:v$(VERSION)
CATALOG_DIR ?= dist/catalog
OPM ?= opm
PREVIOUS_CATALOG ?=

.PHONY: catalog catalog-build rosa-install-manifests
catalog:
	python3 hack/build-fleet-catalog.py \
		--version "$(VERSION)" \
		--control-bundle-ref "$(CONTROL_BUNDLE_REF)" \
		--member-bundle-ref "$(MEMBER_BUNDLE_REF)" \
		--out-dir "$(CATALOG_DIR)" \
		--opm "$(OPM)" \
		--container-tool "$(CONTAINER_TOOL)" \
		$(if $(PREVIOUS_CATALOG),--previous-catalog "$(PREVIOUS_CATALOG)")

catalog-build:
	$(CONTAINER_TOOL) manifest rm "$(CATALOG_IMG)" 2>/dev/null || true
	$(CONTAINER_TOOL) manifest create "$(CATALOG_IMG)"
	$(CONTAINER_TOOL) build --platform linux/amd64,linux/arm64 --manifest "$(CATALOG_IMG)" -f "$(CATALOG_DIR)/Containerfile" "$(CATALOG_DIR)"

rosa-install-manifests:
	python3 hack/render-rosa-install.py "$(VERSION)" "$(CATALOG_REF)" dist

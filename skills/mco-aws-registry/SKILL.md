---
name: mco-aws-registry
description: "Build the fleet's ECR image set with scripts/aws/registry.sh: repos (the tagged repositories), build <component> (podman login, then a multi-arch build of each operator and the VIP pushed as a manifest list and read back per arch), mirror (the operand ladder's composed amd64+arm64 indexes published under the pinned digests via operand-pin.sh), respin (the same digests under a second repository name) and digests (the images.env the deploy layer reads) — each followed by an independent ECR read-back. Teardown is registry.sh down. Host: needs podman + the submodule checkouts + the OpenShift pull secret file."
---

# Fleet image registry (ECR)

Creates the fleet's ECR repositories and fills them: one repository
per component image (`$ECR_PREFIX-control-operator`,
`-member-operator`, `-vip`), the operand repository
(`$ECR_OPERAND_REPO`, `$ECR_PREFIX-etcd-payload`) holding the
digest-pinned ladder rungs, and the respin repository (same digests
under a second name, so a live patch-level move can change the image
reference without changing the delivered version). The operand rungs
are COMPOSED indexes (#71): a Docker manifest list whose two children
are the SAME OpenShift release's official amd64 and arm64 etcd
component digests, verbatim, pushed in the `v2s2` format so the digest
ECR holds EQUALS the pin. The operators and VIP are built for
`$IMAGE_PLATFORMS` as a manifest list. The resolved digest references
land in `$AWS_STATE_DIR/images.env`, which `mco-launch-eks` reads;
nothing is baked into manifests.

The verbs are `scripts/aws/registry.sh repos|build|mirror|respin|digests`
and, in teardown mode, `registry.sh down` (`registry.sh all` runs the
build sequence in one call; this skill splits it so each long build
gets its own step and read-back). ADR-0058: the script owns the
procedure; this skill holds the judgment and the independent ECR
read-backs.

**Host: needs podman + the submodule checkouts.** The steps run on the
host with the site binding loaded, not in the devcontainer: they need
the host's AWS credentials and podman, and the build contexts are the
`control-operator/`, `member-operator/` and `kind/vip/` submodule
checkouts. The operator images are cgo builds: the arm64 leg runs
under qemu emulation (the Red Hat FIPS builder carries no aarch64
cross toolchain) — SLOW, 10 to 30 minutes per Go module.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `ECR_PREFIX`, `ECR_COMPONENTS`,
  `ECR_OPERAND_REPO`, `ECR_RESPIN_REPO`, `IMAGE_PLATFORMS`,
  `IMAGE_TAG`, `FLEET`.
- The operand ladder pins are versioned in `scripts/lib.sh`
  (`ETCD_IMAGE_V0..V2_DIGEST` — composed-index digests — with each
  rung's `ETCD_DELIVERED_V<n>` release) and the committed act-pair
  chain in `scripts/operand-pairs.cache.env` (`rung.<role>.index`);
  every read-back READS them from those files (single source of truth
  — never copy a pin into a skill or a manifest).
- The OpenShift pull secret, a PRIVATE FILE (`OCP_PULL_SECRET_FILE`,
  carried by the gitignored site bindings; default
  `$HOME/.docker/openshift.json`). Composition pulls the official
  payload components from `quay.io/openshift-release-dev` with it, on
  the host only; ECR and the clusters never see it. Get it at
  console.redhat.com → OpenShift → Downloads → Pull Secret, save it to
  that private path (mode 0600), never commit or copy it. Step 3 fails
  closed without it.
- State: writes `$AWS_STATE_DIR/images.env` (read by
  `mco-launch-eks` and the e2e suites). Consumes nothing else.

## Preconditions

The clusters do NOT need to exist — this layer only needs the account
and the host. Steps 1–3 are the precondition gate: the tool chain
(including the arm64 emulation), the submodule checkouts the builds
need, and the pull secret plus the cached ladder pins still equalling
a live resolution (a stale pin fails here, before anything is
half-published).

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: prove the tool chain and the arm64 emulation
Command:
    for tool in "podman --version" "skopeo --version" "jq --version"; do
      printf '%-10s ' "${tool%% *}"; $tool 2>&1 | head -1
    done
    for p in $(echo "$IMAGE_PLATFORMS" | tr ',' ' '); do
      case "$p" in
        linux/amd64) echo "ok $p (native)" ;;
        linux/arm64)
          if [ -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] \
             && grep -q '^enabled' /proc/sys/fs/binfmt_misc/qemu-aarch64; then
            echo "ok $p (qemu-aarch64 binfmt enabled)"
          else
            echo "MISSING $p: qemu-aarch64 binfmt is not registered — install qemu-user-static and restart systemd-binfmt"
          fi ;;
        *) echo "NO-EMULATION-CHECK $p" ;;
      esac
    done
Expect: three tool-version lines, then one line per platform of `$IMAGE_PLATFORMS`
Success: every tool prints a version, and every platform prints `ok` — without binfmt the arm64 leg fails late and cryptically (the build verb re-checks it before the first build)
On failure: stop — install the missing tool or qemu-user-static and re-run this step
Idempotent: yes (read-only)

### Step 2: prove the submodule checkouts (build contexts)
Command:
    for f in control-operator/Dockerfile member-operator/Dockerfile kind/vip/Containerfile; do
      if [ -f "$f" ]; then echo "ok $f"; else echo "MISSING $f"; fi
    done
Expect: three `ok` lines
Success: all three build contexts exist — the components are built from the submodule checkouts at their recorded commits; a missing checkout means the submodules were not initialized
On failure: stop — run `git submodule update --init` and re-run this step
Idempotent: yes (read-only)

### Step 3: prove the pull secret and the cached ladder pins (cache vs live)
Command:
    secret="${OCP_PULL_SECRET_FILE:-$HOME/.docker/openshift.json}"
    if [ -r "$secret" ]; then echo "pull secret: readable at $secret"; else echo "PULL-SECRET-MISSING $secret"; exit 1; fi
    bash scripts/operand-pin.sh verify-cache
Expect: `pull secret: readable at <path>`, then three `cache <X.Y> (<X.Y.Z>): matches a live resolution` lines (the path is printed, the contents never are)
Success: every cached rung re-resolves LIVE (update graph → payload → per-arch component digests → composed index, both arches measured) to the same index digest, component digests and etcd version that `scripts/lib.sh` pins. The pins derive from immutable payload digests, so nothing upstream can re-point one; this probe only asserts the committed cache still equals a fresh resolution
On failure: no pull secret → stop and obtain it (Inputs). A `STALE or unresolvable` line → escalate: `SOP-ESCALATE: the cached ladder pin <X.Y> no longer equals a live resolution — refreshing the cache (operand-pin.sh resolve <X.Y.Z>, then update scripts/lib.sh) is an owner decision`
Idempotent: yes (read-only: pulls components into the host's podman storage, pushes nothing)

### Step 4: create the ECR repositories
Command:
    scripts/aws/registry.sh repos
Expect: `[registry.sh] AWS identity: ...`, then five `[registry.sh] repository <name> exists|created` lines — the three component repositories, the operand repository and the respin repository
Success: Step 5 reads the five repositories back with their registry host and fleet tag
On failure: a `[registry.sh] FAIL: registry.sh repos needs AWS credentials ...` line → stop (re-run the account's login); otherwise retry once, then stop
Idempotent: yes (an existing repository is skipped)

### Step 5: read back the repositories (registry host and fleet tag)
Command:
    for r in "${ECR_COMPONENTS[@]/#/$ECR_PREFIX-}" "$ECR_OPERAND_REPO" "$ECR_RESPIN_REPO"; do
      arn="$(aws ecr describe-repositories --profile "$AWS_PROFILE" --region "$AWS_REGION" --repository-names "$r" --query 'repositories[0].repositoryArn' --output text)"
      uri="$(aws ecr describe-repositories --profile "$AWS_PROFILE" --region "$AWS_REGION" --repository-names "$r" --query 'repositories[0].repositoryUri' --output text)"
      tag="$(aws ecr list-tags-for-resource --profile "$AWS_PROFILE" --region "$AWS_REGION" --resource-arn "$arn" --query 'Tags[?Key==`eqo:fleet`].Value | [0]' --output text)"
      echo "$uri fleet=$tag"
    done
Expect: five lines: `<account-id>.dkr.ecr.<region>.amazonaws.com/<repo> fleet=<fleet>`
Success: all five repositories answer, each URI on the account registry `<account>.dkr.ecr.<region>.amazonaws.com` (every image reference the fleet uses is composed from it), each `fleet=$FLEET` — teardown deletes `$ECR_PREFIX-*` repositories except those tagged for a DIFFERENT fleet; a `fleet=None` repository pre-dates the harness's tagging and is the harness's own (report it, not fatal)
On failure: stop
Idempotent: yes (read-only)

### Step 6: build and push the control-operator image (multi-arch)
Command:
    scripts/aws/registry.sh build control-operator
Expect: `[registry.sh] logged in to <account>.dkr.ecr.<region>.amazonaws.com`, `[registry.sh] building control-operator for <IMAGE_PLATFORMS> (arm64 legs run under qemu, one platform after the other: expect 10-30 min per Go module)`, the podman build output for each platform, `[registry.sh] pushed <registry>/<prefix>-control-operator:<tag> (sha256:...)`, then `[registry.sh] read-back OK: control-operator serves amd64 arm64`. The arm64 leg makes this a 10–30+ minute step: run it with the 60-minute budget
Success: Step 9 reads the pushed manifest list back from ECR with every platform of `$IMAGE_PLATFORMS` (the verb removes a stale local manifest list first — `podman build --manifest` APPENDS to an existing one)
On failure: re-run the verb once (it rebuilds and re-pushes the same tag); a build error that repeats → stop — report it; nothing partial is left under the tag unless the push completed
Idempotent: yes (rebuilds and re-pushes the same tag; the digest changes only when the source does)

### Step 7: build and push the member-operator image (multi-arch)
Command:
    scripts/aws/registry.sh build member-operator
Expect: as Step 6, for `member-operator` (10–30+ minutes; the 60-minute budget)
Success: Step 9 reads it back with both arches, so member-operator pods schedule on Graviton planes too
On failure: as Step 6
Idempotent: yes (as Step 6)

### Step 8: build and push the VIP image (multi-arch, Containerfile)
Command:
    scripts/aws/registry.sh build vip
Expect: as Step 6, for `vip` (built from `kind/vip/Containerfile` — the VIP's build file is a Containerfile, not a Dockerfile)
Success: Step 9 reads it back with every platform
On failure: as Step 6
Idempotent: yes (as Step 6)

### Step 9: read back the component images (digest and platforms)
Command:
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    creds="AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    tmp="$(mktemp)"
    for c in "${ECR_COMPONENTS[@]}"; do
      d="$(aws ecr describe-images --profile "$AWS_PROFILE" --region "$AWS_REGION" --repository-name "$ECR_PREFIX-$c" --image-ids "imageTag=$IMAGE_TAG" --query 'imageDetails[0].imageDigest' --output text)"
      skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_PREFIX-$c@$d" > "$tmp"
      echo "$c $d platforms $(jq -r '[.manifests[]? | "\(.platform.os)/\(.platform.architecture)"] | sort | join(",")' "$tmp")"
    done
    rm -f "$tmp"
    echo "want platforms $(echo "$IMAGE_PLATFORMS" | tr ',' '\n' | sort | paste -sd, -)"
Expect: one line per component: `<component> sha256:<digest> platforms linux/amd64,linux/arm64`, then the `want platforms` line
Success: every component of `ECR_COMPONENTS` prints a `sha256:` digest for `$IMAGE_TAG` and a platform list equal to the `want` line — a single-arch push does not fail cleanly later: Auto Mode launches a whole extra node of the other architecture to run it
On failure: stop — re-run that component's build step (6–8), then this step
Idempotent: yes (read-only)

### Step 10: publish the composed operand index for every ladder and chain rung
Command:
    scripts/aws/registry.sh mirror
Expect: per rung (each channel's top plus every rung of the committed act-pair chain; duplicates collapse) either `[registry.sh] operand <X.Y.Z> sha256:... already mirrored (both arches read back)` or `[registry.sh] operand <X.Y.Z>: composing and publishing sha256:...`, the publisher's `[operand-pin.sh] pushing the composed index to ...` and `[operand-pin.sh] read-back OK: ...` lines, then `[registry.sh] mirrored operand <X.Y.Z> sha256:...`
Success: Step 12 reads every rung back from ECR by its pinned digest, both arch children listed. The publisher composes each rung's two official component digests from the cached pin (the pull secret authenticating the source pulls), pushes in `v2s2` so ECR's digest EQUALS the pin, and tags it with the digest's first 12 hex characters so ECR's lifecycle cannot treat it as untagged; the data planes pull over their NAT instance and node IAM, never from quay. A rung a LIVE act-pair resolution picks beyond the cache is published by `scripts/operand-pin.sh pairs --publish ecr` (the AWS update suite fails closed, naming it, when ECR lacks one)
On failure: a `pull secret not readable` line → stop and obtain it (Inputs); a failure naming a stale cache → the Step 3 escalation; a digest-inequality failure → stop — report the rung and both digests (a rewritten list breaks mixed-arch members at pull time)
Idempotent: yes (a rung ECR already serves whole is skipped)

### Step 11: publish the respin rungs (same digests, second name)
Command:
    scripts/aws/registry.sh respin
Expect: per respin digest (the committed tops' V0/V1, the committed chain's v0/v1 and — when a resolved pairs file stands — its v0/v1; duplicates collapse) `[registry.sh] respin sha256:... already published (both arches read back)` or `[registry.sh] respinned sha256:... into <respin-repo> (digest preserved)`
Success: Step 12 reads every respin digest back from the respin repository — a respin is a new reference, NEVER new content: the same composed index (digest AND both arch children) copied ECR → ECR, so the data planes keep pulling over the NAT instance; the suites reference the respin by digest
On failure: a `respin of ... is not the whole composed index` line → stop — report the digest; otherwise retry once (an ECR token expired), then stop
Idempotent: yes (a digest already in the respin repo is skipped)

### Step 12: read back the operand and respin repositories
Command:
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    creds="AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    refs=""
    for v in $(sed -n 's/^ETCD_IMAGE_V[0-2]_DIGEST="\(sha256:[0-9a-f]*\)".*$/\1/p' scripts/lib.sh) $(sed -n 's/^rung\.[a-z0-9]*\.index=//p' scripts/operand-pairs.cache.env); do refs+=" $ECR_OPERAND_REPO@$v"; done
    for v in $(sed -n 's/^ETCD_IMAGE_V[01]_DIGEST="\(sha256:[0-9a-f]*\)".*$/\1/p' scripts/lib.sh) $(sed -n 's/^rung\.v[01]\.index=//p' scripts/operand-pairs.cache.env); do refs+=" $ECR_RESPIN_REPO@$v"; done
    tmp="$(mktemp)"
    for ref in $refs; do
      skopeo inspect --raw --creds "$creds" "docker://$reg/$ref" > "$tmp" 2>/dev/null || : > "$tmp"
      got="sha256:$(sha256sum "$tmp" | cut -d' ' -f1)"
      archs="$(jq -r '[.manifests[]? | .platform.architecture] | sort | join(",")' "$tmp" 2>/dev/null || true)"
      if [ "$got" = "${ref#*@}" ] && [ "$archs" = amd64,arm64 ]; then echo "ok $ref archs $archs"; else echo "READ-BACK-MISMATCH $ref: serves $got (${archs:-nothing})"; fi
    done
    rm -f "$tmp"
Expect: one `ok <repo>@sha256:<digest> archs amd64,arm64` line per ladder pin (V0–V2), per committed chain rung (v0, pf, v1, v2 — some repeat a ladder pin) and per respin digest (V0, V1, chain v0, v1)
Success: every line is `ok` and NO `READ-BACK-MISMATCH` — the bytes ECR serves for each pin hash to that pin (the list was not rewritten) and list both the amd64 and arm64 children, in the operand repository and, for the respin set, byte the same in the respin repository
On failure: stop — report the mismatched ref and the digest ECR serves; re-run Step 10 (operand) or Step 11 (respin) once, then stop
Idempotent: yes (read-only)

### Step 13: write the digests env
Command:
    scripts/aws/registry.sh digests
Expect: the file it wrote, printed: `# Written by scripts/aws/registry.sh digests — do not edit.`, `ECR_REGISTRY=<registry>`, one `IMAGE_<COMPONENT>=<registry>/<repo>@sha256:<digest>` line per component, three `ECR_ETCD_IMAGE_V<n>=<registry>/<operand-repo>@sha256:<digest>` lines, and `ECR_ETCD_RESPIN_REPO=<registry>/<respin-repo>`
Success: Step 14 checks the file against ECR and the pins
On failure: a `[registry.sh] FAIL: missing or invalid digest for <repo>:<tag>` line → stop — that repository has no `$IMAGE_TAG` image; re-run its build step (6–8)
Idempotent: yes (rewrites the same file atomically)

### Step 14: read back the digests env against ECR and the pins
Command:
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    for c in "${ECR_COMPONENTS[@]}"; do
      want="$(aws ecr describe-images --profile "$AWS_PROFILE" --region "$AWS_REGION" --repository-name "$ECR_PREFIX-$c" --image-ids "imageTag=$IMAGE_TAG" --query 'imageDetails[0].imageDigest' --output text)"
      key="IMAGE_$(echo "$c" | tr 'a-z-' 'A-Z_')"
      have="$(sed -n "s/^$key=//p" "$AWS_STATE_DIR/images.env")"
      if [ "$have" = "$reg/$ECR_PREFIX-$c@$want" ]; then echo "ok $have"; else echo "MISMATCH $key: images.env '${have:-absent}', ECR $reg/$ECR_PREFIX-$c@$want"; fi
    done
    for n in V0 V1 V2; do
      pin="$(sed -n "s/^ETCD_IMAGE_${n}_DIGEST=\"\\(sha256:[0-9a-f]*\\)\".*$/\\1/p" scripts/lib.sh)"
      have="$(sed -n "s/^ECR_ETCD_IMAGE_${n}=//p" "$AWS_STATE_DIR/images.env")"
      if [ -n "$pin" ] && [ "$have" = "$reg/$ECR_OPERAND_REPO@$pin" ]; then echo "ok $have"; else echo "MISMATCH ECR_ETCD_IMAGE_$n: images.env '${have:-absent}', pin '${pin:-missing}'"; fi
    done
    echo "respin repo: $(sed -n 's/^ECR_ETCD_RESPIN_REPO=//p' "$AWS_STATE_DIR/images.env")"
Expect: one `ok <registry>/<repo>@sha256:<digest>` line per component and per ladder rung, then `respin repo: <registry>/<respin-repo>`
Success: every line is `ok` (no `MISMATCH`), every image reference is a digest reference (`@sha256:`) equal to what ECR holds for `$IMAGE_TAG` or to the `scripts/lib.sh` pin, and the respin line names `$ECR_RESPIN_REPO` on the account registry — this file is what `mco-launch-eks` reads (by line, never sourced blindly); a missing or tag-only reference fails the deploy layer loudly
On failure: stop — re-run Step 13 once; a repeat names the component or pin to fix
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

Deletes the binding's own ECR repositories. Names are the scope, tags
are the proof: a `$ECR_PREFIX-*` repository tagged for a DIFFERENT
fleet belongs to that fleet and is left alone with a log line; one
with no fleet tag is the harness's own from before it tagged, and is
deleted.

### Step 15: delete the binding's repositories
Command:
    scripts/aws/registry.sh down
Expect: one `[registry.sh] repository <name> deleted` or `[registry.sh] repository <name> is tagged for fleet '<other>' — leaving it alone` line per `$ECR_PREFIX-*` repository in the region (none on a re-run)
Success: Step 16 reads back that no `$ECR_PREFIX-*` repository this binding owns remains
On failure: retry once, then stop — report the repository
Idempotent: yes (absent repositories produce no lines)

### Step 16: read back the remaining prefix repositories
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    for r in $(aws ecr describe-repositories --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'repositories[].repositoryName' --output text | tr '\t' '\n' | grep "^$ECR_PREFIX-" || true); do
      echo "$r fleet=$(aws ecr list-tags-for-resource --profile "$AWS_PROFILE" --region "$AWS_REGION" --resource-arn "arn:aws:ecr:$AWS_REGION:$account:repository/$r" --query 'Tags[?Key==`eqo:fleet`].Value | [0]' --output text)"
    done
    echo "prefix scan done"
Expect: no repository line (or one `<repo> fleet=<other-fleet>` line per other-fleet repository), then `prefix scan done`
Success: no line reads `fleet=$FLEET` or `fleet=None` — the region holds no `$ECR_PREFIX-*` repository this binding owns; other fleets' repositories remain untouched
On failure: stop — report the surviving repository
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step (build mode):

- Step 5: the three component repositories, the operand repository
  and the respin repository exist, tagged `eqo:fleet=$FLEET`.
- Step 9: each component repository holds an `$IMAGE_TAG` manifest
  list for every platform of `$IMAGE_PLATFORMS`.
- Step 12: the operand repository holds every ladder pin and every
  committed chain rung as a COMPOSED index, addressable by the pin's
  own digest and listing both the amd64 and arm64 children; the respin
  repository holds the V0/V1 and chain v0/v1 digests, byte the same.
- Step 14: `$AWS_STATE_DIR/images.env` carries a digest reference for
  every image the deploy layer uses, equal to ECR and the pins.

In teardown mode, Step 16 is the verification.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a component the verb does not know, a
  pin missing from `scripts/lib.sh`, an images.env line that is not a
  digest reference or disagrees with ECR. Stop; report the step and
  the mismatch.
- **flake** — ECR auth-token expiry mid-run, a throttled push. Retry
  the step once, then stop.
- **environment blip** — expired AWS credentials (the verbs stop at
  their first line of work), missing binfmt (Step 1), uninitialized
  submodules (Step 2), a missing pull secret (Step 3), a cached ladder
  pin that no longer equals a live resolution (Step 3 — escalate,
  never refresh the cache on your own authority).

## Blast radius

- Creates (through registry.sh): the ECR repositories named
  `$ECR_PREFIX-*` (tagged `eqo:fleet=$FLEET`), their images, and
  `$AWS_STATE_DIR/images.env`.
- Never touches: any repository outside `$ECR_PREFIX-*`, any
  repository tagged for a different fleet (`registry.sh down` skips
  them by tag), the upstream quay repositories (read-only composition
  source, authenticated by the private pull-secret file, never
  copied), and the submodule checkouts (read-only build contexts).
- Teardown (Steps 15–16) runs only in teardown mode.

---
name: mco-aws-registry
description: "Build the fleet's ECR image set: the tagged repositories, podman login, multi-arch builds of the operators and VIP pushed as manifest lists (read back per arch), the operand ladder's composed amd64+arm64 index published to ECR under the pinned digests (operand-pin.sh), the respin repository (same digests under a second name), and the digests env the deploy steps read. Host: needs podman + the submodule checkouts + the OpenShift pull secret file. CI equivalent: scripts/aws/registry.sh."
---

# Fleet image registry (ECR)

Creates the fleet's ECR repositories and fills them: one repository
per component image (`$ECR_PREFIX-control-operator`,
`-member-operator`, `-vip`), the operand repository
(`$ECR_OPERAND_REPO`, `$ECR_PREFIX-etcd-payload`) holding the three
digest-pinned ladder rungs, and the respin repository
(same digests under a second name, so a live patch-level move can
change the image reference without changing the delivered version).
The operand rungs are COMPOSED indexes (#71): a Docker manifest list
whose two children are the SAME OpenShift release's official amd64 and
arm64 etcd component digests, verbatim. They are composed and published
by `scripts/operand-pin.sh publish <X.Y.Z> --target ecr` (the `v2s2` list
format, so the digest ECR holds EQUALS the pinned one) and read back
after every publish. The operators and VIP are built for
`$IMAGE_PLATFORMS` (the control member's nodes are arm64, the data
planes amd64 or Graviton; `--platform` overrides) as a manifest list,
also read back per arch.
The resolved digest references land in `$AWS_STATE_DIR/images.env`,
which `mco-launch-eks` reads; nothing is baked into manifests.

**Host: needs podman + the submodule checkouts.** The build steps run
on the host with the site binding loaded, not in the devcontainer:
they need the host's AWS credentials and podman, and the build
contexts are the `control-operator/`, `member-operator/` and
`kind/vip/` submodule checkouts (Step 2 proves them). The operator
images are cgo builds: the arm64 leg runs under emulation, which
needs qemu binfmt registered on the host (Step 1 proves it).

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
  rung's `ETCD_DELIVERED_V<n>` release); every step that
  needs them READS them from that file (single source of truth —
  never copy a pin into a skill or a manifest).
- The OpenShift pull secret, a PRIVATE FILE (`OCP_PULL_SECRET_FILE`,
  carried by the gitignored site bindings; default
  `$HOME/.docker/openshift.json`). Composition pulls the official
  payload components from `quay.io/openshift-release-dev` with it
  (`--authfile`), on the host only; ECR and the clusters never see it.
  Get it at console.redhat.com → OpenShift → Downloads → Pull Secret,
  save it to that private path (mode 0600), never commit or copy it;
  personal quay push credentials stay in podman's `auth.json`. Step 3
  fails closed without it.
- State: writes `$AWS_STATE_DIR/images.env` (read by
  `mco-launch-eks` and the e2e suites). Consumes nothing else.

## Preconditions

The clusters do NOT need to exist — this layer only needs the account
and the host. Steps 1–3 are the precondition gate: the tool chain
(including the arm64 emulation), the submodule checkouts the builds
need, and the pull secret plus the cached ladder pins still equalling a
live resolution (a stale pin fails here, before anything is
half-published).

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` sourcing the binding before params.env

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
Success: every tool prints a version, and every platform prints `ok` — the operator images are cgo builds whose arm64 leg runs under emulation (the Red Hat FIPS builder carries no aarch64 cross toolchain), so the build fails late and cryptically without binfmt
On failure: stop — install the missing tool or qemu-user-static and re-run this step
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/registry.sh` `require_binfmt`

### Step 2: prove the submodule checkouts (build contexts)
Command:
    for f in control-operator/Dockerfile member-operator/Dockerfile kind/vip/Containerfile; do
      if [ -f "$f" ]; then echo "ok $f"; else echo "MISSING $f"; fi
    done
Expect: three `ok` lines
Success: all three build contexts exist — the components are built from the submodule checkouts at their recorded commits; a missing checkout means the submodules were not initialized
On failure: stop — run `git submodule update --init` and re-run this step
Idempotent: yes (read-only)
CI equivalent: none (the harness assumes an initialized checkout)

### Step 3: prove the pull secret and the cached ladder pins (cache vs live)
Command:
    secret="${OCP_PULL_SECRET_FILE:-$HOME/.docker/openshift.json}"
    if [ -r "$secret" ]; then echo "pull secret: readable at $secret"; else echo "PULL-SECRET-MISSING $secret"; exit 1; fi
    bash scripts/operand-pin.sh verify-cache
Expect: `pull secret: readable at <path>`, then three `cache <X.Y> (<X.Y.Z>): matches a live resolution` lines (the path is printed, the contents never are)
Success: every cached rung re-resolves LIVE (update graph → payload → per-arch component digests → composed index, both arches measured) to the same index digest, component digests and etcd version that `scripts/lib.sh` pins. The old rotted-pin class is GONE: the pins derive from immutable payload digests and the index is composed from them, so nothing upstream can re-point a pin under you — this probe now only asserts the committed cache still equals what a fresh resolution gives
On failure: no pull secret → stop and obtain it (Inputs). A `STALE or unresolvable` line → escalate: `SOP-ESCALATE: the cached ladder pin <X.Y> no longer equals a live resolution — refreshing the cache (operand-pin.sh resolve <X.Y.Z>, then update scripts/lib.sh) is an owner decision`
Idempotent: yes (read-only: pulls components into the host's podman storage, pushes nothing)
CI equivalent: `scripts/operand-pin.sh verify-cache`

### Step 4: resolve the account registry
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    reg="$account.dkr.ecr.$AWS_REGION.amazonaws.com"
    echo "registry: $reg"
Expect: one line: `<account-id>.dkr.ecr.<region>.amazonaws.com`
Success: the host matches `<account>.dkr.ecr.<region>.amazonaws.com` — every image reference the fleet uses is composed from it at run time
On failure: stop — no valid credentials for profile `$AWS_PROFILE`
Idempotent: yes (read-only)
CI equivalent: `scripts/aws/lib.sh` `ecr_registry`

### Step 5: create the ECR repositories (idempotent)
Command:
    for r in "${ECR_COMPONENTS[@]/#/$ECR_PREFIX-}" "$ECR_OPERAND_REPO" "$ECR_RESPIN_REPO"; do
      if aws ecr describe-repositories --repository-names "$r" --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null 2>&1; then
        echo "repository $r exists"
      else
        aws ecr create-repository --repository-name "$r" \
          --tags "Key=eqo:fleet,Value=$FLEET" \
          --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
        echo "repository $r created"
      fi
    done
Expect: one `exists` or `created` line per repository — the three component repos, the operand repo and the respin repo
Success: every repository prints a line, and each created one carries the `eqo:fleet=$FLEET` tag (teardown deletes by the `$ECR_PREFIX-` prefix, keeping only prefix-matching repositories tagged for a DIFFERENT fleet — a prefix repo with no fleet tag is the harness's own from before it tagged, and is deleted)
On failure: stop
Idempotent: yes (an existing repository is skipped)
CI equivalent: `scripts/aws/registry.sh repos`

### Step 6: log podman in to ECR
Command:
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | podman login --username AWS --password-stdin "$reg"
Expect: `Login Succeeded!`
Success: podman answers `Login Succeeded!` for the account registry
On failure: stop — credentials expired; re-run the account's login and this step
Idempotent: yes (a fresh token per run)
CI equivalent: `scripts/aws/registry.sh login`

### Step 7: build and push the control-operator image (multi-arch)
Command:
    c="${ECR_COMPONENTS[0]}"
    [ "$c" = control-operator ] || { echo "SHAPE-DEFECT: ECR_COMPONENTS[0] is $c, expected control-operator"; exit 1; }
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    repo="$ECR_PREFIX-$c"
    ref="$reg/$repo:$IMAGE_TAG"
    manifest="localhost/$repo:$IMAGE_TAG"
    base="${BASE_IMAGE:-registry.access.redhat.com/hi/go:1.26-fips-builder}"
    dir="$PWD/control-operator"
    podman manifest rm "$manifest" >/dev/null 2>&1 || true
    podman build --platform "$IMAGE_PLATFORMS" --manifest "$manifest" \
      --build-arg "BASE_IMAGE=$base" -f "$dir/Dockerfile" "$dir"
    tmp="$(mktemp -d)"
    podman manifest push --all --digestfile "$tmp/digest" "$manifest" "docker://$ref"
    echo "pushed $ref ($(cat "$tmp/digest"))"
    skopeo inspect --raw --creds "AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")" "docker://$reg/$repo@$(cat "$tmp/digest")" \
      | jq -r '"read-back platforms: " + ([.manifests[] | "\(.platform.os)/\(.platform.architecture)"] | sort | join(","))'
    rm -rf "$tmp"
Expect: podman build output for both platforms (the arm64 leg runs under emulation and is SLOW — 10 to 30 minutes per Go module; the platforms build one after the other, so give the step a long timeout), one `pushed <ref> (<sha256-digest>)` line, then `read-back platforms: linux/amd64,linux/arm64` (one entry per `$IMAGE_PLATFORMS`; `--platform` on `registry.sh build` overrides the list)
Success: the pushed line names `$ECR_PREFIX-control-operator:$IMAGE_TAG` and a `sha256:` digest, and the READ-BACK of that digest from ECR lists every requested platform — a stale local manifest list is removed first because `podman build --manifest` APPENDS to an existing list
On failure: stop — report the build error; do not push a partial manifest
Idempotent: yes (rebuilds and re-pushes the same tag; the digest changes only when the source does)
CI equivalent: `scripts/aws/registry.sh build control-operator`

### Step 8: build and push the member-operator image (multi-arch)
Command:
    c="${ECR_COMPONENTS[1]}"
    [ "$c" = member-operator ] || { echo "SHAPE-DEFECT: ECR_COMPONENTS[1] is $c, expected member-operator"; exit 1; }
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    repo="$ECR_PREFIX-$c"
    ref="$reg/$repo:$IMAGE_TAG"
    manifest="localhost/$repo:$IMAGE_TAG"
    base="${BASE_IMAGE:-registry.access.redhat.com/hi/go:1.26-fips-builder}"
    dir="$PWD/member-operator"
    podman manifest rm "$manifest" >/dev/null 2>&1 || true
    podman build --platform "$IMAGE_PLATFORMS" --manifest "$manifest" \
      --build-arg "BASE_IMAGE=$base" -f "$dir/Dockerfile" "$dir"
    tmp="$(mktemp -d)"
    podman manifest push --all --digestfile "$tmp/digest" "$manifest" "docker://$ref"
    echo "pushed $ref ($(cat "$tmp/digest"))"
    skopeo inspect --raw --creds "AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")" "docker://$reg/$repo@$(cat "$tmp/digest")" \
      | jq -r '"read-back platforms: " + ([.manifests[] | "\(.platform.os)/\(.platform.architecture)"] | sort | join(","))'
    rm -rf "$tmp"
Expect: as Step 7, for `$ECR_PREFIX-member-operator`
Success: one `pushed` line naming the member-operator repository and a `sha256:` digest, then the read-back platform line (both arches, so member-operator pods schedule on Graviton planes)
On failure: stop — report the build error
Idempotent: yes (as Step 7)
CI equivalent: `scripts/aws/registry.sh build member-operator`

### Step 9: build and push the VIP image (multi-arch, Containerfile)
Command:
    c="${ECR_COMPONENTS[2]}"
    [ "$c" = vip ] || { echo "SHAPE-DEFECT: ECR_COMPONENTS[2] is $c, expected vip"; exit 1; }
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    repo="$ECR_PREFIX-$c"
    ref="$reg/$repo:$IMAGE_TAG"
    manifest="localhost/$repo:$IMAGE_TAG"
    base="${BASE_IMAGE:-registry.access.redhat.com/hi/go:1.26-fips-builder}"
    dir="$PWD/kind/vip"
    podman manifest rm "$manifest" >/dev/null 2>&1 || true
    podman build --platform "$IMAGE_PLATFORMS" --manifest "$manifest" \
      --build-arg "BASE_IMAGE=$base" -f "$dir/Containerfile" "$dir"
    tmp="$(mktemp -d)"
    podman manifest push --all --digestfile "$tmp/digest" "$manifest" "docker://$ref"
    echo "pushed $ref ($(cat "$tmp/digest"))"
    skopeo inspect --raw --creds "AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")" "docker://$reg/$repo@$(cat "$tmp/digest")" \
      | jq -r '"read-back platforms: " + ([.manifests[] | "\(.platform.os)/\(.platform.architecture)"] | sort | join(","))'
    rm -rf "$tmp"
Expect: as Step 7, for `$ECR_PREFIX-vip` (built from `kind/vip/Containerfile` — the VIP's build file is a Containerfile, not a Dockerfile)
Success: one `pushed` line naming the vip repository and a `sha256:` digest, then the read-back platform line
On failure: stop — report the build error
Idempotent: yes (as Step 7)
CI equivalent: `scripts/aws/registry.sh build vip`

### Step 10: publish the composed operand index for every ladder rung and every rung of the committed act-pair chain
Command:
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    creds="AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    rungs="$(for n in V0 V1 V2; do
        echo "$n $(sed -n "s/^ETCD_DELIVERED_${n}=\"\\([0-9.]*\\)\".*$/\\1/p" scripts/lib.sh) $(sed -n "s/^ETCD_IMAGE_${n}_DIGEST=\"\\(sha256:[0-9a-f]*\\)\".*$/\\1/p" scripts/lib.sh)"
      done
      for r in v0 pf v1 v2; do
        echo "chain-$r $(sed -n "s/^rung\\.$r\\.version=//p" scripts/operand-pairs.cache.env) $(sed -n "s/^rung\\.$r\\.index=//p" scripts/operand-pairs.cache.env)"
      done)"
    while read -r n ver v; do
      [ -n "$v" ] && [ -n "$ver" ] || { echo "PIN-MISSING $n"; continue; }
      if skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_OPERAND_REPO@$v" >/dev/null 2>&1; then
        echo "operand $n $v already mirrored"
      else
        bash scripts/operand-pin.sh publish "$ver" --target ecr --offline | grep -E '^(publish\.|operand\.index\.digest)'
      fi
      # Independent read-back: the bytes ECR serves hash to the pin, and BOTH arch children are listed.
      skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_OPERAND_REPO@$v" > "/tmp/operand-$n.json"
      digest="$(sha256sum "/tmp/operand-$n.json" | cut -d' ' -f1)"
      archs="$(jq -r '[.manifests[] | .platform.architecture] | sort | join(",")' "/tmp/operand-$n.json")"
      if [ "sha256:$digest" = "$v" ] && [ "$archs" = "amd64,arm64" ]; then
        echo "operand $n $v read back: digest equal, archs $archs"
      else
        echo "READ-BACK-MISMATCH $n: want $v, ECR serves sha256:$digest ($archs)"
      fi
      rm -f "/tmp/operand-$n.json"
    done <<<"$rungs"
Expect: per ladder rung and per chain rung (the committed chain repeats a rung the ladder already carries — those print `already mirrored`), `publish.*` lines from the verb (or `already mirrored` on a re-run), then `operand <rung> <digest> read back: digest equal, archs amd64,arm64`
Success: every rung prints the read-back line and NO `PIN-MISSING` or `READ-BACK-MISMATCH` — a rung a LIVE act-pair resolution picks beyond the cache is published by `scripts/operand-pin.sh pairs --publish ecr` (the AWS update suite fails closed, naming it, when ECR lacks one) — the verb composes the rung's two official component digests (from the cached pin, the pull secret authenticating the source pulls), pushes the list in the `v2s2` format so ECR's digest EQUALS the pin (the verb asserts it, then reads the index back), and tags it with the digest's first 12 hex characters so ECR's lifecycle cannot treat it as untagged; the data planes pull over their NAT instance and node IAM, never from quay. One ref serves both arches
On failure: stop — a `READ-BACK-MISMATCH` means ECR does not serve the composed index whole (a rewritten list or a missing arch child would break mixed-arch members at pull time); report the rung and both digests. A verb failure naming a stale cache is the Step 3 escalation
Idempotent: yes (a rung ECR already serves is skipped, then read back again)
CI equivalent: `scripts/aws/registry.sh mirror`

### Step 11: publish the respin rungs (same digests, second name)
Command:
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    creds="AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    rungs="$(for n in V0 V1; do
        echo "$n $(sed -n "s/^ETCD_IMAGE_${n}_DIGEST=\"\\(sha256:[0-9a-f]*\\)\".*$/\\1/p" scripts/lib.sh)"
      done
      for r in v0 v1; do echo "chain-$r $(sed -n "s/^rung\\.$r\\.index=//p" scripts/operand-pairs.cache.env)"; done)"
    while read -r n v; do
      [ -n "$v" ] || { echo "PIN-MISSING $n"; continue; }
      if skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_RESPIN_REPO@$v" >/dev/null 2>&1; then
        echo "respin $v already published"
        continue
      fi
      tag="${v:7:12}"
      skopeo copy --all --preserve-digests --src-creds "$creds" --dest-creds "$creds" \
        "docker://$reg/$ECR_OPERAND_REPO@$v" "docker://$reg/$ECR_RESPIN_REPO:$tag"
      skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_RESPIN_REPO@$v" > "/tmp/respin-$n.json"
      digest="$(sha256sum "/tmp/respin-$n.json" | cut -d' ' -f1)"
      archs="$(jq -r '[.manifests[] | .platform.architecture] | sort | join(",")' "/tmp/respin-$n.json")"
      rm -f "/tmp/respin-$n.json"
      if [ "sha256:$digest" = "$v" ] && [ "$archs" = "amd64,arm64" ]; then
        echo "respinned $n $v into $ECR_RESPIN_REPO (digest preserved, archs $archs)"
      else
        echo "DIGEST-MISMATCH $n: want $v, respin repo has sha256:$digest ($archs)"
      fi
    done <<<"$rungs"
Expect: per respin rung (V0, V1 and the committed chain's v0/v1; a digest shared with a ladder rung prints `already published`), `already published` or `respinned <rung> <digest> ... (digest preserved, archs amd64,arm64)`
Success: both rungs print a line and NO `PIN-MISSING` or `DIGEST-MISMATCH` — a respin is a new reference, NEVER new content: the same composed index (digest AND both arch children) under a second repository name, copied ECR → ECR so the data planes keep pulling over the NAT instance; the suites reference the respin by digest
On failure: stop — report the rung and both digests
Idempotent: yes (a rung already in the respin repo is skipped)
CI equivalent: `scripts/aws/registry.sh respin`

### Step 12: write the digests env and read it back
Command:
    mkdir -p "$AWS_STATE_DIR"
    acct="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    [ -n "$acct" ] && [ "$acct" != None ] || { echo "AUTH-FAILED: empty AWS Account"; exit 1; }
    reg="$acct.dkr.ecr.$AWS_REGION.amazonaws.com"
    lines=("# Written by the mco-aws-registry skill (registry.sh digests) — do not edit." "ECR_REGISTRY=$reg")
    for c in "${ECR_COMPONENTS[@]}"; do
      digest="$(aws ecr describe-images --repository-name "$ECR_PREFIX-$c" --image-ids "imageTag=$IMAGE_TAG" \
        --query 'imageDetails[0].imageDigest' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION")"
      [[ "$digest" =~ ^sha256:[0-9a-f]+$ ]] || { echo "DIGEST-MISSING $c: got '${digest:-empty}'"; exit 1; }
      lines+=("$(printf 'IMAGE_%s=%s/%s@%s' "$(echo "$c" | tr 'a-z-' 'A-Z_')" "$reg" "$ECR_PREFIX-$c" "$digest")")
    done
    for n in V0 V1 V2; do
      v="$(sed -n "s/^ETCD_IMAGE_${n}_DIGEST=\"\\(sha256:[0-9a-f]*\\)\".*$/\\1/p" scripts/lib.sh)"
      [[ "$v" =~ ^sha256:[0-9a-f]+$ ]] || { echo "PIN-MISSING $n"; exit 1; }
      lines+=("ECR_ETCD_IMAGE_${n}=$reg/$ECR_OPERAND_REPO@$v")
    done
    lines+=("ECR_ETCD_RESPIN_REPO=$reg/$ECR_RESPIN_REPO")
    out="$AWS_STATE_DIR/images.env"
    printf '%s\n' "${lines[@]}" > "$out"
    cat "$out"
Expect: a header comment, `ECR_REGISTRY=<registry>`, one `IMAGE_<COMPONENT>=<registry>/<repo>@sha256:<digest>` line per component, three `ECR_ETCD_IMAGE_V<n>=...@sha256:<digest>` lines, and `ECR_ETCD_RESPIN_REPO=<registry>/<repo>`
Success: every image line is a digest reference (`@sha256:`) and every component of `ECR_COMPONENTS` appears — this file is what `mco-launch-eks` reads (by line, never sourced blindly); a missing or tag-only reference fails the deploy layer loudly
On failure: stop — a `None` digest means that repository has no `$IMAGE_TAG` image; re-run its build step
Idempotent: yes (rewrites the same file)
CI equivalent: `scripts/aws/registry.sh digests` (writes `$AWS_IMAGES_ENV`)

### Teardown (run ONLY with --mode teardown)

Deletes the binding's own ECR repositories. Names are the scope, tags
are the proof: a `$ECR_PREFIX-*` repository tagged for a DIFFERENT
fleet belongs to that fleet and is left alone with a log line.

### Step 13: delete the binding's repositories
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    while read -r r; do
      [ -n "$r" ] || continue
      tagged="$(aws ecr list-tags-for-resource \
        --resource-arn "arn:aws:ecr:$AWS_REGION:$account:repository/$r" \
        --query 'Tags[?Key==`eqo:fleet`].Value' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" 2>/dev/null || true)"
      if [ -n "$tagged" ] && [ "$tagged" != None ] && [ "$tagged" != "$FLEET" ]; then
        echo "repository $r is tagged for fleet '$tagged' — leaving it alone"
        continue
      fi
      aws ecr delete-repository --repository-name "$r" --force \
        --profile "$AWS_PROFILE" --region "$AWS_REGION" >/dev/null
      echo "repository $r deleted"
    done < <(aws ecr describe-repositories --query 'repositories[].repositoryName' \
               --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep "^$ECR_PREFIX-" || true)
Expect: one `deleted` or `leaving it alone` line per `$ECR_PREFIX-*` repository in the region
Success: one `deleted` line for every repository of THIS binding and one `leaving it alone` line for any other-fleet repository — the region then holds no `$ECR_PREFIX-*` repository this binding owns
On failure: stop
Idempotent: yes (absent repositories produce no lines)
CI equivalent: `scripts/aws/registry.sh down`

## Verification

The converged end state, re-queried after the last step (build mode):

- Step 5: the three component repositories, the operand repository
  and the respin repository exist, tagged `eqo:fleet=$FLEET`.
- Step 7–9: each component repository holds an `$IMAGE_TAG` manifest
  list for every platform of `$IMAGE_PLATFORMS` (a single-arch push
  does not fail cleanly — Auto Mode launches a whole extra node of
  the other architecture to run it).
- Step 10: the operand repository holds all three ladder digests as
  COMPOSED indexes, each addressable by the pin's own digest and listing
  both the amd64 and arm64 children (digest equality and the arch list
  proven by the read-back in the step).
- Step 11: the respin repository holds the V0 and V1 digests, byte
  the same digests as the operand repository.
- Step 12: `$AWS_STATE_DIR/images.env` exists with a digest
  reference for every image the deploy layer uses.

`scripts/aws/registry.sh digests` must agree with the last row.

## Failure taxonomy

- **product defect** — n/a at this layer (no system under test yet).
- **harness-shape defect** — a component index that does not match
  `ECR_COMPONENTS` (the SHAPE-DEFECT lines), a pin missing from
  `scripts/lib.sh`, or an images.env line that is not a digest
  reference. Stop; report the step and the mismatch.
- **flake** — ECR auth-token expiry mid-run, a throttled push. Retry
  the step once, then stop.
- **environment blip** — expired AWS credentials (Step 4), missing
  binfmt (Step 1), uninitialized submodules (Step 2), a missing pull
  secret (Step 3), a cached ladder pin that no longer equals a live
  resolution (Step 3 — escalate, never refresh the cache on your own
  authority). The old rotted-pin class no longer exists: pins derive
  from immutable payload digests (#71).

## Blast radius

- Creates: the ECR repositories named `$ECR_PREFIX-*` (tagged
  `eqo:fleet=$FLEET`), their images, and
  `$AWS_STATE_DIR/images.env`.
- Never touches: any repository outside `$ECR_PREFIX-*`, any
  repository tagged for a different fleet (Step 13 skips them by
  name), the upstream quay repositories (read-only composition source,
  authenticated by the private pull-secret file, never copied), and the
  submodule checkouts (read-only build contexts).
- Teardown (Step 13) runs only in teardown mode.

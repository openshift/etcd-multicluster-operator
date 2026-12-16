---
name: mco-aws-registry
description: "Build the fleet's ECR image set: the tagged repositories, podman login, multi-arch builds of the operators and VIP pushed as manifest lists, the origin-etcd operand ladder mirrored with digest preservation, the respin repository (same digests under a second name), and the digests env the deploy steps read. Host: needs podman + the submodule checkouts. CI equivalent: scripts/aws/registry.sh."
---

# Fleet image registry (ECR)

Creates the fleet's ECR repositories and fills them: one repository
per component image (`$ECR_PREFIX-control-operator`,
`-member-operator`, `-vip`), the operand repository
(`$ECR_PREFIX-origin-etcd`) holding the three digest-pinned
ladder rungs (composed amd64+arm64 indexes, #71) mirrored with
`skopeo copy --all --preserve-digests`, and the respin repository
(same digests under a second name, so a live patch-level move can
change the image reference without changing the delivered version).
The operators and VIP are built for `$IMAGE_PLATFORMS` (the control
member's nodes are arm64, the data planes amd64) as a manifest list.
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
  (`ETCD_IMAGE_REPO`, `ETCD_IMAGE_V0..V2_DIGEST`); every step that
  needs them READS them from that file (single source of truth —
  never copy a pin into a skill or a manifest).
- State: writes `$AWS_STATE_DIR/images.env` (read by
  `mco-launch-eks` and the e2e suites). Consumes nothing else.

## Preconditions

The clusters do NOT need to exist — this layer only needs the account
and the host. Steps 1–3 are the precondition gate: the tool chain
(including the arm64 emulation), the submodule checkouts the builds
need, and the operand pins still resolving upstream (a rotted pin
fails here, before anything is half-mirrored).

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

### Step 3: prove the operand ladder pins still resolve (rotted-pin probe)
Command:
    repo="$(sed -n 's/^ETCD_IMAGE_REPO="\(.*\)"$/\1/p' scripts/lib.sh)"
    echo "operand repo: $repo"
    for n in V0 V1 V2; do
      pin="$(sed -n "s/^ETCD_IMAGE_${n}_DIGEST=\"\\(sha256:[0-9a-f]*\\)\".*$/\\1/p" scripts/lib.sh)"
      if [ -z "$pin" ]; then
        echo "PIN-MISSING $n (ETCD_IMAGE_${n}_DIGEST not found in scripts/lib.sh)"
      elif skopeo inspect --format '{{.Digest}}' "docker://$repo@$pin" >/dev/null 2>&1; then
        echo "ok $n $pin"
      else
        echo "ROTTED $n $pin — the pinned digest no longer resolves upstream"
      fi
    done
Expect: one operand-repo header, then three `ok <rung> <digest>` lines
Success: all three ladder digests resolve on the upstream registry — a digest pin can rot under you (upstream re-points tags and the old digest is removed), and a rotted pin would otherwise surface as members in `ImagePullBackOff` with a tag that still looks fine; the pins are read from `scripts/lib.sh`, never restated here
On failure: escalate: `SOP-ESCALATE: operand pin <rung> is rotted — re-pinning the ladder is an owner decision (prove the version inside any new digest before committing it; see the memoir's rotted-pin drill)`
Idempotent: yes (read-only probes)
CI equivalent: none — the memoir's rotted-pin probe; `scripts/lib.sh` documents the pin history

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
    rm -rf "$tmp"
Expect: podman build output for both platforms (the arm64 leg runs under emulation and is the slow one), then one `pushed <ref> (<sha256-digest>)` line
Success: the pushed line names `$ECR_PREFIX-control-operator:$IMAGE_TAG` and a `sha256:` digest — a stale local manifest list is removed first because `podman build --manifest` APPENDS to an existing list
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
    rm -rf "$tmp"
Expect: as Step 7, for `$ECR_PREFIX-member-operator`
Success: one `pushed` line naming the member-operator repository and a `sha256:` digest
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
    rm -rf "$tmp"
Expect: as Step 7, for `$ECR_PREFIX-vip` (built from `kind/vip/Containerfile` — the VIP's build file is a Containerfile, not a Dockerfile)
Success: one `pushed` line naming the vip repository and a `sha256:` digest
On failure: stop — report the build error
Idempotent: yes (as Step 7)
CI equivalent: `scripts/aws/registry.sh build vip`

### Step 10: mirror the operand ladder with digest preservation
Command:
    src="$(sed -n 's/^ETCD_IMAGE_REPO="\(.*\)"$/\1/p' scripts/lib.sh)"
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    creds="AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    for n in V0 V1 V2; do
      v="$(sed -n "s/^ETCD_IMAGE_${n}_DIGEST=\"\\(sha256:[0-9a-f]*\\)\".*$/\\1/p" scripts/lib.sh)"
      [ -n "$v" ] || { echo "PIN-MISSING $n"; continue; }
      if skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_OPERAND_REPO@$v" >/dev/null 2>&1; then
        echo "operand $v already mirrored"
        continue
      fi
      skopeo copy --all --preserve-digests --dest-creds "$creds" \
        "docker://$src@$v" "docker://$reg/$ECR_OPERAND_REPO:${v:7:12}"
      digest="$(skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_OPERAND_REPO:${v:7:12}" \
        | sha256sum | cut -d' ' -f1)"
      if [ "sha256:$digest" = "$v" ]; then
        echo "mirrored operand $n $v (digest preserved)"
      else
        echo "DIGEST-MISMATCH $n: want $v, ECR has sha256:$digest"
      fi
    done
Expect: per ladder rung, `already mirrored` (re-run) or `mirrored operand <rung> <digest> (digest preserved)`
Success: all three rungs print a line and NO `PIN-MISSING` or `DIGEST-MISMATCH` — `skopeo copy --all --preserve-digests` makes the ECR copy addressable by the very same digest as the pin (each copy is tagged with the digest's first 12 hex characters so ECR's lifecycle cannot treat it as untagged), and the data planes pull over their NAT instance instead of from quay
On failure: stop — a `DIGEST-MISMATCH` means the copy changed content in transit; report the rung and both digests
Idempotent: yes (a rung already present in ECR is skipped)
CI equivalent: `scripts/aws/registry.sh mirror`

### Step 11: publish the respin rungs (same digests, second name)
Command:
    reg="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
    creds="AWS:$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    for n in V0 V1; do
      v="$(sed -n "s/^ETCD_IMAGE_${n}_DIGEST=\"\\(sha256:[0-9a-f]*\\)\".*$/\\1/p" scripts/lib.sh)"
      [ -n "$v" ] || { echo "PIN-MISSING $n"; continue; }
      if skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_RESPIN_REPO@$v" >/dev/null 2>&1; then
        echo "respin $v already published"
        continue
      fi
      tag="${v:7:12}"
      skopeo copy --all --preserve-digests --src-creds "$creds" --dest-creds "$creds" \
        "docker://$reg/$ECR_OPERAND_REPO@$v" "docker://$reg/$ECR_RESPIN_REPO:$tag"
      digest="$(skopeo inspect --raw --creds "$creds" "docker://$reg/$ECR_RESPIN_REPO@$v" \
        | sha256sum | cut -d' ' -f1)"
      if [ "sha256:$digest" = "$v" ]; then
        echo "respinned $n $v into $ECR_RESPIN_REPO (digest preserved)"
      else
        echo "DIGEST-MISMATCH $n: want $v, respin repo has sha256:$digest"
      fi
    done
Expect: per respin rung (V0, V1), `already published` or `respinned <rung> <digest> ... (digest preserved)`
Success: both rungs print a line and NO `PIN-MISSING` or `DIGEST-MISMATCH` — a respin is a new reference, NEVER new content: the same digest under a second repository name, copied ECR → ECR so the data planes keep pulling over the NAT instance; the suites reference the respin by digest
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
- Step 10: the operand repository holds all three ladder digests, each
  addressable by the pin's own digest (digest equality proven in the
  step).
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
  binfmt (Step 1), uninitialized submodules (Step 2), a rotted
  operand pin (Step 3 — escalate, never re-pin on your own
  authority).

## Blast radius

- Creates: the ECR repositories named `$ECR_PREFIX-*` (tagged
  `eqo:fleet=$FLEET`), their images, and
  `$AWS_STATE_DIR/images.env`.
- Never touches: any repository outside `$ECR_PREFIX-*`, any
  repository tagged for a different fleet (Step 13 skips them by
  name), the upstream quay repositories (read-only source), and the
  submodule checkouts (read-only build contexts).
- Teardown (Step 13) runs only in teardown mode.

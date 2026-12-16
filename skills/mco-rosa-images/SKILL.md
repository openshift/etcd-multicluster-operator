---
name: mco-rosa-images
description: "Copy the fleet ECR images into the ROSA internal registry (skopeo, digest- and arch-preserving, explicit dest-creds from the oc token), the image namespace before the first push, the puller serviceaccount with its 90-day token fronting a docker-registry pull secret per consumer namespace, and the verify read-back of the imagestreams. CI equivalent: scripts/openshift/images.sh."
---

# OpenShift image layer (ECR → internal registry, pull identity)

ROSA nodes cannot pull from the fleet ECR (no node-role
credentials), so the operator, VIP and operand images are copied
into the ROSA cluster's internal registry with
`skopeo copy --all --preserve-digests` (digest- and arch-preserving),
under the tag `main` in the image namespace `eqo-openshift`. The
operand is the COMPOSED amd64+arm64 etcd index the fleet ECR serves
(`ECR_ETCD_IMAGE_V2`, #71): its imagestream is named after the composed
repo (`etcd-payload`, read from `ETCD_IMAGE_REPO` in `scripts/lib.sh`)
and carries the SAME index digest as the ECR rung, which
`ROSA_IMAGE_OPERAND` pins. The pull identity is one serviceaccount
(`eqo-puller`) granted `system:image-puller` on that namespace, its
token cached for 90 days in the layer's state and referenced by a
`rosa-registry-pull` docker-registry secret linked into every
consumer namespace — the linking itself happens where the consumer
namespaces are created (`mco-rosa-launch`, mirroring the layer's
`link_pull_secret`). The registry's `defaultRoute` is enabled for
the host-side push and reverted at teardown.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- The OpenShift pull secret, a PRIVATE FILE (`OCP_PULL_SECRET_FILE`,
  carried by the gitignored site bindings; default
  `$HOME/.docker/openshift.json`). This layer copies the composed operand index the fleet ECR
  serves; the secret is the host prerequisite for the one thing that can
  make that index appear or heal — composing and publishing a rung from
  the official payload components (`scripts/operand-pin.sh publish`,
  `mco-aws-registry`) — so a missing or stale ECR rung is fixed from this
  host instead of discovered half-way through a copy. Get it at console.redhat.com →
  OpenShift → Downloads → Pull Secret, save it to that private path
  (mode 0600), never commit or copy it; personal quay push credentials
  stay in podman's `auth.json`, never in this file. Step 0 fails closed
  without it.
- Shape values it relies on: the OpenShift layer's image namespace
  (`eqo-openshift`) and puller serviceaccount (`eqo-puller`) from
  `scripts/openshift/params.env`, and the internal registry's
  in-cluster service DNS name
  (`image-registry.openshift-image-registry.svc.cluster.local:5000`,
  the layer's `rosa_registry`).
- State: consumes `$AWS_STATE_DIR/images.env` (written by
  `mco-aws-registry`; `IMAGE_MEMBER_OPERATOR`,
  `IMAGE_CONTROL_OPERATOR`, `IMAGE_VIP`, `ECR_ETCD_IMAGE_V2`).
  Writes `$AWS_STATE_DIR/rosa/puller-token` and
  `$AWS_STATE_DIR/rosa/images.env` (the resolved ROSA-side refs the
  launch layer reads).

## Preconditions

`mco-rosa-preflight` has passed (oc session cluster-admin, the
fleet image digests recorded). Every mutating step below is
otherwise self-gated. A failed precondition stops the skill before
the first push.

## Procedure

### Step 0: confirm BOTH bindings are loaded (AWS fleet + OpenShift site) and the pull secret is readable
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami
    secret="${OCP_PULL_SECRET_FILE:-$HOME/.docker/openshift.json}"
    if [ -r "$secret" ]; then echo "pull secret: readable at $secret"; else echo "PULL-SECRET-MISSING $secret"; exit 1; fi
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the logged-in OpenShift user, then `pull secret: readable at <path>` (the path is printed, the contents never are)
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and the oc line prints a user name — the OpenShift binding rides the AWS one (the context `$ROSA_CONTEXT` in `~/.kube/config` IS the binding, the way `scripts/openshift/lib.sh` exports KUBECONFIG and pins oc to it)
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"; source scripts/openshift/site.env` (from the repository root) and re-runs this step. `PULL-SECRET-MISSING <path>` means no readable pull secret: obtain it (Inputs — console.redhat.com → Pull Secret, saved to that private path, never committed) or point `OCP_PULL_SECRET_FILE` at it in the site binding, then re-run
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh` failing closed on the seven `ROSA_*` site-binding fields; `scripts/lib.sh` `require_pull_secret` for the pull secret

### Step 1: expose the internal registry's default route
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" \
      patch configs.imageregistry.operator.openshift.io cluster \
      --type merge -p '{"spec":{"defaultRoute":true}}' >/dev/null
    route=""
    for i in $(seq 1 30); do
      route="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n openshift-image-registry \
        get route default-route --template='{{.spec.host}}' 2>/dev/null || true)"
      [ -n "$route" ] && break
      sleep 10
    done
    echo "registry route: $route"
Expect: `registry route: <route-host>` (the route appears within the operator's reconcile, a minute or two; bounded: 30 tries x 10s)
Success: a non-empty route host prints — the host-side `skopeo` push targets it; the route is reverted at teardown (`mco-rosa-teardown`)
On failure: retry once, then stop — report the imageregistry operator's status (`oc ... -n openshift-image-registry get clusteroperators image-registry`)
Idempotent: yes (the merge patch re-applies the same spec)
CI equivalent: `scripts/openshift/images.sh up` (its defaultRoute half)

### Step 2: create the image namespace
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" create namespace eqo-openshift 2>/dev/null || true
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" label namespace eqo-openshift --overwrite eqo.io/openshift=dp0-rosa
Expect: a `namespace/eqo-openshift labeled` line (the create is a no-op when it exists)
Success: the namespace exists carrying `eqo.io/openshift=dp0-rosa` — it MUST exist before the first push: the registry denies manifest uploads into a missing namespace
On failure: stop — report the oc error
Idempotent: yes (create-then-label converges)
CI equivalent: `scripts/openshift/images.sh up` (its `ensure_ns`)

### Step 3: copy the four images ECR → internal registry
Command:
    operand="$(sed -n 's/^ETCD_IMAGE_REPO=".*\/\([^/"]*\)"$/\1/p' scripts/lib.sh)"
    [ -n "$operand" ] || { echo "OPERAND-NAME-MISSING (ETCD_IMAGE_REPO in scripts/lib.sh)"; exit 1; }
    route="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n openshift-image-registry get route default-route --template='{{.spec.host}}')"
    pass="$(aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION")"
    dest_creds="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami):$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami -t)"
    mkdir -p "$AWS_STATE_DIR/rosa"
    for name in member-operator control-operator vip "$operand"; do
      case "$name" in
        member-operator) src="$(sed -n 's/^IMAGE_MEMBER_OPERATOR=//p' "$AWS_STATE_DIR/images.env")" ;;
        control-operator) src="$(sed -n 's/^IMAGE_CONTROL_OPERATOR=//p' "$AWS_STATE_DIR/images.env")" ;;
        vip)              src="$(sed -n 's/^IMAGE_VIP=//p' "$AWS_STATE_DIR/images.env")" ;;
        "$operand")       src="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")" ;;
      esac
      if oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift get imagestream "$name" >/dev/null 2>&1; then
        if [ "$name" = "$operand" ]; then
          # The composed repo's stream must carry exactly the ECR rung's index. A single-arch tag
          # (or another digest, or an origin-etcd-era leftover) is never patched: delete and re-copy.
          have="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift get imagestream "$name" \
            -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}' 2>/dev/null || true)"
          if [ "$have" = "${src##*@}" ]; then
            echo "$name: already copied to the internal registry (the composed index ${src##*@})"
            continue
          fi
          echo "STALE-OPERAND-IMAGESTREAM $name: carries '${have:-no main tag}', not the composed index ${src##*@} — needs delete-and-recopy (never a patch)"
          exit 1
        else
          echo "$name: already copied to the internal registry"
          continue
        fi
      fi
      skopeo copy --all --preserve-digests --retry-times 3 \
        --src-creds "AWS:$pass" \
        --dest-creds "$dest_creds" \
        "docker://$src" \
        "docker://$route/eqo-openshift/$name:main" >/dev/null
      echo "$name: copied ECR -> internal registry"
    done
Expect: four lines, one per image, each `copied` (minutes for the multi-arch operand index) or `already copied`
Success: all four images print — the copies preserve every architecture and every digest (`--all --preserve-digests`), which the Step 6 read-back confirms per imagestream. IMAGESTREAM RULE (#71): an imagestream tag keeps the manifest it first resolved, so an operand stream whose `main` is not exactly the ECR rung's composed index — a single-arch tag, a child copied alone, another digest, the retired `origin-etcd` mirror's leftover — is deleted and re-copied, never patched (a patched tag would serve one arch to a mixed-arch member) — the CI verb deletes and re-copies it itself; this step stops with `STALE-OPERAND-IMAGESTREAM` and the delete is the taxonomy's teardown-mode rule; the destination creds are EXPLICIT (`user:oc-token` built from `oc whoami`/`oc whoami -t`): skopeo resolves the route's auth realm against the INTERNAL registry hostname, so an `oc registry login` auth.json entry keyed by the route host is never matched — omitting `--dest-creds` fails the push with an auth error
On failure: `STALE-OPERAND-IMAGESTREAM` → escalate: `SOP-ESCALATE: operand imagestream is not the composed index — needs delete-and-recopy, teardown mode` (see the taxonomy); otherwise retry once (skopeo's own `--retry-times 3` covers transient blob errors), then stop — a persistent auth failure is the `--dest-creds` rule above; a `manifest blob unknown` / denied-upload error against a namespace that exists is a registry-state problem, report the image name and the skopeo error
Idempotent: yes (an existing imagestream is skipped)
CI equivalent: `scripts/openshift/images.sh up` (its copy loop)

### Step 4: create the puller serviceaccount and cache its token
Command:
    mkdir -p "$AWS_STATE_DIR/rosa"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift create serviceaccount eqo-puller \
      --dry-run=client -o yaml | oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" apply -f - >/dev/null
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" adm policy add-role-to-user system:image-puller \
      -z eqo-puller -n eqo-openshift >/dev/null
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" adm policy add-role-to-group system:image-puller \
      system:serviceaccounts -n eqo-openshift >/dev/null
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift create token eqo-puller \
      --duration=2160h > "$AWS_STATE_DIR/rosa/puller-token"
    chmod 600 "$AWS_STATE_DIR/rosa/puller-token"
    wc -c < "$AWS_STATE_DIR/rosa/puller-token"
Expect: a byte count (the cached token's length, non-zero)
Success: the serviceaccount exists with `system:image-puller` on `eqo-openshift` and a token cached at `$AWS_STATE_DIR/rosa/puller-token` (90 days; the per-namespace pull secrets the launch layer links carry it)
On failure: stop — report the oc error
Idempotent: yes (apply converges the SA; the role grant is a no-op; the token is re-minted per run, which supersedes the cached one)
CI equivalent: `scripts/openshift/images.sh up` (its puller half)

### Step 5: write the resolved ROSA-side image refs
Command:
    mkdir -p "$AWS_STATE_DIR/rosa"
    operand="$(sed -n 's/^ETCD_IMAGE_REPO=".*\/\([^/"]*\)"$/\1/p' scripts/lib.sh)"
    operand_digest="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift get imagestream "$operand" \
      -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}')"
    case "$operand_digest" in sha256:*) ;; *) echo "no digest recorded for $operand main" >&2; exit 1 ;; esac
    ecr_pin="$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
    [ "$operand_digest" = "${ecr_pin##*@}" ] || { echo "OPERAND-DIGEST-MISMATCH: internal registry $operand_digest, ECR rung ${ecr_pin##*@}" >&2; exit 1; }
    cat > "$AWS_STATE_DIR/rosa/images.env" <<EOF
    # Written by the mco-rosa-images skill (mirrors scripts/openshift/images.sh up) — do not edit.
    ROSA_IMAGE_MEMBER_OPERATOR=image-registry.openshift-image-registry.svc.cluster.local:5000/eqo-openshift/member-operator:main
    ROSA_IMAGE_CONTROL_OPERATOR=image-registry.openshift-image-registry.svc.cluster.local:5000/eqo-openshift/control-operator:main
    ROSA_IMAGE_VIP=image-registry.openshift-image-registry.svc.cluster.local:5000/eqo-openshift/vip:main
    ROSA_IMAGE_OPERAND=image-registry.openshift-image-registry.svc.cluster.local:5000/eqo-openshift/$operand@$operand_digest
    EOF
    sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env"
Expect: one line: the operand's in-cluster pull ref, DIGEST-PINNED (`...etcd-payload@sha256:…`, the ECR rung's composed-index digest)
Success: the four refs are written to `$AWS_STATE_DIR/rosa/images.env` — the launch layer reads them by name (the in-cluster service DNS name, not the route: pods pull through the service, the host pushes through the route). The operand ref must carry `@sha256:…`: the EtcdCluster CRD rejects mutable tags on spec.image (#44 OD-2 CEL rule; found live by the first pilot A apply 2026-11-26), and the copy preserves the ladder rung's composed-index digest, so the imagestream's recorded digest for `main` IS the pin (the step also requires it to equal the ECR rung's digest). The operator and vip refs stay on `:main` — Deployments may carry tags; the CEL pin is EtcdCluster.spec.image only
On failure: stop — an empty `operand_digest` means the imagestream status has not recorded the tag yet (re-run Step 6's read-back after a moment); a write failure means `$AWS_STATE_DIR` is not writable
Idempotent: yes (rewrites the same deterministic refs)
CI equivalent: `scripts/openshift/images.sh up` (its images.env write with the imagestream digest read-back)

### Step 6: verify the copies (read-back)
Command:
    operand="$(sed -n 's/^ETCD_IMAGE_REPO=".*\/\([^/"]*\)"$/\1/p' scripts/lib.sh)"
    for name in member-operator control-operator vip "$operand"; do
      digest="$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift get imagestream "$name" \
        -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}' 2>/dev/null || true)"
      if [ -n "$digest" ]; then echo "imagestream $name: main resolved (${digest##*@})"; else echo "FAIL: imagestream $name absent or main unresolved"; fi
    done
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift get serviceaccount eqo-puller -o jsonpath='{.metadata.name}'
    printf '\ntoken bytes: %s\n' "$(wc -c < "$AWS_STATE_DIR/rosa/puller-token")"
Expect: four `imagestream ... main resolved (<digest>)` lines, then `eqo-puller`, then a non-zero token byte count
Success: all checks hold (4 imagestreams + the serviceaccount + the cached token; the CI verb adds the operand's composed-index check, 7/7): each imagestream's `main` tag resolved to a manifest digest, and the operand's digest equals the ECR rung's (`ECR_ETCD_IMAGE_V2`) — which proves the composed index landed whole (an imagestream whose tag resolves but whose arch list is short, or whose digest differs, is the broken-copy case in the Failure taxonomy)
On failure: stop — a `FAIL` line names the missing piece; re-run Step 3 for an absent imagestream only after reading the taxonomy's broken-imagestream rule
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/images.sh verify`

## Verification

The converged end state, re-queried after the last step:

- Step 6: all four imagestreams (`member-operator`,
  `control-operator`, `vip`, `etcd-payload`) in `eqo-openshift`
  resolve `main` to a digest, the operand's being the ECR rung's
  composed-index digest; the `eqo-puller` serviceaccount exists;
  `$AWS_STATE_DIR/rosa/puller-token` is non-empty.
- Step 1: the `default-route` route host answers (until teardown
  reverts it).
- Step 5: `$AWS_STATE_DIR/rosa/images.env` holds the four
  in-cluster refs.

`scripts/openshift/images.sh verify` must print `7/7 ok`.

## Failure taxonomy

- **product defect** — n/a (no system under test at this layer).
- **harness-shape defect** — a source ref missing from
  `$AWS_STATE_DIR/images.env` (the registry layer did not run), the
  image namespace absent at push time (Step 2 skipped or failed), or
  a skill step that disagrees with `images.sh`. Stop; report the
  step and the value.
- **flake** — skopeo blob-upload transients (covered by
  `--retry-times 3` plus one step retry), route propagation lag
  (Step 1's bounded wait). Retry once, then stop.
- **environment blip** — expired oc session (Step 0/3's
  `oc whoami -t` fails: re-login and re-run), expired AWS
  credentials (`aws ecr get-login-password` fails), the ECR password
  being region-scoped wrong (explicit `--region "$AWS_REGION"` on
  every aws call).

Two hard-won rules from the PoC, before any "fix":

- **A push failing with an auth error is the `--dest-creds` rule**
  (Step 3's Success note) — never swap in an `oc registry login`
  flow; the auth.json entry is keyed by the route host and never
  matches the realm skopeo resolves. Executor may not change the
  command; if the documented form fails, escalate.
- **A broken imagestream** (tag unresolved, or the arch list short
  of what `--all` should have landed — `oc ... get imagestream
  <name> -o json` and read `status.tags`) is fixed by deleting the
  imagestream and re-running Step 3 for that one image, then
  re-running Step 6 — never by patching the tag. For the OPERAND
  stream (`etcd-payload`) this is the IMAGESTREAM RULE: when its
  `main` is not exactly the ECR rung's composed index (a single-arch
  tag, another digest, the retired `origin-etcd` leftover) Step 3
  stops with `STALE-OPERAND-IMAGESTREAM` (the CI verb
  `images.sh up` deletes and re-copies it itself). The delete is a
  teardown-mode verb: a control run in build mode escalates
  (`SOP-ESCALATE: broken imagestream <name> — needs delete-and-recopy,
  teardown mode`); a human operator may run it by hand.

## Blast radius

- Creates: the `eqo-openshift` namespace (labelled
  `eqo.io/openshift=dp0-rosa`), four imagestreams in it (via the registry's
  own storage), the `eqo-puller` serviceaccount and its
  `system:image-puller` grant, the `defaultRoute` flip on the
  cluster's imageregistry config, and two state files under
  `$AWS_STATE_DIR/rosa/`.
- Never touches: any imagestream, namespace or serviceaccount
  outside `eqo-openshift`; the registry's storage configuration
  beyond the `defaultRoute` boolean (reverted at teardown); any ECR
  repository (read-only source); the ROSA cluster's own operators.
  No deletes run in the build procedure at all (a stale operand
  imagestream stops Step 3; its delete-and-recopy is the taxonomy's
  teardown-mode rule).
- Teardown (the imagestreams, the namespace, the puller identity and
  the `defaultRoute` flip) lives in `mco-rosa-teardown`, scoped to
  the `eqo.io/openshift` label — never to image names.

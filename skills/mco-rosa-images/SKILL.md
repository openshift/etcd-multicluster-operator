---
name: mco-rosa-images
description: "Copy the fleet ECR images into the ROSA internal registry with scripts/openshift/images.sh up — the registry defaultRoute, the eqo-openshift image namespace before the first push, a digest- and arch-preserving skopeo copy of the operators, the VIP and the composed amd64+arm64 operand index (a stale operand imagestream is deleted and re-copied, never patched), the eqo-puller serviceaccount with its 90-day token, and the resolved ROSA-side refs the launch layer reads — then live read-backs of the route, namespace, imagestreams, puller grant and digest pin, and images.sh verify (7/7)."
---

# OpenShift image layer (ECR → internal registry, pull identity)

ROSA nodes cannot pull from the fleet ECR (no node-role
credentials), so `scripts/openshift/images.sh up` copies the
operator, VIP and operand images into the ROSA cluster's internal
registry (`skopeo copy --all --preserve-digests`) under the tag `main`
in the image namespace `eqo-openshift`. The operand is the COMPOSED
amd64+arm64 etcd index the fleet ECR serves (`ECR_ETCD_IMAGE_V2`,
#71): its imagestream is named after the composed repo
(`etcd-payload`, `ETCD_IMAGE_REPO` in `scripts/lib.sh`) and carries
the SAME index digest as the ECR rung, which `ROSA_IMAGE_OPERAND`
pins. The pull identity is one serviceaccount (`eqo-puller`) granted
`system:image-puller` on that namespace, its token cached for 90 days
and fronting a `rosa-registry-pull` secret linked into every consumer
namespace — the linking happens where those namespaces are created
(`mco-rosa-launch`, the layer's `link_pull_secret`). The registry's
`defaultRoute` is enabled for the host-side push and reverted at
teardown (`mco-rosa-teardown`).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings; the control runner
  loads them via CLAUDE_ENV_FILE, a human operator sources them once
  in their own shell). This skill takes no other arguments.
- The OpenShift pull secret, a PRIVATE FILE (`OCP_PULL_SECRET_FILE`,
  carried by the gitignored site bindings; default
  `$HOME/.docker/openshift.json`). This layer copies the composed
  operand index the fleet ECR serves; the secret is the host
  prerequisite for composing and publishing a rung from the official
  payload components (`scripts/operand-pin.sh publish`,
  `mco-aws-registry`), so a missing or stale ECR rung is fixed from
  this host instead of discovered half-way through a copy. Get it at
  console.redhat.com → OpenShift → Downloads → Pull Secret, save it to
  that private path (mode 0600), never commit or copy it; personal
  quay push credentials stay in podman's `auth.json`. Step 0 fails
  closed without it.
- Shape values: the image namespace (`eqo-openshift`) and puller
  serviceaccount (`eqo-puller`) from `scripts/openshift/params.env`;
  the internal registry's in-cluster service name
  (`image-registry.openshift-image-registry.svc.cluster.local:5000`).
- State: consumes `$AWS_STATE_DIR/images.env` (written by
  `mco-aws-registry`: `IMAGE_MEMBER_OPERATOR`,
  `IMAGE_CONTROL_OPERATOR`, `IMAGE_VIP`, `ECR_ETCD_IMAGE_V2`). Writes
  `$AWS_STATE_DIR/rosa/puller-token` and
  `$AWS_STATE_DIR/rosa/images.env` (the ROSA-side refs the launch
  layer reads).
- **Mixed fleet (#9 C3c): this layer runs ONCE PER RECORD.** The skill
  takes no arguments and acts on the ACTIVE record — the seam pointer
  (`cp cluster-<role>.env cluster.env`) selects the cluster. `mco-rosa-launch`
  part B requires the `eqo-openshift` namespace, the `eqo-puller` SA and
  the copied imagestreams on the CONTROL cluster too, and its token
  re-mint fails closed without them. The refs are service-DNS based and
  resolve in-cluster on every record, so the shared `images.env` is
  safe across records.

## Preconditions

`mco-rosa-preflight` has passed (oc session cluster-admin, the fleet
image digests recorded); Step 1 re-reads the four source refs. A
failed precondition stops the skill before the first push.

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

### Step 1: read the four ECR source refs the copy needs
Command:
    for k in IMAGE_MEMBER_OPERATOR IMAGE_CONTROL_OPERATOR IMAGE_VIP ECR_ETCD_IMAGE_V2; do
      printf '%s=%s\n' "$k" "$(sed -n "s/^$k=//p" "$AWS_STATE_DIR/images.env")"
    done
Expect: four `<KEY>=<ref>` lines
Success: every ref is non-empty and `ECR_ETCD_IMAGE_V2` ends in `@sha256:<digest>` — the composed operand index, digest-pinned (the verb refuses a tag-only operand ref)
On failure: stop — an empty ref means the registry layer did not run (`mco-aws-registry`); a tag-only operand ref needs `scripts/aws/registry.sh digests`
Idempotent: yes (read-only)

### Step 2: copy the images and mint the pull identity
Command:
    scripts/openshift/images.sh up
Expect: on stderr `[images.sh] ready: registry default route`, `[images.sh] registry route: <route-host>`, then one line per image — `member-operator`, `control-operator`, `vip`, `etcd-payload` — each `<name>: copied ECR -> internal registry` (minutes for the multi-arch operand) or `<name>: already copied to the internal registry` (the operand's adds `(the composed index sha256:…)`); an operand stream that is not exactly the ECR rung's index logs `etcd-payload: imagestream carries '…' (…), not the composed index sha256:… — deleting and re-copying` before its copy; last `[images.sh] wrote <state>/rosa/images.env (operand pinned at sha256:…)`
Success: the run ends with the `wrote …/images.env (operand pinned at sha256:…)` line and no `FAIL:` line; the live state is proved by the independent read-backs in Steps 3–5
On failure: retry once (skopeo's own `--retry-times 3` covers transient blob errors), then stop — `FAIL: timed out after 300s waiting for: registry default route` → report `oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" get clusteroperator image-registry`; `FAIL: the internal registry holds the operand at …, not the ECR rung's composed index …` or `… lists only '<arch>'` → escalate: `SOP-ESCALATE: operand imagestream is not the composed index after a fresh copy — report the ECR rung and the imagestream status`; a push auth error is the `--dest-creds` rule (Failure taxonomy)
Idempotent: yes (existing streams are skipped, a stale operand stream is re-copied, the token is re-minted per run)

### Step 3: read back the registry route and the image namespace
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n openshift-image-registry get route default-route --template='{{.spec.host}}{{"\n"}}'
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" get namespace eqo-openshift -o jsonpath='{.metadata.labels.eqo\.io/openshift}{"\n"}'
Expect: the route host, then `dp0-rosa`
Success: the `default-route` host is non-empty (the host-side push target) and `eqo-openshift` carries `eqo.io/openshift=dp0-rosa` — the label is the teardown's scope
On failure: stop — report which read came back empty
Idempotent: yes (read-only)

### Step 4: read back the four imagestreams and the operand pin
Command:
    operand="$(sed -n 's/^ETCD_IMAGE_REPO=".*\/\([^/"]*\)"$/\1/p' scripts/lib.sh)"
    for name in member-operator control-operator vip "$operand"; do
      printf '%s %s\n' "$name" "$(oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n eqo-openshift get imagestream "$name" -o jsonpath='{.status.tags[?(@.tag=="main")].items[0].image}')"
    done
    printf 'ECR rung: %s\n' "$(sed -n 's/^ECR_ETCD_IMAGE_V2=//p' "$AWS_STATE_DIR/images.env")"
Expect: four `<name> sha256:<digest>` lines, then `ECR rung: <ecr-ref>@sha256:<digest>`
Success: every imagestream's `main` tag resolved to a digest, and the `etcd-payload` digest EQUALS the ECR rung's — the composed index landed whole (a resolved tag with another digest is the broken-copy case in the Failure taxonomy)
On failure: stop — name the imagestream with no or the wrong digest
Idempotent: yes (read-only)

### Step 5: read back the puller grant, its token and the resolved refs
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" --token "$(cat "$AWS_STATE_DIR/rosa/puller-token")" auth can-i get imagestreams --subresource=layers -n eqo-openshift
    printf 'token bytes: %s\n' "$(wc -c < "$AWS_STATE_DIR/rosa/puller-token")"
    sed -n 's/^ROSA_IMAGE_[A-Z_]*=//p' "$AWS_STATE_DIR/rosa/images.env"
Expect: `yes` (the puller's own token is authorized for imagestreams/layers in eqo-openshift), then `token bytes: <n>`, then four in-cluster refs (`image-registry.openshift-image-registry.svc.cluster.local:5000/eqo-openshift/…`)
Success: the `eqo-puller` serviceaccount's cached token can pull from `eqo-openshift` (`system:image-puller`) — the review runs AS the puller (its own token), the functional authorization the registry evaluates, which also catches a non-empty-but-invalid token; the member-operator, control-operator and vip refs end `:main`, and the operand ref ends `etcd-payload@sha256:<digest>` with Step 4's digest — the EtcdCluster CRD rejects mutable tags on spec.image (#44 OD-2 CEL), and pods pull through the service name while the host pushed through the route
On failure: stop — a `no` means the grant is missing or the token invalid; an empty token or refs file means the verb did not finish (re-run Step 2). NOTE: the positional `imagestreams/layers` shorthand is broken in oc 5.0.6 and kubectl 1.38 (the client mis-attributes the review and the answer is a false `no`); the subresource MUST go through `--subresource=layers`
Idempotent: yes (read-only)

### Step 6: run the layer's own read-back
Command:
    scripts/openshift/images.sh verify
Expect: on stderr four `[images.sh] imagestream <name>: main tag resolved (sha256:…)` lines, `[images.sh] imagestream etcd-payload: composed index sha256:… (amd64 arm64)` (or `(digest-equal)` when the cluster records no list), then `[images.sh] images verify: 7/7 ok`
Success: the last line reads `images verify: 7/7 ok` and no `FAIL:` line prints — the operand's recorded manifest list serves every `OCP_ARCHES` arch
On failure: stop — the `FAIL:` line names the piece; a short arch list is the broken-imagestream rule
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step:

- Step 3: the `default-route` host answers (until teardown reverts
  it); `eqo-openshift` is labelled `eqo.io/openshift=dp0-rosa`.
- Step 4: `member-operator`, `control-operator`, `vip` and
  `etcd-payload` in `eqo-openshift` resolve `main` to a digest, the
  operand's equal to the ECR rung's composed-index digest.
- Step 5: `eqo-puller` holds `system:image-puller` on the namespace,
  `$AWS_STATE_DIR/rosa/puller-token` is non-empty, and
  `$AWS_STATE_DIR/rosa/images.env` holds the four in-cluster refs,
  the operand digest-pinned.
- Step 6: `scripts/openshift/images.sh verify` prints `7/7 ok`.

## Failure taxonomy

- **product defect** — n/a (no system under test at this layer).
- **harness-shape defect** — a source ref missing from
  `$AWS_STATE_DIR/images.env` (Step 1: the registry layer did not
  run), or a read-back that disagrees with what `images.sh` logged.
  Stop; report the step and the value.
- **flake** — skopeo blob-upload transients (`--retry-times 3` plus
  one step retry), route propagation lag (the verb waits up to 300 s).
  Retry once, then stop.
- **environment blip** — an expired oc session (`oc whoami -t` fails:
  re-login and re-run), expired AWS credentials (`aws ecr
  get-login-password` fails inside the verb).

Two hard-won rules from the PoC, before any "fix":

- **A push failing with an auth error is the `--dest-creds` rule** —
  the verb passes EXPLICIT destination creds (`user:oc-token`):
  skopeo resolves the route's auth realm against the INTERNAL
  registry hostname, so an `oc registry login` auth.json entry keyed
  by the route host never matches. Never swap in a login flow;
  escalate.
- **A broken imagestream** (tag unresolved, or an arch list short of
  what `--all` should have landed — `oc ... get imagestream <name> -o
  json`, read `status.tags`) is never patched: an imagestream tag
  keeps the manifest it first resolved. For the OPERAND stream the
  verb deletes and re-copies it itself (IMAGESTREAM RULE, #71). The
  verb skips any other EXISTING stream, so a broken operator or VIP
  stream needs its imagestream deleted before Step 2 re-runs — there
  is no verb for that delete: escalate: `SOP-ESCALATE: broken
  imagestream <name> — delete it in eqo-openshift, then re-run Step 2`.

## Blast radius

- Creates: the `eqo-openshift` namespace (labelled
  `eqo.io/openshift=dp0-rosa`), four imagestreams in it (via the
  registry's own storage), the `eqo-puller` serviceaccount and its
  `system:image-puller` grants, the `defaultRoute` flip on the
  cluster's imageregistry config, and two state files under
  `$AWS_STATE_DIR/rosa/`.
- Deletes: only a stale `etcd-payload` imagestream in `eqo-openshift`,
  immediately re-copied by the verb.
- Never touches: any imagestream, namespace or serviceaccount outside
  `eqo-openshift`; the registry's storage configuration beyond the
  `defaultRoute` boolean; any ECR repository (read-only source); the
  ROSA cluster's own operators.
- Teardown (the imagestreams, the namespace, the puller identity and
  the `defaultRoute` flip) lives in `mco-rosa-teardown`, scoped to the
  `eqo.io/openshift` label — never to image names.

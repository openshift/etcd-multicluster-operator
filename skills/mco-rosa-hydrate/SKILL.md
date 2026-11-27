---
name: mco-rosa-hydrate
description: "Hydrate a CREATED ROSA cluster through the existing OpenShift layers: with the site binding's ROSA_CLUSTER_ID empty, lib.sh's seam derives the cluster fields from run state (cluster.env, written by mco-rosa-create), and this skill runs the SAME layer sequence as Phase 1 — network (TGW attach, node-SG ingress, API allowlist), images (ECR -> internal registry), identity (web-identity role + dp-admin trust), launch (part A when the shape has an EKS control member, part B always, the VIP with part A) — one path, only the field source differs. The layer skills own the raw procedures; this skill is their sequencing with the state-derived binding. CI equivalent: the scripts/openshift layer verbs it sequences."
---

# Hydrate a created ROSA cluster (the existing layers, state-derived binding)

Phase 1 attached a STANDING cluster whose identifiers live in the
OpenShift site binding. A cluster CREATED by `mco-rosa-create` is
hydrated through the SAME layers with a different field source: the
site binding's `ROSA_CLUSTER_ID` is EMPTY, so
`scripts/openshift/lib.sh`'s hydrate seam sources
`$AWS_STATE_DIR/rosa/cluster.env` (the record `mco-rosa-create` wrote
— cluster id, API URL, VPC, node SG, bastion EIP, OIDC issuer, the oc
context) instead of the binding's seven fields. **One path**: the
layer scripts and the layer skills are unchanged — this skill is the
layer SEQUENCE (network → images → identity → launch) expressed as
their CI verbs, each step's raw procedure living in the layer skill it
cites. Do not fork a layer script or re-author a layer's raw steps
here; a step that disagrees with its layer skill is a harness-shape
defect.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms the AWS four-field printf plus the
  state-derived oc session; the control runner loads them via
  `CLAUDE_ENV_FILE`, a human operator sources them once in their own
  shell). The OpenShift site binding must be in HYDRATE MODE:
  `ROSA_CLUSTER_ID` empty or absent (a binding that names an existing
  cluster hydrates THAT cluster — run the Phase 1 layer skills on it
  directly instead).
- State: `$AWS_STATE_DIR/rosa/cluster.env` (written by
  `mco-rosa-create`; the seam's record — Steps 1–2 prove it complete
  before anything runs) and everything the layer skills consume
  (`$AWS_STATE_DIR/images.env`, `$AWS_STATE_DIR/kubeconfig`, the fleet
  TGW). Writes exactly what the layer skills write.
- Shape values it relies on: the fleet shape (`AWS_CLUSTERS`,
  `DATA_PLANES`, `TGW_NAME`, `FLEET_SUMMARY_CIDR`) and the OpenShift
  shape — the layer skills name them per step.

## Preconditions

`mco-rosa-create` has completed for the role being hydrated (its
Step 9 recorded `cluster.env`), and the fleet below stands (the AWS
network layer with the TGW, the EKS clusters, the registry's
`images.env`, the fleet kubeconfig). Steps 1–2 prove the state file is
complete and live BEFORE anything mutating runs: a failed precondition
stops the skill before the first attach. Part A (Step 7) additionally
requires the shape to carry an EKS control member — a mgmt-optional
shape (ADR-0047) skips it, and that skip is the designed shape, not a
failure.

## Procedure

Step 0 confirms the binding in hydrate mode. Every later step
re-derives the cluster's fields from `$AWS_STATE_DIR/rosa/cluster.env`
by read-only `sed` — the same self-contained rule the Phase 1 skills
follow for the binding's fields.

### Step 0: confirm the binding in hydrate mode (AWS + the state-derived oc session)
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    ctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")"
    oc --kubeconfig "$HOME/.kube/config" --context "$ctx" whoami
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the logged-in OpenShift user
Success: all four AWS fields are non-empty and the member count matches the shape, and the oc line prints a user name — the context recorded in run state IS the binding in hydrate mode, exactly the way `scripts/openshift/lib.sh`'s seam sources `cluster.env` when `ROSA_CLUSTER_ID` is empty and pins every `oc` to `ROSA_CONTEXT`
On failure: stop — the binding is not loaded (under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` from the repository root; the OpenShift site binding needs NO sourcing in hydrate mode — the state file is the field source), or the created cluster's cluster-admin session expired (re-login per `mco-rosa-create` Step 9's On-failure, then re-run this step)
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh`'s seam sourcing `$AWS_STATE_DIR/rosa/cluster.env`

### Step 1: prove the state record is complete
Command:
    for v in ROSA_CLUSTER_ID ROSA_CONTEXT ROSA_API ROSA_INFRA_ID ROSA_VPC ROSA_NODE_SG ROSA_BASTION_EIP ROSA_OIDC_ISSUER; do
      printf '%s=%s\n' "$v" "$(sed -n "s/^$v=//p" "$AWS_STATE_DIR/rosa/cluster.env")"
    done
Expect: eight lines, each `<VAR>=<value>`
Success: all eight values are non-empty — the seam will fail closed in any layer script otherwise (the same seven fields the site binding carries in Phase 1, plus `ROSA_CLUSTER_ID`); an empty field means `mco-rosa-create` Step 9 did not complete — run it, do not hand-fill the file
On failure: stop — report which field is empty
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh` failing closed on the seven `ROSA_*` fields (their state-derived form)

### Step 2: prove the created cluster is live and ready
Command:
    bash scripts/openshift/create.sh status
Expect: the two role rows (VPC stacks, cluster states, records) and a `hydration pointer:` log line naming the role, the cluster and its id
Success: the row whose role the `hydration pointer:` line names reads `ready` in its CLUSTER column and `recorded` in its RECORD column — the pointer (`cluster.env`) and the live cluster agree; a `pending`/`installing` state means `mco-rosa-create` Step 9 has not converged yet — wait for it, never hydrate a half-installed cluster
On failure: stop — no hydration pointer means the seam has no record (run `mco-rosa-create`); a non-ready cluster is reported with its state
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/create.sh status`

### Step 3: attach the created cluster's VPC to the fleet TGW
Command:
    bash scripts/openshift/network.sh attach
Expect: the fleet tgw layer's log lines: `<vpc>: attachment tgw-attach-... (subnet-... ...); waiting` (or `<vpc>: attachment ... exists`), then one route line per route table of the VPC (`<vpc>: <rtb> <summary-cidr> -> tgw-...`); the wait itself is silent
Success: the raw read-back answers — `aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" --filters "Name=vpc-id,Values=$(sed -n 's/^ROSA_VPC=//p' "$AWS_STATE_DIR/rosa/cluster.env")" "Name=state,Values=pendingAcceptance,pending,available,modifying" --query 'TransitGatewayVpcAttachments[0].[TransitGatewayAttachmentId,State]' --output text` prints an attachment id and `available` — the VPC from RUN STATE attaches exactly the way the standing cluster's did (the same procedure as `mco-rosa-network` Steps 1–3; this step is its CI verb)
On failure: retry once (attachment creation is occasionally throttled), then stop — an `OCCUPIED`/`REFUSING` summary route is a stop-and-report (another network owns it)
Idempotent: yes (an existing live attachment is reused)
CI equivalent: `scripts/openshift/network.sh attach`

### Step 4: open the node-SG ingress and the API allowlist
Command:
    bash scripts/openshift/network.sh up
Expect: per the script's logs: the node-SG `already allows`/`allowed` lines and per data plane the `publicAccessCidrs` append lines
Success: the node SG recorded in state admits tcp/2379 and the NodePort range from the mgmt VPC CIDR, and every data plane's `publicAccessCidrs` contains the recorded bastion EIP plus every pre-existing entry — re-query one plane with `aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-${DATA_PLANES[0]}" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text` and confirm both the `/32` from Step 1's `ROSA_BASTION_EIP` and the entries that preceded it (the same procedure as `mco-rosa-network` Steps 4–5)
On failure: retry once (a status read-back can lag the update), then stop — never re-issue an update with a hand-typed list
Idempotent: yes (equal rules and entries are skipped)
CI equivalent: `scripts/openshift/network.sh up`

### Step 5: copy the fleet images into the created cluster's registry
Command:
    bash scripts/openshift/images.sh up
Expect: per the script's logs: the registry route line, four `copied`/`already copied` lines, and the `wrote .../images.env (operand pinned at ...)` line
Success: `$AWS_STATE_DIR/rosa/images.env` holds the four in-cluster refs with the operand DIGEST-PINNED — re-read the operand with `sed -n 's/^ROSA_IMAGE_OPERAND=//p' "$AWS_STATE_DIR/rosa/images.env"` and confirm it ends `@sha256:...`; `bash scripts/openshift/images.sh verify` prints `6/6 ok` (the same procedure as `mco-rosa-images`; the registry and puller identity are the created cluster's own)
On failure: retry once (skopeo's own `--retry-times 3` covers blob transients), then stop — the `--dest-creds` rule and the broken-imagestream rule in `mco-rosa-images`'s taxonomy apply unchanged
Idempotent: yes (an existing imagestream is skipped)
CI equivalent: `scripts/openshift/images.sh up`

### Step 6: wire the control operator's AWS identity
Command:
    bash scripts/openshift/iam.sh up
Expect: per the script's logs: the role-creation/trust lines and the dp-admin trust-append line
Success: the role resolves and its trust names the state-derived issuer — `aws iam get-role --profile "$AWS_PROFILE" --region "$AWS_REGION" --role-name "$FLEET-rosa-control" --query 'Role.AssumeRolePolicyDocument.Statement[0].Principal.Federated' --output text` prints an `arn:aws:iam::<account>:oidc-provider/<issuer>` whose `<issuer>` is exactly the `ROSA_OIDC_ISSUER` read from `$AWS_STATE_DIR/rosa/cluster.env` (the same procedure as `mco-rosa-identity`; the web-identity trust's subject is the CREATED cluster's OIDC issuer, read from run state)
On failure: stop — report the step and the rendered document (`$AWS_STATE_DIR/rosa/rosa-control-trust.json`); the dp-admin append preserves the mgmt IRSA pin verbatim or it is a defect
Idempotent: yes (an existing role and statement are skipped)
CI equivalent: `scripts/openshift/iam.sh up`

### Step 7: launch part A (member operator + Dataplane + VIP) — when the shape has an EKS control member
Command:
    control=""
    for c in "${AWS_CLUSTERS[@]}"; do
      case " ${DATA_PLANES[*]} " in *" $c "*) ;; *) control="$c" ;; esac
    done
    if [ -n "$control" ]; then
      bash scripts/openshift/deploy.sh member
      bash scripts/openshift/deploy.sh vip up
    else
      echo "no EKS control member in this shape — part A does not apply (mgmt-optional, ADR-0047)"
    fi
Expect: with an EKS control member: the member-operator rollout line, the `rosa-kubeconfig secret` line, the `Dataplane dp0-rosa Ready on mgmt` line and the `VIP up` line; on a mgmt-optional shape: the single skip line
Success: with an EKS control member: the Dataplane `dp0-rosa` reads Ready on the control member and the member operator's deployment is available on the created cluster — `kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$control" get dataplane dp0-rosa -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'` prints `True`; on a mgmt-optional shape the skip line IS the success (the created mgmt-role cluster plays the control part — Step 8 — and no Dataplane registers under it from this layer)
On failure: stop — report the failing half (the same procedures as `mco-rosa-launch` part A; the kubeconfigSecret profile is the recorded OpenShift deviation, OpenShift has no EKS access entries)
Idempotent: yes (the layer verbs are idempotent)
CI equivalent: `scripts/openshift/deploy.sh member` + `scripts/openshift/deploy.sh vip up`

### Step 8: launch part B (control operator + sts Dataplanes)
Command:
    bash scripts/openshift/deploy.sh control
Expect: the control-operator rollout line (`web identity -> ...`) and the `Dataplanes dp1 ... dpN Ready on ROSA (sts profile, web identity)` line
Success: the control operator runs on the created cluster over real web identity and every fleet data plane's Dataplane reads Ready on it — `oc --kubeconfig "$HOME/.kube/config" --context "$(sed -n 's/^ROSA_CONTEXT=//p' "$AWS_STATE_DIR/rosa/cluster.env")" get dataplanes --no-headers | wc -l` prints the data-plane count (the same procedure as `mco-rosa-launch` part B; on a mgmt-optional shape this created cluster IS the fleet's control plane, ADR-0047)
On failure: stop — report the failing rollout or Dataplane with its conditions (the same taxonomy as `mco-rosa-launch` part B)
Idempotent: yes (the layer verb is idempotent)
CI equivalent: `scripts/openshift/deploy.sh control`

## Verification

The converged end state is the LAYER SKILLS' converged end state —
re-query their checks against the created cluster (every oc command
names `--kubeconfig "$HOME/.kube/config"` and the context read from
`$AWS_STATE_DIR/rosa/cluster.env`):

- Step 3/4 (`mco-rosa-network`): the state-derived VPC's TGW
  attachment `available`, its route tables carrying the summary CIDR,
  the node-SG rules and every plane's allowlist entry.
- Step 5 (`mco-rosa-images`): `bash scripts/openshift/images.sh
  verify` prints `6/6 ok`.
- Step 6 (`mco-rosa-identity`): the control role resolves with the
  state-derived issuer trust and the dp-admin append in place.
- Steps 7–8 (`mco-rosa-launch`): part A's Dataplane Ready on the EKS
  control member (when the shape has one) and part B's Dataplanes
  Ready on the created cluster.

The end-to-end proof (the pilot quorums, the assertion battery, the
consumer etcdctl probes) is `mco-rosa-verify` — run it next; this
skill's own boundary is the layers converged.

## Failure taxonomy

Classified by the LAYER that failed — its taxonomy applies unchanged
(this skill adds only sequencing):

- **product defect** — see the failing layer's taxonomy (the
  operators are the system under test from Step 7 on).
- **harness-shape defect** — the state record incomplete (Step 1);
  the hydration pointer and the live cluster disagreeing (Step 2);
  a step here that disagrees with its layer script or skill. Stop;
  report the step and the value.
- **flake** — the layer's own transients (skopeo retries, EKS update
  lag, rollout races). Retry the step once, then stop.
- **environment blip** — expired AWS credentials or oc session
  (Step 0), a half-installed cluster (Step 2 — `mco-rosa-create`
  Step 9 has not converged), the fleet below absent (the TGW, the
  kubeconfig, `images.env`).

The executor may fix nothing outside the layer skills' blast radii;
the created cluster itself is `mco-rosa-create`'s to repair or delete.

## Blast radius

- Creates/destroys: exactly what the layer skills create — the TGW
  attachment and network openings for the state-derived VPC, the
  image namespace and puller identity on the created cluster, the
  control role and dp-admin trust append, part A's member operator +
  Dataplane + VIP (when the shape has an EKS control member) and
  part B's control operator + Dataplanes. Every object carries the
  `eqo.io/openshift=dp0-rosa` label / `eqo:openshift` tag as the
  layer skills scope it.
- Never touches: the created cluster's Red Hat-managed control plane
  and node-SG rules beyond the layer's two additive rules, the VPC
  and bastion stacks (`mco-rosa-create`'s), the fleet's own EKS
  clusters and stacks beyond the layer's additive allowlist entries,
  and the keep-set `mco-rosa-create` enumerated.
- Teardown is `mco-rosa-teardown` (the label-scoped layer reversal,
  leaving the created cluster standing and clean) followed by
  `mco-rosa-create`'s teardown step when the cluster itself goes.

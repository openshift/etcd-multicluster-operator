---
name: mco-rosa-preflight
description: "Read-only pre-flight for the OpenShift layers: the AWS identity, the oc session on the ROSA cluster (cluster-admin), the fleet kubeconfig on mgmt, the ROSA VPC's summary-CIDR-to-TGW routing (warn, not stop), the ROSA OIDC provider's IAM registration, the fleet image digests and cert-manager on ROSA. CI equivalent: scripts/openshift/preflight.sh."
---

# OpenShift layer preflight (ROSA attach readiness)

Checks every external precondition of the OpenShift layers before any
of them mutates anything. The ROSA cluster is a **standing, Red
Hat-managed** cluster whose identifiers live in the OpenShift site
binding (`scripts/openshift/site.env`, gitignored — context, API,
infra id, VPC, node SG, bastion EIP, OIDC issuer); this skill never
creates or changes anything, it proves the bindings and the layers
below are real. Run it before `mco-rosa-network` and re-run it
anytime the layers' preconditions are in doubt.

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms BOTH bindings — the AWS four-field
  printf plus the oc session; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). This skill takes no other arguments.
- Shape values it relies on: `AWS_CLUSTERS`, `FLEET_SUMMARY_CIDR`
  (the summary route the ROSA VPC must carry), `TGW_NAME` (the fleet
  TGW the route points at).
- OpenShift site binding: `ROSA_CONTEXT`, `ROSA_VPC`,
  `ROSA_OIDC_ISSUER` (the OIDC provider ARN is composed from the
  account id and the issuer).
- State: `$AWS_STATE_DIR/images.env` (written by
  `mco-aws-registry`; the image refs the copy layer will push). The
  fleet kubeconfig `$AWS_STATE_DIR/kubeconfig` (written by
  `mco-aws-eks-cluster`).

## Preconditions

This skill IS the precondition check — read-only, nothing below it.
Step 0 itself is the only gate: both bindings must be loaded.

## Procedure

Step 0 confirms both bindings. The OpenShift binding rides the AWS
one: there is no separate OpenShift binding file the steps could
read — the context `$ROSA_CONTEXT` in `~/.kube/config` IS the
binding, exactly as `scripts/openshift/lib.sh` exports
`KUBECONFIG="${HOME}/.kube/config"` and pins every `oc` to
`--context "$ROSA_CONTEXT"`. Every `oc` in this skill therefore
names `--kubeconfig "$HOME/.kube/config"` and
`--context "$ROSA_CONTEXT"` explicitly.

### Step 0: confirm BOTH bindings are loaded (AWS fleet + OpenShift site)
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" whoami
Expect: one line `<profile> <region> <fleet> <member-count>`, then one line naming the logged-in OpenShift user
Success: all four AWS fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env), and the oc line prints a user name — the context answered, so the ROSA cluster is reachable and the session is live
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"; source scripts/openshift/site.env` (from the repository root) and re-runs this step
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/lib.sh` failing closed on the seven `ROSA_*` site-binding fields

### Step 1: prove the AWS identity
Command:
    aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Arn --output text
Expect: one line: `arn:aws:sts::<account-id>:assumed-role/...` or `arn:aws:iam::<account-id>:user/...`
Success: the line starts with `arn:aws:sts::` or `arn:aws:iam::` — the profile's credentials are live (the OpenShift layers make AWS writes under this identity)
On failure: stop — no valid credentials for profile `$AWS_PROFILE` (run the account's login and re-run this step)
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/preflight.sh` identity check

### Step 2: prove cluster-admin on the ROSA cluster
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" auth can-i create namespaces
Expect: `yes`
Success: the output is exactly `yes` — the session can create the namespaces every later layer applies into (a read-only user would stop every following skill)
On failure: stop — the oc session is not cluster-admin on `$ROSA_CONTEXT`; report the user Step 0 printed and let the owner fix the session
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/preflight.sh` oc checks

### Step 3: prove the fleet kubeconfig answers on mgmt
Command:
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get dataplanes --no-headers | wc -l
Expect: a number (the Dataplane objects already registered on mgmt)
Success: the command answers with a count (zero is fine — the fleet's launch layer may not have registered its Dataplanes yet); an authentication or timeout error means the fleet kubeconfig or the endpoint allowlist is broken
On failure: stop — the fleet kubeconfig/context is broken; run `mco-aws-eks-cluster` Step 15 (every context answers) before this layer
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/preflight.sh` fleet check

### Step 4: read the ROSA VPC's summary-CIDR routing (warn, not stop)
Command:
    for rtb in $(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
                   --filters "Name=vpc-id,Values=$ROSA_VPC" --query 'RouteTables[].RouteTableId' --output text | tr '\t' '\n'); do
      cur="$(aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" --route-table-ids "$rtb" \
        --query "RouteTables[0].Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].[TransitGatewayId || GatewayId || InstanceId || NatGatewayId || VpcPeeringConnectionId || NetworkInterfaceId]" --output text)"
      case "$cur" in
        tgw-*) echo "ok $rtb: $FLEET_SUMMARY_CIDR -> $cur" ;;
        ""|None) echo "WARN $rtb: no $FLEET_SUMMARY_CIDR route yet (mco-rosa-network attach creates it)" ;;
        *) echo "OCCUPIED $rtb: $FLEET_SUMMARY_CIDR already routes to $cur" ;;
      esac
    done
Expect: one line per route table of the ROSA VPC: `ok`, `WARN` or `OCCUPIED`
Success: every route table of `$ROSA_VPC` prints exactly one line and no line says `OCCUPIED` — a table routing the fleet summary CIDR to a NON-TGW target can never be attached (the attach step refuses to replace an occupied route); `WARN` lines are expected before `mco-rosa-network` runs and are its input, not a failure
On failure: stop — an `OCCUPIED` line means the ROSA VPC already routes `$FLEET_SUMMARY_CIDR` somewhere else; report the route table and the target
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/preflight.sh` TGW routing check (its WARN lines)

### Step 5: prove the ROSA OIDC provider is registered in IAM
Command:
    account="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --query Account --output text)"
    aws iam get-open-id-connect-provider --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --open-id-connect-provider-arn "arn:aws:iam::$account:oidc-provider/$ROSA_OIDC_ISSUER" \
      --query '[Url,ClientIDList[0]]' --output text
Expect: one line: `<issuer-url> sts.amazonaws.com`
Success: the provider ARN resolves and its first client id is `sts.amazonaws.com` — ROSA registered it; the identity layer's web-identity trust builds on exactly this provider
On failure: stop — the ROSA cluster's OIDC provider is not registered in IAM; the identity layer cannot build its trust. Report the composed ARN
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/preflight.sh` OIDC check

### Step 6: prove the fleet image digests are recorded
Command:
    for v in IMAGE_MEMBER_OPERATOR IMAGE_CONTROL_OPERATOR IMAGE_VIP ECR_ETCD_IMAGE_V2; do
      printf '%s=%s\n' "$v" "$(sed -n "s/^$v=//p" "$AWS_STATE_DIR/images.env")"
    done
Expect: four lines, each `<VAR>=<image-ref>`
Success: all four refs are non-empty ECR digest references — the copy layer (`mco-rosa-images`) pushes exactly these into the ROSA internal registry
On failure: stop — run `mco-aws-registry` (its digests step) first
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/preflight.sh` images check

### Step 7: prove cert-manager runs on the ROSA cluster
Command:
    oc --kubeconfig "$HOME/.kube/config" --context "$ROSA_CONTEXT" -n cert-manager \
      get deployment cert-manager -o jsonpath='{.status.readyReplicas}/{.status.replicas}'
Expect: one line `<ready>/<replicas>`, e.g. `1/1`
Success: both numbers are equal and at least 1 — the member operator's admission webhooks need cert-manager on the plane (this preflight is stricter than the CI verb, which only logs the value; a plane without cert-manager fails the launch layer at the webhook, so stop here)
On failure: stop — cert-manager is absent or not ready on the ROSA cluster; the launch layer cannot admit members. Report the value read
Idempotent: yes (read-only)
CI equivalent: `scripts/openshift/preflight.sh` cert-manager check (its log line)

## Verification

The preflight is itself verification — re-running every step above is
the converged check. Summary of what must hold after the last step:

- Step 0: both bindings answer (`<profile> <region> <fleet> <n>` plus
  an OpenShift user name).
- Steps 1–3: AWS identity live, cluster-admin on ROSA, the fleet
  kubeconfig answering on `$FLEET-mgmt`.
- Step 4: every ROSA VPC route table prints `ok` or `WARN`; none
  prints `OCCUPIED`.
- Step 5: the OIDC provider ARN resolves with audience
  `sts.amazonaws.com`.
- Step 6: four non-empty image refs from `$AWS_STATE_DIR/images.env`.
- Step 7: cert-manager `<n>/<n>` ready on ROSA.

`scripts/openshift/preflight.sh` must end `preflight ok` when run
with the same bindings loaded.

## Failure taxonomy

- **product defect** — n/a at this layer (nothing of the system under
  test runs yet).
- **harness-shape defect** — a binding field this skill names
  (`$ROSA_CONTEXT`, `$ROSA_VPC`, `$ROSA_OIDC_ISSUER`) is empty or
  points at something that does not answer: the site binding and the
  live cluster disagree. Stop; report the field and the step.
- **flake** — a transient API error on any read-only step. Retry the
  step once, then stop.
- **environment blip** — expired AWS credentials (Step 1), an oc
  session that expired (Step 0/2 — re-login and re-run), the fleet
  endpoint allowlist blocking this workstation (Step 3 timing out:
  compare `curl -s https://checkip.amazonaws.com` with the
  allowlist), or the registry layer not having run (Step 6).

The executor may fix nothing here: every step is read-only, and a
failed precondition is reported, not worked around.

## Blast radius

- Creates/destroys: nothing — this skill is read-only end to end.
- Never touches: everything. In particular it never assumes the ROSA
  cluster is the only thing in the region: the ROSA VPC, its Red
  Hat-managed route tables and node SG, the managed NLB and the
  `rosa-vpc`/`bastion` CFN stacks are only ever READ by Step 4's
  route queries.

---
name: mco-aws-teardown
description: "Park or tear down the fleet with scripts/aws/fleet.sh. Build mode changes no cloud or cluster state: fleet.sh status, the keep-set enumeration (the shared account's foreign resources park/down must never touch), the egress-allowlist and quorum-scope preconditions (park clears only harness-quorum=true EtcdClusters), clusters.sh kubeconfig (refresh the local contexts) with a /readyz read-back, and a printed plan of what park and down would delete. Teardown mode runs fleet.sh park (keeps VPC/TGW/bastions; deletes quorums with the operators live, LBC/STS IAM, the recorded OIDC providers and the clusters) and fleet.sh down (adds the TGW, the network, ECR and the roles), each read back by fleet.sh status — --expect-empty after down — plus a no-blackhole-route check for borrowed VPCs. The scripts are the only teardown path."
---

# Park or tear down the fleet

The fleet's end-of-life, in two flavors: **park** (D7 — the default
after a green e2e: keep the VPCs, TGW and bastions, the slow-to-rebuild
~$10/day parts; delete the clusters, the IAM and the OIDC providers —
and re-up resumes at the clusters step) and **down** (a full destroy
ending at `fleet.sh status --expect-empty`). The account is SHARED —
other fleets, a ROSA cluster, ~50 OIDC providers that belong to other
people — so every delete is scoped to the fleet's names
(`$FLEET-*`), its tag (`eqo:fleet=$FLEET`) or its ECR prefix
(`$ECR_PREFIX-*`), plus OIDC providers whose exact ARNs were recorded
in state before the clusters went. Never a pattern delete.

The verbs: `scripts/aws/fleet.sh status|park|down` and
`scripts/aws/clusters.sh kubeconfig` (ADR-0058: the scripts are the one
home of the teardown order; there is no raw path). The order is the
point, and `fleet.sh` owns it: the quorum CRs go while the operators
still run (their finalizers retire the NLB listeners/target groups,
the per-quorum namespaces and the member PVCs), the IAM roles lose
their inline policies before they are deleted, the OIDC providers are
recorded before the clusters go (their issuers are unreadable after),
the clusters go before the VPC stacks they hold ENIs in, the summary
routes go before their TGW attachments, and the TGW goes after its
attachments drain. Each step logs an `=== STEP`/`=== STEP EXIT` pair
to `$AWS_STATE_DIR/fleet.log`; a failure stops the run, and re-running
the verb resumes at the failure (every step is idempotent).

## Inputs

- The site binding and fleet shape, already loaded in the shell that
  runs the steps (Step 0 confirms; the control runner loads them via
  CLAUDE_ENV_FILE, a human operator sources them once in their own
  shell). Shape values it relies on: `AWS_CLUSTERS`, `DATA_PLANES`,
  `ECR_PREFIX`, `TGW_NAME` (`$FLEET-tgw`), `FLEET_SUMMARY_CIDR`.
- State: `$AWS_STATE_DIR/kubeconfig` (contexts; Step 4 refreshes it)
  and `$AWS_STATE_DIR/oidc-providers` (the exact ARNs `fleet.sh park`
  records before the clusters go, and empties once it deleted them).
- **Which flavor**: park (default — the fleet survives at ~$10/day and
  re-ups) or down (a full destroy; run it only on an explicit
  instruction naming the fleet). A fleet designated persistent stops
  at park, always.
- **Identity**: the BUILD profile. `fleet.sh park|down` refuse the
  harness-runner identity (down ends by deleting the runner role).

## Preconditions

Steps 1–7 (build mode) are the gate; read their output before any
teardown step runs:

- The operator's CURRENT egress IP must be in every live cluster's
  `publicAccessCidrs` (Step 3): park's quorum step issues kubectl
  calls with no timeout, so a cluster the host cannot reach makes
  `=== STEP quorums-zero` sit silently for as long as the TCP retries
  take (a live down was killed at nine minutes of no output for
  exactly this). The fix is the binding's `EKS_ADMIN_CIDRS` plus a
  re-sync by `scripts/aws/clusters.sh create` (idempotent on a live
  cluster) — an owner action, hence an escalation.
- The contexts in `$AWS_STATE_DIR/kubeconfig` are stale after any
  fleet rebuild; Step 4 rewrites them, Step 5 proves they answer.
- park clears only EtcdClusters labelled `harness-quorum=true`
  (Step 6): any other quorum must be deleted by its owner, with the
  operators live, before park — otherwise its NLB tier survives and
  park's asserts fail.

## Procedure

### Step 0: confirm the site binding is loaded
Command:
    printf '%s %s %s %s\n' "$AWS_PROFILE" "$AWS_REGION" "$FLEET" "${#AWS_CLUSTERS[@]}"
Expect: one line: `<profile> <region> <fleet> <member-count>`
Success: all four fields are non-empty and the member count matches the shape (`AWS_CLUSTERS` in scripts/aws/params.env) — this skill deletes by these names, so the wrong binding here is the one unrecoverable mistake
On failure: stop — the binding is not loaded. Under the control runner that means CLAUDE_ENV_FILE is not set; a human operator loads it once in their own shell with `set -a; source scripts/aws/site.env; source scripts/aws/params.env; set +a; export AWS_STATE_DIR="$PWD/state/aws/$FLEET.$AWS_REGION"` (from the repository root) and re-runs this step
Idempotent: yes (read-only)

### Step 1: read the fleet's state (read-only)
Command:
    scripts/aws/fleet.sh status
Expect: `[fleet.sh] AWS identity: ...`, then fifteen lines, one per resource class, in `down`'s teardown order: `nlbs (pool)`, `iam-roles`, `ec2-instances`, `ebs-volumes`, `enis`, `eks-clusters`, `cloudwatch-log-groups`, `oidc-providers`, `tgw + attachments`, `security-groups`, `target-groups`, `cfn-stacks`, `elastic-ips`, `kms-aliases`, `ecr-repositories`
Success: every line answers with a count (or `0`) — the fleet's whole AWS footprint, each count scoped to the fleet's names or tags (the `oidc-providers` count is the union of the live clusters' issuers, the ARNs recorded in state and the providers eksctl tagged for the fleet); this is the before-picture Steps 9 and 11 compare against
On failure: stop — credentials or egress (see the failure taxonomy); never debug by deleting
Idempotent: yes (read-only)

### Step 2: enumerate the keep-set (read-only)
Command:
    aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --output json \
      | jq -r '[.Vpcs[] | select(.IsDefault != true)
                | select(((.Tags // []) | any(.Key == "eqo:fleet")) | not)] as $f
               | ($f | length), ($f.[].VpcId)' \
      | sed '1s/^/VPCs not tagged for any fleet: /' | sed '1!s/^/  /'
    aws cloudformation list-stacks \
      --stack-status-filter CREATE_IN_PROGRESS CREATE_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE ROLLBACK_IN_PROGRESS ROLLBACK_COMPLETE \
      --query 'StackSummaries[].StackName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep -vE "^($FLEET-|eksctl-$FLEET-)" | grep -c . \
      | sed 's/^/CFN stacks outside the fleet names: /'
    aws iam list-open-id-connect-providers --query 'OpenIDConnectProviderArns' --output text \
      --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep -c . \
      | sed 's/^/OIDC providers in the account (NONE may be pattern-deleted): /'
    aws iam list-roles --query 'Roles[].RoleName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep -cE '^(AmazonEKSAutoClusterRole|AmazonEKSAutoNodeRole)$' \
      | sed 's/^/account-standard Auto Mode roles (kept): /'
    aws ecr describe-repositories --query 'repositories[].repositoryName' --output text \
      --profile "$AWS_PROFILE" --region "$AWS_REGION" | tr '\t' '\n' | grep -cv "^$ECR_PREFIX-" \
      | sed 's/^/ECR repositories outside the fleet prefix: /'
Expect: a VPC count line followed by one foreign VPC id per line, then four more count lines: foreign stacks, the account's OIDC providers, the Auto Mode roles, foreign ECR repositories
Success: the keep-set is enumerated and non-zero in a shared account — every delete the verbs make is scoped to the fleet's names, its tag or its prefix, and NONE of these counts' members is ever touched; ROSA/OpenShift clusters never appear in `aws eks list-clusters` at all, which is why the keep-set is built from VPC/CFN/EC2 inventory, not the EKS API
On failure: stop — a query failure here means the read path is broken; fix that before anything deletes
Idempotent: yes (read-only)

### Step 3: prove this host's egress is on every live cluster's allowlist
Command:
    echo "egress $(curl -s -m 10 https://checkip.amazonaws.com)"
    for c in $(aws eks list-clusters --profile "$AWS_PROFILE" --region "$AWS_REGION" --query 'clusters' --output text | tr '\t' '\n' | grep "^$FLEET-" || true); do
      echo "$c $(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$c" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text)"
    done
Expect: `egress <ip>`, then one line per live `$FLEET-*` cluster: `<cluster> <cidr> <cidr> ...` (no cluster lines once a park has run)
Success: the egress IP falls inside one of the CIDRs on EVERY cluster line (or no cluster is live)
On failure: escalate: `SOP-ESCALATE: this host's egress <ip> is not in <cluster>'s publicAccessCidrs — add it to EKS_ADMIN_CIDRS in the binding, then scripts/aws/clusters.sh create re-syncs every live cluster's allowlist; park/down would otherwise hang at quorums-zero`
Idempotent: yes (read-only)

### Step 4: refresh the fleet kubeconfig contexts (local file only)
Command:
    scripts/aws/clusters.sh kubeconfig
Expect: `[clusters.sh] AWS identity: ...`, then `[clusters.sh] contexts written to <state-dir>/kubeconfig` (only ACTIVE clusters get a context; none once a park has run)
Success: Step 5 reaches every live cluster through the rewritten contexts — this verb writes only the local kubeconfig, no cloud or cluster state
On failure: retry once, then stop
Idempotent: yes (rewrites the same contexts)

### Step 5: read back that every live cluster answers through its context
Command:
    for c in "${AWS_CLUSTERS[@]}"; do
      if [ "$(aws eks describe-cluster --profile "$AWS_PROFILE" --region "$AWS_REGION" --name "$FLEET-$c" --query cluster.status --output text 2>/dev/null || true)" = ACTIVE ]; then
        echo "$c $(kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-$c" --request-timeout=15s get --raw /readyz 2>&1 | head -1)"
      else
        echo "$c no live cluster"
      fi
    done
Expect: one line per member: `<c> ok`, or `<c> no live cluster` (after a park)
Success: every member with an ACTIVE cluster answers `ok` — the host reaches every API the quorum step will call
On failure: escalate: `SOP-ESCALATE: <cluster> does not answer /readyz from this host — the egress allowlist (Step 3) or the context is wrong; park/down would hang at quorums-zero`
Idempotent: yes (read-only)

### Step 6: prove every quorum on the control member is harness-labelled
Command:
    kubectl --kubeconfig "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" --request-timeout=15s get etcdclusters -A -L harness-quorum --no-headers
Expect: one line per EtcdCluster ending in its `harness-quorum` label value, or `No resources found` (also when the shape has no EKS control member, or no cluster is live — the quorum step then has nothing to clear)
Success: every listed EtcdCluster shows `true` in the last column — park's `quorums-zero` step deletes exactly the `harness-quorum=true` quorums (with the operators live) and nothing else
On failure: escalate: `SOP-ESCALATE: EtcdCluster <ns>/<name> on the control member is not harness-labelled — fleet.sh park deletes only harness-quorum=true quorums; its owner must delete it with the operators live before park`
Idempotent: yes (read-only)

### Step 7: print the plan (read-only)
Command:
    echo "== park would delete: every harness EtcdCluster on the control member (operators live),"
    echo "   the per-plane LBCs + roles, the STS dp-admin role and access entries, the clusters,"
    echo "   and exactly the RECORDED OIDC providers"
    echo "== down would additionally delete: the TGW ($TGW_NAME, routes first, attachments drained),"
    echo "   every VPC stack ($FLEET-<c>-vpc and -bastion, the VIP VPC), the ECR repositories"
    echo "   ($ECR_PREFIX-*), the harness-runner role and the control-member IRSA role"
    echo "== both keep: everything Step 2 enumerated"
    aws eks list-clusters --query 'clusters' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep "^$FLEET-" | sed 's/^/  cluster: /' || true
    aws iam list-roles --query 'Roles[].RoleName' --output text --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      | tr '\t' '\n' | grep "^$FLEET-" | sed 's/^/  IAM role: /' || true
    tgw="$(aws ec2 describe-transit-gateways --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=tag:Name,Values=$TGW_NAME" "Name=state,Values=pending,available,modifying" \
      --query 'TransitGateways[0].TransitGatewayId' --output text)"
    for vpc in $(aws ec2 describe-transit-gateway-vpc-attachments --profile "$AWS_PROFILE" --region "$AWS_REGION" \
        --filters "Name=transit-gateway-id,Values=$tgw" "Name=state,Values=pendingAcceptance,pending,available,modifying" \
        --query 'TransitGatewayVpcAttachments[].VpcId' --output text | tr '\t' '\n'); do
      t="$(aws ec2 describe-vpcs --profile "$AWS_PROFILE" --region "$AWS_REGION" --vpc-ids "$vpc" --query "Vpcs[0].Tags[?Key=='eqo:fleet'].Value | [0]" --output text)"
      [ "$t" = "$FLEET" ] || echo "  borrowed VPC on the TGW (down returns it: summary routes, then the attachment): $vpc"
    done
    [ -f "$AWS_STATE_DIR/oidc-providers" ] && sed 's/^/  recorded OIDC: /' "$AWS_STATE_DIR/oidc-providers" \
      || echo "  recorded OIDC: (none yet — park records them before the clusters go)"
Expect: the plan text with the live cluster and IAM-role lists inline, any borrowed VPC on the fleet TGW, and the recorded OIDC ARNs (or the none-yet line)
Success: the plan names every object the chosen flavor would delete — this is the confirm gate: the operator reads this output before anything below runs
On failure: stop
Idempotent: yes (read-only)

### Teardown (run ONLY with --mode teardown)

A park-only run executes Steps 8–9 and stops. The down flavor runs
Steps 8–12 (down repeats park's steps first; on a parked fleet they
are fast no-ops). The repeated create/teardown verification a down
feeds (two `up --sanity`/`down` cycles) is `mco-aws-fleet-cycle`'s
procedure.

### Step 8: park the fleet (keep VPC/TGW/bastions)
Command:
    scripts/aws/fleet.sh park
Expect: `=== STEP <name>` / `=== STEP EXIT <name> rc=0` pairs for `quorums-zero`, `lbc-down`, `sts-down`, `oidc-record` (`[fleet.sh] recorded <n> fleet OIDC provider ARN(s) ...`), `clusters-destroy`, `oidc-delete` (one `OIDC provider <arn> deleted (recorded for this fleet)` or `already gone` per recorded ARN), `park-asserts` (`[fleet.sh] park: no <fleet>-* cluster remains`, `no fleet NLB remains`, `no available member EBS volume remains`), ending `[fleet.sh] park: complete — network intact, clusters gone ...`. The cluster destroys dominate: most of `down`'s observed 30–45 minutes — run it with the 60-minute budget
Success: Step 9 reads the parked shape back with `fleet.sh status`
On failure: re-run the verb — the log names the failing step and every step resumes; a `refusing to run 'park' as the harness runner` line → stop: re-run under the build profile; a quorum that will not delete has a stuck finalizer → escalate: `SOP-ESCALATE: EtcdCluster <ns>/<name> will not delete (stuck finalizer) — never strip it; the owner decides`
Idempotent: yes (each step is re-runnable; OIDC records merge, never truncate)

### Step 9: read back the parked shape
Command:
    scripts/aws/fleet.sh status
Expect: the fifteen class lines
Success: `eks-clusters 0`, `oidc-providers 0`, `nlbs (pool) 0` and `ebs-volumes 0`, while `tgw + attachments` reads `1 (tgw-..., <n> attachments)` and `cfn-stacks`/`elastic-ips` still count the VPC and bastion stacks and their EIPs; `iam-roles` counts what park KEEPS — the five bastion `BastionRole`s and the control-operator IRSA role, plus the harness-runner role if the fleet ran one (a live park read 6 with no runner, 7 with one). Never expect `iam-roles 0` here: that is the full-destroy shape. The parked fleet costs ~$10/day; re-up is `fleet.sh up`, which resumes at the clusters step
On failure: stop — report the class that disagrees; re-run Step 8 once (it resumes), never delete by hand
Idempotent: yes (read-only)

### Step 10: full destroy (down)
Command:
    scripts/aws/fleet.sh down
Expect: park's step pairs (fast on a parked fleet), then `tgw-down` (`[tgw.sh] ... route removed`, `deleting attachment ...`, `TGW tgw-... deleting`), `network-destroy` (`[network.sh] <c>: deleting <fleet>-<c>-bastion`, then `-vpc`), `registry-down`, `runner-down`, `mgmt-role-down` and `status-expect-empty`, each with `rc=0`, ending `[fleet.sh] down: complete — <fleet> is gone from <region>`. Observed 30–45 minutes from a live fleet — run it with the 60-minute budget
Success: Step 11 reads every class back at zero
On failure: re-run the verb (it resumes at the failing step); a VPC stack that fails to delete is usually an ENI not yet drained (cluster or TGW attachment ENIs): wait a few minutes and re-run; never widen a delete by hand
Idempotent: yes (each step is re-runnable)

### Step 11: the final read-back (expect empty)
Command:
    scripts/aws/fleet.sh status --expect-empty
Expect: the fifteen class lines, every count `0`
Success: every class reads `0` and no `[fleet.sh] FAIL: status --expect-empty: <n> resource class(es) not empty` line prints — the fleet is gone from the region
On failure: stop — report the non-empty class and re-run Step 10 once (it resumes); never widen a delete to "clean up everything with the prefix" (the keep-set is one grep away from being inside any pattern)
Idempotent: yes (read-only)

### Step 12: read back that no route was left pointing at the deleted TGW
Command:
    aws ec2 describe-route-tables --profile "$AWS_PROFILE" --region "$AWS_REGION" \
      --filters "Name=route.destination-cidr-block,Values=$FLEET_SUMMARY_CIDR" \
      --query "RouteTables[].[VpcId,RouteTableId,Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].TransitGatewayId,Routes[?DestinationCidrBlock=='$FLEET_SUMMARY_CIDR'] | [0].State]" --output text
Expect: no lines, or one `<vpc> <rtb> tgw-... active` line per route table another fleet routes to its own TGW
Success: no line reads `blackhole` for a VPC Step 7 listed as borrowed (or any fleet VPC) — `tgw.sh down` removed each borrowed VPC's summary routes before its attachment, returning it as found; a route left pointing at a deleted TGW blackholes that destination silently. A blackhole in an unrelated VPC is reported, not touched
On failure: escalate: `SOP-ESCALATE: route table <rtb> in borrowed VPC <vpc> still routes the fleet summary CIDR to a deleted TGW — the VPC's owner removes it`
Idempotent: yes (read-only)

## Verification

The converged end state, re-queried after the last step:

- Park (Steps 8–9): `scripts/aws/fleet.sh status` reports
  `eks-clusters 0`, `oidc-providers 0`, `nlbs (pool) 0`,
  `ebs-volumes 0`, and `iam-roles` at the parked-shape count (6 or 7,
  never 0) — with the TGW, the VPC stacks and the Elastic IPs intact.
- Down (Steps 10–12): `scripts/aws/fleet.sh status --expect-empty`
  reads every class at zero, and no borrowed VPC keeps a blackhole
  route to the fleet summary CIDR.
- The keep-set is untouched: Step 2's counts re-read the same.

## Failure taxonomy

- **environment blip** — credentials, egress IP off the clusters'
  publicAccessCidrs (Step 3; quorums-zero hanging while the AWS calls
  answer), the harness-runner identity (the verbs refuse it). Report
  with the evidence query; re-run the verb after the owner fixes it
  (every step is idempotent).
- **harness-shape defect** — a fleet.sh step or a read-back
  disagreeing with the fleet's shape (a stack the scoping misses, a
  class that never reaches zero). Stop; report the step and the class.
- **product defect** — a quorum finalizer that never releases
  (quorums-zero). Report the object; never strip a finalizer whose
  dependents may be live — that is the residue path, not a shortcut
  past it.
- **flake** — an ENI or attachment drain outlasting a wait, a delete
  racing a consistency window. Re-run the verb once, then stop and
  report.

## Blast radius

- Deletes (teardown mode only, through fleet.sh): every
  `harness-quorum=true` EtcdCluster on the control member; the fleet's
  LBCs, access entries, IAM roles (`$FLEET-*`) and their inline
  policies; the clusters (`$FLEET-<c>`); exactly the OIDC providers
  recorded in `$AWS_STATE_DIR/oidc-providers`; the fleet TGW, its
  attachments and the summary routes it owned; the fleet's
  CloudFormation stacks; the `$ECR_PREFIX-*` ECR repositories not
  tagged for another fleet; the harness-runner and control-member
  roles. Park stops before the TGW, the stacks, ECR and those roles.
- Never touches: anything Step 2 enumerated — other fleets' and
  projects' VPCs, stacks, roles, repositories and OIDC providers; the
  ROSA/OpenShift clusters (invisible to the EKS API and outside these
  names); the account-standard Auto Mode roles; the default VPC; a
  borrowed VPC beyond its summary routes and attachment. No delete by
  pattern or prefix-matched listing beyond the fleet's own
  `$FLEET-`/`$ECR_PREFIX-` names and `eqo:fleet` tag.
- **ECR Public is a different registry**: repositories mirrored to
  `public.ecr.aws` never appear in `describe-repositories` (the
  `ecr-public` API serves exactly one fixed region) and no verb here
  touches them — ask the owner before touching a public repo; its URI
  is referenced by manifests outside the fleet.
- The runner's `~/.aws/config` profile stanza and the binding's
  `AWS_PROFILE` entry are the operator's own to remove.
- Build mode deletes and creates nothing (Step 4 rewrites only the
  local kubeconfig).

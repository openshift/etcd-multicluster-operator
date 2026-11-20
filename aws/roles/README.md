# aws/roles — environment IAM templates (#45, D4)

Versioned IAM artifacts for the roles the **fleet environment** needs
(as opposed to the product roles, which live with the code that makes
the AWS calls: `control-operator/config/aws/iam/` and
`member-operator/config/aws/`). Every document is a template rendered by
`scripts/aws/iam-render.sh <template> VAR=value…` — nothing inlines
policy JSON, on either side.

## The roles

| Role | Trust template | Policy template | Created by |
|---|---|---|---|
| `<fleet>-<plane>-lbc` (one per data plane) | `plane-lbc.trust.json.tpl` | `plane-lbc.policy.json.tpl` | `scripts/aws/lbc.sh up` |
| `<fleet>-harness-runner` | `harness-runner.trust.json.tpl` | `harness-runner.policy.json.tpl` | `scripts/aws/sts.sh runner-up` |

**`<fleet>-<plane>-lbc`** is the IRSA role of the plane's AWS Load
Balancer Controller (`kube-system/aws-load-balancer-controller`). Its
policy is target-group membership only (ADR-0031 D6): register and
deregister targets on the fleet's target groups — the `<fleet>-*` names
the control operator may create and the `<quorum>-tg/*` names it
actually creates — plus the wildcarded read-only describes the LBC's
admission path needs and the cross-VPC lookups. Statement-for-statement
the pre-#45 `lbc.sh` heredoc (`dd3caa1`); `testdata/` proves the
conversion (see `harness/iam-neutrality.sh`).

**`<fleet>-harness-runner`** is NEW in #45: the least-privilege identity
the final e2e runs under (L4), so the chain is proven to need nothing
the fleet doesn't grant. It covers everything `fleet.sh up|park|down`,
`registry.sh`, `deploy.sh` and the suites call:

- CloudFormation on the fleet's own stacks — `<fleet>-*` and the
  `eksctl-<fleet>-*` stacks `clusters.sh` creates — plus the account
  wide `ListStacks`/`ValidateTemplate` (no resource-level support).
  Change-set ARNs are account-wide because `aws cloudformation deploy`
  generates their names.
- EKS on the fleet's clusters; EC2 network reads; EC2 network writes
  where AWS offers no resource-level scoping (the VPC primitives), and
  tag-conditioned (`aws:ResourceTag/eqo:fleet`) deletes where it does
  (the Transit Gateway and the bastion instances). ELB is read-only:
  the control operator owns the endpoint tier through its own role.
- ECR on the `<ECR_PREFIX>-*` repositories (the prefix is binding
  config, not the fleet name — hence its own placeholder).
- IAM on `role/<fleet>-*` and the clusters' OIDC providers only;
  `iam:PassRole` additionally on the account's Auto Mode roles (the
  cluster and node roles `clusters.sh` passes). `accessanalyzer:
  ValidatePolicy` and the policy simulator on the fleet's roles are for
  #38's `verify.sh` checks, which run under this role.
- `servicequotas`/`sts` reads for `preflight.sh`/`require_identity`.

The trust is the account root (a profile with `source_profile` assumes
it — `sts.sh runner-up` prints the stanza). An `sts:ExternalId`
condition can be added when the account is shared beyond the owner's
control; it is left off because the runner exists to be assumed by this
account's own tooling.

Live verification is L4's job: an AccessDenied under the runner role is
a defect in `harness-runner.policy.json.tpl` — fix the template, re-run.

## Placeholders

The product contract (`control-operator/config/aws/iam/README.md`) is
the closed set; the environment templates use `AWS_REGION`,
`ACCOUNT_ID`, `RESOURCE_PREFIX` (= the fleet name), `OIDC_PROVIDER_ARN`,
`OIDC_ISSUER`, `LBC_SERVICE_ACCOUNT_SUBJECT` (the plane LBC trust) and
`ECR_REPOSITORY_PREFIX` (the runner's ECR scope). All are substituted by
`scripts/aws/iam-render.sh`, which rejects anything outside the set.

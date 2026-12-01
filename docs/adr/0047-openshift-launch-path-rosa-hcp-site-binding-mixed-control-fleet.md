# ADR-0047: OpenShift launch path — rosa CLI HCP, the OpenShift site binding, and the mixed-control fleet

- **Status:** Accepted 2026-11-27 (phase 2 pending its live witness)
- **Date:** 2026-11-27
- **Work items:** #9 (this decision); builds on ADR-0046's site-binding
  and SOP-skill model; retires #9's scope-note open decisions (cluster
  creation method, region placement, parked-tooling disposition)

## Context

#45 steered OpenShift out of scope mid-flight (ADR-0046 D5) and parked
the ROSA PoC tooling under `parked/openshift/` for #9. The PoC (merged
on branch `9-openshift-poc`, note 25211344) had proven both directions
with zero operator-code changes — part A, ROSA as a dataplane under an
EKS mgmt through a kubeconfigSecret profile, and part B, the control
operator on ROSA over real web identity (`eqo-rosa-control` →
`eqo-dp-admin` → EKS access entries) with its own `aws-nlb` — but it
consumed the standing `dev` cluster and never created one. #9's scope
note left three decisions open: how clusters are created, where the
ROSA fleet lives, and where the parked tooling goes.

The #9 phase-1 plan (2026-11-26,
`~/.hermes/plans/2026-11-26_084901-9-openshift-launch-skills.md`)
settled the shape before any code moved; its decisions D1–D8 are
recorded here with their live evidence. Phase 1 (us-east-2, around the
standing ROSA `dev`) is complete and live-proven; phase 2 (the
us-west-2 mixed fleet) is authored and pending its live witness.

## Decision

**The OpenShift launch path is the `rosa` CLI on managed HCP clusters,
wired into the fleet through a gitignored OpenShift site binding, with
the EKS fleet shape made mgmt-optional so a ROSA cluster can be the
fleet's only control plane.**

### D1: phase 1 re-proves the dual role; phase 2 builds the mixed fleet

Phase 1 built the full standard fleet (EKS mgmt + dp1–4 + vip) in
us-east-2 with ROSA `dev` attached in its PoC dual role — part A
(ROSA as `Dataplane/dp0-rosa` under the EKS mgmt, kubeconfigSecret
profile) AND part B (the control operator on ROSA driving dp1–4) — so
both directions were re-proven through the official skills, not the
PoC scripts. Phase 2 then builds the shape the PoC never had: a
mgmt-less EKS dataplane set plus ROSA control and dataplane clusters,
with the cross-plane quorum (members on a ROSA plane and an EKS plane
in one EtcdCluster) as the mixed-fleet proof.

### D2a: the EKS fleet shape is mgmt-optional

`AWS_CLUSTERS` may omit the control-plane member (the one entry not
in `DATA_PLANES`); the intended phase-2 shape is
`AWS_CLUSTERS=(dp1 dp2 dp3)` with the vip VPC still built. The whole
catalog enumerates the shape, so network/tgw/clusters/registry need no
change beyond wording, and fleet.sh's park/down/status enumerate what
exists (the keep-set logic is untouched). The control-plane-specific
seams:

- `lib.sh` derives `MGMT_CLUSTER` (the unique non-data-plane member;
  empty on a mgmt-less shape, two is a shape defect) — the one
  predicate every script and skill shares.
- `deploy.sh` takes a **control-plane target** — a parameter, not a
  fork: the shape's own EKS control member (the standing behavior,
  byte-identical: same context, same kubeconfig, same commands) or
  `CONTROL_PLANE_CTX`, an external control cluster's context in the
  caller's own kubeconfig. Neither fails closed before anything runs.
  Against an external target the EKS-native control-plane steps
  (cert-manager, the control IRSA identity and assume policy, the
  ECR-digest control-operator overlay, the Dataplane objects) skip
  themselves with a pointer to the OpenShift layer that owns that
  cluster's wiring; the member-operator half, the plane LBCs, the STS
  plane access and the FIPS proof run unchanged, and fleet-reset's
  control-plane half routes through the target.
- `sts.sh` keeps the dp-admin role, the per-plane access entries and
  the control RBAC on a mgmt-less shape, but renders the dp-admin
  trust as the **empty statement list** (grants nothing; built with
  jq, never an inlined permission) — the document the OpenShift
  layer's `iam.sh` appends the external control role to, the same
  append phase 1 proved live on the mixed trust. `lbc.sh mgmt-role`
  and the mgmt halves of `sts.sh`/`lbc.sh` `status` skip themselves.
- The admin/egress CIDRs never derived from a mgmt VPC and still do
  not: `EKS_ADMIN_CIDRS` comes from the binding, the bastion EIPs from
  whatever members the shape carries.
- The skills express the same target (`mco-launch-eks`,
  `mco-verify-fleet`) or skip-guard (`mco-aws-eks-cluster`'s
  control-member steps, `mco-aws-identity`'s EKS control-identity
  steps) — the us-west-2 runs pass the ROSA control cluster's context.

The regression bar is the standing catalog's behavior when a control
member IS present: the phase-1 shape must run through the catalog
unchanged, and the kind e2e suite (which has no AWS fleet at all — the
shape change cannot touch it) is the gate-level regression net.

### D3: cluster creation is the `rosa` CLI, HCP only

`openshift-install` IPI stays out of scope: it is a separate
toolchain with no current use case (a future HyperShift guest test
rides hosted clusters, not IPI). Managed OIDC matches `dev`, the
account's HCP subscription and the PoC's verified mechanics; the
issuer is stable per cluster, which is what the web-identity trust
pins. An IPI skill can be added later as its own item.

### D4: ROSA→ROSA control auth keeps the kubeconfigSecret profile

The product answer (an operator-side OIDC/TokenRequest profile) is
recorded as a #9 gap; inventing an interim scheme buys nothing. The
kubeconfigSecret profile — part A's proven path — is the documented
harness deviation for a ROSA control plane driving a ROSA dataplane,
carried in the launch skill's failure taxonomy.

### D5: names and CIDRs

The phase-1 fleet is `eqo-use2` (us-east-2); phase 2 reuses `eqo-usw2`
(IAM names freed by the T1 teardown). The new ROSA clusters are
`eqo-rosa-mgmt` / `eqo-rosa-dp`, machine CIDRs 10.10.0.0/16 and
10.11.0.0/16 — inside the 10/8 summary, clear of the fleet's
10.20–10.25 /16s. The ROSA plane registers as `dp0-rosa` so founding
placement (Ready Dataplanes in name order, #42 ND3') takes it first.
*(Amended by [ADR-0048](0048-load-aware-dataplane-and-zone-selection.md)
(#53): selection is now load-aware with a name tie-break — `dp0-rosa`
still founds first because it wins the tie at equal load, not by pure
name order.)*

### D6: validation is the battery plus the pilots

The generalized PoC verify battery (25 checks) and the two acceptance
pilots — rosa-one (1 member on the ROSA plane behind the external
VIP) and rosa-b-three (3 members on fleet planes behind the
operator's own aws-nlb) — plus consumer `etcdctl endpoint health`
probes through both endpoint tiers, all via control runs. The full
e2e suite port to OpenShift clusters stays #9's later acceptance
(SCC/PSA posture, budgets, suite scoping).

### D7: the new ROSA pools are amd64-only

Single-arch worker machine pools retire the arm64-cordon workaround
for the new clusters (the PoC had to cordon mixed-arch workers;
`dev` stays mixed-arch and keeps the cordon mechanism as a recorded
gap). The ECR operator images stay multi-arch — an EKS control member
is arm64 — so one image set serves every shape.

### D8: park after validation

After the phase-2 validation the fleet parks (`fleet.sh park` keeps
VPC/TGW/bastions); the ROSA HCP clusters are **deleted**, not
hibernated (HCP has no hibernate; it bills per cluster-hour, so
deletion is the resting shape). Park + re-up is the teardown skill's
own verification.

## Live evidence

Phase 1 ran on the us-east-2 binding (`eqo-use2`) from an empty
region, live phases executed by the control model following only
`skills/`, judged one execution step at a time; every phase is from
the plan's outcome log (2026-11-26 → 2026-11-27).

| Phase | What ran | Result |
|---|---|---|
| L1 fleet build | the seven build-layer skills (vpc → tgw → eks-cluster → registry → identity → launch-eks → verify-fleet) on the UNCHANGED catalog — the first additional-region witness | all SOP-DONE; 11 CFN stacks, TGW + 6 attachments, 5 EKS clusters, 5 ECR repos, the full IAM set, 4 Dataplanes Ready, control operator 1/1; verify 99 PASS / 0 FAIL; wall ~2h46m including a ~50-min rotted-operand-pin stop |
| L2 OpenShift attach + both parts | mco-rosa-preflight → network → images → identity → launch → verify against the standing `dev` | all DONE; 4 imagestreams in the internal registry, `eqo-use2-rosa-control` web-identity trust, `Dataplane/dp0-rosa` Ready on EKS mgmt (part A) and `Dataplane dp1-4` Ready on ROSA (part B); verify battery 25/0 (part A 10/0, part B 13/0), consumer probes Succeeded through the VIP and the operator's own NLB; member pod under restricted-v2 (the default SCC), gp3-csi PVC Bound |
| T1 teardown | mco-rosa-teardown (label-scoped, `dev` left standing clean) then mco-aws-teardown (fleet down) | rosa layer: CRDs fully removed from ROSA, all nodes schedulable, TGW attachment gone; fleet: `status --expect-empty` all 15 rows zero, 0 eqo-tagged VPCs, TGW deleted; `dev` standing untouched (4.22.22, VPC 10.0.0.0/16 intact) |

Seven harness/skill defects were found and fixed in flight (a rotted
probe-image fallback, an illegal k8s label key, the member-operator
OOM on a busy cluster — requests raised, limits removed, the pilots'
missing `spec.deliveredVersion`, an unpinned operand ref, the
plane-name ordering, a hardcoded plane-name sweep) — every one a
harness or skill defect, none a product defect, each proven by a
re-run. That is the same defect yield ADR-0046 recorded for the
skills-and-control-runs model.

Phase 2 (pending its live witness):

| Phase | What ran | Result |
|---|---|---|
| L4 mixed build | mgmt-less EKS dp set via the standing catalog (`CONTROL_PLANE_CTX` = the ROSA control cluster's context), `mco-rosa-create` ×2, hydrate, launch, verify battery | PENDING |
| L5 exercise | quorum lifecycle on the mixed fleet, the cross-plane quorum (members on the ROSA dp AND an EKS dp in one EtcdCluster), consumer probes, `mco-verify-fleet` green | PENDING |
| park | D8: `fleet.sh park`, ROSA clusters deleted | PENDING |

## Residual: what has never actually run

- The mgmt-optional paths themselves are phase-2 work: the empty
  dp-admin trust on `create-role` (an update to the same empty shape
  is designed into the OpenShift layer's `iam_down`, but the create
  has no first-run witness), `deploy.sh`/`fleet.sh`/the skills'
  skip-and-pointer branches against a real external target,
  `fleet.sh park` and `sanity` on a mgmt-less shape.
- `openshift-install` IPI (D3 keeps it out of scope) and unmanaged
  OIDC configs (D3 chose managed; the issuer-pinning mechanics of an
  unmanaged provider are unwitnessed).
- arm64 placement on the new ROSA clusters (D7 makes them amd64-only;
  `dev` keeps the mixed-arch cordon as the recorded gap — the PoC saw
  an operator pod run fine on arm64, but no member placement was
  proven there).
- LBC-on-ROSA for `aws-nlb` on OpenShift planes: the operator's NLB
  pool is EKS-side; an OpenShift plane's TargetGroupBinding
  reconciliation path is #9's later scope (the closeout list).
- The retry/refusal ceilings the phase-1 runs never exhausted, and
  the credential-lifetime precondition (the ~12 h `aws login` cap)
  that stays the operator's check, as in ADR-0046.

## Consequences

+ A ROSA cluster can be the fleet's only control plane: the shape
  drops the EKS control member, the launch passes the ROSA context as
  `CONTROL_PLANE_CTX`, and every EKS-native control step names the
  layer that owns its counterpart instead of silently forking.
+ The standing catalog is unchanged when a control member exists —
  the same contexts, the same commands, the same outputs — so one
  catalog serves both the standard and the mixed fleet.
+ The control-plane target is explicit and fails closed: no step
  guesses where the control plane lives, and an omitted target on a
  mgmt-less shape is an error with a remedy, not a wrong default.
− A mgmt-less fleet's control-plane behavior is split across two
  layers by design (the EKS scripts' skips point at the OpenShift
  layer's verbs), so a full mixed-fleet launch reads as two
  coordinated procedures — the price of not forking `deploy.sh`.
− The dp-admin trust's empty-statement placeholder is only as safe as
  the append that follows it; the L4 witness is its first live proof,
  and a shape that runs `sts.sh up` without the OpenShift layer
  afterwards holds a role nothing can assume (visible, not silent).
− The phase-2 rows above are PENDING: this ADR records the design and
  its phase-1 evidence; L4/L5 fill the rest.

# kind ↔ AWS parity checklist (#45)

The kind lab and the AWS fleet are two deployments of one system. What
MUST stay in step, what deliberately differs, and where drift bites.
Read before changing either deploy, and again before an AWS cue point
(the memoir's rule: a delegated chunk that edits only the kind copy
leaves the AWS launch racing the guarded window).

## Must stay in step

| What | kind | AWS | Drift bites when |
|---|---|---|---|
| Operator flags | the kustomize overlays (`kustomize/control-operator`, `kustomize/member-operator`) | `scripts/aws/deploy.sh`'s JSON6902 patches | any flag one side carries and the other does not — the AWS fleet runs binary defaults the kind gates never exercised (and a RETIRED flag must leave both) |
| Ordering waits | `scripts/kind/deploy.sh`'s waits (webhook `caBundle`, Dataplane Ready, SA token) | `scripts/aws/deploy.sh`'s same waits (with `--kubeconfig "$KCFG" --context $FLEET-<c>`) | a wait added to one deploy only — the other races the guarded window and fails like a product bug |
| The ladder pins | `scripts/lib.sh` (shared by both) | `scripts/lib.sh`, mirrored to ECR digest-preserving | never — one definition by construction; the ECR mirror must carry the same digests the pins name |
| Image provenance | built from the same submodule Dockerfiles (FIPS base) | the same builds, multi-arch, pushed to ECR | the AWS chain validates the image built when it started — rebuild before a cue point when operator code moved |
| Suite logic | `harness/e2e/<suite>.sh` | `harness/aws/e2e/<suite>.sh` | a kind tier's gate-found fixes landing on the kind copy only — the AWS mirror keeps the pre-fix forms and the cue point fails on assertions the product satisfies; the porting rule is bidirectional |
| The gates | `make lint`/`meta-test`/`image-gate` cover both trees' scripts | same | never — the gates scan both surfaces |
| Quorum posture | Local Services, node-IP advertisement, SAN check on, `harness-quorum` labelling | same | any posture constant defined per-fleet instead of shared |

## Deliberately different

| What | kind | AWS | Why |
|---|---|---|---|
| Endpoint tier | the HAProxy VIP (`scripts/kind/vip.sh`) on the mgmt node, `--endpoint-port-range=22379-22428` (the kind node's kubelet owns 2379/2380) | the operator-owned aws-nlb pool on ECR digests, `--endpoint-port-range=2379-2428` | the VIP is the kind stand-in for the NLB (ADR-0022/0030 vs ADR-0031) |
| Data-plane auth | the `quorum-control` kubeconfigSecret profile (`kind/manifests/dp-rbac.yaml`, long-lived SA token — harness posture, ADR-0014) | the STS profile (dp-admin role, EKS access entries, no static secret, ADR-0035) | OpenShift/EKS-era difference; the product answer for kind is documented as interim |
| Member storage | hostPath on the node's NVMe (the registry stays template-free) | the `etcd-gp3` claim template per Dataplane (ADR-0032) | kind validates real claims (WFFC, local-path); EBS dynamics stay on AWS |
| Storage class | kind's default `standard` | `etcd-gp3` (Auto Mode ships none) | environment default |
| Nodes | one node per kind "plane" | Karpenter on demand, zero-scale planes | NODE_LAUNCH_S does not exist on kind — waits calibrated to kind under-time EKS |
| Reset | `make clusters-down && make clusters-up` (the registry is recreated; `make images` follows) | `deploy.sh fleet-reset --confirm-fleet-reset` (the #57 order: quorums with operators live → operators to 0 → webhooks → trivial finalizers → CRDs) | a rebuilt kind fleet has no stale CRD; the AWS fleet's VPCs stay |

## Before an AWS cue point

1. Diff the branch's kind deploy changes and grep the AWS deploy for
   the same flags and waits; port every one (both directions).
2. Rebuild the images the chain will run (`registry.sh all`), and
   confirm the live deployments name the new digests.
3. Re-run the local gates (`mco-local-gates`) — they cover both trees.
4. Remember the calibration gap: a suite green on kind has NOT proved
   EKS convergence; the AWS copies carry the wider waits.

# Runbook: destroy → apply one data plane

Rebuild one data plane in place. This is the drill that proves the
fleet's rebuild path and the way to replace a plane that has drifted.
It touches one cluster and nothing else: the VPC, its subnets, the
bastion and the TGW attachment survive, so only the cluster-generated
identities change.

All `$FLEET`/`$AWS_REGION`/`$AWS_PROFILE`/`$AWS_STATE_DIR` values come
from the site binding (Step 0 of `mco-aws-eks-cluster`); commands run
from the repository root. Adapted from the harness README's runbook
(introduced with ADR-0029); the scripted form of steps 2–4 is
`scripts/aws/clusters.sh` and `scripts/aws/deploy.sh`, and the SOP form
is `mco-aws-eks-cluster` (create) + `mco-aws-identity` (re-wire).

1. **Retire the Dataplane object** on mgmt — first confirm no
   EtcdCluster names the plane (`kubectl --kubeconfig
   "$AWS_STATE_DIR/kubeconfig" --context "$FLEET-mgmt" get
   etcdclusters -A -o yaml`, look for the plane under
   `spec.dataplanes`), then delete `dataplane <plane>` and wait for it
   to go. If a cluster did use the plane, the delete is held by the
   finalizer until the operator has evacuated the member (ADR-0027) —
   do it before step 2, while the plane is still reachable. In the
   original drill no EtcdCluster used the spare plane, so the delete
   returned immediately.
2. **Destroy the cluster**: `scripts/aws/clusters.sh destroy <plane>`,
   or the teardown step of `mco-aws-eks-cluster`. It deletes the
   `eqo-member` NodePool, then the eksctl CloudFormation stack.
   Measured 2026-11-09: **3m27s**.
3. **Create it again**: `scripts/aws/clusters.sh create <plane>`, or
   re-run `mco-aws-eks-cluster`'s data-plane steps. Reuses the VPC and
   subnets from `params.env`, creates the cluster, the node access
   entry, the `eqo-member` NodeClass + NodePool, writes the context.
   Measured: **11m25s** (the control-plane wait dominates; the cluster
   stack itself completed at about 11 minutes).
4. **Re-wire the Kubernetes side**: `scripts/aws/deploy.sh rbac &&
   scripts/aws/deploy.sh operators && scripts/aws/deploy.sh
   dataplanes`, or re-run `mco-aws-identity` (access entry + control
   RBAC) and `mco-launch-eks` (member operator + Dataplane). This
   recreates the plane's EKS access entry and control RBAC (`sts.sh
   up`), rolls the member operator, and waits for `Dataplane <plane>
   Ready` over the STS client. Measured (pre-#18 static-token path):
   **66s**.
5. **Check the paths**: `scripts/aws/verify.sh` / `mco-verify-fleet` —
   read the caveat below first if any EtcdCluster is live.

**`EKS_ADMIN_CIDRS` must include the operator's current egress IP.**
The create path writes the new cluster's public-endpoint allowlist
from `EKS_ADMIN_CIDRS` plus every bastion Elastic IP, and the harness
on the host reaches that endpoint from its own address. If the egress
IP changed since the fleet was built, every `kubectl` against the new
cluster is refused until `EKS_ADMIN_CIDRS` names it. When reconciling
a changed egress IP, pass the OLD and NEW addresses together
(`EKS_ADMIN_CIDRS="<old-egress>/32 <new-egress>/32"`) so a move back
does not lock you out again, and keep the bastion EIPs as the durable
entries: a workstation address is always temporary. Every context
timing out at once is this allowlist, not the clusters.

**What changes.** Cluster `createdAt`, endpoint DNS name, cluster
security group, the node, and the Dataplane object's uid. **What does
not.** The cluster ARN, the VPC and its three subnets, the public
allowlist, the TGW attachment, and the Dataplane's Ready state.

**`verify.sh` and a live quorum.** The SG checks and the mgmt→API
checks always run. The member path reads every live member's
advertised ports from `status.endpoints` (never a fixed port): each
member Service must publish exactly the status NodePorts with
`externalTrafficPolicy: Local` (every member, whatever its backing —
ADR-0036 D12), kube-proxy must have a ready EndpointSlice, every
member's data claim must be Bound on the `etcd-gp3` class and mounted
at `/var/lib/etcd-member`, and every other member node must reach one
member on both its client and peer NodePorts over the TGW. With no
live quorum those rows are reported as skipped — nothing is guessed —
so the file is green before a quorum exists and gains rows as one is
launched.

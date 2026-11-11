# ADR-0014: MVP hub→member communications — direct Kubernetes API access

- **Status:** Accepted; where the kubeconfig Secret reference lives
  (inline in the cluster spec) is superseded by ADR-0027; superseded for
  AWS data planes by [ADR-0035](0035-sts-assume-role-dataplane-access.md)
- **Date:** 2026-11-07

## Context

ADR-0001 selects hub-and-spoke with outbound member agents and a gateway —
the right target state for NAT'd bare-metal sites, but a large amount of
protocol and identity machinery to build before anything works. The immediate
goal is the smallest working vertical slice. Prior art:
k8ssandra-operator's control-plane/data-plane mode drives data-plane clusters
directly using kubeconfigs stored as secrets on the control-plane cluster;
the same trick works here because MVP member clusters are reachable on the
shared kind network and their apiserver serving certs cover their node IPs
(ADR-0013).

## Decision

For the MVP only, the control operator on the management cluster talks
directly to each data-plane cluster's Kubernetes API. The harness provisions
a `quorum-control` service account on each data plane, builds a kubeconfig
(SA token + cluster CA + `https://<nodeIP>:6443`), and stores it as a Secret
on the management cluster referenced by
`EtcdQuorum.spec.dataPlanes[].kubeconfigSecret`. The control operator applies
projected `QuorumMember` CRs and reads their status through these clients,
and copies issued certificate Secrets to the data planes the same way.
ADR-0001's outbound agent gateway remains the accepted target-state design;
this ADR supersedes it for the MVP only. Replacing this transport is tracked
as work item #18.

## Consequences

+ Projection, status, and secret distribution work with plain client-go —
  no agent protocol before the first end-to-end demo.
+ Membership, PKI, and update logic built now carry over unchanged when the
  transport is replaced by the agent channel.
− Data planes accept inbound API connections — acceptable on the dev
  network, unacceptable for the NAT'd on-prem profile ADR-0001 was written
  for.
− Long-lived service-account tokens with cluster-scoped RBAC. Token lifetime
  and permission scoping are not adequate for production (work item #18).

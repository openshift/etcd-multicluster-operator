# ADR-0041: Peer address model — same-plane peers connect pod-to-pod; member certificates name the pod IP

- **Status:** Accepted
- **Date:** 2026-11-15
- **Work item:** #42 (decision ND12, Steve, 2026-11-14)
- **Supersedes in part:**
  [ADR-0036](0036-etcdcluster-failure-domain-policy.md) D12 — its address
  model ("member→peer traffic leaves through the dialing node's SNAT,
  carrying that node's IP, which is the adopted address and the IP SAN of the
  dialer's certificate"), which does not hold for two members of one quorum
  on one plane. D12's posture — the peer SAN check on, member Services
  `externalTrafficPolicy: Local` — is unchanged and is what this ADR keeps.
- **Related:** [ADR-0030](0030-multi-quorum-dynamic-nodeports-and-shared-vip.md)
  (pod-network members behind NodePorts),
  [ADR-0015](0015-cert-manager-hub-pki.md) (cert-manager issues the member
  certificates), [ADR-0040](0040-version-handling-consolidated.md) (the
  same-plane replacement that first put two members of one quorum on one
  plane)

## Context

ADR-0036 D12 restored etcd's peer client-certificate SAN check by keeping
the source address of peer traffic predictable: with every member Service
`Local`, a peer connection left the dialing node through its SNAT and
arrived carrying that node's IP — the dialer's adopted address, which its
certificate names. That model assumed two members of one quorum never share
a plane.

#42's replacement mechanic (ADR-0040 V8) breaks the assumption by design: a
successor joins as a learner on its predecessor's own plane. Two peers on one
plane connect **pod-to-pod**: the connection never leaves through a node
SNAT, and its source address is the dialer's **pod IP**, which no node-IP
SAN can name. etcd rejected every same-plane connection in both directions
and the learner never caught up — observed live in update act A3:
`tls: "10.244.0.33" does not match any of DNSNames ["dp2-control-plane"]`,
the successor `Running 0/1` for 17 minutes, then `learner did not join and
promote`.

## Decision

**A member's serving certificate names its pod IP, alongside its node IP.**
The member operator reports the pod's own IP in `Member.status.podIP`; the
control operator issues the member certificate with these SANs:

- the member's **target node IP** and **node name** (ADR-0036: the observed
  node for a member awaiting adoption or re-advertise, otherwise the
  adopted one);
- the quorum **VIP** (ADR-0010/0022; for `aws-nlb` the resolved NLB name,
  ADR-0031);
- the member's **pod IP**, when the pod reports one and it differs from the
  node IP.

The pod-IP SAN follows the live pod through the same drift check that
re-issues on a node change: a changed or newly reported pod IP re-issues the
certificate, and the PKI phase — and therefore adoption and the pod's start
gate — holds until the **issued** Secret covers it (cert-manager reports
`Ready` while re-issuing, so `Ready` alone is not trusted). **Adoption waits
for the pod IP**: a member is observed (adoptable) only once its pod has a
node, a node IP and a pod IP and its Service has published both NodePorts,
so etcd never starts on a certificate that omits the pod IP. A member with
no scheduled pod is issued the VIP SANs alone; when the pod goes, the member
operator clears `status.podIP` and the next issuance drops the SAN.

The rest of ADR-0036 D12 stands: every member Service is
`externalTrafficPolicy: Local`, no member renders
`--peer-skip-client-san-verification`, and `--peer-client-cert-auth`
authenticates peers through the quorum CA. **Cross-plane peers still arrive
SNAT'd to the dialing node's IP**, which stays in the SAN set. Two members
of one quorum share a plane only during a same-plane replacement's overlap,
but every member's certificate carries its pod IP, so a replacement needs no
re-issuance of its peers' certificates to begin.

### Rejected options

- **Reinstating `--peer-skip-client-san-verification`.** It backs out
  ADR-0036 D12's posture — the source-address name match is part of the
  peer authentication D12 restored — and D12 already states that a quorum
  that cannot operate with the check on is a defect to fix, not a reason to
  skip the check.
- **Cross-plane-only replacement.** Replacing every member on another plane
  avoids same-plane peers altogether, but reintroduces the spare-plane
  requirement same-plane replacement removed (ADR-0039): a routine version
  update would again need a free plane per move and would rotate placement.

## Consequences

+ Same-plane replacement works with the peer SAN check on, on kind and
  (by the same mechanism) on AWS, where pod IPs are VPC addresses.
+ The address model is now stated for both peer paths: pod-to-pod on one
  plane, node-SNAT'd across planes.
− Every pod recreation re-issues the member's certificate: an in-place
  restart, a reschedule, and a re-advertise all put a cert-manager issuance
  in the member's start path (the start gate waits for the issued Secret).
− The member certificate names an address that is reachable only from
  inside its plane's pod network; it authenticates peers there and is never
  advertised.

#!/usr/bin/env bash
# OpenShift layer teardown (#9). Run on the HOST.
#
#   scripts/openshift/teardown.sh
#
# Label-scoped reversal of everything the OpenShift layers created, in
# the opposite order of the build — the pilot quorums (all three), the
# VIP, the Dataplanes, the operators and cluster-scoped objects, the
# probe pods, pilot C's recorded node-SG rules, the network openings
# (network.sh down) and the IAM role + trust append (iam.sh down) —
# leaving the ROSA cluster(s) themselves standing and clean: everything
# Red Hat manages around them (the VPCs' own route tables and the node
# SGs' Red Hat-owned rules, the managed NLB, the CFN stacks) is never
# touched, and only objects carrying this layer's label and IAM objects
# carrying its tags are deleted.
#
# BINDING mode (a standing cluster) is phase 1 exactly: one cluster, the
# same deletes, no TGW detach (the standing cluster's attachment is the
# fleet layer's). HYDRATE mode (the mixed fleet, #9 C3d) spans the
# RECORDS — cluster-mgmt.env and cluster-dp.env, addressed through
# lib.sh's crc/rmc seams, never the hydration pointer (launch Step 13
# leaves it at the control record): each created cluster loses its
# operators, namespaces, CRDs and image namespace, its registry
# defaultRoute flip and its network openings; the control-plane target
# loses the pilots' EtcdClusters, every Dataplane and the
# rosa-kubeconfig Secret; the member side loses the VIP (the verb runs
# through with_member_pointer) and the cordoned nodes are uncordoned;
# and each created cluster's VPC is DETACHED from the fleet TGW (the
# network layer's own verb, run per record) so mco-rosa-create's delete
# can take the VPC stacks — the standing cluster's attachment stays the
# fleet layer's, phase 1's rule.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0" >&2; exit 2; }
[ $# -eq 0 ] || usage

# with_record_pointer <record-file> <cmd...> — run a command with the
# hydration pointer at one RECORD (the layer verbs that read the ACTIVE
# record — network.sh down/detach — run once per created cluster), the
# pointer restored after. The record files are create.sh's own; the
# pointer is a copy of one of them, never a fourth cluster.
with_record_pointer() {
  local recf="$1"; shift
  local saved=""
  [ -f "$ROSA_STATE/cluster.env" ] && saved="$(cat "$ROSA_STATE/cluster.env")"
  cp "$recf" "$ROSA_STATE/cluster.env"
  local st=$?
  if [ "$st" = 0 ]; then
    "$@"
    st=$?
  fi
  if [ -n "$saved" ]; then printf '%s\n' "$saved" > "$ROSA_STATE/cluster.env"; fi
  return "$st"
}

teardown() {
  local dp rec recf ctx plane
  plane="$(rosa_plane)"

  log "teardown: quorums"
  # Uncordon any arm64 node the pilot cordoned (the member side's list;
  # exactly the recorded nodes, never a sweep).
  if [ -f "$ROSA_STATE/cordoned-nodes" ]; then
    while read -r n; do
      [ -n "$n" ] || continue
      rmc adm uncordon "$n" >/dev/null 2>&1 || true
      log "uncordoned $n"
    done < "$ROSA_STATE/cordoned-nodes"
    rm -f "$ROSA_STATE/cordoned-nodes"
  fi
  # Part B's quorum lives on the CONTROL side; part A's and the
  # cross-plane pilot's on the CONTROL-PLANE TARGET (on the mixed fleet
  # both are the control record's cluster; on phase 1 they are the
  # standing cluster and the EKS control member).
  if part_b_applies; then
    crc -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_B" --ignore-not-found >/dev/null 2>&1 || true
    wait_for "control side $QUORUM_B gone" 600 bash -c "! crc -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_B >/dev/null 2>&1"
  fi
  if part_a_applies; then
    kcc -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_A" "$QUORUM_C" --ignore-not-found >/dev/null 2>&1 || true
    wait_for "control-plane target $QUORUM_A gone" 600 bash -c "! kcc -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_A >/dev/null 2>&1"
    wait_for "control-plane target $QUORUM_C gone" 600 bash -c "! kcc -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_C >/dev/null 2>&1"
  fi
  # The operators' own projections — the per-plane fleet-identity member
  # namespaces (#54, ADR-0049, labelled quorum-name=<quorum>) and PVCs —
  # retire through the quorums' finalizers; wait for them across all planes.
  if part_b_applies; then
    for dp in "${DATA_PLANES[@]}"; do
      wait_for "$dp: $QUORUM_B projected namespace gone" 600 \
        bash -c "[ -z \"\$(kc $dp get ns -l etcd-multicluster.managed.openshift.io/quorum-name=$QUORUM_B -o name 2>/dev/null)\" ]"
    done
  fi
  if part_a_applies; then
    for dp in "${DATA_PLANES[@]}"; do
      wait_for "$dp: $QUORUM_C projected namespace gone" 600 \
        bash -c "[ -z \"\$(kc $dp get ns -l etcd-multicluster.managed.openshift.io/quorum-name=$QUORUM_C -o name 2>/dev/null)\" ]"
    done
    for q in "$QUORUM_A" "$QUORUM_C"; do
      wait_for "member plane: $q projected namespace gone" 600 \
        bash -c "[ -z \"\$(rmc get ns -l etcd-multicluster.managed.openshift.io/quorum-name=$q -o name 2>/dev/null)\" ]"
    done
    rmc delete namespace "$QUORUM_A" --ignore-not-found >/dev/null 2>&1 || true
  fi

  log "teardown: VIP"
  if part_a_applies; then
    with_member_pointer "$OPENSHIFT_DIR/deploy.sh" vip down || true
  fi

  log "teardown: Dataplanes"
  # The member plane's Dataplane + kubeconfig Secret on the
  # control-plane target; the sts Dataplanes on the control side (on
  # the mixed fleet both target the control record's cluster — the
  # names are disjoint).
  if part_a_applies; then
    kcc delete dataplane "$plane" --ignore-not-found >/dev/null 2>&1 || true
    kcc -n "$QUORUM_NAMESPACE" delete secret rosa-kubeconfig --ignore-not-found >/dev/null 2>&1 || true
  fi
  if part_b_applies; then
    for dp in "${DATA_PLANES[@]}"; do crc delete dataplane "$dp" --ignore-not-found >/dev/null 2>&1 || true; done
  fi

  log "teardown: probe pods"
  kcc -n "$QUORUM_NAMESPACE" delete pod etcdctl-check etcdctl-check-a etcdctl-check-c --ignore-not-found >/dev/null 2>&1 || true
  if part_b_applies && [ "$CRC_CTX" != "$CONTROL_CTX" ]; then
    crc -n "$QUORUM_NAMESPACE" delete pod etcdctl-check etcdctl-check-b --ignore-not-found >/dev/null 2>&1 || true
  fi

  log "teardown: operators and cluster-scoped objects"
  if [ "$ROSA_HYDRATE" = 0 ]; then
    # Binding mode: ONE cluster plays both sides — phase 1's single
    # pass, byte-identical.
    rc delete namespace etcd-multicluster-operator etcd-multicluster-member-operator \
      etcd-multicluster "$OPENSHIFT_IMAGE_NS" --ignore-not-found --timeout=300s >/dev/null 2>&1 || true
    rc delete clusterrole quorum-control --ignore-not-found >/dev/null 2>&1 || true
    rc delete clusterrolebinding quorum-control --ignore-not-found >/dev/null 2>&1 || true
    rc delete crd etcdclusters.etcd-multicluster.managed.openshift.io \
      dataplanes.etcd-multicluster.managed.openshift.io \
      members.etcd-multicluster.managed.openshift.io --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  else
    # Hydrate mode: per record. The MEMBER record's cluster carries the
    # member operator, the shared quorum namespace (dp-rbac + VIP) and
    # the image namespace; the CONTROL record's carries the control
    # operator, its own quorum namespace and image namespace. Each
    # record's pass names its own objects; --ignore-not-found makes an
    # absent record's pass a no-op.
    if [ "$MEMBER_FROM_RECORD" = 1 ] || [ -z "$CRC_CTX" ]; then
      rmc delete namespace etcd-multicluster-member-operator etcd-multicluster \
        "$OPENSHIFT_IMAGE_NS" --ignore-not-found --timeout=300s >/dev/null 2>&1 || true
      rmc delete clusterrole quorum-control --ignore-not-found >/dev/null 2>&1 || true
      rmc delete clusterrolebinding quorum-control --ignore-not-found >/dev/null 2>&1 || true
      rmc delete crd etcdclusters.etcd-multicluster.managed.openshift.io \
        dataplanes.etcd-multicluster.managed.openshift.io \
        members.etcd-multicluster.managed.openshift.io --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
    fi
    if [ -n "$CRC_CTX" ]; then
      crc delete namespace etcd-multicluster-operator etcd-multicluster \
        "$OPENSHIFT_IMAGE_NS" --ignore-not-found --timeout=300s >/dev/null 2>&1 || true
      crc delete crd etcdclusters.etcd-multicluster.managed.openshift.io \
        dataplanes.etcd-multicluster.managed.openshift.io \
        members.etcd-multicluster.managed.openshift.io --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
    fi
  fi

  log "teardown: network"
  # Pilot C's recorded node-SG rules first (the exact triples; the
  # member plane's node SG), then the layer's own openings per cluster.
  if [ -f "$ROSA_STATE/pilot-c-sg" ]; then
    local kind sg spec cidr
    while read -r kind sg spec cidr; do
      [ -n "$sg" ] || continue
      awsx ec2 revoke-security-group-ingress --group-id "$sg" \
        --protocol tcp --port "$spec" --cidr "$cidr" >/dev/null 2>&1 || true
      log "revoked $kind rule $sg tcp/$spec from $cidr"
    done < "$ROSA_STATE/pilot-c-sg"
    rm -f "$ROSA_STATE/pilot-c-sg"
  fi
  if [ "$ROSA_HYDRATE" = 0 ]; then
    "$OPENSHIFT_DIR/network.sh" down
    rc patch configs.imageregistry.operator.openshift.io cluster \
      --type merge -p '{"spec":{"defaultRoute":false}}' >/dev/null 2>&1 || true
  else
    # Per created record: the node-SG rules and allowlist entries
    # (network.sh down reads the ACTIVE record — hence the record
    # pointer), the registry defaultRoute flip, and the TGW DETACH — a
    # created cluster's VPC is mco-rosa-create's own stack, and the
    # stack cannot delete under a live attachment.
    for rec in mgmt dp; do
      recf="$ROSA_STATE/cluster-$rec.env"
      [ -f "$recf" ] || continue
      ctx="$(sed -n 's/^ROSA_CONTEXT=//p' "$recf")"
      oc --kubeconfig "$HOME/.kube/config" --context "$ctx" \
        patch configs.imageregistry.operator.openshift.io cluster \
        --type merge -p '{"spec":{"defaultRoute":false}}' >/dev/null 2>&1 || true
      with_record_pointer "$recf" "$OPENSHIFT_DIR/network.sh" down
      with_record_pointer "$recf" "$OPENSHIFT_DIR/network.sh" detach
    done
  fi

  log "teardown: IAM"
  "$OPENSHIFT_DIR/iam.sh" down

  log "teardown done (residue check: labelled namespaces per cluster zero, the control role gone)"
  rmc get ns -l "${OPENSHIFT_LABEL_KEY}=${plane}" --no-headers 2>/dev/null | wc -l
  if [ "$CRC_CTX" != "$MEMBER_CTX" ]; then
    crc get ns -l "${OPENSHIFT_LABEL_KEY}=${plane}" --no-headers 2>/dev/null | wc -l
  fi
  if [ "$CONTROL_KCFG" != "$HOME/.kube/config" ] || [ "$CONTROL_CTX" != "$CRC_CTX" ]; then
    kcc get ns -l "${OPENSHIFT_LABEL_KEY}=${plane}" --no-headers 2>/dev/null | wc -l
  fi
  awsx iam get-role --role-name "$ROSA_CONTROL_ROLE" --query 'Role.RoleName' --output text 2>/dev/null || echo NONE
}

teardown

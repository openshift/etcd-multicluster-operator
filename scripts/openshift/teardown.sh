#!/usr/bin/env bash
# OpenShift layer teardown (#9). Run on the HOST.
#
#   scripts/openshift/teardown.sh
#
# Label-scoped reversal of everything the OpenShift layers created, in
# the opposite order of the build — quorums, VIP, Dataplanes, operators
# and cluster-scoped objects, the network openings (network.sh down),
# the IAM role and trust append (iam.sh down) — leaving the ROSA
# cluster itself standing and clean: everything Red Hat manages around
# it (the VPC's own route tables and the node SG's Red Hat-owned rules,
# the managed NLB, the CFN stacks) is never touched, and only objects
# carrying this layer's label and IAM objects carrying its tags are
# deleted.
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"

usage() { echo "usage: $0" >&2; exit 2; }
[ $# -eq 0 ] || usage

teardown() {
  local dp
  log "teardown: quorums"
  # Uncordon any arm64 node the pilot cordoned (operand arch gap workaround).
  if [ -f "$ROSA_STATE/cordoned-nodes" ]; then
    while read -r n; do
      [ -n "$n" ] || continue
      rc adm uncordon "$n" >/dev/null 2>&1 || true
      log "uncordoned $n"
    done < "$ROSA_STATE/cordoned-nodes"
    rm -f "$ROSA_STATE/cordoned-nodes"
  fi
  rc -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_B" --ignore-not-found >/dev/null 2>&1 || true
  wait_for "rosa $QUORUM_B gone" 600 bash -c "! rc -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_B >/dev/null 2>&1"
  kc mgmt -n "$QUORUM_NAMESPACE" delete etcdcluster "$QUORUM_A" --ignore-not-found >/dev/null 2>&1 || true
  wait_for "mgmt $QUORUM_A gone" 600 bash -c "! kc mgmt -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_A >/dev/null 2>&1"
  for dp in "${DATA_PLANES[@]:0:3}"; do
    wait_for "$dp: $QUORUM_B namespace gone" 600 \
      bash -c "! kc $dp get ns $QUORUM_B >/dev/null 2>&1"
  done
  rc delete namespace "$QUORUM_A" --ignore-not-found >/dev/null 2>&1 || true

  log "teardown: VIP"
  "$OPENSHIFT_DIR/deploy.sh" vip down || true

  log "teardown: Dataplanes"
  for dp in "${DATA_PLANES[@]}"; do rc delete dataplane "$dp" --ignore-not-found >/dev/null 2>&1 || true; done
  kc mgmt delete dataplane "$ROSA_PLANE" --ignore-not-found >/dev/null 2>&1 || true
  kc mgmt -n "$QUORUM_NAMESPACE" delete secret rosa-kubeconfig --ignore-not-found >/dev/null 2>&1 || true

  log "teardown: operators and cluster-scoped objects"
  rc delete namespace etcd-multicluster-operator etcd-multicluster-member-operator \
    etcd-multicluster "$OPENSHIFT_IMAGE_NS" --ignore-not-found --timeout=300s >/dev/null 2>&1 || true
  rc delete clusterrole quorum-control clusterrolebinding quorum-control --ignore-not-found >/dev/null 2>&1 || true
  rc delete crd etcdclusters.etcd-multicluster.managed.openshift.io \
    dataplanes.etcd-multicluster.managed.openshift.io \
    members.etcd-multicluster.managed.openshift.io --ignore-not-found >/dev/null 2>&1 || true

  log "teardown: network"
  "$OPENSHIFT_DIR/network.sh" down
  rc patch configs.imageregistry.operator.openshift.io cluster \
    --type merge -p '{"spec":{"defaultRoute":false}}' >/dev/null 2>&1 || true

  log "teardown: IAM"
  "$OPENSHIFT_DIR/iam.sh" down

  log "teardown done (residue check: rc get ns -l ${OPENSHIFT_LABEL_KEY}=${ROSA_PLANE} should be empty)"
}

teardown

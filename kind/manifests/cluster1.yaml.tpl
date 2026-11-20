# The fleet CR (ADR-0014), templated for the harness: spec.endpoint names
# the VIP on the mgmt node (ADR-0022). deploy.sh substitutes the live
# mgmt node IP for the placeholder token — the checked-in
# control-operator/ sample cannot carry a dynamic address — into
# harness/state/cluster1.yaml (gitignored), which e2e/create.sh applies.
# No port is declared (#36, ADR-0043): the operator picks it from its
# --endpoint-port-range (22379-22428 on kind, because the kind node's own
# kubelet etcd owns 2379, ADR-0016) and publishes it in status.endpoint.
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: cluster1
  namespace: etcd-multicluster
spec:
  members: 3
  # Bottom rung of the origin-etcd ladder (harness/lib.sh, #16/#42);
  # the update suite rolls up from here. 4.20 runs etcd 3.5.26 — the
  # real 3.5 -> 3.6 WAL line crossing one minor lower (ADR-0038).
  # Digest-pinned; the operator MEASURES the etcd line by executing the
  # image (#44, ADR-0042) — nothing declares it — and deliveredVersion
  # carries the admission ordering (ADR-0025/0038).
  image: __ETCD_IMAGE_V0__
  deliveredVersion: "__ETCD_DELIVERED_V0__"
  endpoint:
    host: __VIP_HOST__
  # The placement policy is stated, not defaulted (#8, ADR-0036): kind
  # planes report no zones, so only cluster (distinct Dataplanes) is
  # creatable here; the suites validate it at launch and after every
  # replacement (assert_placement in harness/e2e/lib.sh).
  failureDomain: cluster
  # No planes are named: placement is the control operator's, selected
  # from the Ready Dataplanes and reported in status.placement.current
  # (#42, ADR-0039). harness/manifests/dataplanes.yaml registers the
  # fleet's planes; this spec says how many members, not where they run.

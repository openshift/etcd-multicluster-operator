# The fleet CR (ADR-0014), templated for the harness: spec.endpoint names
# the VIP on the mgmt node (ADR-0022). deploy.sh substitutes the live
# mgmt node IP and VIP port for the placeholder tokens — the checked-in
# control-operator/ sample cannot carry a dynamic address — into
# harness/state/cluster1.yaml (gitignored), which e2e/create.sh applies.
# The port is 22379, not 2379, because the kind node's own kubelet etcd
# owns 2379 (ADR-0016); production profiles use 2379.
apiVersion: etcd-multicluster.managed.openshift.io/v1alpha1
kind: EtcdCluster
metadata:
  name: cluster1
  namespace: quorum-system
spec:
  members: 3
  # Bottom rung of the origin-etcd ladder (harness/lib.sh, #16/#27);
  # the update suite rolls up from here. Digest-pinned: etcdVersion
  # carries the ordering information (ADR-0025).
  image: __ETCD_IMAGE_V1__
  etcdVersion: "__ETCD_VERSION_V1__"
  endpoint:
    host: __VIP_HOST__
    port: __VIP_PORT__
  dataPlanes:
    - name: dp1
      kubeconfigSecret:
        name: dp1-kubeconfig
    - name: dp2
      kubeconfigSecret:
        name: dp2-kubeconfig
    - name: dp3
      kubeconfigSecret:
        name: dp3-kubeconfig

# The fleet CR (ADR-0014), templated for the harness: spec.endpoint names
# the VIP on the mgmt node (ADR-0022). deploy.sh substitutes the live
# mgmt node IP and VIP port for the placeholder tokens — the checked-in
# control/ sample cannot carry a dynamic address — into
# harness/state/quorum1.yaml (gitignored), which e2e/create.sh applies.
# The port is 22379, not 2379, because the kind node's own kubelet etcd
# owns 2379 (ADR-0016); production profiles use 2379.
apiVersion: quorum.io/v1alpha1
kind: EtcdQuorum
metadata:
  name: quorum1
  namespace: quorum-system
spec:
  members: 3
  image: kind-registry:5000/etcd-member:v3.5.35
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

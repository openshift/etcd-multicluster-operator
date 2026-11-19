# The #17 consumer: a second kube-apiserver static pod on the mgmt node,
# derived verbatim from the node's own kube-apiserver manifest so it
# inherits a known-valid flag set (service-account keys, front-proxy,
# admission, probes) instead of a hand-assembled one. Only the storage
# surface is rewired (ADR-0022):
#   - name kube-apiserver-quorum17
#   - --etcd-servers: the quorum VIP, __ETCD_SERVERS__ (rendered by
#     consumer.sh from the quorum's published status.endpoint — the
#     operator picks the port, #36)
#   - --etcd-cafile/certfile/keyfile: the quorum client cert/key/CA,
#     mounted from /etc/quorum-client (hostPath written by consumer.sh)
#   - --etcd-prefix /registry-quorum17: the consumer gets its own
#     keyspace in the quorum
#   - --secure-port 6444: the node's own apiserver owns 6443
#   - --authorization-mode AlwaysAllow: test consumer, no RBAC surface
# The source's liveness/readiness/startup probes and the named probe
# port they targeted are dropped: AlwaysAllow forces AnonymousAuth off
# (the apiserver resets it at startup with a warning), so the kubelet's
# credential-less probes answer 401 and the startup probe killed the
# container on a ~4-minute cadence. consumer.sh is this pod's health
# manager — it gates on the consumer's data appearing under
# /registry-quorum17 — and /readyz answers authenticated requests.
# advertise-address carries the mgmt node IP as captured (10.89.1.2);
# re-capture from the node if the fleet is rebuilt with different node
# IPs.
apiVersion: v1
kind: Pod
metadata:
  annotations:
    kubeadm.kubernetes.io/kube-apiserver.advertise-address.endpoint: 10.89.1.2:6443
  labels:
    component: kube-apiserver
    tier: control-plane
  name: kube-apiserver-quorum17
  namespace: kube-system
spec:
  containers:
  - command:
    - kube-apiserver
    - --advertise-address=10.89.1.2
    - --allow-privileged=true
    - --authorization-mode=AlwaysAllow
    - --client-ca-file=/etc/kubernetes/pki/ca.crt
    - --enable-admission-plugins=NodeRestriction
    - --enable-bootstrap-token-auth=true
    - --etcd-cafile=/etc/quorum-client/ca.crt
    - --etcd-certfile=/etc/quorum-client/tls.crt
    - --etcd-keyfile=/etc/quorum-client/tls.key
    - --etcd-prefix=/registry-quorum17
    - --etcd-servers=__ETCD_SERVERS__
    - --kubelet-client-certificate=/etc/kubernetes/pki/apiserver-kubelet-client.crt
    - --kubelet-client-key=/etc/kubernetes/pki/apiserver-kubelet-client.key
    - --kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname
    - --proxy-client-cert-file=/etc/kubernetes/pki/front-proxy-client.crt
    - --proxy-client-key-file=/etc/kubernetes/pki/front-proxy-client.key
    - --requestheader-allowed-names=front-proxy-client
    - --requestheader-client-ca-file=/etc/kubernetes/pki/front-proxy-ca.crt
    - --requestheader-extra-headers-prefix=X-Remote-Extra-
    - --requestheader-group-headers=X-Remote-Group
    - --requestheader-username-headers=X-Remote-User
    - --secure-port=6444
    - --service-account-issuer=https://kubernetes.default.svc.cluster.local
    - --service-account-key-file=/etc/kubernetes/pki/sa.pub
    - --service-account-signing-key-file=/etc/kubernetes/pki/sa.key
    - --service-cluster-ip-range=10.96.0.0/16
    - --tls-cert-file=/etc/kubernetes/pki/apiserver.crt
    - --tls-private-key-file=/etc/kubernetes/pki/apiserver.key
    - --runtime-config=
    - --feature-gates=KubeletInUserNamespace=true
    image: registry.k8s.io/kube-apiserver:v1.37.0
    imagePullPolicy: IfNotPresent
    name: kube-apiserver
    resources:
      requests:
        cpu: 250m
    volumeMounts:
    - mountPath: /etc/ssl/certs
      name: ca-certs
      readOnly: true
    - mountPath: /etc/ca-certificates
      name: etc-ca-certificates
      readOnly: true
    - mountPath: /etc/kubernetes/pki
      name: k8s-certs
      readOnly: true
    - mountPath: /usr/local/share/ca-certificates
      name: usr-local-share-ca-certificates
      readOnly: true
    - mountPath: /usr/share/ca-certificates
      name: usr-share-ca-certificates
      readOnly: true
    - mountPath: /etc/quorum-client
      name: quorum-client
      readOnly: true
  hostNetwork: true
  priority: 2000001000
  priorityClassName: system-node-critical
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  volumes:
  - hostPath:
      path: /etc/ssl/certs
      type: DirectoryOrCreate
    name: ca-certs
  - hostPath:
      path: /etc/ca-certificates
      type: DirectoryOrCreate
    name: etc-ca-certificates
  - hostPath:
      path: /etc/kubernetes/pki
      type: DirectoryOrCreate
    name: k8s-certs
  - hostPath:
      path: /usr/local/share/ca-certificates
      type: DirectoryOrCreate
    name: usr-local-share-ca-certificates
  - hostPath:
      path: /usr/share/ca-certificates
      type: DirectoryOrCreate
    name: usr-share-ca-certificates
  - hostPath:
      path: /etc/quorum-client
      type: Directory
    name: quorum-client
status: {}

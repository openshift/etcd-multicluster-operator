# The VIP's HAProxy config, rendered by harness/vip/vip.sh: it renders
# haproxy.cfg.tpl (VIP_PORT plus server lines from status.endpoints) and
# injects the result as __HAPROXY_CFG__. The deployment mounts this
# ConfigMap at /etc/haproxy and reloads on change, so a retarget never
# drops the listener (ADR-0022).
apiVersion: v1
kind: ConfigMap
metadata:
  name: cluster1-vip-haproxy
  namespace: etcd-multicluster
  labels:
    app: cluster1-vip
data:
  haproxy.cfg: |
__HAPROXY_CFG__

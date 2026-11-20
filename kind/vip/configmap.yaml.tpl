# The shared VIP's HAProxy config, rendered by scripts/kind/vip.sh: one
# frontend/backend section per quorum (haproxy.cfg.tpl plus server lines
# from each quorum's status.endpoints) injected as __HAPROXY_CFG__. The
# deployment mounts this ConfigMap at /etc/haproxy and reloads on change,
# so a retarget never drops any quorum's listener (ADR-0022/0030).
apiVersion: v1
kind: ConfigMap
metadata:
  name: __VIP_CONFIGMAP__
  namespace: __VIP_NAMESPACE__
  labels:
    app: __VIP_NAME__
data:
  haproxy.cfg: |
__HAPROXY_CFG__

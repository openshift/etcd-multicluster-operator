global
  maxconn 1024
  stats socket /tmp/haproxy.sock mode 600 level admin

defaults
  mode tcp
  timeout connect 2s
  timeout client  3600s
  timeout server  3600s
  retries 1
  option redispatch

# One frontend/backend section pair per quorum, rendered by
# harness/vip/vip.sh: the bind port is the quorum's spec.endpoint.port
# and the backends are its status.endpoints (per-member host:port).
__SECTIONS__

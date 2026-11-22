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
# scripts/kind/vip.sh: the bind port is the one in the quorum's
# status.endpoint (the operator picks it) and the backends are its
# status.endpoints (per-member host:port).
__SECTIONS__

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

frontend quorum_vip
  bind :__VIP_PORT__
  default_backend members

backend members
  balance roundrobin
  option tcp-check
__BACKENDS__

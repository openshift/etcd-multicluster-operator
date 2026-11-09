#!/usr/bin/env bash
# VIP for the kind harness: an L4 passthrough fronting the quorum members —
# the local stand-in for an internal NLB with ip targets (ADR-0010/0022).
# Retargets from EtcdCluster status.endpoints, the way a target-group
# controller would. Run INSIDE the devcontainer.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

MGMT="$(kctx mgmt)"
VIP_NAME="${QUORUM_NAME}-vip"
VIP_CONFIGMAP="${VIP_NAME}-haproxy"

usage() { echo "usage: $0 up|down|status|apply|watch" >&2; exit 2; }
[ $# -eq 1 ] || usage

# current_endpoints — the quorum's live member client URLs; empty before
# the control operator first publishes status.endpoints
current_endpoints() {
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
    -o jsonpath='{.status.endpoints[*]}' 2>/dev/null || true
}

# render_backends <endpoints...> — HAProxy server lines from member
# client URLs (https://host:port). The check keywords are the VIP's
# failover contract (#17): a member failing two 1s checks is marked
# down (~2s) and its established sessions are reset
# (on-marked-down shutdown-sessions), forcing clients pinned to it to
# reconnect and be redispatched to a healthy member. Without the
# session reset HAProxy never notices a dead pinned connection
# (timeout server 3600s) and a consumer rides the dead backend through
# the whole member restart.
render_backends() {
  local ep host port
  for ep in "$@"; do
    host="${ep#https://}"; host="${host%%:*}"
    port="${ep##*:}"
    printf '  server member-%s %s:%s check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions\n' \
      "$(echo "$host" | tr '.:' '--')" "$host" "$port"
  done
}

# render_cfg <backends...> — haproxy.cfg text from the template
render_cfg() {
  # shellcheck disable=SC2086
  sed -e "s/__VIP_PORT__/$VIP_PORT/" "$ROOT/harness/vip/haproxy.cfg.tpl" \
    | awk -v servers="$(render_backends "$@")" \
        '{ if ($0 == "__BACKENDS__") printf "%s", servers; else print }'
}

# render_configmap <backends...> — the ConfigMap carrying the rendered
# config (haproxy.cfg.tpl is the single source of the config; this
# embeds it, indented, into the ConfigMap template)
render_configmap() {
  local cfg
  cfg="$(render_cfg "$@")"
  awk -v cfg="$cfg" '
    { if ($0 == "__HAPROXY_CFG__") {
        n = split(cfg, lines, "\n")
        for (i = 1; i <= n; i++)
          if (lines[i] == "") print ""
          else print "    " lines[i]
      } else print
    }' "$ROOT/harness/vip/configmap.yaml.tpl"
}

vip_up() { # bring up the VIP with whatever backends status carries
  local desired
  desired="$(current_endpoints)"
  # shellcheck disable=SC2086
  render_configmap $desired | kubectl --context "$MGMT" apply -f - >/dev/null
  kubectl --context "$MGMT" apply -f "$ROOT/harness/vip/deployment.yaml" >/dev/null
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" rollout status "deployment/$VIP_NAME" \
    --timeout=180s >/dev/null
  log "VIP listening on $(vip_host):$VIP_PORT"
}

vip_apply() { # retarget from live status.endpoints if it changed
  local desired rendered
  desired="$(current_endpoints)"
  [ -n "$desired" ] || return 0 # nothing published yet; nothing to retarget
  # shellcheck disable=SC2086
  rendered="$(render_configmap $desired)"
  if [ -f "$VIP_STATE" ] && [ "$rendered" = "$(cat "$VIP_STATE")" ]; then return 0; fi
  printf '%s\n' "$rendered" > "$VIP_STATE"
  printf '%s\n' "$rendered" | kubectl --context "$MGMT" apply -f - >/dev/null
  log "VIP retargeted: ${desired// /,}"
}

vip_watch() { # apply every 3s; one loop per host (pidfile-guarded)
  if [ -f "$VIP_WATCH_PIDFILE" ]; then
    local pid; pid="$(cat "$VIP_WATCH_PIDFILE" 2>/dev/null || true)"
    if [ -n "$pid" ] && [ "$pid" != "$$" ] && kill -0 "$pid" 2>/dev/null \
       && grep -q "vip.sh" "/proc/$pid/cmdline" 2>/dev/null; then
      fail "VIP watch loop already running (pid $pid)"
    fi
  fi
  echo $$ > "$VIP_WATCH_PIDFILE"
  log "watching status.endpoints for retargets (every 3s)"
  while true; do
    vip_apply || true
    sleep 3
  done
}

vip_down() { # stop the watch loop and remove the VIP objects
  vip_watch_stop
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete deployment "$VIP_NAME" \
    --ignore-not-found >/dev/null
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" delete configmap "$VIP_CONFIGMAP" \
    --ignore-not-found >/dev/null
  rm -f "$VIP_STATE"
  log "VIP removed"
}

vip_status() { # report deployment, backends, watch loop
  local ready backends
  echo "VIP: $(vip_url) (quorum $QUORUM_NAME, namespace $QUORUM_NAMESPACE)"
  ready="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get deployment "$VIP_NAME" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  if [ "$ready" = "1" ]; then
    echo "deployment/$VIP_NAME: ready"
  else
    echo "deployment/$VIP_NAME: NOT ready (readyReplicas='${ready:-0}')"
  fi
  backends="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get configmap "$VIP_CONFIGMAP" \
    -o jsonpath='{.data.haproxy\.cfg}' 2>/dev/null | grep '^  server ' || true)"
  if [ -n "$backends" ]; then
    echo "backends:"
    echo "$backends"
  else
    echo "backends: none (status.endpoints not published yet?)"
  fi
  if [ -f "$VIP_WATCH_PIDFILE" ] && kill -0 "$(cat "$VIP_WATCH_PIDFILE")" 2>/dev/null; then
    echo "watch loop: running (pid $(cat "$VIP_WATCH_PIDFILE"))"
  else
    echo "watch loop: not running"
  fi
}

case "$1" in
  up)     vip_up ;;
  down)   vip_down ;;
  status) vip_status ;;
  apply)  vip_apply ;;
  watch)  vip_watch ;;
  *) usage ;;
esac

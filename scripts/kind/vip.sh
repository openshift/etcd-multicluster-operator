#!/usr/bin/env bash
# VIP for the kind harness: ONE shared L4 passthrough fronting every
# quorum — the local stand-in for an internal NLB with ip targets and one
# listener per quorum (ADR-0010/0022/0030). It renders one
# frontend/backend section per live EtcdCluster that the operator has
# published on this VIP host, binding the port of its status.endpoint (the
# operator picks the port, #36/ADR-0043; nothing declares it) and using its
# status.endpoints as backends, the way a target-group controller would.
# Run INSIDE the devcontainer.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

MGMT="$(kctx mgmt)"
# VIP_NAME, VIP_CONFIGMAP and VIP_NAMESPACE are the shared fleet-level
# object names, defined once in harness/lib.sh (ADR-0030).

# How long a ConfigMap change may take to reach the pod's mounted file:
# kubelet-bound, and on kind this is routinely several seconds.
VIP_CONFIG_TIMEOUT="${VIP_CONFIG_TIMEOUT:-120}"

usage() { echo "usage: $0 up|down|status|apply|watch" >&2; exit 2; }
[ $# -eq 1 ] || usage

# current_quorums — one TSV line per live quorum whose published
# status.endpoint is on this VIP host and that has published member
# endpoints:
#   <sanitized-section-name> <endpoint-port> <endpoint1> <endpoint2> ...
# The bind port is the one in status.endpoint. A quorum that has not
# published an endpoint yet is skipped (the endpoint step publishes first in
# the pass, so it appears on the next 3s watch cycle). Section names include
# the namespace so two quorums with the same name in different namespaces
# cannot collide in the HAProxy config.
current_quorums() {
  kubectl --context "$MGMT" get etcdclusters -A -o json 2>/dev/null | jq -r --arg vip "$(vip_host)" '
    .items[]
    | select((.metadata.deletionTimestamp // null) == null)
    | select(((.status.endpoints // []) | length) > 0)
    | (.status.endpoint // "" | capture("^https://(?<host>[^:/]+):(?<port>[0-9]+)$")?) as $e
    | select($e != null and $e.host == $vip)
    | [ ((.metadata.namespace + "-" + .metadata.name) | gsub("[^A-Za-z0-9_-]"; "_")),
        $e.port,
        ((.status.endpoints // []) | join(" ")) ]
    | @tsv' || true
}

# render_backends <endpoints...> — HAProxy server lines from member
# client URLs (https://host:port). The check keywords are the VIP's
# failover contract (#17): a member failing two 1s checks is marked
# down (~2s) and its established sessions are reset
# (on-marked-down shutdown-sessions), forcing clients pinned to it to
# reconnect and be redispatched to a healthy member.
render_backends() {
  local ep host port
  for ep in "$@"; do
    host="${ep#https://}"; host="${host%%:*}"
    port="${ep##*:}"
    printf '  server member-%s %s:%s check inter 1s fall 2 rise 2 on-marked-down shutdown-sessions\n' \
      "$(echo "$host" | tr '.:' '--')" "$host" "$port"
  done
}

# render_sections <quorums-tsv> — one frontend/backend pair per quorum;
# the bind port is the one in the quorum's status.endpoint, the backends are
# its status.endpoints (per-member host:port).
render_sections() {
  local quorums="$1" section port endpoints
  while IFS=$'\t' read -r section port endpoints; do
    [ -n "$section" ] || continue
    printf 'frontend vip_%s\n  bind :%s\n  default_backend members_%s\n\n' \
      "$section" "$port" "$section"
    printf 'backend members_%s\n  balance roundrobin\n  option tcp-check\n' "$section"
    # shellcheck disable=SC2086 # endpoints is a space-separated list
    render_backends $endpoints
    printf '\n'
  done <<< "$quorums"
}

# render_cfg <sections-text> — haproxy.cfg text from the template
render_cfg() {
  awk -v sections="$1" \
    '{ if ($0 == "__SECTIONS__") printf "%s", sections; else print }' \
    "$ROOT/harness/vip/haproxy.cfg.tpl"
}

# render_configmap <sections-text> — the ConfigMap carrying the rendered
# config (haproxy.cfg.tpl is the template; this embeds the result,
# indented, into the ConfigMap template)
render_configmap() {
  local cfg
  cfg="$(render_cfg "$1")"
  sed -e "s/__VIP_NAME__/$VIP_NAME/g" \
      -e "s/__VIP_CONFIGMAP__/$VIP_CONFIGMAP/g" \
      -e "s/__VIP_NAMESPACE__/$VIP_NAMESPACE/g" \
      "$ROOT/harness/vip/configmap.yaml.tpl" \
    | awk -v cfg="$cfg" '
        { if ($0 == "__HAPROXY_CFG__") {
            n = split(cfg, lines, "\n")
            for (i = 1; i <= n; i++)
              if (lines[i] == "") print ""
              else print "    " lines[i]
          } else print
        }'
}

# render_deployment — the shared VIP deployment with the fleet names
render_deployment() {
  sed -e "s/__VIP_NAME__/$VIP_NAME/g" \
      -e "s/__VIP_CONFIGMAP__/$VIP_CONFIGMAP/g" \
      -e "s/__VIP_NAMESPACE__/$VIP_NAMESPACE/g" \
      "$ROOT/harness/vip/deployment.yaml"
}

# vip_haproxy_pid — the running HAProxy master's pid, from inside the
# VIP pod ("" when the pod or pidfile is not there yet).
vip_haproxy_pid() {
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" exec "deployment/$VIP_NAME" -- \
    cat /tmp/haproxy.pid 2>/dev/null || true
}

# config_in_pod — the haproxy.cfg the VIP container currently has mounted
config_in_pod() {
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" exec "deployment/$VIP_NAME" -- \
    cat /etc/haproxy/haproxy.cfg 2>/dev/null
}

# config_matches <quorums-tsv> — does the pod's mounted config already
# carry every quorum's frontend and bind port?
config_matches() {
  local quorums="$1" cfg section port endpoints ok=1
  cfg="$(config_in_pod)" || return 1
  [ -n "$cfg" ] || return 1
  while IFS=$'\t' read -r section port endpoints; do
    [ -n "$section" ] || continue
    printf '%s\n' "$cfg" | grep -qx "frontend vip_$section" || ok=0
    printf '%s\n' "$cfg" | grep -qx "  bind :$port" || ok=0
  done <<< "$quorums"
  [ "$ok" -eq 1 ]
}

# tcp_open <host> <port> — one TCP connect, the same check an L4 LB does
tcp_open() { timeout 2 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# ports_of <quorums-tsv> — comma-separated listener ports, for logs
ports_of() { printf '%s\n' "$1" | cut -f2 | grep -v '^$' | paste -sd, - || true; }

# vip_assert_frontends <quorums-tsv> <old-pid> <matched-before> —
# prove the applied config became the serving one, not a silent stale
# process: (1) the new config reached the pod's mounted file, (2) a reload
# happened when the config changed, (3) every quorum's frontend answers
# TCP within 10s.
vip_assert_frontends() {
  local quorums="$1" old_pid="$2" matched_before="$3"
  local deadline host pending section port endpoints

  deadline=$(( $(date +%s) + VIP_CONFIG_TIMEOUT ))
  until config_matches "$quorums"; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "ERROR: new HAProxy config did not reach the pod within ${VIP_CONFIG_TIMEOUT}s"
      return 1
    fi
    sleep 2
  done

  if [ "$matched_before" != 1 ] && [ -n "$old_pid" ]; then
    deadline=$(( $(date +%s) + 15 ))
    until [ "$(vip_haproxy_pid)" != "$old_pid" ]; do
      if [ "$(date +%s)" -ge "$deadline" ]; then
        log "ERROR: HAProxy did not reload (master pid $old_pid unchanged); the old config may still be serving"
        return 1
      fi
      sleep 1
    done
  fi

  host="$(vip_host)"
  deadline=$(( $(date +%s) + 10 ))
  while :; do
    pending=0
    while IFS=$'\t' read -r section port endpoints; do
      [ -n "$port" ] || continue
      tcp_open "$host" "$port" || pending=1
    done <<< "$quorums"
    [ "$pending" -eq 0 ] && return 0
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "ERROR: VIP frontend(s) did not answer TCP within 10s of the config landing"
      return 1
    fi
    sleep 1
  done
}

# prune_legacy_vip — remove the pre-fleet per-quorum VIP objects (one
# deployment named <quorum>-vip). A leftover hostNetwork pod would fight
# the shared listeners for the same ports; the fleet VIP replaces it.
prune_legacy_vip() {
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" delete deployment "${QUORUM_NAME}-vip" \
    --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" delete configmap "${QUORUM_NAME}-vip-haproxy" \
    --ignore-not-found >/dev/null 2>&1 || true
}

vip_up() { # bring up the shared VIP with every live quorum's section
  local quorums sections rendered matched_before=0 old_pid
  prune_legacy_vip
  quorums="$(current_quorums)"
  sections="$(render_sections "$quorums")"
  rendered="$(render_configmap "$sections")"
  config_matches "$quorums" && matched_before=1
  old_pid="$(vip_haproxy_pid)"
  printf '%s\n' "$rendered" | kubectl --context "$MGMT" apply -f - >/dev/null
  render_deployment | kubectl --context "$MGMT" apply -f - >/dev/null
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" rollout status "deployment/$VIP_NAME" \
    --timeout=180s >/dev/null
  if ! vip_assert_frontends "$quorums" "$old_pid" "$matched_before"; then
    fail "VIP did not converge after apply"
  fi
  printf '%s\n' "$rendered" > "$VIP_STATE"
  log "VIP listening on $(vip_host) ports: $(ports_of "$quorums")"
}

vip_apply() { # retarget every quorum's section from live status
  local quorums sections rendered matched_before=0 old_pid
  quorums="$(current_quorums)"
  sections="$(render_sections "$quorums")"
  rendered="$(render_configmap "$sections")"
  if [ -f "$VIP_STATE" ] && [ "$rendered" = "$(cat "$VIP_STATE")" ]; then return 0; fi
  config_matches "$quorums" && matched_before=1
  old_pid="$(vip_haproxy_pid)"
  printf '%s\n' "$rendered" | kubectl --context "$MGMT" apply -f - >/dev/null
  if ! kubectl --context "$MGMT" -n "$VIP_NAMESPACE" get "deployment/$VIP_NAME" >/dev/null 2>&1; then
    render_deployment | kubectl --context "$MGMT" apply -f - >/dev/null
    kubectl --context "$MGMT" -n "$VIP_NAMESPACE" rollout status "deployment/$VIP_NAME" \
      --timeout=180s >/dev/null
  fi
  if ! vip_assert_frontends "$quorums" "$old_pid" "$matched_before"; then
    log "VIP apply did not converge; retrying next cycle"
    return 1
  fi
  printf '%s\n' "$rendered" > "$VIP_STATE"
  log "VIP retargeted: ports $(ports_of "$quorums")"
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
  log "watching every quorum's status.endpoints for retargets (every 3s)"
  while true; do
    vip_apply || true
    sleep 3
  done
}

vip_down() { # stop the watch loop and remove the shared VIP objects
  vip_watch_stop
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" delete deployment "$VIP_NAME" \
    --ignore-not-found >/dev/null
  kubectl --context "$MGMT" -n "$VIP_NAMESPACE" delete configmap "$VIP_CONFIGMAP" \
    --ignore-not-found >/dev/null
  rm -f "$VIP_STATE"
  log "shared VIP removed"
}

vip_status() { # report deployment, every quorum's section, watch loop
  local quorums ready
  quorums="$(current_quorums)"
  echo "VIP: $(vip_host) (shared, namespace $VIP_NAMESPACE)"
  ready="$(kubectl --context "$MGMT" -n "$VIP_NAMESPACE" get deployment "$VIP_NAME" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  if [ "$ready" = "1" ]; then
    echo "deployment/$VIP_NAME: ready"
  else
    echo "deployment/$VIP_NAME: NOT ready (readyReplicas='${ready:-0}')"
  fi
  if [ -n "$quorums" ]; then
    echo "quorums:"
    printf '%s\n' "$quorums" | while IFS=$'\t' read -r section port endpoints; do
      echo "  $section -> :$port (backends: ${endpoints// /,})"
    done
  else
    echo "quorums: none (no EtcdCluster has published status.endpoints yet?)"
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

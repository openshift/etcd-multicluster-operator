#!/bin/sh
# Failover prober (runs INSIDE a client pod; POSIX sh + curl + date).
# Usage: prober.sh <endpoint-url> <duration-s> <interval-ms>
#
# Sequential PUTs to /v3/kv/put through the given endpoint (the NLB VIP),
# one fresh TLS connection each (curl is re-exec'd), so every sample asks
# the NLB for a target — the question is "how long does a NEW consumer
# connection fail after a member dies", which is the NLB health-check
# floor, not client-side reconnect logic. One line per attempt:
#   <epoch_ms> <ok|fail> <http_code> <total_ms> <member_id|->
# The member_id in the response header names the etcd member that served
# the request (via the target the NLB picked), so the output also shows
# when traffic stops reaching the dead member.
set -u
ep="$1"; dur="$2"; ival_ms="$3"
set -- --cacert /certs/ca.crt --cert /certs/tls.crt --key /certs/tls.key
key=$(printf /eqo/nlb-failover | base64)
end=$(( $(date +%s) + dur ))
n=0
while [ "$(date +%s)" -lt "$end" ]; do
  n=$((n + 1))
  val=$(printf "%s" "$n" | base64)
  t0=$(date +%s%3N)
  out=$(curl -s "$@" --connect-timeout 2 --max-time 3 -w '\n%{http_code}' \
        -X POST -d "{\"key\":\"$key\",\"value\":\"$val\"}" "$ep/v3/kv/put" 2>/dev/null)
  t1=$(date +%s%3N)
  # Guarded captures (ADR-0023): a failed request yields empty fields,
  # never a dead prober.
  code=$(printf '%s' "$out" | tail -n 1 || true)
  mid=$(printf '%s' "$out" | sed -n 's/.*"member_id":"\([0-9]*\)".*/\1/p' | head -n 1 || true)
  if [ "$code" = 200 ]; then st=ok; else st=fail; fi
  echo "$t0 $st ${code:-000} $((t1 - t0)) ${mid:--}"
  # pace to the interval (sleep takes fractional seconds in coreutils)
  left=$(( ival_ms - (t1 - t0) ))
  if [ "$left" -gt 0 ]; then sleep "$(awk -v m="$left" 'BEGIN{printf "%.3f", m/1000}')"; fi
done

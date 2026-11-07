#!/usr/bin/env bash
# Continuous writer for the update-availability suite (M5): puts a
# monotonically increasing counter every 500ms with per-op retries; a put
# that still fails after the retry budget counts as one availability
# failure. The final line reports successful writes, hard failures, and
# the last acknowledged value (the no-lost-writes oracle).
#
# usage: writer.sh <certdir> <endpoints-csv> <results-file>
set -euo pipefail
source "$(dirname "$0")/lib.sh"

[ $# -eq 3 ] || { echo "usage: $0 <certdir> <endpoints> <results-file>" >&2; exit 2; }
certdir="$1"; endpoints="$2"; results="$3"

: > "$results"
i=0
writes=0
failures=0
last_written=""
trap 'printf "done writes=%d failures=%d last=%s\n" "$writes" "$failures" "$last_written" >> "$results"; exit 0' INT TERM

while true; do
  i=$((i + 1))
  ok=0
  for _ in 1 2 3 4 5; do # retry budget ~10s
    if etcd_client "$certdir" "$endpoints" put counter "$i" >/dev/null 2>&1; then
      ok=1; break
    fi
    sleep 2
  done
  if [ "$ok" -eq 1 ]; then
    writes=$((writes + 1))
    last_written="$i"
  else
    failures=$((failures + 1))
    printf '%s write-failure counter=%d\n' "$(date -Ins)" "$i" >> "$results"
  fi
  sleep 0.5
done

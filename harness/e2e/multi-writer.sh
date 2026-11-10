#!/usr/bin/env bash
# Unique-key continuous writer for the multi-quorum suite (#5): writes
# <prefix>/<seq> every 200ms with per-op retries, so a later key count
# proves whether any acknowledged write was lost (a data gap). The final
# line reports successful writes, hard failures, and the last
# acknowledged sequence — the same no-lost-writes oracle as writer.sh,
# with unique keys to make gaps observable.
#
# usage: multi-writer.sh <certdir> <endpoints> <prefix> <results-file>
set -euo pipefail
source "$(dirname "$0")/lib.sh"

[ $# -eq 4 ] || { echo "usage: $0 <certdir> <endpoints> <prefix> <results-file>" >&2; exit 2; }
certdir="$1"; endpoints="$2"; prefix="$3"; results="$4"

: > "$results"
i=0
writes=0
failures=0
last_written=""
trap 'printf "done writes=%d failures=%d last=%s\n" "$writes" "$failures" "$last_written" >> "$results"; exit 0' INT TERM

while true; do
  i=$((i + 1))
  ok=0
  for _ in 1 2 3 4 5; do # retry budget ~5s
    if etcd_client "$certdir" "$endpoints" put "$prefix/$i" "$i" >/dev/null 2>&1; then
      ok=1; break
    fi
    sleep 1
  done
  if [ "$ok" -eq 1 ]; then
    writes=$((writes + 1))
    last_written="$i"
  else
    failures=$((failures + 1))
    printf '%s write-failure key=%s/%d\n' "$(date -Ins)" "$prefix" "$i" >> "$results"
  fi
  sleep 0.2
done

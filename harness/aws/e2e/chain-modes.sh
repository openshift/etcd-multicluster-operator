#!/usr/bin/env bash
# The AWS chain's mode rule that must hold BEFORE any live work (#15).
# Pure bash: no fleet read, no binding, no file written. Sourced by
# harness/aws/e2e/run.sh (its FIRST act, ahead of lib.sh, whose sourcing
# already reads the fleet, and ahead of the log, the exit file and the
# EXIT trap) and by scripts/sop-control/aws-verify-chain.sh (valid_mode);
# executed as `bash harness/aws/e2e/chain-modes.sh <mode words...>` by
# skills/mco-suite-run Step 2. One definition, three callers, applied to
# EVERY mode (no mode word bypasses it).
#
# Why the tuning word runs ALONE. Every other chain keeps the #39 contract:
# its EXIT trap sweeps every harness-labelled EtcdCluster in every namespace
# by name (clear_harness_quorums), and several suites run that same sweep
# themselves as their clean slate before they create anything — update.sh
# and mixed-arch.sh among them, as do launch, move, multi, pool and
# readvertise. The tuning suite (#15, ADR-0057) refuses to start beside ANY
# standing EtcdCluster and owns only what it created, by UID; any sweep in
# the same chain — a prefix suite's own clean slate, or the trap's — could
# delete exactly the pre-existing or successor objects its refusal exists to
# protect. No word is therefore safe beside it, before or after.
#
# The ONE supported tuning mode is the single word `tuning`:
#
#   tuning              the whole mode — no argument, no other word
#
# Everything else that names tuning is REFUSED here, before any live work:
# a prefix or suffix suite (`update tuning`, `mixed-arch tuning`, `verify
# tuning`, `tuning update`), a composite mode or flag beside it (`smoke
# tuning`, `merge-batch tuning`, `--help tuning`), tuning twice, and any
# argumentized form (`tuning:<arg>`, `tuning <arg>`). Run any other suite as
# its own chain, before or after. Modes that never name tuning (smoke,
# merge-batch, `update verify`, every other suite list) are left to the
# runner's own validation, unchanged.

# chain_mode_ok <word...> — exit 0 iff the word list does not name tuning,
# or is exactly the single word `tuning`; the reason is printed on stderr
# otherwise.
chain_mode_ok() {
  local w named=0
  for w in "$@"; do
    case "$w" in *tuning*) named=1 ;; esac
  done
  if [ "$named" -eq 0 ]; then return 0; fi
  if [ "$#" -eq 1 ] && [ "$1" = tuning ]; then return 0; fi
  printf 'chain mode: tuning runs alone — the mode must be exactly the single word "tuning", with no argument and no other word, flag or mode before or after it (got: %s); run any other suite as its own chain\n' "$*" >&2
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  chain_mode_ok "$@"
  exit "$?"
fi

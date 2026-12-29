#!/usr/bin/env bash
# Offline regression tests for the creation-canary gates (#15):
# harness/canary-verdict.sh, the bottom_read/bottom_canary_gate pair in
# BOTH harness/e2e/update.sh (kind) and harness/aws/e2e/update.sh (EKS),
# and the create path of harness/e2e/create.sh (kind; the EKS chain has no
# create suite — its quorums are created and gated by aws/e2e/update.sh).
#
# The create path is driven as shipped: whatever create.sh runs between
# its per-member loop and its spec.etcdVersion assertion (today the
# create_canary_gate call), with any create_read/create_canary_gate
# definitions it ships. The stub also answers the three jsonpath reads the
# former one-shot assertions made, so the same cases replayed against that
# code show the race: Measuring-then-Verified fails its ImageVerified row
# on the Measuring sample, and a stale verdict passes.
#
# The gate functions are extracted VERBATIM from the shipped suites (the
# tuning-safety-test technique), so the code that runs live is the code
# tested — including the AWS lib's kc(), so the captured call is the real
# kubectl argv the EKS suite would send. kubectl is a stub that serves a
# scripted sequence of EtcdCluster objects — one per read, the last one
# repeating forever — with read-error and NotFound injection; every call
# is logged so a case can prove the gate made no write and sent the live
# GET to the management cluster. The stub REFUSES any GET without a
# positive --request-timeout=<N>s and records "<clock> <N>" per read. The
# clock is fake: it advances when the observer sleeps and, for a read
# scripted with a duration, WHILE the read runs — a duration past the
# bound times the request out at the bound (as kubectl would) unless it is
# marked overrun (a client that returns late anyway). A permanent pending
# runs out its budget instantly and deterministically. Each case ends the
# driver with an ADVANCED marker standing in for A1: a stop must never
# reach it.
#
# Fixtures carry no site values: the repository is registry.example.invalid
# and the digests are letters only (the portability gate rejects 12-digit
# runs). Bash + jq only, no clusters.
#
# Run: bash harness/update-canary-wait-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT/harness/canary-verdict.sh"
KIND_SUITE="$ROOT/harness/e2e/update.sh"
AWS_SUITE="$ROOT/harness/aws/e2e/update.sh"
AWS_LIB="$ROOT/harness/aws/e2e/lib.sh"
CREATE_SUITE="$ROOT/harness/e2e/create.sh"
for f in "$HELPER" "$KIND_SUITE" "$AWS_SUITE" "$AWS_LIB" "$CREATE_SUITE"; do
  [ -f "$f" ] || { printf 'update-canary-wait-test: %s missing\n' "$f" >&2; exit 1; }
done
command -v jq >/dev/null 2>&1 || { printf 'update-canary-wait-test: jq is required\n' >&2; exit 1; }

pass=0; failed=0
ok()  { pass=$((pass + 1)); }
bad() { failed=$((failed + 1)); printf 'update-canary-wait-test: FAIL %s\n' "$1" >&2; }
check() { # check <label> <command...>
  local label="$1"; shift
  if "$@"; then ok; else bad "$label"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- fixtures ------------------------------------------------------------------
letters() { local s=""; while [ "${#s}" -lt 64 ]; do s+="$1"; done; printf '%s' "$s"; }
REPO="registry.example.invalid/etcd-operand"
DIGEST_A="sha256:$(letters a)"
DIGEST_B="sha256:$(letters b)"
IMG_A="$REPO@$DIGEST_A"
IMG_B="$REPO@$DIGEST_B"
VER="3.5.99"
VER_OTHER="3.6.99"
UID_OK="uid-fixture-created-by-this-run"
UID_OTHER="uid-fixture-recreated-elsewhere"

# obj <uid> <generation> <spec-image> <condition> <measured-image> <measured-version>
#   <condition>: none | STATUS/REASON/OBSERVED-GENERATION (empty = field absent)
#   <measured-*>: "-" = field absent
# Every object also carries memberStatuses whose serverVersion is the
# EXPECTED version: the pod-stamp evidence the gate must never accept in
# place of the canary's measurement.
obj() {
  jq -cn --arg uid "$1" --argjson gen "$2" --arg img "$3" --arg cond "$4" \
    --arg mimg "$5" --arg mver "$6" --arg stamp "$VER" '
    ( if $cond == "none" then []
      else ($cond | split("/")) as $p
        | [ {type: "ImageVerified", status: $p[0], reason: $p[1]}
            + (if ($p[2] // "") == "" then {} else {observedGeneration: ($p[2] | tonumber)} end) ]
      end ) as $iv
    | ( if $mimg == "-" then {}
        else {measuredImage: ({image: $mimg} + (if $mver == "-" then {} else {etcdVersion: $mver} end))}
        end ) as $m
    | { apiVersion: "etcd-multicluster.managed.openshift.io/v1alpha1",
        kind: "EtcdCluster",
        metadata: {name: "fixture", uid: $uid, generation: $gen},
        spec: {image: $img, members: 3},
        status: ({ appliedImage: $img,
                   conditions: ([{type: "QuorumHealthy", status: "True", reason: "Healthy",
                                  observedGeneration: $gen}] + $iv),
                   memberStatuses: [{name: "fixture-dp1-a", serverVersion: $stamp},
                                    {name: "fixture-dp2-a", serverVersion: $stamp},
                                    {name: "fixture-dp3-a", serverVersion: $stamp}] } + $m) }'
}
ABSENT="$(obj "$UID_OK" 1 "$IMG_A" none - -)"
MEASURING="$(obj "$UID_OK" 1 "$IMG_A" Unknown/Measuring/1 - -)"
MEASURING_MATCHED="$(obj "$UID_OK" 1 "$IMG_A" Unknown/Measuring/1 "$IMG_A" "$VER")"
VERIFIED="$(obj "$UID_OK" 1 "$IMG_A" True/Verified/1 "$IMG_A" "$VER")"
# Present but stale or malformed conditions (never a pass), and the genuine
# in-flight shape without observedGeneration (still pending).
STALE_UNKNOWN="$(obj "$UID_OK" 1 "$IMG_A" Unknown/Measuring/0 - -)"
FUTURE_UNKNOWN="$(obj "$UID_OK" 1 "$IMG_A" Unknown/Measuring/2 - -)"
UNKNOWN_NO_OG="$(obj "$UID_OK" 1 "$IMG_A" Unknown/Measuring/ - -)"
MALFORMED_OG="$(jq -c '.status.conditions[-1].observedGeneration = "one"' <<< "$MEASURING")"
STATUSLESS="$(jq -c 'del(.status.conditions[-1].status)' <<< "$MEASURING")"

# --- extract the shipped gate functions ------------------------------------------
extract() { # extract <suite> <fn> <out> — fails closed if the function moved
  if ! grep -q "^$2() {" "$1"; then
    printf 'update-canary-wait-test: %s() not found in %s\n' "$2" "$1" >&2
    exit 1
  fi
  sed -n "/^$2() {/,/^}/p" "$1" >> "$3"
}
extract_line() { # extract_line <file> <fn> <out> — a one-line function definition
  if ! grep -qE "^$2\(\) \{.*\}$" "$1"; then
    printf 'update-canary-wait-test: one-line %s() not found in %s\n' "$2" "$1" >&2
    exit 1
  fi
  grep -m1 -E "^$2\(\) \{.*\}$" "$1" >> "$3"
}
: > "$WORK/fns-kind.sh"
: > "$WORK/fns-aws.sh"
extract_line "$AWS_LIB" kc "$WORK/fns-aws.sh"
for fn in bottom_read bottom_canary_gate; do
  extract "$KIND_SUITE" "$fn" "$WORK/fns-kind.sh"
  extract "$AWS_SUITE" "$fn" "$WORK/fns-aws.sh"
done
# The create path: the gate functions when create.sh ships them (a missing
# one is a FAIL in the static wiring below, not an abort, so the same cases
# also replay against a create.sh without a gate), and the section create.sh
# runs where it asserts the measurement — from the line after its first
# `done <<< "$PLACEMENT"` up to its spec.etcdVersion assertion. The section
# must exist and must reach ImageVerified, or the test stops.
: > "$WORK/fns-create.sh"
for fn in create_read create_canary_gate; do
  if grep -q "^$fn() {" "$CREATE_SUITE"; then
    sed -n "/^$fn() {/,/^}/p" "$CREATE_SUITE" >> "$WORK/fns-create.sh"
  fi
done
awk 'f && /^assert "no spec\.etcdVersion is set/ { exit }
     f { print }
     /^done <<< "\$PLACEMENT"$/ { f = 1 }' "$CREATE_SUITE" > "$WORK/section-create.sh"
if ! grep -qE 'create_canary_gate|ImageVerified' "$WORK/section-create.sh"; then
  printf 'update-canary-wait-test: the creation-canary section not found in %s\n' "$CREATE_SUITE" >&2
  exit 1
fi

# --- the per-driver preamble: stubs, fake clock, suite globals ---------------------
cat > "$WORK/stubs.sh" <<'STUBS'
log()  { printf '[log] %s\n' "$*" >&2; }
fail() { printf 'FAILED: %s\n' "$*" >&2; exit 1; }
E2E_FAILURES=0
assert() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then printf 'PASS  %s\n' "$desc"
  else printf 'FAIL  %s\n' "$desc"; E2E_FAILURES=$((E2E_FAILURES + 1)); fi
}
dump_artifacts() { printf 'DUMP artifacts\n' >> "$CUR/calls"; }
dump_state()     { printf 'DUMP state\n' >> "$CUR/calls"; }
# _fake_get <request-timeout> — one scripted object per read (file-backed:
# the reader runs in a command substitution); past the end of the script
# the last entry repeats. The GET must be bounded: anything but a positive
# whole-second "<N>s" is logged as UNBOUNDED and fails without serving.
# seq/<n>.delay ("<seconds> [overrun]") is the read's duration on the fake
# clock: past the bound the request times out AT the bound, unless overrun.
_fake_get() {
  local t="$1" n count f d=0 mode="" now
  case "$t" in
    [1-9]*s) t="${t%s}" ;;
    *) t="" ;;
  esac
  case "$t" in
    ""|*[!0-9]*)
      printf 'UNBOUNDED get\n' >> "$CUR/calls"
      printf 'error: the fake refuses a GET without a positive request timeout\n' >&2
      return 98 ;;
  esac
  now="$(cat "$CUR/clock")"
  printf '%s %s\n' "$now" "$t" >> "$CUR/timeouts"
  n=$(( $(cat "$CUR/reads") + 1 ))
  printf '%s\n' "$n" > "$CUR/reads"
  count="$(cat "$CUR/count")"
  [ "$n" -le "$count" ] || n="$count"
  f="$CUR/seq/$n"
  if [ -f "$f.delay" ]; then
    read -r d mode < "$f.delay" || true
  fi
  if [ "$d" -gt "$t" ] && [ "$mode" != overrun ]; then
    printf '%s\n' $((now + t)) > "$CUR/clock"
    printf 'Unable to connect to the server: context deadline exceeded\n' >&2
    return 1
  fi
  printf '%s\n' $((now + d)) > "$CUR/clock"
  case "$(cat "$f")" in
    @ERR) printf 'Unable to connect to the server: i/o timeout\n' >&2; return 1 ;;
    @NOTFOUND) printf 'Error from server (NotFound): etcdclusters "fixture" not found\n' >&2; return 1 ;;
    *) cat "$f" ;;
  esac
}
# kubectl — the only binary stand-in. The AWS suite reaches it through the
# lib's real kc(), so the logged argv carries its kubeconfig and context.
kubectl() {
  printf 'kubectl %s\n' "$*" >> "$CUR/calls"
  case " $* " in *" get etcdcluster "*" -o json "*) ;; *) return 99 ;; esac
  local a t=""
  for a in "$@"; do
    case "$a" in --request-timeout=*) t="${a#--request-timeout=}" ;; esac
  done
  _fake_get "$t"
}
# The fake clock: time moves when the observer sleeps (each pause logged)
# and while a scripted slow read runs.
_cw_now()   { cat "$CUR/clock"; }
_cw_sleep() {
  printf '%s\n' "$1" >> "$CUR/sleeps"
  printf '%s\n' $(( $(cat "$CUR/clock") + $1 )) > "$CUR/clock"
}
STUBS

BUDGET=20 # a test budget: 10 reads at 2 s per poll (the last bounded by 2 s), then the bound fires
START=1000 # the fake clock's start; the deadline is START + the case's budget
{
  printf 'MGMT=kind-mgmt\nQUORUM_NAMESPACE=etcd-multicluster\nQUORUM_NAME=fixture\n'
  printf 'CANARY_VERDICT_BUDGET=%s\nBOTTOM_UID=%q\nBOTTOM_GEN=1\n' "$BUDGET" "$UID_OK"
  printf 'ETCD_IMAGE_V0=%q\nETCD_VERSION_V0=%q\n' "$IMG_A" "$VER"
} > "$WORK/globals-kind.sh"
{
  printf 'NAME=eqo-update\nQUORUM_NAMESPACE=etcd-multicluster\n'
  printf 'KCFG=/nonexistent/fixture-kubeconfig\nFLEET=fixturefleet\n'
  printf 'CANARY_VERDICT_BUDGET=%s\nBOTTOM_UID=%q\nBOTTOM_GEN=1\n' "$BUDGET" "$UID_OK"
  printf 'IMG_V0=%q\nETCD_VERSION_V0=%q\n' "$IMG_A" "$VER"
} > "$WORK/globals-aws.sh"
{
  printf 'MGMT=kind-mgmt\nQUORUM_NAMESPACE=etcd-multicluster\nQUORUM_NAME=fixture\n'
  printf 'CANARY_VERDICT_BUDGET=%s\nCREATE_UID=%q\nCREATE_GEN=1\n' "$BUDGET" "$UID_OK"
  printf 'ETCD_IMAGE_V0=%q\nETCD_VERSION_V0=%q\n' "$IMG_A" "$VER"
} > "$WORK/globals-create.sh"

# The create path's kubectl: the same scripted sequence, plus the three
# jsonpath reads create.sh's former one-shot assertions made (each one read
# of the sequence, served even unbounded so the race stays observable, but
# logged UNBOUNDED). Exported, because those assertions read in `bash -c`.
cat > "$WORK/stubs-create.sh" <<'STUBS'
_fake_jsonpath() {
  local t="$1" jp="$2" q n count f
  case "$t" in [1-9]*s) ;; *) printf 'UNBOUNDED get\n' >> "$CUR/calls" ;; esac
  case "$jp" in
    '{.status.conditions[?(@.type=="ImageVerified")].status}/{.status.conditions[?(@.type=="ImageVerified")].reason}')
      q='([.status.conditions[]? | select(.type == "ImageVerified")][0] // {}) | "\(.status // "")/\(.reason // "")"' ;;
    '{.status.measuredImage.image}') q='.status.measuredImage.image // ""' ;;
    '{.status.measuredImage.etcdVersion}') q='.status.measuredImage.etcdVersion // ""' ;;
    *) return 99 ;;
  esac
  n=$(( $(cat "$CUR/reads") + 1 ))
  printf '%s\n' "$n" > "$CUR/reads"
  count="$(cat "$CUR/count")"
  [ "$n" -le "$count" ] || n="$count"
  f="$CUR/seq/$n"
  case "$(cat "$f")" in
    @ERR) printf 'Unable to connect to the server: i/o timeout\n' >&2; return 1 ;;
    @NOTFOUND) printf 'Error from server (NotFound): etcdclusters "fixture" not found\n' >&2; return 1 ;;
  esac
  jq -r "$q" "$f"
}
kubectl() {
  printf 'kubectl %s\n' "$*" >> "$CUR/calls"
  local a t="" jp=""
  for a in "$@"; do
    case "$a" in
      --request-timeout=*) t="${a#--request-timeout=}" ;;
      jsonpath=*) jp="${a#jsonpath=}" ;;
    esac
  done
  case " $* " in
    *" get etcdcluster "*" -o json "*) _fake_get "$t" ;;
    *" get etcdcluster "*" -o jsonpath="*) _fake_jsonpath "$t" "$jp" ;;
    *) return 99 ;;
  esac
}
export CUR
export -f kubectl _fake_get _fake_jsonpath
STUBS

# want_get <suite> <timeout-s> — the live GET's exact argv as the stub logs
# it: the management cluster, bounded by <timeout-s>.
want_get() {
  case "$1" in
    kind|create) printf 'kubectl --context kind-mgmt --request-timeout=%ss -n etcd-multicluster get etcdcluster fixture -o json' "$2" ;;
    aws)  printf 'kubectl --kubeconfig /nonexistent/fixture-kubeconfig --context fixturefleet-mgmt --request-timeout=%ss -n etcd-multicluster get etcdcluster eqo-update -o json' "$2" ;;
  esac
}

# --- case machinery -------------------------------------------------------------------
SUITE=""; CASE=""; CUR=""; COUNT=0; RC=0; OUT=""; INJECT=""; CASE_BUDGET="$BUDGET"
new_case() { # new_case <suite> <name>
  SUITE="$1"; CASE="$2"; CUR="$WORK/cases/$1-$2"; COUNT=0; INJECT=""; CASE_BUDGET="$BUDGET"
  mkdir -p "$CUR/seq"
  printf '0\n' > "$CUR/reads"
  printf '0\n' > "$CUR/count"
  printf '%s\n' "$START" > "$CUR/clock"
  : > "$CUR/calls"
  : > "$CUR/timeouts"
  : > "$CUR/sleeps"
}
add() { # add <object-or-@ERR/@NOTFOUND> — the next read's response
  COUNT=$((COUNT + 1))
  printf '%s' "$1" > "$CUR/seq/$COUNT"
  printf '%s\n' "$COUNT" > "$CUR/count"
}
add_slow() { # add_slow <seconds> <honour|overrun> <object> — a read that takes <seconds> on the fake clock
  add "$3"
  printf '%s %s\n' "$1" "$2" > "$CUR/seq/$COUNT.delay"
}
# run_gate [budget] — the shipped gate (budget overridable; $INJECT is
# appended after the extracted functions for fault injection), then the A1
# stand-in, then the checks every gate run owes.
run_gate() {
  CASE_BUDGET="${1:-$BUDGET}"
  {
    printf 'set -euo pipefail\nCUR=%q\nTMPDIR=%q\n' "$CUR" "$CUR"
    printf 'source %q\n' "$HELPER"
    cat "$WORK/stubs.sh" "$WORK/globals-$SUITE.sh" "$WORK/fns-$SUITE.sh"
    printf 'CANARY_VERDICT_BUDGET=%q\n%s\n' "$CASE_BUDGET" "$INJECT"
    printf 'bottom_canary_gate\necho ADVANCED-TO-A1\n'
  } > "$CUR/driver.sh"
  OUT="$(bash "$CUR/driver.sh" 2>&1)"
  RC=$?
  check "[$SUITE] $CASE: every read is bounded by exactly the whole seconds left, all positive" bounded
  check "[$SUITE] $CASE: every call is the live GET to the management cluster" live_gets
  check "[$SUITE] $CASE: every pause is 1-2 s and capped by the time left" sleeps_capped
  check "[$SUITE] $CASE: read-only" read_only
  check "[$SUITE] $CASE: no repository host in the output" nonsecret
}
reads() { cat "$CUR/reads"; }
clock() { cat "$CUR/clock"; }
timeouts_are() { [ "$(cat "$CUR/timeouts")" = "$(printf '%s\n' "$@")" ]; }
sleeps_are() { [ "$(cat "$CUR/sleeps")" = "$(printf '%s\n' "$@")" ]; }
bounded() { # no unbounded GET; each recorded bound is positive and equals deadline - clock at the read
  local now t deadline=$((START + CASE_BUDGET)) n=0
  ! grep -q '^UNBOUNDED' "$CUR/calls" || return 1
  while read -r now t; do
    n=$((n + 1))
    [ "$t" -gt 0 ] && [ "$t" -eq $((deadline - now)) ] || return 1
  done < "$CUR/timeouts"
  [ "$n" -eq "$(reads)" ]
}
live_gets() { # the logged calls are exactly the suite's live GET, one per recorded bound
  local now t want="" got
  while read -r now t; do
    want+="$(want_get "$SUITE" "$t")"$'\n'
  done < "$CUR/timeouts"
  got="$(grep -v '^DUMP' "$CUR/calls" || true)"
  [ "$got" = "${want%$'\n'}" ]
}
sleeps_capped() { # each pause 1..2 s, and pauses never carry the clock past the deadline
  local s total=0
  while read -r s; do
    [ "$s" -ge 1 ] && [ "$s" -le 2 ] || return 1
    total=$((total + s))
  done < "$CUR/sleeps"
  [ "$total" -le "$CASE_BUDGET" ]
}
rows() { grep -c "^$1  \[bottom\]" <<< "$OUT" || true; }
advanced() { [ "$RC" -eq 0 ] && grep -q '^ADVANCED-TO-A1$' <<< "$OUT"; }
stopped() { # stopped <diag-substring> — stopped closed, with the diagnostic and both assertion rows
  [ "$RC" -ne 0 ] && ! grep -q 'ADVANCED-TO-A1' <<< "$OUT" &&
    grep -qF 'stopping before the first spec mutation (A1)' <<< "$OUT" &&
    grep -qF -- "$1" <<< "$OUT" &&
    [ $(( $(rows PASS) + $(rows FAIL) )) -eq 2 ] && grep -q '^DUMP' "$CUR/calls"
}
read_only() { # every stub call was the one EtcdCluster read (no write, no other object)
  ! grep -v '^DUMP' "$CUR/calls" | grep -vqE '^(kubectl|kc) .* get etcdcluster [^ ]+ -o json$'
}
nonsecret() { ! grep -qF 'registry.example.invalid' <<< "$OUT"; }

for S in kind aws; do
  # Eventual success: absent -> Unknown/Measuring -> measured-but-pending ->
  # True/Verified. Converges within the bound, both assertions PASS on the
  # final read, the suite advances.
  new_case "$S" eventual-success
  add "$ABSENT"; add "$MEASURING"; add "$MEASURING_MATCHED"; add "$VERIFIED"
  run_gate
  check "[$S] eventual success advances to A1" advanced
  check "[$S] eventual success took exactly 4 reads (got $(reads))" test "$(reads)" = 4
  check "[$S] eventual success: both assertions PASS, none FAIL" test "$(rows PASS)/$(rows FAIL)" = 2/0
  check "[$S] eventual success: read-only" read_only
  check "[$S] eventual success: no repository host in the output" nonsecret
  check "[$S] eventual success: each GET bounded by the time left (20, 18, 16, 14 s)" \
    timeouts_are "1000 20" "1002 18" "1004 16" "1006 14"
  check "[$S] eventual success: the first call is the bounded live GET to the management cluster" \
    test "$(head -n1 "$CUR/calls")" = "$(want_get "$S" 20)"

  new_case "$S" immediate-success
  add "$VERIFIED"
  run_gate
  check "[$S] an already-verified fixture advances after one read" \
    bash -c '[ "$1" = 1 ] && [ "$2" = 2/0 ]' _ "$(reads)" "$(rows PASS)/$(rows FAIL)"
  check "[$S] immediate success advances" advanced

  # Permanent Unknown/Measuring — the observed failure shape, with every
  # member's pod stamp at the expected version: never advances, the bound
  # holds (10 reads at 2 s inside a 20 s budget: no read starts at the
  # deadline, where no positive bound is left), the diagnostic names it.
  new_case "$S" permanent-unknown
  add "$ABSENT"; add "$MEASURING"
  run_gate
  check "[$S] permanent Unknown/Measuring does NOT advance" stopped "timed out after ${BUDGET}s"
  check "[$S] permanent Unknown/Measuring names the pending state" \
    grep -qF 'ImageVerified=Unknown/Measuring' <<< "$OUT"
  check "[$S] permanent Unknown/Measuring honours the bound (10 reads, got $(reads))" test "$(reads)" = 10
  check "[$S] permanent Unknown/Measuring: the last read was bounded by 2 s and the clock stops AT the deadline (got $(clock))" \
    bash -c '[ "$(tail -n1 "$1")" = "1018 2" ] && [ "$2" = 1020 ]' _ "$CUR/timeouts" "$(clock)"
  check "[$S] permanent Unknown/Measuring: both assertions FAIL" test "$(rows FAIL)" = 2
  check "[$S] permanent Unknown/Measuring: read-only" read_only

  # Pod stamps never substitute: the condition never appears although every
  # memberStatuses serverVersion is the expected version.
  new_case "$S" stamps-only
  add "$ABSENT"
  run_gate
  check "[$S] matching pod stamps without a canary verdict do NOT advance" stopped "ImageVerified=absent"

  # Refusal after pending: stops at once, reason named.
  new_case "$S" refused
  add "$MEASURING"; add "$(obj "$UID_OK" 1 "$IMG_A" False/CanaryTimedOut/1 - -)"
  run_gate
  check "[$S] a refusal does NOT advance" stopped "refused"
  check "[$S] a refusal names its reason" grep -qF 'False/CanaryTimedOut' <<< "$OUT"
  check "[$S] a refusal stops at the read that saw it (2, got $(reads))" test "$(reads)" = 2

  # Wrong measurements: another digest, another etcd version — terminal
  # even while the condition still reads pending.
  new_case "$S" wrong-digest
  add "$(obj "$UID_OK" 1 "$IMG_A" True/Verified/1 "$IMG_B" "$VER")"
  run_gate
  check "[$S] True/Verified with another measured digest does NOT advance" stopped "measuredImage is another digest"
  check "[$S] the wrong-digest diagnostic names the digest, not the repository" \
    bash -c 'grep -qF "$1" <<< "$2" && ! grep -qF registry.example.invalid <<< "$2"' _ "$DIGEST_B" "$OUT"

  new_case "$S" pending-then-mismatch
  add "$MEASURING"; add "$(obj "$UID_OK" 1 "$IMG_A" Unknown/Measuring/1 "$IMG_B" "$VER")"
  run_gate
  check "[$S] a foreign measurement while pending does NOT advance" stopped "stale or foreign measurement"
  check "[$S] the mismatch stops at once (2 reads, got $(reads))" test "$(reads)" = 2

  new_case "$S" wrong-version
  add "$(obj "$UID_OK" 1 "$IMG_A" True/Verified/1 "$IMG_A" "$VER_OTHER")"
  run_gate
  check "[$S] True/Verified at another etcd version does NOT advance" stopped "another etcd version"

  new_case "$S" verified-without-measurement
  add "$(obj "$UID_OK" 1 "$IMG_A" True/Verified/1 - -)"
  run_gate
  check "[$S] True/Verified without measuredImage on the same read does NOT advance" stopped "without the matching measuredImage"

  new_case "$S" version-without-image
  add "$(obj "$UID_OK" 1 "$IMG_A" Unknown/Measuring/1 - -)"
  jq -c '.status.measuredImage = {etcdVersion: "'"$VER"'"}' "$CUR/seq/1" > "$CUR/seq/1.tmp" && mv "$CUR/seq/1.tmp" "$CUR/seq/1"
  run_gate
  check "[$S] a measured version without an image does NOT advance" stopped "version without an image"

  # Stale verdicts: for generation 0, and with no observedGeneration at all.
  new_case "$S" stale-generation
  add "$(obj "$UID_OK" 1 "$IMG_A" True/Verified/0 "$IMG_A" "$VER")"
  run_gate
  check "[$S] True/Verified for an older generation does NOT advance" stopped "stale"

  new_case "$S" no-observed-generation
  add "$(obj "$UID_OK" 1 "$IMG_A" True/Verified/ "$IMG_A" "$VER")"
  run_gate
  check "[$S] True/Verified without observedGeneration does NOT advance" stopped "observedGeneration=none"

  new_case "$S" other-true-reason
  add "$(obj "$UID_OK" 1 "$IMG_A" True/Cached/1 "$IMG_A" "$VER")"
  run_gate
  check "[$S] True with a reason other than Verified does NOT advance" stopped "without reason Verified"

  # Identity: a replaced object (another UID), a moved generation, a moved
  # spec.image, a vanished object — each terminal, even when its status
  # would otherwise verify.
  new_case "$S" replaced
  add "$MEASURING"; add "$(obj "$UID_OTHER" 1 "$IMG_A" True/Verified/1 "$IMG_A" "$VER")"
  run_gate
  check "[$S] a replaced fixture (another UID) does NOT advance" stopped "replaced"

  new_case "$S" mutated
  add "$(obj "$UID_OK" 2 "$IMG_A" True/Verified/2 "$IMG_A" "$VER")"
  run_gate
  check "[$S] a fixture whose generation moved does NOT advance" stopped "mutated"

  new_case "$S" spec-image-moved
  add "$(obj "$UID_OK" 1 "$IMG_B" True/Verified/1 "$IMG_B" "$VER")"
  run_gate
  check "[$S] a fixture whose spec.image is not the expected digest does NOT advance" stopped "spec.image is not the expected digest"

  new_case "$S" not-found
  add "$MEASURING"; add "@NOTFOUND"
  run_gate
  check "[$S] a vanished fixture (NotFound) does NOT advance" stopped "gone (NotFound)"
  check "[$S] NotFound stops at once (2 reads, got $(reads))" test "$(reads)" = 2

  # Read failures are terminal, never retried into a pass.
  new_case "$S" read-error
  add "@ERR"; add "$VERIFIED"
  run_gate
  check "[$S] a failed read does NOT advance (even with a verified object queued behind it)" stopped "the status read failed"
  check "[$S] a failed read is not retried (1 read, got $(reads))" test "$(reads)" = 1
  check "[$S] the read-error diagnostic does not echo the API error text" \
    bash -c '! grep -qF "i/o timeout" <<< "$1"' _ "$(grep 'stopping before' <<< "$OUT" || true)"

  new_case "$S" garbage
  add "not json at all"
  run_gate
  check "[$S] an unparseable read does NOT advance" stopped "no parseable EtcdCluster object"

  new_case "$S" duplicate-condition
  add "$VERIFIED"
  jq -c '.status.conditions += [.status.conditions[-1]]' "$CUR/seq/1" > "$CUR/seq/1.tmp" && mv "$CUR/seq/1.tmp" "$CUR/seq/1"
  run_gate
  check "[$S] two ImageVerified conditions on one object do NOT advance" stopped "2 ImageVerified conditions"

  # --- the deadline is strict: the clock advances WHILE the fake reads ---
  # Timing-boundary control: a Verified read that completes one second
  # before the deadline advances.
  new_case "$S" verified-before-deadline
  add_slow 19 honour "$VERIFIED"
  run_gate
  check "[$S] control: a Verified read completing 1 s before the deadline advances" advanced
  check "[$S] control: both assertions PASS (got $(rows PASS)/$(rows FAIL))" test "$(rows PASS)/$(rows FAIL)" = 2/0
  check "[$S] control: the read was bounded by the whole 20 s budget" timeouts_are "1000 20"
  check "[$S] control: the read completed at +19 s (clock $(clock))" test "$(clock)" = 1019

  # The same Verified response completing AT the deadline is discarded.
  new_case "$S" verified-at-deadline
  add_slow 20 honour "$VERIFIED"
  run_gate
  check "[$S] a Verified read completing AT the deadline does NOT advance" stopped "not before the deadline"
  check "[$S] the late read is discarded, not asserted on (both rows FAIL)" test "$(rows FAIL)" = 2

  # A Verified response returned PAST the deadline (a client that overran
  # its request timeout) is discarded.
  new_case "$S" verified-past-deadline
  add "$MEASURING"; add_slow 30 overrun "$VERIFIED"
  run_gate
  check "[$S] a Verified read returned past the deadline does NOT advance" stopped "not before the deadline"
  check "[$S] past-deadline: 2 reads, the second bounded by the 18 s left" timeouts_are "1000 20" "1002 18"
  check "[$S] past-deadline: the late read is discarded (both rows FAIL)" test "$(rows FAIL)" = 2
  check "[$S] past-deadline: the diagnostic names the bound and the completion time" \
    grep -qF 'read 2 (bounded by 18s) completed at +32s' <<< "$OUT"

  # A read slower than its bound is cut at the bound — at the deadline —
  # and is a timeout, never a pass, though Verified was queued.
  new_case "$S" slow-read-times-out
  add_slow 60 honour "$VERIFIED"
  run_gate
  check "[$S] a read slower than the time left does NOT advance" stopped "timed out after ${BUDGET}s"
  check "[$S] the slow read was cut at the deadline (clock $(clock), want 1020)" test "$(clock)" = 1020
  check "[$S] the request-timeout error text is not echoed" \
    bash -c '! grep -qF "context deadline exceeded" <<< "$1"' _ "$OUT"

  # A slow pending read shrinks the next read's bound to what is left.
  new_case "$S" slow-pending-shrinks-bound
  add_slow 7 honour "$MEASURING"; add "$VERIFIED"
  run_gate
  check "[$S] after a 7 s pending read the next GET is bounded by the 11 s left" timeouts_are "1000 20" "1009 11"
  check "[$S] a verdict inside the shrunken bound advances" advanced

  # An odd budget: the last pause is capped to the 1 s left and the run
  # ends exactly at the deadline.
  new_case "$S" odd-budget-capped-sleep
  add "$MEASURING"
  run_gate 5
  check "[$S] odd budget: permanent pending does NOT advance" stopped "timed out after 5s"
  check "[$S] odd budget: bounds 5, 3, 1 s" timeouts_are "1000 5" "1002 3" "1004 1"
  check "[$S] odd budget: pauses 2, 2, 1 s (the last capped)" sleeps_are 2 2 1
  check "[$S] odd budget: the clock ends at the deadline (got $(clock))" test "$(clock)" = 1005

  # No time, no read: a zero budget issues no GET at all (kubectl would
  # read --request-timeout=0 as unbounded) and fails closed.
  new_case "$S" zero-budget
  add "$VERIFIED"
  run_gate 0
  check "[$S] a zero budget does NOT advance" stopped "no time left for a bounded read"
  check "[$S] a zero budget makes no call (got $(reads) reads)" \
    bash -c '[ "$1" = 0 ] && ! grep -q "^kubectl" "$2"' _ "$(reads)" "$CUR/calls"

  # --- present stale or malformed conditions never pass --------------------
  new_case "$S" stale-unknown
  add "$STALE_UNKNOWN"; add "$VERIFIED"
  run_gate
  check "[$S] Unknown for an older generation does NOT advance" stopped "ImageVerified=Unknown is for another generation"
  check "[$S] stale Unknown stops at once (1 read, got $(reads))" test "$(reads)" = 1

  new_case "$S" future-unknown
  add "$FUTURE_UNKNOWN"
  run_gate
  check "[$S] Unknown for a newer generation does NOT advance" stopped "ImageVerified=Unknown is for another generation"

  new_case "$S" malformed-observed-generation
  add "$MALFORMED_OG"; add "$VERIFIED"
  run_gate
  check "[$S] a non-integer observedGeneration does NOT advance" stopped "non-integer observedGeneration"
  check "[$S] the malformed value itself is not echoed" \
    bash -c 'grep -qF "observedGeneration=non-integer" <<< "$1" && ! grep -qF "observedGeneration=one" <<< "$1"' _ "$OUT"

  new_case "$S" status-less-condition
  add "$STATUSLESS"; add "$VERIFIED"
  run_gate
  check "[$S] an ImageVerified condition without a status does NOT advance" stopped "present without a status"

  # Genuine asynchronous transitions are preserved: Unknown without
  # observedGeneration, then for the generation, then Verified.
  new_case "$S" unknown-without-generation-then-verified
  add "$UNKNOWN_NO_OG"; add "$MEASURING"; add "$VERIFIED"
  run_gate
  check "[$S] Unknown without observedGeneration stays pending and converges" advanced
  check "[$S] the transition took 3 reads (got $(reads))" test "$(reads)" = 3

  # --- a failed substantive assertion stops the gate whatever the wait said --
  # assert() only counts a FAIL row; fault-inject each half on a verified
  # wait and prove the gate still refuses A1.
  new_case "$S" assertion-verified-fails
  add "$VERIFIED"
  INJECT='canary_json_verified() { return 1; }'
  run_gate
  check "[$S] a failed ImageVerified assertion on a verified wait does NOT advance" stopped "wait=1 ImageVerified-assertion=0 measuredImage-assertion=1"
  check "[$S] ...and its row is the one FAIL (got $(rows PASS)/$(rows FAIL))" test "$(rows PASS)/$(rows FAIL)" = 1/1

  new_case "$S" assertion-measured-fails
  add "$VERIFIED"
  INJECT='canary_json_measured() { return 1; }'
  run_gate
  check "[$S] a failed measuredImage assertion on a verified wait does NOT advance" stopped "wait=1 ImageVerified-assertion=1 measuredImage-assertion=0"
  check "[$S] ...and its row is the one FAIL (got $(rows PASS)/$(rows FAIL))" test "$(rows PASS)/$(rows FAIL)" = 1/1

  # Unforced divergence: a tag-pinned expectation verifies by equality but
  # fails the digest-pinned measurement assertion — still no advance.
  if [ "$S" = kind ]; then imgvar=ETCD_IMAGE_V0; else imgvar=IMG_V0; fi
  new_case "$S" tag-pinned-expectation
  add "$(obj "$UID_OK" 1 "$REPO:fixture" True/Verified/1 "$REPO:fixture" "$VER")"
  INJECT="$imgvar=$(printf '%q' "$REPO:fixture")"
  run_gate
  check "[$S] a verified wait on a tag-pinned (no digest) expectation does NOT advance" stopped "wait=1 ImageVerified-assertion=1 measuredImage-assertion=0"

  # The live adapter itself: no request without a positive whole-second
  # bound; with one, exactly the bounded GET to the management cluster.
  new_case "$S" adapter-bound
  add "$VERIFIED"
  {
    printf 'set -euo pipefail\nCUR=%q\nTMPDIR=%q\n' "$CUR" "$CUR"
    printf 'source %q\n' "$HELPER"
    cat "$WORK/stubs.sh" "$WORK/globals-$S.sh" "$WORK/fns-$S.sh"
    cat <<'DRV'
for a in "" 0 00 05 -3 1.5 abc 3s; do
  if bottom_read "$a" >/dev/null 2>&1; then printf 'READ-ISSUED [%s]\n' "$a"; fi
done
if bottom_read >/dev/null 2>&1; then printf 'READ-ISSUED [no argument]\n'; fi
[ ! -s "$CUR/calls" ] && echo REFUSALS-MADE-NO-CALL
bottom_read 7 >/dev/null
echo CONTROL-DONE
DRV
  } > "$CUR/driver.sh"
  OUT="$(bash "$CUR/driver.sh" 2>&1)"
  check "[$S] the live adapter refuses no/zero/negative/fractional/suffixed bounds without a call" \
    bash -c 'grep -qx REFUSALS-MADE-NO-CALL <<< "$1" && ! grep -q READ-ISSUED <<< "$1"' _ "$OUT"
  check "[$S] control: the live adapter given 7 s sends exactly the bounded GET to the management cluster" \
    bash -c 'grep -qx CONTROL-DONE <<< "$1" && [ "$(cat "$2")" = "$3" ]' _ "$OUT" "$CUR/calls" "$(want_get "$S" 7)"
done

# --- the create path (harness/e2e/create.sh) -------------------------------------------
# run_create [budget] — the shipped create section (with the gate functions
# it ships), then a stand-in for the suite's remaining assertions, then the
# checks every gate run owes. The two assertion rows keep create.sh's own
# text, unchanged by the gate.
run_create() {
  CASE_BUDGET="${1:-$BUDGET}"
  {
    printf 'set -euo pipefail\nCUR=%q\nTMPDIR=%q\n' "$CUR" "$CUR"
    printf 'source %q\n' "$HELPER"
    cat "$WORK/stubs.sh" "$WORK/stubs-create.sh" "$WORK/globals-create.sh" "$WORK/fns-create.sh"
    printf 'CANARY_VERDICT_BUDGET=%q\n%s\n' "$CASE_BUDGET" "$INJECT"
    cat "$WORK/section-create.sh"
    printf 'echo ADVANCED-PAST-CANARY\n'
  } > "$CUR/driver.sh"
  OUT="$(bash "$CUR/driver.sh" 2>&1)"
  RC=$?
  check "[create] $CASE: every read is bounded by exactly the whole seconds left, all positive" bounded
  check "[create] $CASE: every call is the live GET to the management cluster" live_gets
  check "[create] $CASE: every pause is 1-2 s and capped by the time left" sleeps_capped
  check "[create] $CASE: read-only" read_only
  check "[create] $CASE: no repository host in the output" nonsecret
}
# crows <PASS|FAIL> — create.sh's two creation-canary assertion rows, by
# their unchanged text.
crows() {
  grep -cE "^$1  (ImageVerified=True/Verified at creation \(the canary measured the 4\.20 digest\)|measuredImage records the 4\.20 digest at etcd $VER)$" <<< "$OUT" || true
}
cpassed() { # the create path went on with both assertions PASS and none FAIL
  [ "$RC" -eq 0 ] && grep -q '^ADVANCED-PAST-CANARY$' <<< "$OUT" && [ "$(crows PASS)/$(crows FAIL)" = 2/0 ]
}
cstopped() { # cstopped <diag-substring> — stopped closed, with the diagnostic and both assertion rows
  [ "$RC" -ne 0 ] && ! grep -q 'ADVANCED-PAST-CANARY' <<< "$OUT" &&
    grep -qF 'stopping before the remaining create assertions' <<< "$OUT" &&
    grep -qF -- "$1" <<< "$OUT" &&
    [ $(( $(crows PASS) + $(crows FAIL) )) -eq 2 ] && grep -q '^DUMP' "$CUR/calls"
}

# Measuring then Verified — the e2e-create failure shape: the quorum is
# healthy while the canary still measures. The path must wait it out and
# pass. A one-shot read samples the Measuring object and FAILs its
# ImageVerified row (red on the former create.sh).
new_case create measuring-then-verified
add "$ABSENT"; add "$MEASURING"; add "$MEASURING_MATCHED"; add "$VERIFIED"
run_create
check "[create] Measuring then Verified passes: both assertions PASS, the suite goes on (got $(crows PASS)/$(crows FAIL), rc $RC)" cpassed
check "[create] Measuring then Verified took exactly 4 reads (got $(reads))" test "$(reads)" = 4
check "[create] Measuring then Verified: each GET bounded by the time left (20, 18, 16, 14 s)" \
  timeouts_are "1000 20" "1002 18" "1004 16" "1006 14"

new_case create measuring-then-verified-quick
add "$MEASURING"; add "$VERIFIED"
run_create
check "[create] one Measuring read then Verified passes (got $(crows PASS)/$(crows FAIL), rc $RC)" cpassed
check "[create] ...after exactly 2 reads (got $(reads))" test "$(reads)" = 2

# Control: a verdict already standing at the first read passes after one read.
new_case create immediate-success
add "$VERIFIED"
run_create
check "[create] control: an already-verified quorum passes (got $(crows PASS)/$(crows FAIL), rc $RC)" cpassed
check "[create] control: one read (got $(reads))" test "$(reads)" = 1

# Measuring forever: never passes, the bound holds, the diagnostic names it.
new_case create measuring-forever
add "$ABSENT"; add "$MEASURING"
run_create
check "[create] Measuring forever does NOT pass: it times out" cstopped "timed out after ${BUDGET}s"
check "[create] Measuring forever names the pending state" grep -qF 'ImageVerified=Unknown/Measuring' <<< "$OUT"
check "[create] Measuring forever honours the bound (10 reads, got $(reads))" test "$(reads)" = 10
check "[create] Measuring forever: both assertions FAIL" test "$(crows FAIL)" = 2

# Verified at an older generation, with the matching measurement on the
# same object: stale, never a pass (a one-shot read accepts it).
new_case create verified-older-generation
add "$(obj "$UID_OK" 1 "$IMG_A" True/Verified/0 "$IMG_A" "$VER")"
run_create
check "[create] Verified at an older generation does NOT pass" cstopped "stale: the verdict is not for the current generation"
check "[create] the stale diagnostic names both generations" \
  bash -c 'grep -qF "observedGeneration=0" <<< "$1" && grep -qF "want uid=$2 generation=1" <<< "$1"' _ "$OUT" "$UID_OK"

new_case create measuring-older-generation
add "$STALE_UNKNOWN"; add "$VERIFIED"
run_create
check "[create] Unknown at an older generation does NOT pass (Verified queued behind it)" cstopped "ImageVerified=Unknown is for another generation"
check "[create] ...and stops at once (1 read, got $(reads))" test "$(reads)" = 1

# Refusal after pending: stops at once, reason named.
new_case create refused
add "$MEASURING"; add "$(obj "$UID_OK" 1 "$IMG_A" False/CanaryTimedOut/1 - -)"
run_create
check "[create] ImageVerified=False does NOT pass" cstopped "refused: the canary refused the image"
check "[create] the refusal names its reason" grep -qF 'ImageVerified=False/CanaryTimedOut' <<< "$OUT"
check "[create] the refusal stops at the read that saw it (2, got $(reads))" test "$(reads)" = 2

# Read errors: terminal at once, never retried into a pass, API text not echoed.
new_case create read-error
add "@ERR"; add "$VERIFIED"
run_create
check "[create] a failed read does NOT pass (Verified queued behind it)" cstopped "unreadable: the status read failed (exit 1) at read 1"
check "[create] a failed read is not retried (1 read, got $(reads))" test "$(reads)" = 1
check "[create] the read-error diagnostic does not echo the API error text" \
  bash -c '! grep -qF "i/o timeout" <<< "$1"' _ "$(grep 'stopping before' <<< "$OUT" || true)"

new_case create read-error-after-measuring
add "$MEASURING"; add "@ERR"; add "$VERIFIED"
run_create
check "[create] a failed read after Measuring does NOT pass" cstopped "unreadable: the status read failed (exit 1) at read 2"

new_case create not-found
add "$MEASURING"; add "@NOTFOUND"
run_create
check "[create] a vanished quorum (NotFound) does NOT pass" cstopped "replaced: the fixture is gone (NotFound) at read 2"

# Identity and measurement: another UID, a moved generation, another version.
new_case create replaced
add "$(obj "$UID_OTHER" 1 "$IMG_A" True/Verified/1 "$IMG_A" "$VER")"
run_create
check "[create] another object under the name does NOT pass" cstopped "replaced: the object is not the fixture created by this run"

new_case create mutated
add "$(obj "$UID_OK" 2 "$IMG_A" True/Verified/2 "$IMG_A" "$VER")"
run_create
check "[create] a quorum whose generation moved does NOT pass" cstopped "mutated: the spec moved since CREATE"

new_case create wrong-version
add "$(obj "$UID_OK" 1 "$IMG_A" True/Verified/1 "$IMG_A" "$VER_OTHER")"
run_create
check "[create] True/Verified at another etcd version does NOT pass" cstopped "another etcd version"

# A Verified completing AT the deadline is discarded.
new_case create verified-at-deadline
add_slow 20 honour "$VERIFIED"
run_create
check "[create] a Verified read completing AT the deadline does NOT pass" cstopped "not before the deadline"

# A failed substantive assertion stops the path whatever the wait said.
new_case create assertion-verified-fails
add "$VERIFIED"
INJECT='canary_json_verified() { return 1; }'
run_create
check "[create] a failed ImageVerified assertion on a verified wait does NOT pass" cstopped "wait=1 ImageVerified-assertion=0 measuredImage-assertion=1"
check "[create] ...and its row is the one FAIL (got $(crows PASS)/$(crows FAIL))" test "$(crows PASS)/$(crows FAIL)" = 1/1

new_case create assertion-measured-fails
add "$VERIFIED"
INJECT='canary_json_measured() { return 1; }'
run_create
check "[create] a failed measuredImage assertion on a verified wait does NOT pass" cstopped "wait=1 ImageVerified-assertion=1 measuredImage-assertion=0"
check "[create] ...and its row is the one FAIL (got $(crows PASS)/$(crows FAIL))" test "$(crows PASS)/$(crows FAIL)" = 1/1

# The live adapter: no request without a positive whole-second bound; with
# one, exactly the bounded GET to the management cluster.
new_case create adapter-bound
add "$VERIFIED"
{
  printf 'set -euo pipefail\nCUR=%q\nTMPDIR=%q\n' "$CUR" "$CUR"
  printf 'source %q\n' "$HELPER"
  cat "$WORK/stubs.sh" "$WORK/stubs-create.sh" "$WORK/globals-create.sh" "$WORK/fns-create.sh"
  cat <<'DRV'
for a in "" 0 00 05 -3 1.5 abc 3s; do
  if create_read "$a" >/dev/null 2>&1; then printf 'READ-ISSUED [%s]\n' "$a"; fi
done
if create_read >/dev/null 2>&1; then printf 'READ-ISSUED [no argument]\n'; fi
[ ! -s "$CUR/calls" ] && echo REFUSALS-MADE-NO-CALL
create_read 7 >/dev/null
echo CONTROL-DONE
DRV
} > "$CUR/driver.sh"
OUT="$(bash "$CUR/driver.sh" 2>&1)"
check "[create] the live adapter refuses no/zero/negative/fractional/suffixed bounds without a call" \
  bash -c 'grep -qx REFUSALS-MADE-NO-CALL <<< "$1" && ! grep -q READ-ISSUED <<< "$1"' _ "$OUT"
check "[create] control: the live adapter given 7 s sends exactly the bounded GET to the management cluster" \
  bash -c 'grep -qx CONTROL-DONE <<< "$1" && [ "$(cat "$2")" = "$3" ]' _ "$OUT" "$CUR/calls" "$(want_get create 7)"

# --- the helper on its own ------------------------------------------------------------
# helper_wait <budget> — canary_wait_verified straight, with a minimal
# bounded reader (the timeout is the reader's trailing argument).
helper_wait() {
  {
    printf 'set -euo pipefail\nCUR=%q\nTMPDIR=%q\n' "$CUR" "$CUR"
    printf 'source %q\n' "$HELPER"
    cat "$WORK/stubs.sh"
    printf 'r() { kubectl --request-timeout="${1}s" get etcdcluster fixture -o json; }\n'
    printf 'rc=0; canary_wait_verified "[t]" %q %q 1 %q %q r || rc=$?\n' "$1" "$UID_OK" "$IMG_A" "$VER"
    printf 'printf "rc=%%s json=%%s diag=%%s\\n" "$rc" "${#CANARY_WAIT_JSON}" "$CANARY_WAIT_DIAG"\n'
  } > "$CUR/driver.sh"
  OUT="$(bash "$CUR/driver.sh" 2>&1)"
}
# A zero budget never passes, and — with no positive bound left — issues
# no read at all (it used to read once unbounded-in-effect; kubectl takes
# --request-timeout=0 as "no timeout").
new_case helper zero-budget
add "$VERIFIED"
helper_wait 0
check "[helper] a zero budget makes no read and times out, even with Verified queued (got: $OUT)" \
  bash -c '[ "$1" = 0 ] && [ ! -s "$2" ] &&
           grep -q "^rc=1 json=0 diag=timed out after 0s and 0 read(s): no time left for a bounded read" <<< "$3"' \
  _ "$(reads)" "$CUR/calls" "$OUT"

# A one-second budget: one read bounded by 1 s; an instant Verified passes.
new_case helper one-second-budget
add "$VERIFIED"
helper_wait 1
check "[helper] a 1 s budget reads once, bounded by 1 s, and an in-budget Verified passes (got: $OUT)" \
  bash -c '[ "$1" = "1000 1" ] && grep -q "^rc=0 json=[1-9][0-9]* diag=verified: " <<< "$2"' \
  _ "$(cat "$CUR/timeouts")" "$OUT"

# The same Verified taking its whole 1 s completes at the deadline: discarded.
new_case helper one-second-budget-late
add_slow 1 honour "$VERIFIED"
helper_wait 1
check "[helper] a 1 s budget whose Verified completes at the deadline fails with the JSON discarded (got: $OUT)" \
  bash -c 'grep -q "^rc=1 json=0 diag=timed out after 1s: read 1 (bounded by 1s) completed at +1s" <<< "$1"' _ "$OUT"

# A malformed budget is refused without a read.
for bad_budget in "" -5 abc 2.5; do
  new_case helper "bad-budget-${bad_budget:-empty}"
  add "$VERIFIED"
  helper_wait "$bad_budget"
  check "[helper] budget '$bad_budget' is refused without a read (got: $OUT)" \
    bash -c '[ "$1" = 0 ] && grep -q "^rc=1 json=0 diag=unreadable: the budget is not a whole number of seconds" <<< "$2"' \
    _ "$(reads)" "$OUT"
done

# The verdict's return codes: 0 verified, 3 pending, 1 terminal.
verdict_rc() { # verdict_rc <json> — canary_verdict's rc against the standard expectation
  bash -c 'source "$1"; canary_verdict "$2" "$3" 1 "$4" "$5" >/dev/null' _ \
    "$HELPER" "$1" "$UID_OK" "$IMG_A" "$VER"
  printf '%s' "$?"
}
check "[helper] verified -> rc 0" test "$(verdict_rc "$VERIFIED")" = 0
check "[helper] absent -> rc 3 (pending)" test "$(verdict_rc "$ABSENT")" = 3
check "[helper] Unknown/Measuring -> rc 3 (pending)" test "$(verdict_rc "$MEASURING")" = 3
check "[helper] Unknown with the matching measurement -> rc 3 (pending)" test "$(verdict_rc "$MEASURING_MATCHED")" = 3
check "[helper] refused -> rc 1" test "$(verdict_rc "$(obj "$UID_OK" 1 "$IMG_A" False/BelowObservedVersion/1 "$IMG_A" "$VER")")" = 1
check "[helper] empty read -> rc 1" test "$(verdict_rc "")" = 1
check "[helper] JSON null -> rc 1" test "$(verdict_rc null)" = 1
check "[helper] Unknown for an older generation -> rc 1 (stale)" test "$(verdict_rc "$STALE_UNKNOWN")" = 1
check "[helper] Unknown for a newer generation -> rc 1 (stale)" test "$(verdict_rc "$FUTURE_UNKNOWN")" = 1
check "[helper] Unknown without observedGeneration -> rc 3 (pending)" test "$(verdict_rc "$UNKNOWN_NO_OG")" = 3
check "[helper] a non-integer observedGeneration -> rc 1" test "$(verdict_rc "$MALFORMED_OG")" = 1
check "[helper] a condition without a status -> rc 1" test "$(verdict_rc "$STATUSLESS")" = 1

# --- the suites' wiring (static) ------------------------------------------------------
line_of() { grep -n -m1 -E -- "$2" "$1" | cut -d: -f1 || true; }
count_of() { grep -c -E -- "$2" "$1" || true; }
for pair in "kind:$KIND_SUITE:../canary-verdict.sh:240:act_in_place A1 " \
            "aws:$AWS_SUITE:../../canary-verdict.sh:300:act_in_place A1 "; do
  IFS=: read -r S F REL BUDGET_WANT FIRST_MUT <<< "$pair"
  check "[$S] the suite sources the shared helper" \
    grep -qxF "source \"\$(dirname \"\$0\")/$REL\"" "$F"
  check "[$S] the canary budget is the suite's existing L2 verdict budget ($BUDGET_WANT)" \
    grep -qx "CANARY_VERDICT_BUDGET=$BUDGET_WANT" "$F"
  check "[$S] both L2 verdict waits read the same budget" \
    test "$(count_of "$F" '"\$CANARY_VERDICT_BUDGET" bash -c')" = 2
  check "[$S] the fixture is CREATEd and its UID/generation captured from the response" \
    bash -c 'grep -q "^BOTTOM_CREATED=\"\$(.* create -f - \\\\$" "$1" &&
             grep -qF -- "-o jsonpath='"'"'{.metadata.uid} {.metadata.generation}'"'"'" "$1" &&
             grep -q "^read -r BOTTOM_UID BOTTOM_GEN _ <<< \"\$BOTTOM_CREATED\"$" "$1"' _ "$F"
  check "[$S] the gate runs exactly once at top level" test "$(count_of "$F" '^bottom_canary_gate$')" = 1
  created="$(line_of "$F" '^BOTTOM_CREATED=')"
  gate="$(line_of "$F" '^bottom_canary_gate$')"
  first_mut="$(line_of "$F" "^$FIRST_MUT")"
  first_pair="$(line_of "$F" '^run_pair_act ')"
  first_reject="$(line_of "$F" '^rejected ')"
  check "[$S] the gate runs after CREATE and before the first spec mutation (create $created < gate $gate < A1 $first_mut, pairs $first_pair, admission $first_reject)" \
    bash -c '[ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] && [ -n "$5" ] &&
             [ "$1" -lt "$2" ] && [ "$2" -lt "$3" ] && [ "$2" -lt "$4" ] && [ "$2" -lt "$5" ]' \
    _ "$created" "$gate" "$first_mut" "$first_pair" "$first_reject"
  check "[$S] the instantaneous ImageVerified/measuredImage samples are gone" \
    test "$(count_of "$F" '= True/Verified \]')" = 0
  check "[$S] the gate reads only the EtcdCluster (no Member/pod stamp substitutes)" \
    bash -c '! grep -qE "get (member|pod)|etcdVersion\}|serverVersion" "$1"' _ "$WORK/fns-$S.sh"
done
F="$CREATE_SUITE"; CREATE_REL=../canary-verdict.sh
check "[create] create.sh sources the shared helper" \
  grep -qxF "source \"\$(dirname \"\$0\")/$CREATE_REL\"" "$F"
check "[create] create.sh defines the bounded reader and the gate (create_read, create_canary_gate)" \
  bash -c 'grep -q "^create_read() {" "$1" && grep -q "^create_canary_gate() {" "$1"' _ "$F"
check "[create] the canary budget is the kind update suite's existing one (240), not a new value" \
  bash -c 'grep -qx "CANARY_VERDICT_BUDGET=240" "$1" &&
           [ "$(grep -x "CANARY_VERDICT_BUDGET=[0-9]*" "$1")" = "$(grep -x "CANARY_VERDICT_BUDGET=[0-9]*" "$2")" ]' _ "$F" "$KIND_SUITE"
check "[create] the quorum is CREATEd and its UID/generation captured from the response" \
  bash -c 'grep -q "^CREATED=\"\$(kubectl .* create -f \"\$RENDERED\" \\\\$" "$1" &&
           grep -qF -- "-o jsonpath='"'"'{.metadata.uid} {.metadata.generation}'"'"'" "$1" &&
           grep -q "^read -r CREATE_UID CREATE_GEN _ <<< \"\$CREATED\"$" "$1"' _ "$F"
check "[create] the gate runs exactly once at top level" test "$(count_of "$F" '^create_canary_gate$')" = 1
created="$(line_of "$F" '^CREATED=')"
healthy="$(line_of "$F" '^wait_for "QuorumHealthy=True" ')"
gate="$(line_of "$F" '^create_canary_gate$')"
next_assert="$(line_of "$F" '^assert "no spec\.etcdVersion is set')"
check "[create] the gate runs after CREATE and the readiness wait, before the remaining assertions (create $created < healthy $healthy < gate $gate < next $next_assert)" \
  bash -c '[ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] &&
           [ "$1" -lt "$2" ] && [ "$2" -lt "$3" ] && [ "$3" -lt "$4" ]' \
  _ "$created" "$healthy" "$gate" "$next_assert"
check "[create] both assertions keep their text, once each" \
  bash -c '[ "$(grep -cF "assert \"ImageVerified=True/Verified at creation (the canary measured the 4.20 digest)\"" "$1")" = 1 ] &&
           [ "$(grep -cF "assert \"measuredImage records the 4.20 digest at etcd \$ETCD_VERSION_V0\"" "$1")" = 1 ]' _ "$F"
check "[create] the one-shot ImageVerified/measuredImage samples are gone" \
  bash -c '[ "$(grep -cE "= True/Verified \\]|jsonpath='"'"'\\{\\.status\\.measuredImage" "$1")" = 0 ]' _ "$F"
check "[create] the gate reads only the EtcdCluster (no Member/pod stamp substitutes)" \
  bash -c '! grep -qE "get (member|pod)|etcdVersion\}|serverVersion" "$1"' _ "$WORK/fns-create.sh"
check "[helper] the observer never consults pod stamps or memberStatuses" \
  bash -c '! grep -v "^[[:space:]]*#" "$1" | grep -qE "memberStatuses|serverVersion|get (member|pod)"' _ "$HELPER"
check "[helper] the observer runs no kubectl of its own (the suite passes its reader)" \
  bash -c '! grep -v "^[[:space:]]*#" "$1" | grep -qw kubectl' _ "$HELPER"
check "[helper] the observer never wraps the reader in timeout(1) (a function cannot be exec'd)" \
  bash -c '! grep -v "^[[:space:]]*#" "$1" | grep -qE "(^|[^_[:alnum:]])timeout +\""' _ "$HELPER"
check "[make] the lint gate runs this test" \
  grep -qF 'bash harness/update-canary-wait-test.sh' "$ROOT/Makefile"

printf 'update-canary-wait-test: %d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]

#!/usr/bin/env bash
# Creation-canary observer shared by the kind and AWS update suites (#15).
# Sourced, never run: it defines functions only and touches no cluster
# itself — the caller passes its own reader (one `get etcdcluster -o json`
# through the suite's existing kubectl helper). The observer calls the
# reader with ONE extra trailing argument: the remaining budget as a
# positive whole number of seconds, which the reader must pass as the GET's
# --request-timeout (and refuse to read without). No read is issued once
# no positive budget remains, and a read that returns at or after the
# deadline is discarded, whatever it says.
#
# The creation canary is asynchronous and report-only (ADR-0042 M3/M4,
# OD-5): a quorum goes healthy and applies its image while ImageVerified is
# still absent or Unknown/Measuring and status.measuredImage is unset. A
# suite that asserts the measurement right after create samples that
# window, and a suite that then mutates spec.image moves the canary's
# target before it ever reports. canary_wait_verified waits for the
# verdict instead — bounded by the caller's budget — and every decision is
# taken from ONE object read: identity (UID + generation captured at
# CREATE), spec.image, the ImageVerified condition and its
# observedGeneration, and status.measuredImage{image, etcdVersion} must
# agree in the same response. Member pod stamps are never consulted: they
# prove a pod started, not that the canary measured the digest.
#
# Verdicts (canary_verdict prints "<verdict>: <detail>"):
#   verified    True/Verified for the captured generation, measuredImage is
#               the expected digest at the expected etcd version   rc 0
#   pending     condition absent, or Unknown for the captured generation
#               or without observedGeneration (canaries running), and no
#               measurement that contradicts the expectation       rc 3
#   refused     ImageVerified=False (any reason)                    rc 1
#   replaced    UID differs from the one captured at CREATE         rc 1
#   mutated     metadata.generation moved since CREATE              rc 1
#   stale       True or Unknown for another generation: the generation
#               was captured at CREATE, so no genuine report on this UID
#               can name another one                                rc 1
#   wrong       spec.image or measuredImage is not the expected digest or
#               etcd version, True without its measurement, or a
#               malformed condition (present without a status, or a
#               non-integer observedGeneration)                     rc 1
#   unreadable  no parseable EtcdCluster object, or duplicate
#               ImageVerified conditions                            rc 1
# Only "pending" is retried; everything else stops the caller at once.
# Diagnostics name digests, versions, UIDs, generations and condition
# status/reason only — never a registry host or a condition message, which
# can carry site-bound repository names.

# _cw_now / _cw_sleep <seconds> — the clock (whole seconds, truncated) and
# the pause between polls. The poll cadence is wait_for's 2 s, capped by
# the caller to the time left. The offline regression test overrides both.
_CW_POLL=2
_cw_now() { date +%s; }
_cw_sleep() { sleep "$1"; }

# _cw_digest <image-ref> — the digest of a reference, without its
# repository; "none" for empty, "no-digest" for a reference without one.
_cw_digest() {
  case "$1" in
    "") printf 'none' ;;
    *@*) printf '%s' "${1##*@}" ;;
    *) printf 'no-digest' ;;
  esac
}

# _cw_load <json> — extract every field the verdict needs from ONE object
# into _CW_F (index: 0 uid, 1 generation, 2 spec.image, 3 ImageVerified
# count, 4 status, 5 reason, 6 observedGeneration, 7 measuredImage.image,
# 8 measuredImage.etcdVersion, 9 the END sentinel). Returns nonzero when
# the input is not an EtcdCluster-shaped object.
_cw_load() {
  local out
  _CW_F=()
  out="$(jq -r '
    if type != "object" then error("not an object") else . end
    | ([.status.conditions[]? | select(.type == "ImageVerified")]) as $cs
    | ($cs[0] // {}) as $c
    | (.status.measuredImage // {}) as $m
    | [ (.metadata.uid // ""),
        ((.metadata.generation // "") | tostring),
        (.spec.image // ""),
        ($cs | length | tostring),
        ($c.status // ""),
        ($c.reason // ""),
        (($c.observedGeneration // "") | tostring),
        ($m.image // ""),
        ($m.etcdVersion // ""),
        "END" ]
    | map(tostring | gsub("[\r\n]"; " "))
    | .[]' <<< "$1" 2>/dev/null)" || return 1
  mapfile -t _CW_F <<< "$out"
  [ "${#_CW_F[@]}" -eq 10 ] && [ "${_CW_F[9]}" = END ] && [ -n "${_CW_F[0]}" ]
}

# canary_verdict <json> <uid> <generation> <image> <etcd-version> — print
# "<verdict>: <detail>" for one object read; rc 0 verified, 3 pending,
# 1 anything else (see the header).
canary_verdict() {
  local uid="$2" gen="$3" image="$4" version="$5" seen
  if ! _cw_load "$1"; then
    printf 'unreadable: the read returned no parseable EtcdCluster object\n'
    return 1
  fi
  local r_uid="${_CW_F[0]}" r_gen="${_CW_F[1]}" r_img="${_CW_F[2]}" n="${_CW_F[3]}"
  local st="${_CW_F[4]}" rs="${_CW_F[5]}" og="${_CW_F[6]}" m_img="${_CW_F[7]}" m_ver="${_CW_F[8]}"
  local st_shown="${st:-absent}" og_shown="${og:-none}"
  if [ "$n" != 0 ] && [ -z "$st" ]; then st_shown="no-status"; fi
  case "$og" in *[!0-9]*) og_shown="non-integer" ;; esac
  seen="uid=$r_uid generation=$r_gen spec.image=@$(_cw_digest "$r_img")"
  seen+=" ImageVerified=${st_shown}${rs:+/$rs} observedGeneration=${og_shown}"
  seen+=" measuredImage=@$(_cw_digest "$m_img")/${m_ver:-none}"
  seen+=" (want uid=$uid generation=$gen @$(_cw_digest "$image")/$version)"
  if [ "$r_uid" != "$uid" ]; then
    printf 'replaced: the object is not the fixture created by this run — %s\n' "$seen"; return 1
  fi
  if [ "$r_gen" != "$gen" ]; then
    printf 'mutated: the spec moved since CREATE — %s\n' "$seen"; return 1
  fi
  if [ "$r_img" != "$image" ]; then
    printf 'wrong: spec.image is not the expected digest — %s\n' "$seen"; return 1
  fi
  if [ "$n" != 0 ] && [ "$n" != 1 ]; then
    printf 'unreadable: %s ImageVerified conditions on one object — %s\n' "$n" "$seen"; return 1
  fi
  # A PRESENT condition must be well formed: a status, and an integer
  # observedGeneration when it carries one. Only an absent condition is
  # "not reported yet".
  if [ "$n" = 1 ] && [ -z "$st" ]; then
    printf 'wrong: ImageVerified is present without a status (malformed) — %s\n' "$seen"; return 1
  fi
  case "$og" in
    *[!0-9]*)
      printf 'wrong: ImageVerified carries a non-integer observedGeneration (malformed) — %s\n' "$seen"; return 1 ;;
  esac
  # A measurement on the object must be THIS digest at THIS version, even
  # while the condition still reads pending: anything else is a stale or
  # foreign record and cannot converge into the expected one.
  if [ -n "$m_img" ] && [ "$m_img" != "$image" ]; then
    printf 'wrong: measuredImage is another digest (stale or foreign measurement) — %s\n' "$seen"; return 1
  fi
  if [ -n "$m_ver" ] && [ "$m_ver" != "$version" ]; then
    printf 'wrong: measuredImage reports another etcd version — %s\n' "$seen"; return 1
  fi
  if [ -z "$m_img" ] && [ -n "$m_ver" ]; then
    printf 'wrong: measuredImage carries a version without an image — %s\n' "$seen"; return 1
  fi
  case "$st" in
    ""|Unknown)
      # Unknown for the captured generation (or without one) is a genuine
      # in-flight measurement; Unknown naming any other generation cannot
      # be — the generation was captured at CREATE on this UID.
      if [ -n "$og" ] && [ "$og" != "$gen" ]; then
        printf 'stale: ImageVerified=Unknown is for another generation — %s\n' "$seen"; return 1
      fi
      printf 'pending: the creation canary has not reported — %s\n' "$seen"; return 3 ;;
    False)
      printf 'refused: the canary refused the image — %s\n' "$seen"; return 1 ;;
    True)
      if [ "$rs" != Verified ]; then
        printf 'wrong: ImageVerified=True without reason Verified — %s\n' "$seen"; return 1
      fi
      if [ "$og" != "$gen" ]; then
        printf 'stale: the verdict is not for the current generation — %s\n' "$seen"; return 1
      fi
      if [ "$m_img" != "$image" ] || [ "$m_ver" != "$version" ]; then
        printf 'wrong: True/Verified without the matching measuredImage on the same object — %s\n' "$seen"; return 1
      fi
      printf 'verified: %s\n' "$seen"; return 0 ;;
    *)
      printf 'wrong: ImageVerified has an unrecognised status — %s\n' "$seen"; return 1 ;;
  esac
}

# canary_json_verified <json> <uid> <generation> — the ImageVerified half
# of the substantive assertion, on the same read: the fixture's identity,
# exactly one ImageVerified, True/Verified for that generation.
canary_json_verified() {
  _cw_load "$1" || return 1
  [ "${_CW_F[0]}" = "$2" ] && [ "${_CW_F[1]}" = "$3" ] && [ "${_CW_F[3]}" = 1 ] &&
    [ "${_CW_F[4]}" = True ] && [ "${_CW_F[5]}" = Verified ] && [ "${_CW_F[6]}" = "$3" ]
}

# canary_json_measured <json> <image> <etcd-version> — the measurement half,
# on the same read: spec.image and measuredImage.image are the expected
# digest-pinned reference and measuredImage.etcdVersion the expected line.
canary_json_measured() {
  _cw_load "$1" || return 1
  case "$2" in *@sha256:*) ;; *) return 1 ;; esac
  [ "${_CW_F[2]}" = "$2" ] && [ "${_CW_F[7]}" = "$2" ] &&
    [ "$(_cw_digest "${_CW_F[7]}")" = "$(_cw_digest "$2")" ] && [ "${_CW_F[8]}" = "$3" ]
}

# canary_wait_verified <label> <budget-s> <uid> <generation> <image>
#                      <etcd-version> <reader...>
# Poll `<reader...> <timeout-s>` (which must print the EtcdCluster as JSON,
# its GET bounded by <timeout-s>) until the verdict is "verified" (rc 0) or
# anything other than "pending" (rc 1), or the budget runs out (rc 1). The
# budget is strict: each read is bounded by the whole seconds left before
# the deadline, no read starts without at least one, every pause is capped
# by the time left, and a read that completes at or after the deadline is
# discarded — a late Verified is a timeout, never a pass. Sets
# CANARY_WAIT_JSON to the last read ACCEPTED in budget — the one coherent
# object the caller asserts on; empty when the last read failed or was
# late — and CANARY_WAIT_DIAG to a one-line, nonsecret account of why it
# stopped. A failed read is terminal (NotFound reads as replaced); it is
# never retried into a pass. Call it directly (not in a command
# substitution) so the two variables reach the caller.
canary_wait_verified() {
  local label="$1" budget="$2" uid="$3" gen="$4" image="$5" version="$6"; shift 6
  local started deadline now left errf rc verdict="" shown="" reads=0
  CANARY_WAIT_JSON=""
  CANARY_WAIT_DIAG=""
  case "$budget" in
    ""|*[!0-9]*)
      CANARY_WAIT_DIAG="unreadable: the budget is not a whole number of seconds"
      return 1 ;;
  esac
  started="$(_cw_now)"
  deadline=$((started + budget))
  errf="$(mktemp "${TMPDIR:-/tmp}/canary-wait-XXXXXX")"
  while :; do
    now="$(_cw_now)"
    left=$((deadline - now))
    if [ "$left" -le 0 ]; then
      if [ -n "$verdict" ]; then
        CANARY_WAIT_DIAG="timed out after ${budget}s and $reads read(s), still $verdict"
      else
        CANARY_WAIT_DIAG="timed out after ${budget}s and $reads read(s): no time left for a bounded read"
      fi
      rm -f "$errf"
      return 1
    fi
    reads=$((reads + 1))
    if CANARY_WAIT_JSON="$("$@" "$left" 2>"$errf")"; then
      rc=0
    else
      rc=$?
    fi
    now="$(_cw_now)"
    if [ "$now" -ge "$deadline" ]; then
      CANARY_WAIT_JSON=""
      CANARY_WAIT_DIAG="timed out after ${budget}s: read $reads (bounded by ${left}s) completed at +$((now - started))s, not before the deadline — its result is discarded"
      rm -f "$errf"
      return 1
    fi
    if [ "$rc" -ne 0 ]; then
      CANARY_WAIT_JSON=""
      if grep -q 'NotFound' "$errf"; then
        CANARY_WAIT_DIAG="replaced: the fixture is gone (NotFound) at read $reads"
      else
        CANARY_WAIT_DIAG="unreadable: the status read failed (exit $rc) at read $reads"
      fi
      rm -f "$errf"
      return 1
    fi
    if verdict="$(canary_verdict "$CANARY_WAIT_JSON" "$uid" "$gen" "$image" "$version")"; then
      rc=0
    else
      rc=$?
    fi
    case "$rc" in
      0)
        CANARY_WAIT_DIAG="$verdict [read $reads, $((now - started))s]"
        rm -f "$errf"
        return 0 ;;
      3)
        if [ "$verdict" != "$shown" ] && declare -F log >/dev/null; then
          log "$label creation canary still pending (bounded by ${budget}s): ${verdict#pending: }"
        fi
        shown="$verdict" ;;
      *)
        CANARY_WAIT_DIAG="$verdict [read $reads]"
        rm -f "$errf"
        return 1 ;;
    esac
    # Pending, and the read finished before the deadline: pause for the
    # poll cadence or the time left, whichever is shorter.
    left=$((deadline - now))
    if [ "$left" -lt "$_CW_POLL" ]; then
      _cw_sleep "$left"
    else
      _cw_sleep "$_CW_POLL"
    fi
  done
}

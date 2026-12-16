#!/usr/bin/env bash
# act-pairs.sh — the update suites' ACT PAIRS (#71, Rev 3/4): a library
# sourced after scripts/lib.sh by scripts/operand-pin.sh (the writer) and
# the update suites (the readers). It is TEST TOOLING: no operator code
# reads a pairs file or the graph behind it.
#
# A pairs file is the resolver's answer for one run, `key=value` lines:
#   pairs.source=live|cache        live = this run's graph resolution;
#                                  cache = the committed last-resolved cache
#   pairs.resolved=<UTC timestamp>
#   rung.<pf|v0|v1|v2>.{channel,version,index,etcd,amd64,arm64}
#   pair.<patch|replace|delivered>.{from,to,link,delta,mechanic}
# The rungs form ONE continuous chain so a single quorum can walk it:
#   v0 --replace--> pf --patch--> v1 --delivered--> v2
# (v0/v1/v2 are the registry's channels in ladder order, lib.sh; pf is an
# older release of v1's channel — the patch pair is hosted by the second
# channel because the first channel's older builds cannot be recomposed
# byte-identically, see operand-pin.sh pick_patch_replace). `link` records why the endpoints are
# compatible: edge (a direct graph edge), path (reachable through the
# channel's graph), channel-step (the next registry channel's graph holds
# no node of the previous one, so only the registry's own ladder order
# links them), cache (offline: edges NOT re-verified).
#
# CLASSIFICATION IS KEYED BY THE MEASURED ETCD VERSION (ADR-0042 M6), never
# by a version number written in a suite: the mechanic of a pair is a
# function of the measured delta. etcd_delta/etcd_mechanic below are that
# function; the resolver applies it when it picks pairs and the suites
# apply it AGAIN to the file they load, so a stale or hand-edited file
# cannot smuggle a mislabelled pair in.

# shellcheck disable=SC2034 # act_pairs_load assigns the sourcing suite's variables
# etcd_delta <from> <to> — patch | minor | major | same | downgrade
etcd_delta() {
  local f="$1" t="$2" fa fb fc ta tb tc
  [[ "$f" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] || { echo "unparseable"; return 1; }
  fa="${BASH_REMATCH[1]}"; fb="${BASH_REMATCH[2]}"; fc="${BASH_REMATCH[3]}"
  [[ "$t" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] || { echo "unparseable"; return 1; }
  ta="${BASH_REMATCH[1]}"; tb="${BASH_REMATCH[2]}"; tc="${BASH_REMATCH[3]}"
  if [ "$ta" -ne "$fa" ]; then
    if [ "$ta" -gt "$fa" ]; then echo major; else echo downgrade; fi
  elif [ "$tb" -ne "$fb" ]; then
    if [ "$tb" -gt "$fb" ]; then echo minor; else echo downgrade; fi
  elif [ "$tc" -ne "$fc" ]; then
    if [ "$tc" -gt "$fc" ]; then echo patch; else echo downgrade; fi
  else
    echo same
  fi
}

# etcd_mechanic <from> <to> — the update mechanic the operator's
# classification must pick (ADR-0042 M6): REPLACE iff the measured etcd
# version crosses a major or minor; a patch move or an unchanged etcd
# (delivered-only) is IN-PLACE; a downgrade is refused (the floor gate).
etcd_mechanic() {
  case "$(etcd_delta "$1" "$2")" in
    major|minor)   echo replace ;;
    patch|same)    echo in-place ;;
    downgrade)     echo refused ;;
    *)             echo unparseable ;;
  esac
}

ACT_PAIR_ROLES=(v0 pf v1 v2)
# The class each pair must be, and the measured delta that proves it.
#   patch      in-channel z move (pf -> v1), etcd differs at the PATCH level
#   replace    cross-channel move (v0 -> pf), etcd crosses a minor (or major)
#   delivered  same measured etcd, a different release/build
act_pair_expect() { # <class> -> "<from-role> <to-role> <deltas...>"
  case "$1" in
    patch)     echo "pf v1 patch" ;;
    replace)   echo "v0 pf minor major" ;;
    delivered) echo "v1 v2 same" ;;
    *)         return 1 ;;
  esac
}

# pairs_get <file> <key> — the value of the first <key>=... line
pairs_get() {
  sed -n "/^${2//./\\.}=/{s///;p;q}" "$1"
}

# pairs_default_file — where `make update-pairs` / the AWS suites keep the
# resolved chain (state/ is gitignored and shared with the devcontainer)
pairs_default_file() {
  printf '%s\n' "${OPERAND_PAIRS_FILE:-${ROOT:?}/state/operand-pairs.env}"
}

# pairs_check <file> — validate a pairs file; prints every problem and
# returns 1 on any. Fail-closed: a required act with no valid pair, a pair
# whose measured delta contradicts its class, a broken chain, or a source
# that is neither live nor cache.
pairs_check() {
  local f="$1" bad=0 role class spec from to want delta mech got link src k
  [ -r "$f" ] || { echo "pairs: cannot read $f" >&2; return 1; }
  src="$(pairs_get "$f" pairs.source)"
  case "$src" in
    live|cache) ;;
    *) echo "pairs: pairs.source is '${src:-missing}' (want live|cache)" >&2; bad=1 ;;
  esac
  for role in "${ACT_PAIR_ROLES[@]}"; do
    for k in version index etcd; do
      [ -n "$(pairs_get "$f" "rung.$role.$k")" ] \
        || { echo "pairs: rung.$role.$k missing" >&2; bad=1; }
    done
    [[ "$(pairs_get "$f" "rung.$role.index")" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || { echo "pairs: rung.$role.index is not a sha256 digest" >&2; bad=1; }
  done
  for class in patch replace delivered; do
    spec="$(act_pair_expect "$class")"
    from="${spec%% *}"; spec="${spec#* }"; to="${spec%% *}"; want="${spec#* }"
    [ "$(pairs_get "$f" "pair.$class.from")" = "$from" ] \
      && [ "$(pairs_get "$f" "pair.$class.to")" = "$to" ] \
      || { echo "pairs: pair.$class is not $from -> $to (the chain is broken)" >&2; bad=1; continue; }
    link="$(pairs_get "$f" "pair.$class.link")"
    case "$link" in
      edge|path|channel-step|cache) ;;
      *) echo "pairs: pair.$class.link is '${link:-missing}'" >&2; bad=1 ;;
    esac
    delta="$(etcd_delta "$(pairs_get "$f" "rung.$from.etcd")" "$(pairs_get "$f" "rung.$to.etcd")")" || delta=unparseable
    mech="$(etcd_mechanic "$(pairs_get "$f" "rung.$from.etcd")" "$(pairs_get "$f" "rung.$to.etcd")")"
    case " $want " in
      *" $delta "*) ;;
      *) echo "pairs: the $class pair ($(pairs_get "$f" "rung.$from.version") etcd $(pairs_get "$f" "rung.$from.etcd") -> $(pairs_get "$f" "rung.$to.version") etcd $(pairs_get "$f" "rung.$to.etcd")) is a '$delta' move, not one of: $want" >&2; bad=1 ;;
    esac
    got="$(pairs_get "$f" "pair.$class.mechanic")"
    [ "$got" = "$mech" ] \
      || { echo "pairs: pair.$class.mechanic is '$got' but the measured delta says '$mech'" >&2; bad=1; }
  done
  [ "$bad" -eq 0 ]
}

# act_pairs_load [file] [max-age-hours] — load, validate and LABEL the
# resolved chain; export ACT_* and re-point the suite's rung variables at
# the RESOLVED values (V0/V1/V2 keep their ladder roles; only their values
# come from the file instead of the committed cache):
#   ACT_SOURCE ACT_RESOLVED ACT_PF_* ACT_V0_* ... (VERSION INDEX ETCD)
#   ACT_<CLASS>_LINK / _DELTA / _MECHANIC
# Fails closed: no file, too old, invalid, or the chain missing an act.
# A cache-sourced file never passes as a fresh resolution: the label says
# so, and ACT_SOURCE=cache is what a suite prints at start and at the end.
act_pairs_load() {
  local f="${1:-$(pairs_default_file)}" max_h="${2:-${OPERAND_PAIRS_MAX_AGE_H:-24}}"
  local role class up r ts now age k fr to_
  [ -r "$f" ] \
    || fail "no resolved act pairs at $f — resolve them first (host: make update-pairs; add OPERAND_PIN_OFFLINE=1 to use the labelled committed cache)"
  pairs_check "$f" || fail "the act pairs in $f are not a valid chain — re-resolve (make update-pairs)"
  ACT_SOURCE="$(pairs_get "$f" pairs.source)"
  ACT_CACHE_RESOLVED="$(pairs_get "$f" pairs.cache.resolved)"
  ACT_RESOLVED="$(pairs_get "$f" pairs.resolved)"
  ts="$(date -u -d "$ACT_RESOLVED" +%s 2>/dev/null || true)"
  [ -n "$ts" ] || fail "pairs.resolved '$ACT_RESOLVED' in $f is not a timestamp"
  now="$(date -u +%s)"
  age=$(( (now - ts) / 3600 ))
  [ "$age" -le "$max_h" ] \
    || fail "the act pairs in $f were resolved $age h ago ($ACT_RESOLVED; limit ${max_h}h, OPERAND_PAIRS_MAX_AGE_H) — re-resolve at run start (make update-pairs)"
  for role in "${ACT_PAIR_ROLES[@]}"; do
    r="${role^^}"
    for k in version index etcd; do
      printf -v "ACT_${r}_${k^^}" '%s' "$(pairs_get "$f" "rung.$role.$k")"
    done
  done
  for class in patch replace delivered; do
    up="${class^^}"
    read -r fr to_ _ <<<"$(act_pair_expect "$class")"
    printf -v "ACT_${up}_LINK" '%s' "$(pairs_get "$f" "pair.$class.link")"
    printf -v "ACT_${up}_DELTA" '%s' "$(etcd_delta "$(pairs_get "$f" "rung.$fr.etcd")" "$(pairs_get "$f" "rung.$to_.etcd")")"
    printf -v "ACT_${up}_MECHANIC" '%s' "$(pairs_get "$f" "pair.$class.mechanic")"
  done
  # Re-point the rung variables the suites use (V0 = the first channel's
  # resolved release, V1 = the second, V2 = the top) at the resolved chain.
  ETCD_DELIVERED_V0="$ACT_V0_VERSION"; ETCD_VERSION_V0="$ACT_V0_ETCD"; ETCD_IMAGE_V0_DIGEST="$ACT_V0_INDEX"
  ETCD_DELIVERED_V1="$ACT_V1_VERSION"; ETCD_VERSION_V1="$ACT_V1_ETCD"; ETCD_IMAGE_V1_DIGEST="$ACT_V1_INDEX"
  ETCD_DELIVERED_V2="$ACT_V2_VERSION"; ETCD_VERSION_V2="$ACT_V2_ETCD"; ETCD_IMAGE_V2_DIGEST="$ACT_V2_INDEX"
  ETCD_IMAGE_V0="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V0_DIGEST"
  ETCD_IMAGE_V1="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V1_DIGEST"
  ETCD_IMAGE_V2="$ETCD_IMAGE_REPO@$ETCD_IMAGE_V2_DIGEST"
  ETCD_IMAGE_V0_RESPIN="$ETCD_RESPIN_REPO@$ETCD_IMAGE_V0_DIGEST"
  ETCD_IMAGE_V1_RESPIN="$ETCD_RESPIN_REPO@$ETCD_IMAGE_V1_DIGEST"
  ETCD_DELIVERED_PATCH="$(bump_patch "$ETCD_DELIVERED_V0" 1)"
  ETCD_IMAGE_PF_DIGEST="$ACT_PF_INDEX"; ETCD_VERSION_PF="$ACT_PF_ETCD"; ETCD_DELIVERED_PF="$ACT_PF_VERSION"
  ETCD_IMAGE_PF="$ETCD_IMAGE_REPO@$ETCD_IMAGE_PF_DIGEST"
  ACT_PAIRS_FILE="$f"
  act_pairs_label
}

# act_pairs_resolve_and_load — RESOLVE the chain at run start (the host-side
# suites: the AWS update suite), then load it. The resolver is
# scripts/operand-pin.sh pairs: a live graph resolution, or — with
# OPERAND_PIN_OFFLINE=1 — the committed CACHE, which the label then says.
# OPERAND_PAIRS_REUSE=1 loads an existing, still-fresh pairs file instead
# of resolving again (act_pairs_load enforces the age limit). Fails closed:
# a resolver failure stops the suite, never falls back to the cache.
act_pairs_resolve_and_load() {
  local f; f="$(pairs_default_file)"
  if [ -n "${OPERAND_PAIRS_REUSE:-}" ] && [ -r "$f" ]; then
    log "reusing the existing act pairs file $f (OPERAND_PAIRS_REUSE)"
  else
    log "resolving the act pairs at run start (scripts/operand-pin.sh pairs${OPERAND_PIN_OFFLINE:+ — OFFLINE: the committed cache})"
    "${ROOT:?}/scripts/operand-pin.sh" pairs --out "$f" >/dev/null \
      || fail "the act pairs did not resolve (above) — nothing falls back to the cache silently; fix the cause, or set OPERAND_PIN_OFFLINE=1 to run on the labelled committed cache"
  fi
  act_pairs_load "$f"
}

# act_pairs_label — the self-label every run prints (start and finish)
act_pairs_label() {
  if [ "$ACT_SOURCE" = cache ]; then
    log "ACT PAIRS: source=CACHE (the committed last-resolved chain, scripts/operand-pairs.cache.env, first resolved live ${ACT_CACHE_RESOLVED:-at an unrecorded time} — NOT a fresh graph resolution; edges not re-verified) emitted=$ACT_RESOLVED file=$ACT_PAIRS_FILE"
  else
    log "ACT PAIRS: source=live (this run's graph resolution) resolved=$ACT_RESOLVED file=$ACT_PAIRS_FILE"
  fi
  log "  replace   $ACT_V0_VERSION (etcd $ACT_V0_ETCD) -> $ACT_PF_VERSION (etcd $ACT_PF_ETCD)  link=$ACT_REPLACE_LINK delta=$ACT_REPLACE_DELTA => $ACT_REPLACE_MECHANIC"
  log "  patch     $ACT_PF_VERSION (etcd $ACT_PF_ETCD) -> $ACT_V1_VERSION (etcd $ACT_V1_ETCD)  link=$ACT_PATCH_LINK delta=$ACT_PATCH_DELTA => $ACT_PATCH_MECHANIC"
  log "  delivered $ACT_V1_VERSION (etcd $ACT_V1_ETCD) -> $ACT_V2_VERSION (etcd $ACT_V2_ETCD)  link=$ACT_DELIVERED_LINK delta=$ACT_DELIVERED_DELTA => $ACT_DELIVERED_MECHANIC"
}

# respin_digests — the composed-index digests a respin run owes, one per
# line: the committed tops' V0/V1 (what the cache-driven suites use), the
# committed act-pair chain's v0/v1 and — when a valid pairs file stands —
# the resolved chain's v0/v1 (the rungs the update suites respin); duplicates
# collapse.
respin_digests() {
  local f; f="$(pairs_default_file)"
  {
    printf '%s\n' "$ETCD_IMAGE_V0_DIGEST" "$ETCD_IMAGE_V1_DIGEST"
    pairs_get "$OCP_PAIRS_CACHE_FILE" rung.v0.index
    pairs_get "$OCP_PAIRS_CACHE_FILE" rung.v1.index
    if [ -r "$f" ] && pairs_check "$f" 2>/dev/null; then
      pairs_get "$f" rung.v0.index
      pairs_get "$f" rung.v1.index
    fi
  } | awk '!seen[$0]++' # lint-ok: pipefail
}

# ladder_rungs — "<version> <index>" per cached rung a publisher owes: each
# channel's resolved top plus every rung of the committed act-pair chain
# (the update suites' chain starts from them offline); duplicates collapse.
ladder_rungs() {
  local xy r
  {
    for xy in "${OCP_CHANNELS[@]}"; do
      printf '%s %s\n' "${OCP_CACHE_VERSION[$xy]}" "${OCP_CACHE_INDEX[$xy]}"
    done
    for r in "${ACT_PAIR_ROLES[@]}"; do
      printf '%s %s\n' "$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$r.version")" "$(pairs_get "$OCP_PAIRS_CACHE_FILE" "rung.$r.index")"
    done
  } | awk '!seen[$1]++' # lint-ok: pipefail
}

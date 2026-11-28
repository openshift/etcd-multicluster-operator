#!/usr/bin/env bash
# shellcheck disable=SC2016 # the AWS --query JMESPath literals carry backticks
# Whole-fleet lifecycle (#45, Task 0.6). Run on the HOST, against the
# site binding. Every step is idempotent and re-runnable: a failed step
# stops the run with its exit code and the fix-and-re-run hint, and the
# step markers (=== STEP / === STEP EXIT) land in the binding's state
# dir fleet.log.
#
#   scripts/aws/fleet.sh up [--sanity]
#                               preflight -> cluster VPCs (parallel) ->
#                               vip VPC -> TGW -> attach (vip included) ->
#                               clusters (the control member first when
#                               the shape has one, data planes parallel)
#                               -> registry -> deploy -> verify; with
#                               --sanity the final step is the light
#                               sanity check instead of verify.sh (plain
#                               up is unchanged)
#   scripts/aws/fleet.sh park   zero harness quorums (operators live, so
#                               their finalizers clean up) -> LBC down ->
#                               STS down -> record the fleet clusters'
#                               OIDC provider ARNs -> clusters destroy ->
#                               delete exactly those providers -> assert
#                               no cluster, no fleet NLB, no orphan EBS.
#                               Keeps VPCs/TGW/bastions (D7: ~$10/day).
#   scripts/aws/fleet.sh down   park -> TGW down (attachments drained) ->
#                               network destroy (vip included) -> registry
#                               down -> runner role down -> mgmt control
#                               role down -> status --expect-empty
#   scripts/aws/fleet.sh sanity the light up-and-communicating check (no
#                               quorums, no suites): clusters ACTIVE +
#                               /readyz, the deploy landed (when it ran),
#                               mgmt -> every dp API privately over the
#                               TGW, a dp node-to-node ring over the TGW.
#                               Read-only except one throwaway namespace
#                               per cluster; either identity may run it
#   scripts/aws/fleet.sh cycle [n]
#                               refuse to start on a non-empty footprint,
#                               then n x ( up --sanity -> down ->
#                               status --expect-empty ), default n=2, one
#                               === CYCLE i/n up|down|empty marker pair
#                               per phase with its wall-clock recorded,
#                               ending CYCLE_RESULT: <n> cycles, rc=<rc>.
#                               A failure stops the cycle at the failing
#                               phase and KEEPS the fleet as it is — no
#                               auto-cleanup that could hide the leftover
#   scripts/aws/fleet.sh status [--expect-empty]
#                               one line per resource class, in down's
#                               teardown order, everything scoped to the
#                               fleet's names or tags (the oidc count is
#                               the union of the live issuers, the
#                               recorded ARNs and the eksctl-tagged
#                               providers); with --expect-empty any
#                               non-zero count exits 1
#
# IDENTITY: the whole-fleet lifecycle (up/park/down/cycle) runs under
# the BUILD profile and REFUSES the harness-runner identity — down ends
# with runner-down (a cycle under the runner would delete the role it is
# using), and up creates IAM/OIDC the runner policy may not allow. Only
# the e2e chain runs under the runner (D4). status and sanity run under
# either identity.
#
# The account is shared (a ROSA cluster, other fleets, ~50 OIDC
# providers that are not ours): park/down only ever touch resources
# NAMED for $FLEET or tagged eqo:fleet=$FLEET, plus OIDC providers whose
# exact ARNs were recorded in state before the clusters were deleted —
# never a pattern delete.
#
# MGMT-OPTIONAL (D2a, ADR-0047): every verb enumerates the SHAPE
# (AWS_CLUSTERS/DATA_PLANES), so a fleet without an EKS control member
# builds, parks, tears down and status-checks correctly: up creates the
# data planes only, park/down enumerate what exists, status/--expect-empty
# count the same classes, and the keep-set logic is unchanged. sanity
# skips the control-plane-sourced checks with a note when the shape has
# no EKS control member (the external control plane's paths are the
# OpenShift layer's).
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/../lib.sh"     # log, fail, wait_for
# shellcheck source-path=SCRIPTDIR
source "$(dirname "$0")/lib.sh"        # awsx, fleet params, binding state dir
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1091
source "$(dirname "$0")/probe-lib.sh"  # run_pod, tcp_from, api_private_any (shared with verify.sh)
set -euo pipefail

usage() {
  cat >&2 <<EOF
usage: $0 up [--sanity] | park | down | sanity | cycle [n] | status [--expect-empty]
planes: ${AWS_CLUSTERS[*]}
EOF
  exit 2
}
[ $# -ge 1 ] || usage
CMD="$1"; shift
UP_SANITY=0
CYCLES=2
case "$CMD" in
  up)
    case "${1:-}" in
      "") ;;
      --sanity) UP_SANITY=1; shift ;;
      *) usage ;;
    esac
    [ $# -eq 0 ] || usage ;;
  park|down|sanity) [ $# -eq 0 ] || usage ;;
  cycle)
    if [ $# -gt 0 ]; then
      case "$1" in ''|*[!0-9]*) usage ;; esac
      CYCLES="$1"; shift
      [ "$CYCLES" -ge 1 ] || usage
      [ $# -eq 0 ] || usage
    fi ;;
  status) case "${1:-}" in ""|--expect-empty) ;; *) usage ;; esac ;;
  *) usage ;;
esac

DPS=()
for c in "${AWS_CLUSTERS[@]}"; do
  if is_data_plane "$c"; then DPS+=("$c"); fi
done
NLB_NAME="$FLEET-vip"
FLEET_LOG="$AWS_STATE_DIR/fleet.log"
OIDC_STATE="$AWS_STATE_DIR/oidc-providers"
ACCOUNT_ID=""

account_id() {
  if [ -z "$ACCOUNT_ID" ]; then
    ACCOUNT_ID="$(awsx sts get-caller-identity --query Account --output text)"
    [ -n "$ACCOUNT_ID" ] || fail "could not resolve the AWS account id"
  fi
  printf '%s' "$ACCOUNT_ID"
}

# --- step runner -------------------------------------------------------------
# step <name> <argv...> — run one step, its output teed to $FLEET_LOG
# between the marker pair; a failed step stops the run (every step is
# idempotent, so re-running the verb resumes at the failure). The
# pipeline's status is the step's (pipefail: the rightmost nonzero — tee
# does not fail).
step() {
  local name="$1"; shift
  local rc=0
  printf '=== STEP %s\n' "$name" | tee -a "$FLEET_LOG"
  "$@" 2>&1 | tee -a "$FLEET_LOG" || rc=$?
  printf '=== STEP EXIT %s rc=%d\n' "$name" "$rc" | tee -a "$FLEET_LOG"
  [ "$rc" -eq 0 ] \
    || fail "step $name failed (rc=$rc) — fix and re-run '$0 $CMD'; every step is idempotent"
}

# --- up ----------------------------------------------------------------------
preflight_step()   { "$AWS_DIR/preflight.sh"; }
network_fleet()    { "$AWS_DIR/network.sh" create fleet; }
network_vip()      { "$AWS_DIR/network.sh" create "$VIP_VPC_NAME"; }
tgw_up_step()      { "$AWS_DIR/tgw.sh" up; }
tgw_attach_step()  { "$AWS_DIR/tgw.sh" attach fleet; }

# clusters_step — the control member first when the shape has one (the
# control plane every data plane's deploy talks to), then every data
# plane in parallel, all waited. A mgmt-optional shape (D2a, ADR-0047)
# has no control member: the data planes are all there is, and the
# control plane is the external cluster the launch passes to deploy.sh.
clusters_step() {
  local c pid rc=0
  local -a pids=()
  local -a failed=()
  local i
  if has_mgmt; then
    "$AWS_DIR/clusters.sh" create "$MGMT_CLUSTER"
  else
    log "no EKS control member in the shape — creating the data planes only (the control plane is external, D2a/ADR-0047)"
  fi
  # Staggered starts: four eksctl processes refreshing the same `aws login`
  # session at once drew a 429 from Signin CreateOAuth2Token, and dp2's
  # eksctl died mid-wait while its stack went on to CREATE_COMPLETE (#45 L6,
  # cycle 1/2 up).
  for c in "${DPS[@]}"; do
    "$AWS_DIR/clusters.sh" create "$c" &
    pids+=($!)
    sleep 20
  done
  for i in "${!pids[@]}"; do
    wait "${pids[$i]}" || failed+=("${DPS[$i]}")
  done
  # One serial retry per failed plane: create_one is idempotent (an existing
  # cluster is waited ACTIVE, then its kubeconfig/SG/access-entry/pool steps
  # run), so a transient client-side failure converges here instead of
  # failing the whole up.
  for c in "${failed[@]}"; do
    log "$c: create failed in the parallel pass — one serial retry (idempotent)"
    "$AWS_DIR/clusters.sh" create "$c" || rc=1
  done
  [ "$rc" -eq 0 ] || fail "one or more data-plane cluster creates failed after a retry (see the logs above)"
  log "every cluster created (${MGMT_CLUSTER:+$MGMT_CLUSTER first, }data planes parallel${failed[*]:+; retried: ${failed[*]}})"
}
registry_step()    { "$AWS_DIR/registry.sh" all; }
deploy_step()      { "$AWS_DIR/deploy.sh" all; }
verify_step()      { "$AWS_DIR/verify.sh"; }

up() {
  log "fleet up: $FLEET in $AWS_REGION (profile $AWS_PROFILE); log: ${FLEET_LOG#"$ROOT"/}"
  step preflight     preflight_step
  step network-fleet network_fleet
  step network-vip   network_vip
  step tgw           tgw_up_step
  step tgw-attach    tgw_attach_step
  step clusters      clusters_step
  step registry      registry_step
  step deploy        deploy_step
  if [ "$UP_SANITY" = 1 ]; then
    # the light up-and-communicating check instead of the full verify
    # (#45 C5: the cycle passes need no in-cluster suites)
    step sanity       sanity_step
    log "fleet up: complete ($FLEET in $AWS_REGION; sanity green)"
  else
    step verify       verify_step
    log "fleet up: complete ($FLEET in $AWS_REGION)"
  fi
}

# --- park --------------------------------------------------------------------
# Zero harness quorums with the operators live (their finalizers retire
# the NLB listeners/target groups, the quorum namespaces and the member
# PVCs); the shared helper lives in the e2e lib (#39 owns its collapse).
quorums_zero_step() {
  # Re-run safe: once the clusters are gone there is no quorum to clear,
  # and the suite lib's STS preflight would fail against a missing mgmt
  # (the first live down's resume stopped exactly there, #45 L6).
  if [ "$(fleet_cluster_count)" = 0 ]; then
    log "no $FLEET-* cluster — no harness quorums to clear"
    return 0
  fi
  # shellcheck disable=SC1091 # the suite lib (sourced, not run)
  source "$ROOT/harness/aws/e2e/lib.sh"
  clear_harness_quorums
}

# fleet_cluster_count — live $FLEET-* EKS clusters (park's re-run guard)
fleet_cluster_count() {
  awsx eks list-clusters --query 'clusters' --output text \
    | tr '\t' '\n' | grep -c "^$FLEET-" || true
}
lbc_down_step() { "$AWS_DIR/lbc.sh" down; }
sts_down_step()  { "$AWS_DIR/sts.sh" down; }

# record_oidc_providers — BEFORE the clusters go: the exact ARNs of the
# IAM OIDC providers of $FLEET-* clusters, saved to state. Deletion later
# touches only these ARNs — the account holds ~50 providers that belong
# to other people, so OIDC providers are never pattern-deleted.
record_oidc_providers() {
  local name issuer
  # MERGE, never truncate: a park re-run after the clusters are gone finds
  # no issuers, and truncating would erase the only list deletion trusts —
  # a park that failed between oidc-record and oidc-delete would then leak
  # the providers on resume (#45 L6). Duplicates are folded below.
  touch "$OIDC_STATE"
  while read -r name; do
    [ -n "$name" ] || continue
    issuer="$(awsx eks describe-cluster --name "$name" \
      --query 'cluster.identity.oidc.issuer' --output text 2>/dev/null || true)"
    [ -n "$issuer" ] && [ "$issuer" != None ] || continue
    printf 'arn:aws:iam::%s:oidc-provider/%s\n' "$(account_id)" "${issuer#https://}" >> "$OIDC_STATE"
  done < <(awsx eks list-clusters --query 'clusters' --output text \
             | tr '\t' '\n' | grep "^$FLEET-" || true)
  sort -u -o "$OIDC_STATE" "$OIDC_STATE"
  log "recorded $(grep -c . "$OIDC_STATE" || true) fleet OIDC provider ARN(s) to ${OIDC_STATE#"$ROOT"/}"
}
oidc_record_step() { record_oidc_providers; }

clusters_destroy_step() { "$AWS_DIR/clusters.sh" destroy; }

# delete_recorded_oidc_providers — exactly the ARNs recorded above, each
# checked before deletion; an absent provider is reported, not failed.
delete_recorded_oidc_providers() {
  local arn
  if [ ! -f "$OIDC_STATE" ]; then
    log "no recorded OIDC providers (park never ran here)"
    return 0
  fi
  while read -r arn; do
    [ -n "$arn" ] || continue
    if awsx iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" >/dev/null 2>&1; then
      awsx iam delete-open-id-connect-provider --open-id-connect-provider-arn "$arn"
      log "OIDC provider $arn deleted (recorded for this fleet)"
    else
      log "OIDC provider $arn already gone"
    fi
  done < "$OIDC_STATE"
  # Every recorded provider is now gone: empty the record so the merge in
  # record_oidc_providers does not carry dead ARNs into the next cycle
  # (the second live down recorded 10 — 5 live + 5 from cycle 0).
  : > "$OIDC_STATE"
}
oidc_delete_step() { delete_recorded_oidc_providers; }

# park_asserts — the parked shape: no cluster, no fleet NLB, no member
# EBS volume left available (the CSI driver's residue).
park_asserts() {
  local n
  n="$(awsx eks list-clusters --query 'clusters' --output text \
         | tr '\t' '\n' | grep -c "^$FLEET-" || true)"
  [ "$n" = 0 ] || fail "park: $n $FLEET-* cluster(s) remain"
  log "park: no $FLEET-* cluster remains"
  n="$("$AWS_DIR/nlb.sh" pool 2>/dev/null | grep -c . || true)"
  [ "$n" = 0 ] || fail "park: $n fleet NLB(s) remain ($NLB_NAME-*)"
  log "park: no fleet NLB remains ($NLB_NAME-*)"
  n="$(awsx ec2 describe-volumes \
         --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=*" \
         --query 'length(Volumes[?State==`available`])' --output text)"
  [ "$n" = 0 ] || fail "park: $n available member EBS volume(s) remain"
  log "park: no available member EBS volume remains"
}
park_asserts_step() { park_asserts; }

park() {
  log "park: zeroing the fleet but keeping VPC/TGW/bastions ($FLEET in $AWS_REGION)"
  step quorums-zero      quorums_zero_step
  step lbc-down          lbc_down_step
  step sts-down          sts_down_step
  step oidc-record       oidc_record_step
  step clusters-destroy  clusters_destroy_step
  step oidc-delete       oidc_delete_step
  step park-asserts      park_asserts_step
  log "park: complete — network intact, clusters gone (re-up: '$0 up' resumes at clusters)"
}

# --- down --------------------------------------------------------------------
# tgw_down_step — tgw.sh down detaches every attachment (waiting per
# attachment) and deletes the TGW; the belt is a bounded wait for ZERO
# attachments in any state on the fleet TGW before the VPCs go.
wait_attachments_gone() {
  local tgw n deadline
  tgw="$(awsx ec2 describe-transit-gateways \
    --filters "Name=tag:Name,Values=$TGW_NAME" \
      "Name=state,Values=pending,available,modifying" \
    --query 'TransitGateways[0].TransitGatewayId' --output text 2>/dev/null || true)"
  if [ -z "$tgw" ] || [ "$tgw" = None ]; then
    log "no TGW $TGW_NAME"
    return 0
  fi
  deadline=$(( $(date +%s) + 600 ))
  while :; do
    # Live attachments only: AWS keeps `deleted` attachments listed for a
    # while, and counting them failed the first live down with "still has
    # 6 attachment(s)" when all six were already deleted (#45 L6).
    n="$(awsx ec2 describe-transit-gateway-vpc-attachments \
      --filters "Name=transit-gateway-id,Values=$tgw" \
        "Name=state,Values=pendingAcceptance,pending,available,modifying,deleting,rollingBack,failing" \
      --query 'length(TransitGatewayVpcAttachments)' --output text 2>/dev/null || true)"
    if [ "${n:-0}" = 0 ]; then return 0; fi
    [ "$(date +%s)" -lt "$deadline" ] || fail "TGW $tgw still has $n attachment(s) after 600s"
    sleep 10
  done
}
tgw_down_step() {
  "$AWS_DIR/tgw.sh" down
  wait_attachments_gone
}
network_destroy_step() { "$AWS_DIR/network.sh" destroy fleet; }
registry_down_step()  { "$AWS_DIR/registry.sh" down; }
runner_down_step()    { "$AWS_DIR/sts.sh" runner-down; }
mgmt_role_down_step() { "$AWS_DIR/lbc.sh" mgmt-role-down; }

down() {
  log "down: full teardown of $FLEET in $AWS_REGION (park, then the network and the identities)"
  park
  step tgw-down          tgw_down_step
  step network-destroy   network_destroy_step
  step registry-down     registry_down_step
  step runner-down       runner_down_step
  step mgmt-role-down    mgmt_role_down_step
  step status-expect-empty status_fleet --expect-empty
  log "down: complete — $FLEET is gone from $AWS_REGION"
}

# --- sanity ------------------------------------------------------------------
# The light "up and can communicate" check (#45, owner directive
# 2026-11-21: "a little sanity check the clusters are up and can
# communicate" — no internal-to-cluster suites): every cluster ACTIVE
# and answering /readyz, the deploy landed (when it ran), mgmt reaching
# every data-plane API privately over the TGW, and a data-plane
# node-to-node ring over the TGW. NO quorums, NO EtcdCluster, NO NLB.
# Its only write is one throwaway namespace per cluster (eqo-sanity),
# deleted by the EXIT trap even on failure; read-only otherwise, and
# allowed under either identity (build or harness runner).
#
# Budget: <= 10 min on a fresh fleet. The planes keep no warm node
# (ADR-0036), so a probe pod on an empty plane makes Karpenter launch
# one — the ring's listener pods are created in PARALLEL and each wait
# budgets 2 * NODE_LAUNCH_S.
SANE_NS=eqo-sanity
# One port inside the NodePort range the cluster SGs admit from
# FLEET_SUMMARY_CIDR (members advertise their NodePorts in the same
# range; on a fresh fleet nothing is bound there).
SANITY_PORT="${SANITY_PORT:-31777}"
KCFG="$AWS_STATE_DIR/kubeconfig"
# The EKS control member, EMPTY on a mgmt-optional shape (D2a,
# ADR-0047): the control-plane-sourced checks below then skip with a
# note — the external control plane's paths to the planes are the
# OpenShift layer's (mco-rosa-preflight / mco-rosa-verify).
MGMT="$MGMT_CLUSTER"
# probe-lib.sh's run_pod/tcp_from/api_private_any read these
NS="$SANE_NS"

kc() { local c="$1"; shift; kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" "$@"; }

sanity_passed=0
sanity_failures=0

# sanity_check <label> <command...> — verify.sh's check shape: up to 3
# tries, retries reported, a FAIL line per exhausted label.
sanity_check() {
  local label="$1" try; shift
  for try in 1 2 3; do
    if "$@" >/dev/null 2>&1; then
      if [ "$try" -gt 1 ]; then printf 'PASS  %s (try %d)\n' "$label" "$try"
      else printf 'PASS  %s\n' "$label"; fi
      sanity_passed=$((sanity_passed + 1))
      return 0
    fi
    sleep 5
  done
  printf 'FAIL  %s\n' "$label"
  sanity_failures=$((sanity_failures + 1))
}

sanity_cleanup() {
  local c
  for c in ${MGMT:+"$MGMT"} "${DPS[@]}"; do
    kubectl --kubeconfig "$KCFG" --context "$FLEET-$c" \
      delete namespace "$SANE_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}

cluster_active() { # <cluster>
  [ "$(awsx eks describe-cluster --name "$FLEET-$1" \
    --query 'cluster.status' --output text 2>/dev/null)" = ACTIVE ]
}

# /readyz through the binding's kubeconfig — the caller's own identity,
# so it works under the runner too
api_readyz() { # <cluster>
  [ "$(kc "$1" get --raw /readyz 2>/dev/null || true)" = ok ]
}

deployment_available() { # <cluster> <namespace> <deployment> (bounded wait)
  kc "$1" -n "$2" wait --for=condition=Available "deployment/$3" --timeout=30s >/dev/null 2>&1
}

control_deployed() {
  kc "$MGMT" -n etcd-multicluster-operator \
    get deployment etcd-multicluster-operator-controller-manager >/dev/null 2>&1
}

# member_deployed_count — planes whose member operator Deployment
# exists (sanity's mgmt-optional gate: the member signal is plane-side
# and survives a shape without an EKS control member).
member_deployed_count() {
  local c n=0
  for c in "${DPS[@]}"; do
    kc "$c" -n etcd-multicluster-member-operator \
      get deployment etcd-multicluster-member-operator-controller-manager \
      >/dev/null 2>&1 && n=$((n + 1))
  done
  echo "$n"
}

dataplane_ready() { # <plane>
  [ "$(kc "$MGMT" get dataplane "$1" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)" = True ]
}

# sanity_ring — a hostNetwork listener pod on every data plane (created
# in PARALLEL: an empty plane launches a node per pod), then a client on
# each plane TCP-connecting to the NEXT plane's listener node — a ring
# derived from DATA_PLANES (on this shape dp1->dp2->dp3->dp4->dp1),
# never hard-coded. The probe image has socat (nc is absent).
sanity_ring() {
  local c pid rc=0 i src dst dst_ip
  local -a pids=()
  for c in "${DPS[@]}"; do
    run_pod "$c" listener true "" \
      "exec socat TCP-LISTEN:$SANITY_PORT,fork,reuseaddr EXEC:/bin/true" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || rc=1
  done
  [ "$rc" -eq 0 ] || fail "sanity: a ring listener pod did not start (see the logs above)"
  local -a ring=("${DPS[@]}")
  local n=${#ring[@]}
  for ((i = 0; i < n; i++)); do
    src="${ring[$i]}"
    dst="${ring[$(( (i + 1) % n ))]}"
    dst_ip="$(kc "$dst" -n "$NS" get pod listener -o jsonpath='{.status.hostIP}' 2>/dev/null || true)"
    if [ -z "$dst_ip" ]; then
      printf 'FAIL  %s -> %s ring listener has no node IP\n' "$src" "$dst"
      sanity_failures=$((sanity_failures + 1))
      continue
    fi
    sanity_check "$src -> $dst node $dst_ip:$SANITY_PORT (node-to-node over TGW)" \
      tcp_from "$src" "$dst_ip" "$SANITY_PORT" listener
  done
}

sanity() {
  local c ep host
  [ -f "$KCFG" ] || fail "sanity: no fleet kubeconfig at $KCFG — run 'clusters.sh kubeconfig' first"
  [ "$SANITY_PORT" -ge "$NODEPORT_RANGE_START" ] && [ "$SANITY_PORT" -le "$NODEPORT_RANGE_END" ] \
    || fail "sanity: SANITY_PORT $SANITY_PORT is outside the NodePort range the cluster SGs admit ($NODEPORT_RANGE_START-$NODEPORT_RANGE_END)"
  trap sanity_cleanup EXIT
  log "sanity: the light up-and-communicating check (no quorums, no suites)"

  # 1. every cluster ACTIVE, and its API answers /readyz through the
  #    binding's kubeconfig.
  for c in "${AWS_CLUSTERS[@]}"; do
    sanity_check "$c: cluster $FLEET-$c ACTIVE" cluster_active "$c"
    sanity_check "$c: API answers /readyz (binding kubeconfig)" api_readyz "$c"
  done

  # 2. the deploy landed — the cheap signals, skipped with a note when
  #    up ran without deploy (sanity also serves as a mid-build check).
  #    On a mgmt-optional shape the control-operator and Dataplane
  #    signals are the external control plane's own layer's; the
  #    member-operator signal is plane-side and still checked when the
  #    EKS-side deploy ran.
  if ! has_mgmt; then
    if [ "$(member_deployed_count)" -gt 0 ]; then
      log "sanity: no EKS control member in the shape — the control-operator and Dataplane checks are the external control plane's own layer's; skipped"
      for c in "${DPS[@]}"; do
        sanity_check "$c: member operator Deployment Available" \
          deployment_available "$c" etcd-multicluster-member-operator etcd-multicluster-member-operator-controller-manager
      done
    else
      log "sanity: operators not deployed — deploy checks skipped (up without deploy, or mid-build)"
    fi
  elif control_deployed; then
    sanity_check "mgmt: control operator Deployment Available" \
      deployment_available "$MGMT" etcd-multicluster-operator etcd-multicluster-operator-controller-manager
    for c in "${DPS[@]}"; do
      sanity_check "$c: member operator Deployment Available" \
        deployment_available "$c" etcd-multicluster-member-operator etcd-multicluster-member-operator-controller-manager
      sanity_check "$c: Dataplane Ready=True" dataplane_ready "$c"
    done
  else
    log "sanity: operators not deployed on mgmt — deploy checks skipped (up without deploy, or mid-build)"
  fi

  # 3. mgmt -> every data-plane API private endpoint over the TGW: probe
  #    ALL in-use EKS API ENIs (EKS rotates them; any one answering
  #    passes, three tries each) — verify.sh's proven form, shared
  #    through probe-lib.sh. Skipped on a mgmt-optional shape (no
  #    in-fleet source for the probe; the external control plane's
  #    reachability is proven by its own layer).
  if has_mgmt; then
    run_pod "$MGMT" client false "" 'exec sleep infinity'
    for c in "${DPS[@]}"; do
      ep="$(awsx eks describe-cluster --name "$FLEET-$c" --query cluster.endpoint --output text)"
      host="${ep#https://}"
      read -r -a pips <<<"$(awsx ec2 describe-network-interfaces \
        --filters "Name=description,Values=Amazon EKS $FLEET-$c" "Name=status,Values=in-use" \
        --query 'NetworkInterfaces[].PrivateIpAddress' --output text | tr '\t\n' '  ')"
      sanity_check "mgmt -> $c API private endpoint over TGW (one of: ${pips[*]:-none})" \
        api_private_any "$ep" "$host" "${pips[@]}"
    done
  fi

  # 4. the data-plane node-to-node ring over the TGW.
  sanity_ring

  printf '== sanity: %d passed, %d failed\n' "$sanity_passed" "$sanity_failures"
  if [ "$sanity_failures" -gt 0 ]; then
    fail "sanity: $sanity_failures check(s) failed"
  fi
  log "sanity: the fleet is up and its planes communicate"
}
sanity_step() { sanity; }

# --- cycle -------------------------------------------------------------------
# cycle <n> (default 2): refuse to start on a non-empty footprint (a
# cycle must start from empty so anything left after it is provably its
# own), then n x ( up --sanity -> down -> status --expect-empty ). One
# === CYCLE i/n up|down|empty marker pair per phase, its wall-clock
# recorded in the EXIT line (recorded, never asserted), and a final
# CYCLE_RESULT line. On a failure the cycle STOPS at the failing phase
# and the fleet is left exactly as the failure left it — no
# auto-cleanup that could hide the leftover; every phase is idempotent,
# so re-running the failed verb and then the cycle resumes.
CY_I=0
CY_N=0
CY_PHASE=""

cycle_phase() { # cycle_phase <label> <argv...>
  local label="$1"; shift
  local rc=0 t0 t1
  CY_PHASE="$label"
  t0="$(date +%s)"
  printf '=== CYCLE %d/%d %s\n' "$CY_I" "$CY_N" "$label" | tee -a "$FLEET_LOG"
  # a subshell: a failing phase (its steps call fail) must stop the
  # cycle, not the script before CYCLE_RESULT prints
  ( "$@" ) || rc=$?
  t1="$(date +%s)"
  printf '=== CYCLE EXIT %d/%d %s rc=%d (%ds)\n' "$CY_I" "$CY_N" "$label" "$rc" "$((t1 - t0))" | tee -a "$FLEET_LOG"
  return "$rc"
}
cycle_up_step()   { up; }   # cycle always runs the up phases with --sanity
cycle_down_step() { down; }
# the empty phase's table goes to the log too (status itself does not
# tee; the up/down phases' steps already do)
cycle_empty_step() { status_fleet --expect-empty | tee -a "$FLEET_LOG"; }

cycle() {
  local n="$CYCLES" i rc=0 finished=0
  log "cycle: $n x (up --sanity -> down -> status --expect-empty), $FLEET in $AWS_REGION"
  if ! ( status_fleet --expect-empty ) 2>&1 | tee -a "$FLEET_LOG"; then
    fail "cycle: the footprint above is not empty — a cycle must start from empty so anything left after it is provably its own; run '$0 down' first (or clean the classes named above) and re-run"
  fi
  UP_SANITY=1
  for i in $(seq 1 "$n"); do
    CY_I="$i"; CY_N="$n"; rc=0
    cycle_phase up    cycle_up_step    || { rc=$?; break; }
    cycle_phase down  cycle_down_step  || { rc=$?; break; }
    cycle_phase empty cycle_empty_step || { rc=$?; break; }
    finished=$((finished + 1))
  done
  if [ "$rc" -eq 0 ]; then
    printf 'CYCLE_RESULT: %d cycles, rc=0\n' "$finished" | tee -a "$FLEET_LOG"
    log "cycle: complete — $finished full cycle(s), the footprint is empty again"
  else
    printf 'CYCLE_RESULT: %d cycles (stopped at cycle %d/%d, phase %s), rc=%d — the fleet is left as the failure left it\n' \
      "$finished" "$CY_I" "$CY_N" "$CY_PHASE" "$rc" | tee -a "$FLEET_LOG"
    exit "$rc"
  fi
}

# --- status ------------------------------------------------------------------
# One line per resource class, in `down`'s TEARDOWN ORDER (a reader sees
# what park removes first and what only a full down retires), everything
# scoped to the fleet's names or tags; --expect-empty exits 1 when any
# count is non-zero. The account is shared (a ROSA cluster, other
# fleets, ~50 OIDC providers that are not ours), so where a tag exists
# the count is by TAG, never by bare prefix.

# fleet_cluster_names — "$FLEET-<c>" for every member, comma-joined (the
# EC2/ELB tag-filter Values form)
fleet_cluster_names() {
  printf '%s\n' "${AWS_CLUSTERS[@]/#/$FLEET-}" | paste -sd, -
}

# fleet_vpc_ids — the VPCs tagged eqo:fleet=$FLEET (the VPC stacks tag
# their resources); gone stacks mean gone VPCs and an empty answer.
fleet_vpc_ids() {
  awsx ec2 describe-vpcs --filters "Name=tag:eqo:fleet,Values=$FLEET" \
    --query 'Vpcs[].VpcId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
}

# oidc_provider_union — the fleet's IAM OIDC providers, one ARN per line,
# as the UNION of:
#   (a) the providers of the LIVE $FLEET-* clusters' issuers (read
#       straight off the clusters, before any park could record them);
#   (b) the ARNs recorded in $OIDC_STATE that still exist (park's record
#       — the only list deletion ever touches);
#   (c) providers eksctl tagged alpha.eksctl.io/cluster-name=$FLEET-*,
#       the tag every eksctl-created cluster provider carries.
# The union is what makes the count honest: the state file is written
# only by park, so before any park the recorded-only count read 0 while
# every fleet issuer was registered (found by the supervisor reading the
# live account, 2026-11-21). (c) is a scoped TAG READ, never a pattern
# delete: deletion still touches only the exact recorded ARNs — the
# never-pattern-delete rule is unchanged.
oidc_provider_union() {
  local c issuer arn tagged
  for c in "${AWS_CLUSTERS[@]}"; do
    issuer="$(awsx eks describe-cluster --name "$FLEET-$c" \
      --query 'cluster.identity.oidc.issuer' --output text 2>/dev/null || true)"
    if [ -n "$issuer" ] && [ "$issuer" != None ]; then
      printf 'arn:aws:iam::%s:oidc-provider/%s\n' "$(account_id)" "${issuer#https://}"
    fi
  done
  if [ -f "$OIDC_STATE" ]; then
    while read -r arn; do
      [ -n "$arn" ] || continue
      if awsx iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" >/dev/null 2>&1; then
        printf '%s\n' "$arn"
      fi
    done < "$OIDC_STATE"
  fi
  while read -r arn; do
    [ -n "$arn" ] || continue
    tagged="$(awsx iam list-open-id-connect-provider-tags \
      --open-id-connect-provider-arn "$arn" \
      --query 'Tags[?Key==`alpha.eksctl.io/cluster-name`].Value' --output text 2>/dev/null || true)"
    # AWS text output: fold tabs and newlines, pad the haystack
    case " $(printf '%s' "$tagged" | tr '\t\n' '  ') " in
      *" $FLEET-"*) printf '%s\n' "$arn" ;;
    esac
  done < <(awsx iam list-open-id-connect-providers \
             --query 'OpenIDConnectProviderArns' --output text 2>/dev/null \
    | tr '\t' '\n' | grep . || true)
}

status_fleet() {
  local expect_empty=0 n tgw bad=0 ct vpcs vpcf ids
  if [ "${1:-}" = --expect-empty ]; then expect_empty=1; fi

  line() { # line <class> <count>
    printf '%-24s %s\n' "$1" "$2"
    [ "$2" = 0 ] || bad=$((bad + 1))
  }
  count_ids() { # count_ids <newline-joined ids> — the union's size
    printf '%s' "$1" | grep -c . || true
  }

  ct="$(fleet_cluster_names)"
  vpcs="$(fleet_vpc_ids)"
  vpcf=""
  if [ -n "$vpcs" ]; then vpcf="$(printf '%s\n' "$vpcs" | paste -sd, -)"; fi

  # park's order: the quorum tier (its NLBs), the fleet's IAM, then the
  # clusters (instances, volumes, ENIs, log groups), then the OIDC
  # providers. down continues with the TGW, the VPC stacks (security
  # groups, target groups, the stacks, the Elastic IPs), ECR and the key
  # material.

  n="$(awsx elbv2 describe-load-balancers \
         --query 'LoadBalancers[].LoadBalancerName' --output text 2>/dev/null \
    | tr '\t' '\n' | grep -cE "^$FLEET-vip-[0-9]+$" || true)"
  line "nlbs (pool)" "${n:-0}"

  # every $FLEET-* role: the plane LBCs, dp-admin, the mgmt control
  # operator AND the harness runner ($FLEET-harness-runner is a $FLEET-*
  # role; runner-down retires it with the rest of them).
  n="$(awsx iam list-roles --query 'Roles[].RoleName' --output text \
         | tr '\t' '\n' | grep -c "^$FLEET-" || true)"
  line "iam-roles" "${n:-0}"

  # EC2 instances in any non-terminated state tagged for the fleet: the
  # bastions (eqo:fleet) and the Auto Mode nodes (eks:eks-cluster-name).
  ids="$({ awsx ec2 describe-instances \
             --filters "Name=tag:eqo:fleet,Values=$FLEET" \
               "Name=instance-state-name,Values=pending,running,stopping,stopped" \
             --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
           awsx ec2 describe-instances \
             --filters "Name=tag:eks:eks-cluster-name,Values=$ct" \
               "Name=instance-state-name,Values=pending,running,stopping,stopped" \
             --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
         } | sort -u)"
  line "ec2-instances" "$(count_ids "$ids")"

  # EBS volumes in ANY state tagged for a fleet cluster — not only
  # `available`: a volume another state hides today would be invisible
  # to the old available-only count.
  ids="$({ awsx ec2 describe-volumes \
             --filters "Name=tag:kubernetes.io/cluster,Values=$ct" \
             --query 'Volumes[].VolumeId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
           awsx ec2 describe-volumes \
             --filters "Name=tag:eks:eks-cluster-name,Values=$ct" \
             --query 'Volumes[].VolumeId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
         } | sort -u)"
  line "ebs-volumes" "$(count_ids "$ids")"

  # ENIs whose description names a fleet cluster (the EKS API ENIs) or
  # the pool NLB (the ELB's data-plane ENIs).
  ids="$({ awsx ec2 describe-network-interfaces \
             --filters "Name=description,Values=Amazon EKS $FLEET-*" \
             --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
           awsx ec2 describe-network-interfaces \
             --filters "Name=description,Values=ELB net/$NLB_NAME-*" \
             --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null \
             | tr '\t' '\n' | grep . || true
         } | sort -u)"
  line "enis" "$(count_ids "$ids")"

  n="$(awsx eks list-clusters --query 'clusters' --output text \
         | tr '\t' '\n' | grep -c "^$FLEET-" || true)"
  line "eks-clusters" "${n:-0}"

  n="$(awsx logs describe-log-groups --log-group-name-prefix "/aws/eks/$FLEET-" \
         --query 'logGroups[].logGroupName' --output text 2>/dev/null \
    | tr '\t' '\n' | grep -c . || true)"
  line "cloudwatch-log-groups" "${n:-0}"

  n="$(oidc_provider_union | sort -u | grep -c . || true)"
  line "oidc-providers" "${n:-0}"

  tgw="$(awsx ec2 describe-transit-gateways \
    --filters "Name=tag:Name,Values=$TGW_NAME" \
      "Name=state,Values=pending,available,modifying" \
    --query 'TransitGateways[0].TransitGatewayId' --output text 2>/dev/null || true)"
  if [ -n "$tgw" ] && [ "$tgw" != None ]; then
    n="$(awsx ec2 describe-transit-gateway-vpc-attachments \
      --filters "Name=transit-gateway-id,Values=$tgw" \
        "Name=state,Values=pendingAcceptance,pending,available,modifying,deleting,rollingBack,failing" \
      --query 'length(TransitGatewayVpcAttachments)' --output text 2>/dev/null || true)"
    line "tgw + attachments" "1 (${tgw}, ${n:-0} attachments)"
  else
    line "tgw + attachments" 0
  fi

  # security groups: LBC/EKS-tagged for a fleet cluster, plus every SG in
  # a fleet VPC other than the VPC default (which dies with the VPC).
  ids="$({ awsx ec2 describe-security-groups \
             --filters "Name=tag:elbv2.k8s.aws/cluster,Values=$ct" \
             --query 'SecurityGroups[].GroupId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
           awsx ec2 describe-security-groups \
             --filters "Name=tag:aws:eks:cluster-name,Values=$ct" \
             --query 'SecurityGroups[].GroupId' --output text 2>/dev/null | tr '\t' '\n' | grep . || true
           if [ -n "$vpcf" ]; then
             awsx ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpcf" \
               --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null \
               | tr '\t' '\n' | grep . || true
           fi
         } | sort -u)"
  line "security-groups" "$(count_ids "$ids")"

  if [ -n "$vpcf" ]; then
    n="$(awsx elbv2 describe-target-groups --filters "Name=vpc-id,Values=$vpcf" \
           --query 'TargetGroups[].TargetGroupArn' --output text 2>/dev/null \
      | tr '\t' '\n' | grep -c . || true)"
  else
    n=0
  fi
  line "target-groups" "${n:-0}"

  n="$(awsx cloudformation list-stacks \
    --stack-status-filter CREATE_IN_PROGRESS CREATE_COMPLETE UPDATE_IN_PROGRESS UPDATE_COMPLETE UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_COMPLETE REVIEW_IN_PROGRESS IMPORT_IN_PROGRESS IMPORT_COMPLETE ROLLBACK_IN_PROGRESS ROLLBACK_COMPLETE \
    --query 'StackSummaries[].StackName' --output text | tr '\t' '\n' \
    | grep -cE "^($FLEET-|eksctl-$FLEET-)" || true)"
  line "cfn-stacks" "${n:-0}"

  n="$(awsx ec2 describe-addresses --filters "Name=tag:eqo:fleet,Values=$FLEET" \
         --query 'length(Addresses)' --output text 2>/dev/null || true)"
  line "elastic-ips" "${n:-0}"

  n="$(awsx kms list-aliases --query 'Aliases[].AliasName' --output text 2>/dev/null \
         | tr '\t' '\n' | grep -c "$FLEET" || true)"
  line "kms-aliases" "${n:-0}"

  n="$(awsx ecr describe-repositories --query 'repositories[].repositoryName' \
         --output text | tr '\t' '\n' | grep -c "^$ECR_PREFIX-" || true)"
  line "ecr-repositories" "${n:-0}"

  if [ "$expect_empty" = 1 ] && [ "$bad" -gt 0 ]; then
    fail "status --expect-empty: $bad resource class(es) not empty"
  fi
}

# require_build_identity — the whole-fleet lifecycle (up/park/down/cycle)
# runs under the BUILD profile (#45 C5, the cycle identity decision):
# `down` ends with runner-down — a cycle under the runner would delete
# the role it is using — and `up` creates IAM/OIDC the runner policy may
# not allow. Only the e2e chain runs under the runner (D4); status and
# sanity stay allowed under either identity. The check is on the CALLER
# IDENTITY, not the profile name: any assumed role of
# $FLEET-harness-runner is refused, and the hint names the build profile
# (the runner stanza's source_profile, read locally from ~/.aws/config
# when it resolves).
require_build_identity() {
  local arn src
  arn="$(awsx sts get-caller-identity --query Arn --output text 2>/dev/null)" \
    || fail "no valid AWS credentials for profile $AWS_PROFILE (aws login?)"
  case "$arn" in
    *"assumed-role/$FLEET-harness-runner/"*)
      src="$(aws configure get "profile.$AWS_PROFILE.source_profile" 2>/dev/null || true)"
      fail "refusing to run '$CMD' as the harness runner: down would delete the runner role it is using, and up creates IAM/OIDC beyond the runner policy — run the whole-fleet lifecycle under the build profile (AWS_PROFILE=${src:-<binding build profile>}); only the e2e chain runs under the runner" ;;
  esac
}

require_identity
case "$CMD" in
  up|park|down|cycle) require_build_identity ;;
esac
case "$CMD" in
  up)     up ;;
  park)   park ;;
  down)   down ;;
  sanity) sanity ;;
  cycle)  cycle ;;
  status) status_fleet "${1:-}" ;;
  *)      usage ;;
esac

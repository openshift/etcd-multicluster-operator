#!/usr/bin/env bash
# E2E suite: admission — the member operator's validating webhook (ADR-0037)
# denies in-place corruption of a projected Member and admits exactly the
# writes the control operator legitimately makes (#41). Runs against the
# quorum e2e-create leaves. A final section probes the control API's
# endpoint shape with server-side dry runs (#36, ADR-0043): the removed
# endpoint port field is rejected under strict validation and pruned
# otherwise, and provider external without a host stays rejected.
# A last section proves the member-name 63-character budget (#60, ADR-0049):
# over-budget EtcdCluster and Dataplane names are denied by the CRDs' CEL
# rules (healthy-at-budget is create.sh's W60).
#
# Every DENIED assertion patches the live member on the quorum's first placement plane (read from
# status.placement.current — its name is not its plane, ND11) and is
# side-effect-free by construction: admission rejects the write, nothing
# lands, the control operator never sees it. Every ADMITTED mutation that
# would actually land (create, advertisement replacement, delete) runs on
# a scratch Member in a scratch namespace instead — the scratch form the
# plan prescribes for the delete — because a replaced advertisement on the
# live member races the control operator's own reconcile down the
# re-advertise path (ADR-0036 D11) and disturbs the quorum the later
# suites need.
#
# The scratch Member is DERIVED from the live one, never hand-written: the
# live spec copied verbatim (image, ports, TLS names, the CRD-required
# bootstrap fields), with only the identity changed — metadata.name and
# namespace, memberName, quorumName — plus the dataDir, which embeds the
# quorum and member names and must follow them: a scratch Member keeping
# the live dataDir would have its cleanup finalizer wipe the LIVE member's
# data directory (cleanup.go mounts spec.dataDir on the advertised node).
#
# A final section asserts the Member's cross-cluster provenance (#53,
# ADR-0048): spec.owner carries the owning EtcdCluster's namespace, name
# and uid plus the management cluster's identity (its kube-system
# Namespace uid, the standard cluster-ID convention), and admission
# freezes it — native metadata.ownerReferences cannot cross clusters
# (the plane's garbage collector would treat the remote owner as missing
# and delete the Member), so spec.owner is the only provenance surface.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MGMT="$(kctx mgmt)"
# The plane is whatever the placement selector picked for the quorum —
# load-aware placement does not guarantee dp1 (alphabetical tie-break
# only wins when every plane reports the same member count), so the
# suite reads it from status.placement.current like everything else.
DP="$(kubectl --context "$(kctx mgmt)" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath="{.status.placement.current[0].name}")"
[ -n "$DP" ] || fail "no plane in status.placement.current"
DCTX="$(kctx "$DP")"
# A member's name is not its plane (ND11, #42): the member e2e-create
# leaves on that plane carries the control operator's -a/-b suffix, so it is
# read from status.placement.current, never derived from the plane name.
MEMBER="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath="{.status.placement.current[?(@.name==\"$DP\")].member}")"
[ -n "$MEMBER" ] || fail "no member placed on $DP (status.placement.current)"
SCRATCH_NS="admission-e2e"
SCRATCH="admission-e2e-scratch"

# rejected <description> <expected-message-substring> <command...> — PASS
# iff the command fails AND its output names the substring: an admission
# denial is proven by both the failure and the webhook's message, not by
# the failure alone (a CRD or connection error would fail too).
rejected() {
  local desc="$1" want="$2"; shift 2
  local out=""
  if out="$("$@" 2>&1)"; then
    printf 'FAIL  %s (unexpectedly accepted)\n' "$desc"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  elif printf '%s' "$out" | grep -q "$want"; then
    printf 'PASS  %s\n' "$desc"
  else
    printf 'FAIL  %s (denied without naming %q)\n' "$desc" "$want"
    E2E_FAILURES=$((E2E_FAILURES + 1))
  fi
}

# Preconditions: the quorum's member exists and the webhook the operator
# serves is actually live on the plane (deploy.sh waited for this).
wait_for "$MEMBER exists on $DP" 300 \
  kubectl --context "$DCTX" -n "$(quorum_ns)" get member "$MEMBER"
assert "the ValidatingWebhookConfiguration carries the operator's caBundle" bash -c "
  [ -n \"\$(kubectl --context $DCTX get validatingwebhookconfiguration \
      etcd-multicluster-member-operator-validating-webhook-configuration \
      -o jsonpath='{.webhooks[0].clientConfig.caBundle}')\" ]"

# --- denied: in-place corruption of the live member -------------------------
# Image mutations are the plane-side downgrade guard: Member carries no
# etcdVersion (#41's corrected premise) — the version rides the digest, and
# the ladder rungs in lib.sh give two digests different from the live one.
rejected "patching spec.image on $MEMBER is denied (message names spec.image)" \
  "spec.image is immutable" \
  kubectl --context "$DCTX" -n "$(quorum_ns)" patch member "$MEMBER" --type=merge \
    -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V2\"}}"
rejected "patching spec.image to a different digest is denied (the downgrade class)" \
  "spec.image is immutable" \
  kubectl --context "$DCTX" -n "$(quorum_ns)" patch member "$MEMBER" --type=merge \
    -p "{\"spec\":{\"image\":\"$ETCD_IMAGE_V1\"}}"
rejected "patching spec.dataDir on $MEMBER is denied" \
  "spec.dataDir is immutable" \
  kubectl --context "$DCTX" -n "$(quorum_ns)" patch member "$MEMBER" --type=merge \
    -p "{\"spec\":{\"dataDir\":\"/var/lib/kubelet/etcd-multicluster/$QUORUM_NAME/elsewhere\"}}"
# A JSON merge patch with null removes the field — the omitzero shape means
# "cleared", which the grammar rejects (an empty {} would die in CRD
# validation first and prove nothing about the webhook).
rejected "clearing spec.advertisement on $MEMBER is denied" \
  "spec.advertisement may be replaced" \
  kubectl --context "$DCTX" -n "$(quorum_ns)" patch member "$MEMBER" --type=merge \
    -p '{"spec":{"advertisement":null}}'
assert "none of the denied writes landed ($MEMBER still runs $ETCD_IMAGE_V0)" bash -c "
  [ \"\$(kubectl --context $DCTX -n $(quorum_ns) get member $MEMBER \
      -o jsonpath='{.spec.image}')\" = '$ETCD_IMAGE_V0' ]"

# --- spec.owner provenance (#53, ADR-0048) ----------------------------------
# The projected Member names the EtcdCluster that owns it (namespace,
# name, uid) and the management cluster that reconciles it (the
# kube-system Namespace uid — present on every cluster, no endpoint
# leaked onto the shared data plane). The same uid serves every hub on
# one management cluster, so #54's cross-hub identity comparisons have a
# stable key.
KUBE_SYSTEM_UID="$(kubectl --context "$MGMT" get ns kube-system -o jsonpath='{.metadata.uid}')"
QUORUM_UID="$(kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" get etcdcluster "$QUORUM_NAME" \
  -o jsonpath='{.metadata.uid}')"
[ -n "$KUBE_SYSTEM_UID" ] || fail "no kube-system Namespace uid on $MGMT"
[ -n "$QUORUM_UID" ] || fail "no EtcdCluster uid on $MGMT for $QUORUM_NAMESPACE/$QUORUM_NAME"
assert "$MEMBER carries spec.owner.clusterID — the mgmt cluster's kube-system Namespace uid" bash -c "
  [ \"\$(kubectl --context $DCTX -n $(quorum_ns) get member $MEMBER \
      -o jsonpath='{.spec.owner.clusterID}')\" = '$KUBE_SYSTEM_UID' ]"
assert "$MEMBER carries spec.owner.namespace/name ($QUORUM_NAMESPACE/$QUORUM_NAME)" bash -c "
  [ \"\$(kubectl --context $DCTX -n $(quorum_ns) get member $MEMBER \
      -o jsonpath='{.spec.owner.namespace}')\" = '$QUORUM_NAMESPACE' ] &&
  [ \"\$(kubectl --context $DCTX -n $(quorum_ns) get member $MEMBER \
      -o jsonpath='{.spec.owner.name}')\" = '$QUORUM_NAME' ]"
assert "$MEMBER carries spec.owner.uid — the owning EtcdCluster's uid" bash -c "
  [ \"\$(kubectl --context $DCTX -n $(quorum_ns) get member $MEMBER \
      -o jsonpath='{.spec.owner.uid}')\" = '$QUORUM_UID' ]"
# Provenance is immutable like every identity-pinning field: a merge
# patch touching only clusterID still changes the owner struct, and the
# denial must name spec.owner (the same message shape as the image and
# dataDir guards above).
rejected "tampering spec.owner.clusterID on $MEMBER is denied" \
  "spec.owner is immutable" \
  kubectl --context "$DCTX" -n "$(quorum_ns)" patch member "$MEMBER" --type=merge \
    -p '{"spec":{"owner":{"clusterID":"tampered"}}}'

# --- admitted: control's own re-publish of the live member ------------------
LIVE="$(mktemp /tmp/quorum-admission-member-XXXXXX.json)"
SCRATCH_JSON="$(mktemp /tmp/quorum-admission-scratch-XXXXXX.json)"
scratch_down() { # best-effort, safe in an EXIT trap: remove the temp files
  # and initiate the scratch namespace delete without waiting, so a failed
  # run leaves nothing behind; on a passing run the inline teardown below
  # has already removed the namespace and this is a no-op.
  rm -f "$LIVE" "$SCRATCH_JSON" "${EP_PORT_JSON:-}" "${EP_NOHOST_JSON:-}" \
    "${BUDGET_QUORUM_JSON:-}" "${BUDGET_PLANE_JSON:-}"
  kubectl --context "$DCTX" delete namespace "$SCRATCH_NS" --ignore-not-found --wait=false \
    >/dev/null 2>&1 || true
}
trap scratch_down EXIT
kubectl --context "$DCTX" -n "$(quorum_ns)" get member "$MEMBER" -o json > "$LIVE"
assert "re-applying the unmodified live object is admitted (control's re-publish path)" \
  kubectl --context "$DCTX" -n "$(quorum_ns)" apply -f "$LIVE"

# --- admitted mutations run on a scratch Member, not the quorum -------------
# Idempotent slate: a failed previous run may have left the scratch objects
# behind; clear them before deriving anew (the quorum's objects are never
# touched).
if kubectl --context "$DCTX" -n "$SCRATCH_NS" get member "$SCRATCH" >/dev/null 2>&1; then
  log "deleting leftover scratch Member from a previous run"
  kubectl --context "$DCTX" -n "$SCRATCH_NS" delete member "$SCRATCH" --wait=false >/dev/null
  wait_for "leftover scratch Member removed (cleanup finalizer released)" "$CLEANUP_BUDGET_S" \
    bash -c "! kubectl --context $DCTX -n $SCRATCH_NS get member $SCRATCH 2>/dev/null"
fi
# A crash between the member delete and the namespace delete of an earlier
# run can leave the namespace terminating; wait that out (or its
# disappearance) before (re)creating, so the derived Member has an active
# namespace to land in.
wait_for "scratch namespace gone or active" 180 bash -c "
  ! kubectl --context $DCTX get namespace $SCRATCH_NS >/dev/null 2>&1 ||
  [ \"\$(kubectl --context $DCTX get namespace $SCRATCH_NS \
      -o jsonpath='{.status.phase}')\" = Active ]"
kubectl --context "$DCTX" create namespace "$SCRATCH_NS" >/dev/null 2>&1 || true
# The scratch namespace must claim the scratch quorum the way control stamps a
# real one (#54, ADR-0049): the Member webhook checks a projection against the
# namespace's quorum-name label, not its name, so an unlabelled namespace is
# where the next act proves the guard still bites.
kubectl --context "$DCTX" label namespace "$SCRATCH_NS" --overwrite \
  "etcd-multicluster.managed.openshift.io/quorum-name=$SCRATCH_NS" >/dev/null

# Derive the scratch Member from the live one: spec verbatim, identity
# renamed, status dropped. The dataDir rewrite rewrites the two trailing
# path segments (quorum, member) the way DefaultDataDir builds them.
# spec.owner is dropped with the rename: the webhook requires
# owner.name == spec.quorumName when owner is set (#53), and an owner copied
# verbatim would carry the live quorum's names — rejected at creation. owner is
# optional, and the provenance the webhook checks here is the namespace's
# quorum-name label (stamped above), not the owner.
LIVE_DATADIR="$(kubectl --context "$DCTX" -n "$(quorum_ns)" get member "$MEMBER" -o jsonpath='{.spec.dataDir}')"
kubectl --context "$DCTX" -n "$(quorum_ns)" get member "$MEMBER" -o json | jq \
  --arg ns "$SCRATCH_NS" --arg name "$SCRATCH" '
  .metadata = {name: $name, namespace: $ns}
  | .spec.memberName = $name
  | .spec.quorumName = $ns
  | .spec.dataDir |= sub("/[^/]+/[^/]+$"; "/" + $ns + "/" + $name)
  | del(.spec.owner)
  | del(.status)' > "$SCRATCH_JSON"
# The dataDir guard is the safety line of this fixture: a scratch Member
# whose dataDir still aliases the live member's would have its cleanup
# finalizer wipe the live member's data.
[ -z "$LIVE_DATADIR" ] || [ "$(jq -r .spec.dataDir "$SCRATCH_JSON")" = "${LIVE_DATADIR%/*/*}/$SCRATCH_NS/$SCRATCH" ] \
  || fail "scratch dataDir does not follow the scratch names (live: $LIVE_DATADIR)"
kubectl --context "$DCTX" -n "$SCRATCH_NS" apply -f "$SCRATCH_JSON" >/dev/null
assert "creating the derived scratch Member is admitted" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" get member "$SCRATCH"

# The same Member dropped into a namespace that claims no quorum is refused:
# that is a Member nobody projected, sitting in a namespace control never
# stamped (#54, ADR-0049).
SCRATCH_DENY_NS="admission-e2e-unlabelled"
SCRATCH_DENY_JSON="${SCRATCH_JSON%.json}-unlabelled.json"
kubectl --context "$DCTX" delete namespace "$SCRATCH_DENY_NS" --ignore-not-found --wait=false >/dev/null 2>&1 \
  && wait_for "stray unlabelled namespace gone" 120 \
    bash -c "! kubectl --context $DCTX get namespace $SCRATCH_DENY_NS 2>/dev/null"
kubectl --context "$DCTX" create namespace "$SCRATCH_DENY_NS" >/dev/null
jq --arg ns "$SCRATCH_DENY_NS" --arg name "$SCRATCH" '
  .metadata = {name: $name, namespace: $ns}
  | .spec.memberName = $name
  | .spec.quorumName = $ns
  | .spec.dataDir |= sub("/[^/]+/[^/]+$"; "/" + $ns + "/" + $name)' "$SCRATCH_JSON" > "$SCRATCH_DENY_JSON"
assert "creating a Member in an unlabelled namespace is refused" \
  bash -c "! kubectl --context $DCTX -n $SCRATCH_DENY_NS apply -f $SCRATCH_DENY_JSON 2>/dev/null"
kubectl --context "$DCTX" delete namespace "$SCRATCH_DENY_NS" --wait=false >/dev/null 2>&1 || true

assert "replacing spec.advertisement (the re-advertise shape) is admitted" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" patch member "$SCRATCH" --type=merge \
    -p '{"spec":{"advertisement":{"address":"192.0.2.10","nodeName":"'"'"$DP"'"'-control-plane"}}}'
assert "replacing spec.advertisement again (the restore shape) is admitted" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" patch member "$SCRATCH" --type=merge \
    -p '{"spec":{"advertisement":{"address":"192.0.2.11","nodeName":"'"'"$DP"'"'-control-plane"}}}'
rejected "clearing spec.advertisement on the scratch Member is denied" \
  "spec.advertisement may be replaced" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" patch member "$SCRATCH" --type=merge \
    -p '{"spec":{"advertisement":null}}'

# --- delete is not blocked ---------------------------------------------------
# Deleting a Member is the replacement path's own operation; admission must
# not stand in its way. --wait=false keeps the assertion about admission
# (the request returning), not the asynchronous cleanup finalizer.
assert "deleting the scratch Member is admitted (the delete path is unguarded)" \
  kubectl --context "$DCTX" -n "$SCRATCH_NS" delete member "$SCRATCH" --wait=false
wait_for "scratch Member removed (cleanup finalizer released)" "$CLEANUP_BUDGET_S" \
  bash -c "! kubectl --context $DCTX -n $SCRATCH_NS get member $SCRATCH 2>/dev/null"
kubectl --context "$DCTX" delete namespace "$SCRATCH_NS" >/dev/null
wait_for "scratch namespace gone" 120 \
  bash -c "! kubectl --context $DCTX get namespace $SCRATCH_NS 2>/dev/null"

# --- the control API's endpoint shape (#36, ADR-0043) -----------------------
# The endpoint port field is gone from the EtcdCluster API: the operator
# picks the port and publishes it in status.endpoint. The probe manifest
# builds the removed field's name from REMOVED_FIELD, so no script in the
# harness spells a declared port any more. Both probes are server-side
# dry runs on mgmt (nothing is created, no port is allocated), so the
# quorum is untouched. The observed behaviour is the structural schema's:
#   - under strict field validation a manifest still carrying the field is
#     REJECTED ("unknown field") — what kubectl does by default;
#   - with validation off the field is PRUNED: the would-be object keeps
#     spec.endpoint.host and no port.
# External without a host stays rejected by the CEL rule on EndpointSpec.
REMOVED_FIELD=port
EP_PORT_JSON="$(mktemp /tmp/quorum-admission-endpoint-port-XXXXXX.json)"
EP_NOHOST_JSON="$(mktemp /tmp/quorum-admission-endpoint-nohost-XXXXXX.json)"
jq -n --arg ns "$QUORUM_NAMESPACE" --arg img "$ETCD_IMAGE_V0" --arg del "$ETCD_DELIVERED_V0" \
  --arg f "$REMOVED_FIELD" '{
  apiVersion: "etcd-multicluster.managed.openshift.io/v1alpha1", kind: "EtcdCluster",
  metadata: {name: "admission-e2e-endpoint", namespace: $ns},
  spec: {members: 1, image: $img, deliveredVersion: $del, failureDomain: "cluster",
         endpoint: ({host: "192.0.2.1"} + {($f): 2379})}}' > "$EP_PORT_JSON"
jq --arg f "$REMOVED_FIELD" 'del(.spec.endpoint.host, .spec.endpoint[$f]) | .spec.endpoint.provider = "external"' \
  "$EP_PORT_JSON" > "$EP_NOHOST_JSON"

# endpoint_port_pruned — the server-side dry run of the port-carrying
# manifest, validation off, returns an object WITHOUT the removed field
# and WITH the host (so an empty or failed response cannot pass).
endpoint_port_pruned() {
  kubectl --context "$MGMT" apply --dry-run=server --validate=ignore -f "$EP_PORT_JSON" -o json \
    | jq -e --arg f "$REMOVED_FIELD" '(.spec.endpoint | has($f) | not) and .spec.endpoint.host == "192.0.2.1"'
}
rejected "a manifest carrying the removed endpoint port field is rejected under strict field validation" \
  "unknown field" \
  kubectl --context "$MGMT" apply --dry-run=server --validate=strict -f "$EP_PORT_JSON"
assert "with validation off the removed endpoint port field is pruned (it is gone from the schema)" \
  endpoint_port_pruned
rejected "provider external without a host is rejected (CEL rule on EndpointSpec)" \
  "spec.endpoint.host is required" \
  kubectl --context "$MGMT" apply --dry-run=server --validate=strict -f "$EP_NOHOST_JSON"
assert "the dry runs created no EtcdCluster" bash -c "
  ! kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster admission-e2e-endpoint 2>/dev/null"

# --- the member-name 63-character budget (#60, ADR-0049) --------------------
# A member is named <quorum>-<plane>-a|b and must fit the 63-character
# DNS-label budget. Root-level CEL rules on both CRDs bound the quorum name at
# 44 and the Dataplane name at 16 (16 reserved for plane names), so an
# over-budget name is denied at the API server instead of wedging the quorum in
# a placement refusal minutes later. Both probes are server-side dry runs
# (nothing is created, so a missing rule cannot leave a wedged quorum behind),
# and each asserts a STABLE clause of the denial, not the full message.
# The healthy-at-budget half (a 44-character quorum reaching QuorumHealthy=True
# with exact member names) needs the create waits, which this suite does not
# carry: it lives in create.sh (W60).
BUDGET_QUORUM_MAX=44
BUDGET_PLANE_MAX=16
pad_name() { # pad_name <prefix> <length> — the prefix right-padded with x to exactly <length>
  local out="$1"
  while [ "${#out}" -lt "$2" ]; do out="${out}x"; done
  printf '%s' "$out"
}
OVER_QUORUM="$(pad_name admission-e2e-budget- $((BUDGET_QUORUM_MAX + 1)))"
OVER_PLANE="$(pad_name admission-e2e- $((BUDGET_PLANE_MAX + 1)))"
[ "${#OVER_QUORUM}" -eq $((BUDGET_QUORUM_MAX + 1)) ] || fail "over-budget quorum fixture is ${#OVER_QUORUM} characters"
[ "${#OVER_PLANE}" -eq $((BUDGET_PLANE_MAX + 1)) ] || fail "over-budget plane fixture is ${#OVER_PLANE} characters"
BUDGET_QUORUM_JSON="$(mktemp /tmp/quorum-admission-budget-quorum-XXXXXX.json)"
BUDGET_PLANE_JSON="$(mktemp /tmp/quorum-admission-budget-plane-XXXXXX.json)"
# The EtcdCluster fixture is the endpoint probe's shape (external + host, which
# is valid) with only the name changed and the removed port field dropped; the
# Dataplane is the kind fleet's kubeconfig-profile shape
# (kind/manifests/dataplanes.yaml). Dataplane is cluster-scoped: no namespace.
jq --arg name "$OVER_QUORUM" --arg f "$REMOVED_FIELD" \
  '.metadata.name = $name | del(.spec.endpoint[$f])' "$EP_PORT_JSON" > "$BUDGET_QUORUM_JSON"
jq -n --arg name "$OVER_PLANE" '{
  apiVersion: "etcd-multicluster.managed.openshift.io/v1alpha1", kind: "Dataplane",
  metadata: {name: $name},
  spec: {kubeconfigSecret: {name: "dp0-kubeconfig", namespace: "etcd-multicluster"}}}' > "$BUDGET_PLANE_JSON"
rejected "an EtcdCluster named ${#OVER_QUORUM} characters is denied at admission (quorum name budget is $BUDGET_QUORUM_MAX)" \
  "must be at most $BUDGET_QUORUM_MAX characters" \
  kubectl --context "$MGMT" -n "$QUORUM_NAMESPACE" apply --dry-run=server --validate=ignore -f "$BUDGET_QUORUM_JSON"
rejected "a Dataplane named ${#OVER_PLANE} characters is denied at admission (plane name budget is $BUDGET_PLANE_MAX)" \
  "must be at most $BUDGET_PLANE_MAX characters" \
  kubectl --context "$MGMT" apply --dry-run=server --validate=ignore -f "$BUDGET_PLANE_JSON"
assert "the budget dry runs created neither the over-budget EtcdCluster nor the Dataplane" bash -c "
  ! kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $OVER_QUORUM 2>/dev/null &&
  ! kubectl --context $MGMT get dataplane $OVER_PLANE 2>/dev/null"

# The suite must leave the quorum exactly as it found it.
assert "the quorum is still healthy after the admission probe" bash -c "
  [ \"\$(kubectl --context $MGMT -n $QUORUM_NAMESPACE get etcdcluster $QUORUM_NAME \
      -o jsonpath='{.status.conditions[?(@.type==\"QuorumHealthy\")].status}')\" = True ]"

finish

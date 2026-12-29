#!/usr/bin/env bash
# Verifies the rubrik-agent kustomize layout against an RSC manifest.
# Usage: test/verify.sh [overlay-dir] [rsc-manifest]
#   defaults: overlays/test  test/sample-rsc-manifest.yaml
# Requires: oc or kubectl, jq, and yq (either mikefarah v4 or the python jq-wrapper).
# Runs a server-side dry-run only if the cluster is reachable.
set -uo pipefail
cd "$(dirname "$0")/.."

OVERLAY=${1:-overlays/test}
MANIFEST=${2:-test/sample-rsc-manifest.yaml}
EXPECTED_TAG=9.6.2
NS=rubrik-kupr
DEPLOY=rubrik-backup-agent
CLUSTERROLE=rubrik-backup-role
SECRET=rubrik-agent-config
KUBECTL=$(command -v oc || command -v kubectl)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=1; }
# check NAME GOT WANT - fails on mismatch AND when either side is empty/null
check(){
  if [ -z "$2" ] || [ "$2" = null ] || [ -z "$3" ] || [ "$3" = null ]; then bad "$1 (empty: got='$2' want='$3')"
  elif [ "$2" == "$3" ]; then pass "$1"; else bad "$1 (got: $2 | want: $3)"; fi; }

# YAML stream -> JSON array, whichever yq flavour is installed
to_json() {
  if yq --version 2>&1 | grep -qiE 'mikefarah|version v?4'; then yq -o=json -I=0 '.' "$1" | jq -s 'map(select(. != null))'
  else yq -c '.' "$1" | jq -s 'map(select(. != null))'; fi; }

echo "== Build $OVERLAY"
if ! $KUBECTL kustomize "$OVERLAY" > "$TMP/out.yaml" 2> "$TMP/err"; then
  cat "$TMP/err"; bad "kustomize build"; exit 1
fi
to_json "$TMP/out.yaml" > "$TMP/r.json"; to_json "$MANIFEST" > "$TMP/m.json"
pass "kustomize build ($(jq length "$TMP/r.json") objects)"

# -S: sort object keys so field order (kustomize reorders) never causes a diff
R() { jq -cS "$1" "$TMP/r.json"; }
M() { jq -cS "$1" "$TMP/m.json"; }
DEP=".[] | select(.kind==\"Deployment\" and .metadata.name==\"$DEPLOY\")"
SEC=".[] | select(.kind==\"Secret\" and .metadata.name==\"$SECRET\")"
CR=".[]  | select(.kind==\"ClusterRole\" and .metadata.name==\"$CLUSTERROLE\")"
C0="$DEP | .spec.template.spec.containers[0]"

echo "== Placeholders / version"
if grep -q REPLACE_ME "$TMP/out.yaml"; then bad "REPLACE_ME still present"; else pass "no REPLACE_ME left"; fi
img=$(jq -r "$C0 | .image" "$TMP/r.json")
check "image tag is $EXPECTED_TAG" "${img##*:}" "$EXPECTED_TAG"
check "version label" "$(jq -r "$DEP | .metadata.labels[\"app.kubernetes.io/version\"]" "$TMP/r.json")" "$EXPECTED_TAG"

echo "== Compare with RSC manifest ($MANIFEST)"
kinds='[.[] | .kind + "/" + .metadata.name] | sort'
missing=$(jq -n --argjson r "$(R "$kinds")" --argjson m "$(M "$kinds")" '$m - $r | join(", ")' -r)
[ -z "$missing" ] && pass "every manifest object is rendered" || bad "missing from render: $missing"
check "image"          "$(R "$C0 | .image")"                          "$(M "$C0 | .image")"
check "serviceAccount" "$(R "$DEP | .spec.template.spec.serviceAccountName")" "$(M "$DEP | .spec.template.spec.serviceAccountName")"
check "envFrom secret" "$(R "$C0 | .envFrom[0].secretRef.name")"      "$(M "$C0 | .envFrom[0].secretRef.name")"
ARGS="$C0 | [.args[]? | select(test(\"^--log-level\") | not)]"   # overlays may tune log level
check "args (excl. log-level)" "$(R "$ARGS")"                         "$(M "$ARGS")"
check "ClusterRole rules"      "$(R "$CR | .rules")"                  "$(M "$CR | .rules")"
check "secret keys"            "$(R "$SEC | .stringData | keys")"     "$(M "$SEC | .stringData | keys")"

echo "== Internal consistency"
keys=$(jq -r "$SEC | .stringData | keys[]" "$TMP/r.json")
for v in $(jq -r "$C0 | .args[]?" "$TMP/r.json" | grep -o '\$([A-Z_]*)' | tr -d '$()'); do
  grep -qx "$v" <<< "$keys" && pass "arg var \$($v) exists in secret" || bad "arg var \$($v) not in secret"
done
uid=$(jq -r "$C0 | .securityContext.runAsUser // empty" "$TMP/m.json")
scc=$(jq -r '.[] | select(.kind=="RoleBinding") | .roleRef.name' "$TMP/r.json")
if [ -n "$uid" ] && [[ "$scc" != *nonroot* && "$scc" != *anyuid* && "$scc" != *privileged* ]]; then
  bad "manifest pins runAsUser=$uid but SCC '$scc' assigns a random UID"
else pass "SCC binding ($scc) allows manifest securityContext"; fi
wrong=$(R "[.[] | select(.metadata.namespace != null and .metadata.namespace != \"$NS\") | .kind+\"/\"+.metadata.name] | join(\", \")")
[ "$wrong" = '""' ] && pass "all namespaced objects in $NS" || bad "outside $NS ns: $wrong"

echo "== Server-side dry-run"
if $KUBECTL auth can-i create deployments -n "$NS" --request-timeout=5s >/dev/null 2>&1; then
  $KUBECTL apply --dry-run=server -f "$TMP/out.yaml" > "$TMP/dry" 2>&1 && pass "server dry-run" || { cat "$TMP/dry"; bad "server dry-run"; }
else echo "  SKIP cluster not reachable / not logged in"; fi

echo; [ $fail -eq 0 ] && echo "ALL CHECKS PASSED" || echo "SOME CHECKS FAILED"
exit $fail

#!/usr/bin/env bash
# Checks a running cluster against "Done when" in PLAN.md.
# Usage: scripts/check.sh kind|kind-spire|eks|eks-spire
. "$(dirname "$0")/lib.sh"
use_cluster "${1:-}"
need age-keygen jq kubectl sops

NS=hello-spiffe
ID=spiffe://eks-flux.internal/ns/$NS/sa
SECRET=examples/hello-spiffe/deploy/base/secret.sops.yaml
INTRUDER=intruder-$RANDOM   # new each run, so old log lines can't match
tmp=$(mktemp -d)
cleanup() {
  kubectl delete deployment,serviceaccount "$INTRUDER" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

failed=0
pass() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failed=1; }
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
# Retries for up to a minute.
eventually() { local _; for _ in $(seq 20); do "$@" && return 0; sleep 3; done; return 1; }
logs() { kubectl logs -n "$NS" "deployment/$1" --tail=-1 2>/dev/null; }
# No grep -q on a pipe: it stops early, and pipefail reports that as a failure.
logged() { logs "$1" | grep -F "$2" | grep -F "$3" >/dev/null; }

kubectl get --raw /readyz >/dev/null 2>&1 || die "can't reach the cluster: run scripts/up.sh $1 (on EKS, check that AWS_PROFILE is signed in)"

# 1. Everything Flux manages is Ready.
all_ready() {
  kubectl get fluxinstances,gitrepositories,ocirepositories,helmrepositories,kustomizations.kustomize.toolkit.fluxcd.io,helmreleases -A -o json |
    jq -e '(.items | length) >= 9 and all(.items[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null
}
check "1. every Flux resource is Ready" eventually all_ready

# 2. The cluster has the decrypted value, the app read it, git has ciphertext.
SOPS_AGE_KEY_FILE=keys/$NS.agekey sops decrypt --extract '["stringData"]["greeting"]' "$SECRET" > "$tmp/want"
kubectl get secret "$NS" -n "$NS" -o jsonpath='{.data.greeting}' | base64 -d > "$tmp/have"
check "2a. Flux decrypted the secret" cmp -s "$tmp/want" "$tmp/have"
bytes=$(wc -c < "$tmp/want" | tr -d ' ')
check "2b. the app served it" eventually logged hello-spiffe-client "got greeting" "bytes=$bytes "
check "2c. git holds only ciphertext" scripts/check-encrypted.sh

# 3. Each side saw the other's SPIFFE ID.
check "3a. client verified the server" eventually logged hello-spiffe-client "got greeting" "peer=$ID/server "
check "3b. server verified the client" eventually logged hello-spiffe-server "served greeting" "peer=$ID/client"
if [ "$SPIFFE" = spire ]; then
  check "3c. server certificate has its DNS name" eventually logged hello-spiffe-client "got greeting" "hello-spiffe-server.$NS.svc"
fi

# 4. The same client under another service account gets a valid certificate,
#    and the server refuses it because of its ID.
kubectl create serviceaccount "$INTRUDER" -n "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl get deployment hello-spiffe-client -n "$NS" -o json |
  jq --arg name "$INTRUDER" '{apiVersion, kind, metadata: {name: $name, namespace: .metadata.namespace}, spec: .spec}
      | .spec.selector.matchLabels = {app: $name} | .spec.template.metadata.labels = {app: $name}
      | .spec.template.spec.serviceAccountName = $name | .spec.template.spec.serviceAccount = $name' |
  kubectl apply -f - >/dev/null
check "4a. server refused another identity" eventually logged hello-spiffe-server "unexpected ID" "$ID/$INTRUDER"
got_nothing() {
  logs "$INTRUDER" > "$tmp/intruder" && grep -q "request failed" "$tmp/intruder" &&
    ! grep -q "got greeting" "$tmp/intruder"
}
check "4b. the intruder tried and got nothing" eventually got_nothing

# 5. Certificates last an hour, so a renewal shows up only in an older cluster.
pods=$(kubectl get pods -n "$NS" -l app=hello-spiffe-server -o json)
restarts=$(jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0' <<<"$pods")
age=$(jq '[.items[].status.startTime | fromdateiso8601] | (now - min) / 60 | floor' <<<"$pods")
# Only certificates seen since this server pod took over: an earlier pod had its own.
since=$(jq -r '[.items[].status.startTime | fromdateiso8601] | max + 60 | todateiso8601' <<<"$pods")
serials=$(kubectl logs -n "$NS" deployment/hello-spiffe-client --since-time="$since" |
  sed -n 's/.* serial=\([0-9]*\).*/\1/p' | sort -u | wc -l | tr -d ' ')
if [ "$serials" -ge 2 ] && [ "$restarts" = 0 ]; then
  pass "5. certificate renewed without a restart ($serials seen, server pod up $age minutes)"
elif [ "$age" -lt 60 ]; then
  echo "WAIT  5. no renewal yet: the server pod is $age minutes old; check again after an hour"
else
  fail "5. no renewal after $age minutes ($restarts restarts)"
fi

# 6. The app's Flux account is confined to its namespace.
tenant() { kubectl --as="system:serviceaccount:$NS:flux" "$@"; }
allowed() { tenant create configmap probe --from-literal=a=b --dry-run=server -n "$1" >/dev/null 2>"$tmp/err"; }
refused() { ! allowed "$1" && grep -qi "is forbidden" "$tmp/err"; }
check "6a. tenant can deploy to its own namespace" allowed "$NS"
check "6b. tenant can't deploy to another namespace" refused default
cannot() { [ "$(tenant auth can-i "$@" 2>/dev/null)" = no ]; }
if [ "$SPIFFE" = spire ]; then
  check "6c. tenant can't get into the SPIRE server" cannot create pods/exec -n spire-server
  check "6c. tenant can't register identities" cannot create clusterspiffeids.spire.spiffe.io
else
  check "6c. tenant can't read the CA key" cannot get secrets -n cert-manager
fi
no_cross_refs() {
  kubectl get deployment kustomize-controller helm-controller -n flux-system -o json |
    jq -e 'all(.items[]; .spec.template.spec.containers[0].args | index("--no-cross-namespace-refs=true"))' >/dev/null
}
check "6d. Flux refuses cross-namespace references" no_cross_refs

# 7. This app's key opens nothing encrypted for another app.
age-keygen -pq -o "$tmp/other.agekey" 2>/dev/null
printf 'a: b\n' > "$tmp/other.yaml"
sops --config /dev/null encrypt --age "$(age-keygen -y "$tmp/other.agekey")" "$tmp/other.yaml" > "$tmp/other.enc.yaml"
opens() { SOPS_AGE_KEY_FILE=$1 sops decrypt "$tmp/other.enc.yaml" >/dev/null 2>&1; }
if opens "$tmp/other.agekey" && ! opens "keys/$NS.agekey"; then
  pass "7. one app's key can't open another's secrets"
else
  fail "7. one app's key can't open another's secrets"
fi

# 8. EKS only: the server uses S3 through its own role; the client has none.
if [ "$PLATFORM" = eks ]; then
  has_role() {
    kubectl get pods -n "$NS" -l "app=$1" -o json |
      jq -e '(.items | length) > 0 and all(.items[].spec.containers[]; any(.env[]?; .name == "AWS_CONTAINER_CREDENTIALS_FULL_URI"))' >/dev/null
  }
  has_no_role() { ! has_role "$1"; }
  check "8a. server wrote to S3 and read it back" eventually logged hello-spiffe-server "used S3" "bucket="
  check "8b. server gets its AWS role from Pod Identity" has_role hello-spiffe-server
  check "8c. client has no AWS role" has_no_role hello-spiffe-client
fi

[ "$failed" = 0 ] || die "some checks failed"

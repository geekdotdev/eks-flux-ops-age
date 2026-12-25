#!/usr/bin/env bash
# Creates a cluster and hands it to Flux, which deploys the rest from GitHub.
# Safe to run again. Usage: scripts/up.sh kind|kind-spire
# kind gets SPIFFE certificates from cert-manager, kind-spire from SPIRE.
. "$(dirname "$0")/lib.sh"
use_cluster "${1:-}"
need git helm jq kind kubectl podman

FLUX_OPERATOR_VERSION=0.65.0
IMAGE=$(sed -n 's/^ *image: *//p' examples/hello-spiffe/deploy/base/server.yaml)

for dir in tenants/*/; do
  app=$(basename "$dir")
  [ -f "keys/$app.agekey" ] || die "keys/$app.agekey is missing: restore it from your backup"
done

# Flux deploys what is on GitHub, not what is on this disk.
remote=$(GIT_TERMINAL_PROMPT=0 git ls-remote origin refs/heads/main | cut -f1)
[ -n "$remote" ] || die "main isn't on GitHub yet: push it first"
[ "$remote" = "$(git rev-parse HEAD)" ] || log "warning: HEAD differs from main on GitHub; Flux uses GitHub's"
[ -z "$(git status --porcelain)" ] || log "warning: uncommitted changes won't reach the cluster"

mkdir -p .kube
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  log "cluster $CLUSTER exists"
  kind export kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG" 2>/dev/null
else
  kind create cluster --name "$CLUSTER" --config cluster/kind.yaml --kubeconfig "$KUBECONFIG" --wait 2m
fi

log "building and loading $IMAGE"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
podman build -q -t "$IMAGE" -f examples/hello-spiffe/Containerfile examples/hello-spiffe >/dev/null
podman save -q -o "$tmp/image.tar" "$IMAGE"
kind load image-archive "$tmp/image.tar" --name "$CLUSTER"

# The one thing Flux can't fetch: each app's private key. Server-side apply,
# so the key isn't copied into a last-applied annotation.
for dir in tenants/*/; do
  app=$(basename "$dir")
  kubectl apply --server-side -f "$dir/namespace.yaml"
  kubectl create secret generic sops-age -n "$app" --from-file=age.agekey="keys/$app.agekey" \
    --dry-run=client -o yaml | kubectl apply --server-side -f -
done

# Kind on podman cuts off all traffic for any pod that a NetworkPolicy selects
# (kindnet, seen 2026-12-24), so Flux's own policies are off here, on Kind only.
charts=oci://ghcr.io/controlplaneio-fluxcd/charts
helm upgrade --install flux-operator "$charts/flux-operator" --version "$FLUX_OPERATOR_VERSION" \
  -n flux-system --create-namespace --set web.networkPolicy.create=false --wait --timeout 3m >/dev/null
helm upgrade --install flux "$charts/flux-instance" --version "$FLUX_OPERATOR_VERSION" \
  -n flux-system -f cluster/flux-values.yaml --set instance.cluster.networkPolicy=false \
  --set instance.sync.path="$SYNC_PATH" >/dev/null
log "Flux installed; waiting up to 5 minutes for it to deploy everything"

# One line per resource that isn't Ready, with Flux's own explanation.
not_ready() {
  local kind
  for kind in fluxinstances gitrepositories ocirepositories helmrepositories kustomizations.kustomize.toolkit.fluxcd.io helmreleases; do
    kubectl get "$kind" -A -o json 2>/dev/null | jq -r '.items[]
      | (.status.conditions // [] | map(select(.type == "Ready")) | first) as $c
      | select($c.status != "True")
      | "  \(.kind)/\(.metadata.name): \($c.message // "waiting")"[:200]' || true
  done
}
app_ready() {
  kubectl get kustomizations.kustomize.toolkit.fluxcd.io hello-spiffe -n hello-spiffe -o json 2>/dev/null |
    jq -e 'any(.status.conditions[]?; .type == "Ready" and .status == "True")' >/dev/null
}
last=
end=$((SECONDS + 300))
while [ "$SECONDS" -lt "$end" ]; do
  if app_ready; then
    log "ready; next: scripts/check.sh $1"
    exit 0
  fi
  now=$(not_ready)
  if [ "$now" != "$last" ]; then log "waiting on:"; echo "$now" >&2; last=$now; fi
  sleep 5
done
die "timed out; the last list above shows what is stuck"

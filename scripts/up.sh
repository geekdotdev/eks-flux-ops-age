#!/usr/bin/env bash
# Creates a cluster and hands it to Flux, which deploys the rest from GitHub.
# Safe to run again. Usage: scripts/up.sh kind
. "$(dirname "$0")/lib.sh"
use_cluster "${1:-}"
need git helm jq kind kubectl podman

FLUX_OPERATOR_VERSION=0.65.0
IMAGE=$(sed -n 's/^ *image: *//p' examples/hello-spiffe/deploy/server.yaml)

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

charts=oci://ghcr.io/controlplaneio-fluxcd/charts
helm upgrade --install flux-operator "$charts/flux-operator" --version "$FLUX_OPERATOR_VERSION" \
  -n flux-system --create-namespace --wait --timeout 5m >/dev/null
helm upgrade --install flux "$charts/flux-instance" --version "$FLUX_OPERATOR_VERSION" \
  -n flux-system -f cluster/flux-values.yaml >/dev/null
log "Flux installed; waiting for it to deploy everything (up to 10 minutes)"

for _ in $(seq 120); do
  if kubectl get kustomization hello-spiffe -n hello-spiffe -o json 2>/dev/null |
    jq -e 'any(.status.conditions[]?; .type == "Ready" and .status == "True")' >/dev/null; then
    log "ready; next: scripts/check.sh $1"
    exit 0
  fi
  sleep 5
done
kubectl get fluxinstances,gitrepositories,ocirepositories,kustomizations,helmreleases -A >&2 || true
die "timed out; the status above shows what is stuck"

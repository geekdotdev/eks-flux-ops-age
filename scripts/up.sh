#!/usr/bin/env bash
# Creates a cluster and hands it to Flux, which deploys the rest from GitHub.
# Safe to run again. Usage: scripts/up.sh kind|kind-spire
#                    AWS_REGION=<region> scripts/up.sh eks|eks-spire [--yes]
# SPIFFE certificates come from SPIRE with -spire, and otherwise from cert-manager.
# EKS is billed, so without --yes it only says what it would create.
. "$(dirname "$0")/lib.sh"
use_cluster "${1:-}"
need git helm jq kubectl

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

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

up_kind() {
  need kind podman
  if kind get clusters 2>/dev/null | grep -x "$CLUSTER" >/dev/null; then
    log "cluster $CLUSTER exists"
    kind export kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG" 2>/dev/null
  else
    kind create cluster --name "$CLUSTER" --config cluster/kind.yaml --kubeconfig "$KUBECONFIG" --wait 2m
  fi
  log "building and loading $IMAGE"
  podman build -q -t "$IMAGE" -f examples/hello-spiffe/Containerfile examples/hello-spiffe >/dev/null
  podman save -q -o "$tmp/image.tar" "$IMAGE"
  kind load image-archive "$tmp/image.tar" --name "$CLUSTER"
}

# EKS nodes pull the image from GHCR without credentials.
image_is_public() {
  local repo=${IMAGE#ghcr.io/} token
  local tag=${repo##*:}
  repo=${repo%:*}
  token=$(curl -s "https://ghcr.io/token?scope=repository:$repo:pull" | jq -r '.token // empty')
  [ -n "$token" ] || return 1
  curl -sfL -H "Authorization: Bearer $token" -H 'Accept: application/vnd.oci.image.index.v1+json' \
    "https://ghcr.io/v2/$repo/manifests/$tag" |
    jq -e 'any(.manifests[]?; .platform.architecture == "arm64")' >/dev/null
}

# Two zones that EKS accepts and that offer the node type, one per line.
pick_zones() {
  set -e # $(...) turns it off
  aws ec2 describe-instance-type-offerings --location-type availability-zone \
    --filters Name=instance-type,Values=t4g.medium --output json > "$tmp/offers.json"
  aws ec2 describe-availability-zones --output json --filters \
    Name=zone-type,Values=availability-zone Name=state,Values=available > "$tmp/zones.json"
  # EKS doesn't allow cluster subnets in these three zones.
  jq -r --slurpfile offers "$tmp/offers.json" '
    [$offers[0].InstanceTypeOfferings[].Location] as $ok
    | [.AvailabilityZones[]
       | select(.ZoneId as $id | ["use1-az3", "usw1-az2", "cac1-az3"] | index($id) | not)
       | .ZoneName | select(. as $z | $ok | index($z))]
    | sort | .[:2][]' "$tmp/zones.json"
}

up_eks() {
  need curl
  use_aws
  local status stacks zones bucket
  image_is_public || die "$IMAGE isn't publicly available for arm64: publish it first (README.md, EKS)"
  status=$(eks_status)
  if [ "$status" = NONE ]; then
    stacks=$(eks_stacks)
    [ -z "$stacks" ] || die "an earlier attempt left stacks behind: run scripts/down.sh $TARGET first"
    zones=$(pick_zones)
    [ "$(wc -l <<<"$zones" | tr -d ' ')" = 2 ] || die "$AWS_REGION doesn't have two usable zones with t4g.medium"
    sed -e "s/@CLUSTER@/$CLUSTER/" -e "s/@REGION@/$AWS_REGION/" -e "s/@BUCKET@/$BUCKET/" \
      -e "s/@ZONE_A@/$(sed -n 1p <<<"$zones")/" -e "s/@ZONE_B@/$(sed -n 2p <<<"$zones")/" \
      cluster/eks.yaml.tmpl > "$tmp/eks.yaml"
    cat >&2 <<MSG

This creates, in AWS account $ACCOUNT, region $AWS_REGION:
  - EKS cluster $CLUSTER (Kubernetes 1.36)
  - 2 t4g.medium nodes with 20 GB disks and public IP addresses
  - S3 bucket $BUCKET
  - a VPC, IAM roles and, with eks-spire, a small volume
Roughly \$0.20 an hour, about \$5 a day, until you run scripts/down.sh $TARGET.

MSG
    [ "$YES" = --yes ] || die "nothing created; add --yes to go ahead"
    log "creating the cluster; this usually takes 15 to 20 minutes"
    eksctl create cluster -f "$tmp/eks.yaml" --kubeconfig "$KUBECONFIG" ||
      die "creation failed and may have left billed resources: run scripts/down.sh $TARGET"
  else
    [ "$status" = ACTIVE ] || die "cluster $CLUSTER is $status; try again when that finishes"
    # The driver is installed last, so an active one means creation finished.
    [ "$(aws eks describe-addon --cluster-name "$CLUSTER" --addon-name aws-ebs-csi-driver \
      --query addon.status --output text 2>/dev/null)" = ACTIVE ] ||
      die "cluster $CLUSTER is only partly built: run scripts/down.sh $TARGET, then this again"
    log "cluster $CLUSTER exists"
  fi
  eks_kubeconfig
  sed "s/@CLUSTER@/$CLUSTER/" cluster/eks-storage.yaml.tmpl | kubectl apply -f -

  # hello-spiffe's bucket. New buckets are private and encrypted by default.
  bucket=$(eks_bucket)
  if [ -z "$bucket" ]; then
    # us-east-1 is the default and may not be named.
    if [ "$AWS_REGION" = us-east-1 ]; then
      aws s3api create-bucket --bucket "$BUCKET" >/dev/null
    else
      aws s3api create-bucket --bucket "$BUCKET" \
        --create-bucket-configuration "LocationConstraint=$AWS_REGION" >/dev/null
    fi
  fi
  kubectl apply --server-side -f tenants/hello-spiffe/namespace.yaml
  kubectl create configmap aws -n hello-spiffe --from-literal=bucket="$BUCKET" \
    --dry-run=client -o yaml | kubectl apply --server-side -f -
}

TARGET=$1
YES=${2:-}
mkdir -p .kube
"up_$PLATFORM"

# The one thing Flux can't fetch: each app's private key. Server-side apply,
# so the key isn't copied into a last-applied annotation.
for dir in tenants/*/; do
  app=$(basename "$dir")
  kubectl apply --server-side -f "$dir/namespace.yaml"
  kubectl create secret generic sops-age -n "$app" --from-file=age.agekey="keys/$app.agekey" \
    --dry-run=client -o yaml | kubectl apply --server-side -f -
done

# Kind on podman cuts off all traffic for any pod that a NetworkPolicy selects
# (kindnet, seen 2026-12-24), so Flux's own policies are off on Kind only.
policies=true
minutes=10
if [ "$PLATFORM" = kind ]; then policies=false; minutes=5; fi
charts=oci://ghcr.io/controlplaneio-fluxcd/charts
helm upgrade --install flux-operator "$charts/flux-operator" --version "$FLUX_OPERATOR_VERSION" \
  -n flux-system --create-namespace --set web.networkPolicy.create=$policies --wait --timeout 3m >/dev/null
helm upgrade --install flux "$charts/flux-instance" --version "$FLUX_OPERATOR_VERSION" \
  -n flux-system -f cluster/flux-values.yaml --set instance.cluster.networkPolicy=$policies \
  --set instance.sync.path="$SYNC_PATH" >/dev/null
log "Flux installed; waiting up to $minutes minutes for it to deploy everything"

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
end=$((SECONDS + minutes * 60))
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

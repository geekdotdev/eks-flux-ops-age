# Shared by the scripts. Sourced, not run.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"

log() { printf '%s: %s\n' "$(basename "$0")" "$*" >&2; }
die() { log "$*"; exit 1; }

need() { local t; for t; do command -v "$t" >/dev/null || die "$t is not installed"; done; }

# Each cluster has its own kubeconfig; ~/.kube/config is never touched.
use_cluster() {
  case "${1:-}" in
    kind | eks) CLUSTER=eks-flux-demo; SPIFFE=cert-manager; SYNC_PATH=clusters/demo ;;
    kind-spire | eks-spire) CLUSTER=eks-flux-demo-spire; SPIFFE=spire; SYNC_PATH=clusters/demo-spire ;;
    *) die "usage: $(basename "$0") kind|kind-spire|eks|eks-spire" ;;
  esac
  PLATFORM=${1%%-*}
  export KUBECONFIG=$ROOT/.kube/$1
  export KIND_EXPERIMENTAL_PROVIDER=podman
}

# --- EKS only ---

# Never guess where to create or delete something that is billed.
use_aws() {
  need aws eksctl jq
  [ -n "${AWS_REGION:-}" ] || die "set AWS_REGION, for example AWS_REGION=us-west-2"
  export AWS_REGION AWS_DEFAULT_REGION=$AWS_REGION AWS_PAGER=
  ACCOUNT=$(aws sts get-caller-identity --query Account --output text) ||
    die "not signed in to AWS: set AWS_PROFILE and run 'aws sso login'"
  # Bucket names are shared by all of AWS, so it includes the account ID.
  BUCKET=$CLUSTER-hello-spiffe-$ACCOUNT-$AWS_REGION
}

# Prints the bucket's name if this account has it.
eks_bucket() {
  aws s3api list-buckets --output json | jq -r --arg b "$BUCKET" '.Buckets[]? | select(.Name == $b) | .Name'
}

# Prints the cluster's status, or NONE. Any other error stops the script, so
# an expired login is never mistaken for "no cluster".
eks_status() {
  local out
  if out=$(aws eks describe-cluster --name "$CLUSTER" --output json 2>&1); then
    [ "$(jq -r '.cluster.tags.project // ""' <<<"$out")" = eks-flux-ops-age ] ||
      die "a cluster named $CLUSTER exists but isn't from this repository; leaving it alone"
    jq -r .cluster.status <<<"$out"
  elif [[ $out == *ResourceNotFoundException* ]]; then
    echo NONE
  else
    die "$out"
  fi
}

# The cluster's CloudFormation stacks. Matched by tag, because one cluster's
# name is a prefix of the other's.
eks_stacks() {
  aws cloudformation describe-stacks --output json | jq -r --arg c "$CLUSTER" '.Stacks[]
    | select(any(.Tags[]?; .Key == "alpha.eksctl.io/cluster-name" and .Value == $c)) | .StackName'
}

eks_kubeconfig() {
  aws eks update-kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG" >/dev/null
}

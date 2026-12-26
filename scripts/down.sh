#!/usr/bin/env bash
# Deletes a cluster and everything in it. The keys in keys/ are kept.
# Usage: scripts/down.sh kind|kind-spire
#        AWS_REGION=<region> scripts/down.sh eks|eks-spire
. "$(dirname "$0")/lib.sh"
use_cluster "${1:-}"

down_kind() {
  need kind
  kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG"
}

# EBS volumes outlive a cluster unless Kubernetes deletes them first.
release_volumes() {
  local claims volumes ns _
  # Stop Flux, or it puts back what is deleted. The operator goes first,
  # because it would restart the others.
  if kubectl get deployment flux-operator -n flux-system >/dev/null 2>&1; then
    kubectl scale deployment flux-operator -n flux-system --replicas=0 || return 1
    kubectl wait --for=delete pod -n flux-system -l app.kubernetes.io/name=flux-operator --timeout=1m || return 1
    kubectl scale deployment --all -n flux-system --replicas=0 || return 1
  fi
  claims=$(kubectl get pvc -A -o json | jq -r '[.items[].metadata.namespace] | unique[]') || return 1
  for ns in $claims; do
    kubectl delete deployments,statefulsets,daemonsets,cronjobs,jobs --all -n "$ns" --timeout=2m || return 1
    kubectl delete pvc --all -n "$ns" --timeout=2m || return 1
  done
  for _ in $(seq 60); do
    volumes=$(kubectl get pv -o name) || return 1
    [ -n "$volumes" ] || return 0
    sleep 3
  done
  return 1
}

# What still exists in AWS, one per line. Deleting takes a moment to show.
leftovers() {
  set -e # $(...) turns it off, and a failed query must not look like "nothing left"
  local status
  status=$(eks_status)
  [ "$status" = NONE ] || echo "cluster $CLUSTER ($status)"
  eks_stacks | sed 's/^/stack /'
  eks_bucket | sed 's/^/bucket /'
  aws ec2 describe-instances --output json --filters "Name=tag:eks:cluster-name,Values=$CLUSTER" \
    Name=instance-state-name,Values=pending,running,stopping,stopped |
    jq -r '.Reservations[].Instances[] | "instance \(.InstanceId)"'
  aws ec2 describe-volumes --output json --filters "Name=tag:eks-flux-cluster,Values=$CLUSTER" |
    jq -r '.Volumes[] | "volume \(.VolumeId)"'
}

down_eks() {
  use_aws
  local status found stacks bucket _
  status=$(eks_status)
  found=$(leftovers)
  [ -n "$found" ] || die "found nothing of $CLUSTER in account $ACCOUNT, region $AWS_REGION: check both"
  log "deleting $CLUSTER from account $ACCOUNT, region $AWS_REGION"
  if [ "$status" = ACTIVE ]; then
    { eks_kubeconfig && release_volumes; } ||
      log "warning: couldn't release every volume; deleting the cluster anyway, then checking"
  fi
  stacks=$(eks_stacks)
  if [ "$status" != NONE ] || [ -n "$stacks" ]; then
    eksctl delete cluster --name "$CLUSTER" --region "$AWS_REGION" --wait --disable-nodegroup-eviction ||
      die "deletion failed; AWS is still billing. Run this again"
  fi
  # Last, so that nothing is still writing to it.
  bucket=$(eks_bucket)
  if [ -n "$bucket" ]; then
    aws s3 rb "s3://$bucket" --force >/dev/null || die "couldn't delete bucket $bucket. Run this again"
  fi
  for _ in $(seq 12); do
    found=$(leftovers)
    if [ -z "$found" ]; then
      log "gone: no cluster, stack, node, volume or bucket of $CLUSTER is left in $AWS_REGION"
      return 0
    fi
    sleep 10
  done
  echo "$found" >&2
  die "these are still in AWS and may be billed; delete them in the console"
}

"down_$PLATFORM"
rm -f "$KUBECONFIG"

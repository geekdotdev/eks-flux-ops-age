#!/usr/bin/env bash
# Deletes the cluster. The keys in keys/ are kept. Usage: scripts/down.sh kind|kind-spire
. "$(dirname "$0")/lib.sh"
use_cluster "${1:-}"
need kind

kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG"
rm -f "$KUBECONFIG"

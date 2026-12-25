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
    kind) CLUSTER=eks-flux-demo; SPIFFE=cert-manager; SYNC_PATH=clusters/demo ;;
    kind-spire) CLUSTER=eks-flux-demo-spire; SPIFFE=spire; SYNC_PATH=clusters/demo-spire ;;
    eks) die "eks isn't built yet (PLAN.md, step 5)" ;;
    *) die "usage: $(basename "$0") kind|kind-spire" ;;
  esac
  export KUBECONFIG=$ROOT/.kube/$1
  export KIND_EXPERIMENTAL_PROVIDER=podman
}

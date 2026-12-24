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
    kind) ;;
    eks) die "eks isn't built yet (PLAN.md, step 5)" ;;
    *) die "usage: $(basename "$0") kind" ;;
  esac
  CLUSTER=eks-flux-demo
  export KUBECONFIG=$ROOT/.kube/$1
  export KIND_EXPERIMENTAL_PROVIDER=podman
}

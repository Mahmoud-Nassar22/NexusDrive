#!/usr/bin/env bash
# Removes NexusDrive from the local cluster.
#   ./k8s/down.sh             keep data (PVCs and secrets stay)
#   ./k8s/down.sh --volumes   delete the whole namespace: Postgres and S3 data included
set -euo pipefail
K8S="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL="$K8S/overlays/local"
NS=nexusdrive

ctx="$(kubectl config current-context)"
[[ "$ctx" == "docker-desktop" ]] || { echo "error: current kubectl context is '$ctx', expected 'docker-desktop'" >&2; exit 1; }

if [[ "${1:-}" == "--volumes" ]]; then
  kubectl delete namespace "$NS" --ignore-not-found
  exit 0
fi

kubectl -n "$NS" delete job seed-bucket seed-users --ignore-not-found
# PVCs come from the StatefulSets' volumeClaimTemplates, so they are not in the render and survive.
kubectl kustomize "$LOCAL" | kubectl delete -f - --ignore-not-found
echo "Stopped. Data kept in the PVCs; ./k8s/up.sh brings it back."

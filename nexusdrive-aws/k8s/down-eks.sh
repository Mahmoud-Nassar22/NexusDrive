#!/usr/bin/env bash
# Removes NexusDrive from the EKS cluster.
#   ./k8s/down-eks.sh             remove workloads + load balancers; keep secrets, the PVC and the EFS data
#   ./k8s/down-eks.sh --volumes   also delete the namespace (PVC, secrets) and the PV object. EFS DATA STAYS in EFS
#                                 until you run terraform destroy. The RDS database is never touched.
set -euo pipefail
NS=nexusdrive
ctx="$(kubectl config current-context)"
[[ "$ctx" != "docker-desktop" ]] || { echo "error: context is docker-desktop; use ./k8s/down.sh for local" >&2; exit 1; }
echo "kubectl context: $ctx"

if [[ "${1:-}" == "--volumes" ]]; then
  kubectl delete namespace "$NS" --ignore-not-found      # also removes the 5 Classic LBs
  kubectl delete pv efs-pv-s3 --ignore-not-found
  kubectl delete storageclass efs-sc --ignore-not-found
  exit 0
fi

kubectl -n "$NS" delete job seed-bucket init-rds-databases --ignore-not-found
# Workloads and Services only (this also removes the Classic LBs). The PVC created by the
# s3 StatefulSet, the PV and the secrets survive.
kubectl -n "$NS" delete deployment,statefulset,service --all
echo "Stopped. EFS data kept; ./k8s/up-eks.sh brings it back."

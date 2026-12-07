#!/usr/bin/env bash
# Deploys NexusDrive to the local Docker Desktop Kubernetes cluster.
# App images come from Docker Hub (pushed by Jenkins), so nothing is built here.
#
#   ./k8s/up.sh              apply everything and wait
#   ./k8s/up.sh --restart    also restart the 4 app Deployments (pull freshly pushed :latest images)
set -euo pipefail
K8S="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$K8S/.." && pwd)"
NS=nexusdrive

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Apply every non-empty .yml in the given paths (the HPA placeholders are empty files).
apply() {
  for f in "$@"; do
    [[ -s "$f" ]] && kubectl apply -f "$f" >/dev/null && echo "applied ${f#"$K8S"/}"
  done
}

# --- Safety checks -------------------------------------------------------------
# This script creates test users with known passwords: never run it against a real cluster.
ctx="$(kubectl config current-context)"
[[ "$ctx" == "docker-desktop" ]] || die "current kubectl context is '$ctx', expected 'docker-desktop'"
[[ -f "$K8S/secrets/secrets.env" ]] || die "k8s/secrets/secrets.env is missing (cp k8s/secrets/secrets.env.example k8s/secrets/secrets.env)"

# --- Namespace, secrets, realm --------------------------------------------------
log "namespace and secrets"
kubectl apply -f "$K8S/namespace.yml" >/dev/null
"$K8S/secrets/create-secrets.sh"

# One copy of the realm file for npm run dev, Docker and Kubernetes.
kubectl create configmap keycloak-realm -n "$NS" \
  --from-file=nexusdrive-realm.json="$ROOT/config/keycloak/nexusdrive-realm.json" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "configmap/keycloak-realm: ok"

# --- Config and data ------------------------------------------------------------
log "config and data layer"
apply "$K8S"/configmaps/*.yml "$K8S"/data/*.yml
kubectl -n "$NS" rollout status statefulset/postgres --timeout=180s
kubectl -n "$NS" rollout status deployment/redis --timeout=120s
kubectl -n "$NS" rollout status statefulset/s3 --timeout=180s

# --- Platform and apps ----------------------------------------------------------
# Services first: web's nginx refuses to start if file/user/chat-service don't resolve.
log "platform and apps"
apply "$K8S"/platform/*.yml "$K8S"/*-service/service.yml "$K8S"/web/service.yml
apply "$K8S"/*-service/deployment.yml "$K8S"/web/deployment.yml
apply "$K8S"/public/*.yml

if [[ "${1:-}" == "--restart" ]]; then
  log "restarting app Deployments"
  kubectl -n "$NS" rollout restart deployment/user-service deployment/file-service \
    deployment/chat-service deployment/web
fi

# --- Seed -----------------------------------------------------------------------
log "seeding (bucket + test users)"
kubectl -n "$NS" delete job seed-bucket seed-users --ignore-not-found >/dev/null
apply "$K8S"/jobs/*.yml

# --- Wait -----------------------------------------------------------------------
log "waiting for everything to be ready"
for d in keycloak livekit drawio user-service file-service chat-service web; do
  kubectl -n "$NS" rollout status "deployment/$d" --timeout=300s
done
kubectl -n "$NS" wait --for=condition=complete job/seed-bucket job/seed-users --timeout=600s

log "done"
kubectl -n "$NS" get pods
cat <<MSG

App:                    http://localhost:5173
Keycloak admin console: http://localhost:8080  (admin / your KEYCLOAK_ADMIN_PASSWORD)
Test users:             demo alice carol dave erin  (password = username; demo is admin)
Check a service:        kubectl -n $NS port-forward svc/file-service 3001:3001   then   curl localhost:3001/ready
Stop (keep data):       ./k8s/down.sh      Stop and delete data: ./k8s/down.sh --volumes
MSG

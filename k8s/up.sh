#!/usr/bin/env bash
# Deploys NexusDrive to the local Docker Desktop Kubernetes cluster (overlays/local).
# App images come from Docker Hub (pushed by Jenkins), so nothing is built here.
#
#   ./k8s/up.sh              apply everything and wait
#   ./k8s/up.sh --restart    also restart the 4 app Deployments (pull freshly pushed :latest images)
set -euo pipefail
K8S="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$K8S/.." && pwd)"
LOCAL="$K8S/overlays/local"
NS=nexusdrive

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- Safety checks -------------------------------------------------------------
# This script creates test users with known passwords: never run it against a real cluster.
ctx="$(kubectl config current-context)"
[[ "$ctx" == "docker-desktop" ]] || die "current kubectl context is '$ctx', expected 'docker-desktop'"
[[ -f "$LOCAL/secrets/secrets.env" ]] || die "k8s/overlays/local/secrets/secrets.env is missing (cp secrets.env.example secrets.env in that folder)"

# --- Namespace, secrets, realm --------------------------------------------------
log "namespace and secrets"
kubectl apply -f "$K8S/namespace.yml" >/dev/null
"$LOCAL/secrets/create-secrets.sh"

# One copy of the realm file for npm run dev, Docker and Kubernetes.
kubectl create configmap keycloak-realm -n "$NS" \
  --from-file=nexusdrive-realm.json="$ROOT/config/keycloak/nexusdrive-realm.json" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "configmap/keycloak-realm: ok"

# --- Everything else: one render of the local overlay ----------------------------
log "applying overlays/local"
kubectl kustomize "$LOCAL" | kubectl apply -f -

if [[ "${1:-}" == "--restart" ]]; then
  log "restarting app Deployments"
  kubectl -n "$NS" rollout restart deployment/user-service deployment/file-service \
    deployment/chat-service deployment/web
fi

log "waiting for the data layer"
kubectl -n "$NS" rollout status statefulset/postgres --timeout=180s
kubectl -n "$NS" rollout status deployment/redis --timeout=120s
kubectl -n "$NS" rollout status statefulset/s3 --timeout=180s

# --- Seed -----------------------------------------------------------------------
log "seeding (bucket + test users)"
kubectl -n "$NS" delete job seed-bucket seed-users --ignore-not-found >/dev/null
kubectl apply -f "$LOCAL/seed/"

# --- Wait -----------------------------------------------------------------------
# Keycloak and the services may restart a few times on a fresh start while Postgres comes up.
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

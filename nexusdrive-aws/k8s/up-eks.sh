#!/usr/bin/env bash
# Deploys NexusDrive to OUR EKS cluster (overlays/eks): EFS storage, RDS database, Classic Load Balancers.
#
#   cp k8s/overlays/eks/eks.env.example k8s/overlays/eks/eks.env                  (edit)
#   cp k8s/overlays/eks/secrets/secrets.env.example k8s/overlays/eks/secrets/secrets.env   (edit)
#   ./k8s/up-eks.sh              apply everything and wait
#   ./k8s/up-eks.sh --restart    also restart the 4 app Deployments (pull freshly pushed :latest images)
set -euo pipefail
K8S="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$K8S/.." && pwd)"
EKS="$K8S/overlays/eks"
NS=nexusdrive

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- Safety -------------------------------------------------------------------------
ctx="$(kubectl config current-context)"
[[ "$ctx" != "docker-desktop" ]] || die "current kubectl context is docker-desktop. Switch to the EKS cluster (aws eks update-kubeconfig ...)"
echo "kubectl context: $ctx"
[[ -f "$EKS/eks.env" ]] || die "$EKS/eks.env is missing (cp eks.env.example eks.env)"
REALM_FILE="${REALM_FILE:-$ROOT/config/keycloak/nexusdrive-realm.json}"
[[ -f "$REALM_FILE" ]] || die "Set REALM_FILE to the GitHub source checkout's config/keycloak/nexusdrive-realm.json"

set -a; source "$EKS/eks.env"; set +a
: "${AWS_REGION:?}"
WEB_ELB_HOSTNAME=""
KEYCLOAK_ELB_HOSTNAME=""
S3_ELB_HOSTNAME=""
DRAWIO_ELB_HOSTNAME=""
LIVEKIT_ELB_HOSTNAME=""

# --- EFS / RDS values: from eks.env, else from terraform output ----------------------
TF_DIR="${TF_DIR:-$ROOT/terraform}"
tf() { terraform -chdir="$TF_DIR" output -raw "$1" 2>/dev/null || true; }
EFS_ID="${EFS_ID:-$(tf efs_file_system_id)}"
EFS_AP_ID="${EFS_AP_ID:-$(tf efs_access_point_id)}"
RDS_ENDPOINT="${RDS_ENDPOINT:-$(tf rds_address)}"
RDS_SECRET_ARN="${RDS_SECRET_ARN:-$(tf rds_secret_arn)}"
for v in EFS_ID EFS_AP_ID RDS_ENDPOINT RDS_SECRET_ARN; do
  [[ -n "${!v}" ]] || die "$v is empty: set it in eks.env or point TF_DIR at the terraform folder"
done
export RDS_ENDPOINT RDS_SECRET_ARN AWS_REGION

# Fill the placeholders of a rendered manifest (originals keep their placeholders)
fill() {
  sed -e "s|WEB_ELB_HOSTNAME|$WEB_ELB_HOSTNAME|g" \
      -e "s|KEYCLOAK_ELB_HOSTNAME|$KEYCLOAK_ELB_HOSTNAME|g" \
      -e "s|S3_ELB_HOSTNAME|$S3_ELB_HOSTNAME|g" \
      -e "s|DRAWIO_ELB_HOSTNAME|$DRAWIO_ELB_HOSTNAME|g" \
      -e "s|LIVEKIT_ELB_HOSTNAME|$LIVEKIT_ELB_HOSTNAME|g" \
      -e "s|CHANGE_ME_REGION|$AWS_REGION|g" \
      -e "s|CHANGE_ME_RDS_ENDPOINT|$RDS_ENDPOINT|g" \
      -e "s|EFS_ID_HERE|$EFS_ID|g" \
      -e "s|ACCESS_POINT_ID_HERE|$EFS_AP_ID|g"
}

# --- Namespace, secrets, realm --------------------------------------------------------
log "namespace and secrets"
kubectl apply -f "$K8S/namespace.yml" >/dev/null
"$EKS/secrets/create-secrets.sh"

# Create the public HTTP endpoints first so app URLs can use their AWS hostnames.
kubectl apply -f "$EKS/public-services.yml"
for service in web-public keycloak-public s3-public drawio-public livekit-public; do
  for _ in {1..60}; do
    host="$(kubectl -n "$NS" get svc "$service" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    [[ -n "$host" ]] && break
    sleep 10
  done
  [[ -n "${host:-}" ]] || die "AWS hostname was not assigned to $service within 10 minutes"
done
WEB_ELB_HOSTNAME="$(kubectl -n "$NS" get svc web-public -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
KEYCLOAK_ELB_HOSTNAME="$(kubectl -n "$NS" get svc keycloak-public -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
S3_ELB_HOSTNAME="$(kubectl -n "$NS" get svc s3-public -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
DRAWIO_ELB_HOSTNAME="$(kubectl -n "$NS" get svc drawio-public -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
LIVEKIT_ELB_HOSTNAME="$(kubectl -n "$NS" get svc livekit-public -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
export WEB_ELB_HOSTNAME KEYCLOAK_ELB_HOSTNAME S3_ELB_HOSTNAME DRAWIO_ELB_HOSTNAME LIVEKIT_ELB_HOSTNAME

realm_tmp="$(mktemp)"
trap 'rm -f "$realm_tmp"' EXIT
sed -e "s|WEB_ELB_HOSTNAME|$WEB_ELB_HOSTNAME|g" "$REALM_FILE" > "$realm_tmp"
kubectl create configmap keycloak-realm -n "$NS" \
  --from-file=nexusdrive-realm.json="$realm_tmp" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
rm -f "$realm_tmp"
trap - EXIT
echo "configmap/keycloak-realm: ok"

# --- RDS: create the keycloak database before Keycloak starts --------------------------
log "RDS databases"
kubectl -n "$NS" delete job init-rds-databases --ignore-not-found >/dev/null
fill < "$EKS/jobs/init-rds-databases.yml" | kubectl apply -f -
kubectl -n "$NS" wait --for=condition=complete job/init-rds-databases --timeout=300s

# --- Everything else: one render of the EKS overlay ------------------------------------
log "applying overlays/eks"
kubectl kustomize "$EKS" | fill | kubectl apply -f -

if [[ "${1:-}" == "--restart" ]]; then
  log "restarting app Deployments"
  kubectl -n "$NS" rollout restart deployment/user-service deployment/file-service \
    deployment/chat-service deployment/web
fi

log "waiting for the data layer (EFS-backed S3, Redis)"
kubectl -n "$NS" rollout status statefulset/s3 --timeout=300s
kubectl -n "$NS" rollout status deployment/redis --timeout=120s

# --- Bucket (same Job as local; it only creates the empty bucket) ---------------------
log "creating the bucket"
kubectl -n "$NS" delete job seed-bucket --ignore-not-found >/dev/null
kubectl apply -f "$K8S/overlays/local/seed/seed-bucket.yml"

log "waiting for everything to be ready"
for d in keycloak livekit drawio user-service file-service chat-service web; do
  kubectl -n "$NS" rollout status "deployment/$d" --timeout=600s
done
kubectl -n "$NS" wait --for=condition=complete job/seed-bucket --timeout=600s

log "done"
kubectl -n "$NS" get pods,pvc
echo
echo "Open the app at: http://$WEB_ELB_HOSTNAME/"
echo "Keycloak admin: http://$KEYCLOAK_ELB_HOSTNAME/"
echo "File uploads: http://$S3_ELB_HOSTNAME/"
echo "Draw.io: http://$DRAWIO_ELB_HOSTNAME/"
echo "LiveKit signaling: ws://$LIVEKIT_ELB_HOSTNAME/"


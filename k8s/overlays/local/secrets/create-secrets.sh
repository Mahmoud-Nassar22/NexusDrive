#!/usr/bin/env bash
# Creates (or updates) every Kubernetes Secret NexusDrive needs from secrets/secrets.env.
# The values never touch a file that git tracks, and each pod only gets the keys it needs.
#
#   ./k8s/secrets/create-secrets.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

NS=nexusdrive
ENV_FILE=secrets.env

[[ -f "$ENV_FILE" ]] || { echo "error: $PWD/$ENV_FILE is missing. Run: cp secrets.env.example secrets.env" >&2; exit 1; }

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

for v in POSTGRES_PASSWORD KEYCLOAK_ADMIN_PASSWORD USER_SERVICE_CLIENT_SECRET \
         LIVEKIT_API_KEY LIVEKIT_API_SECRET AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  [[ -n "${!v:-}" ]] || { echo "error: $v is empty in $ENV_FILE" >&2; exit 1; }
done
[[ "$POSTGRES_PASSWORD" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "error: POSTGRES_PASSWORD may only contain letters, digits, - and _" >&2; exit 1; }

# create ... --dry-run | apply makes this safe to run again (it updates instead of failing)
mk() {
  local name=$1; shift
  kubectl create secret generic "$name" -n "$NS" "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "secret/$name: ok"
}

DB_URL="postgres://nexusdrive:${POSTGRES_PASSWORD}@postgres:5432/nexusdrive"

mk postgres-secret --from-literal=POSTGRES_PASSWORD="$POSTGRES_PASSWORD"

mk keycloak-secret \
  --from-literal=KC_DB_PASSWORD="$POSTGRES_PASSWORD" \
  --from-literal=KC_BOOTSTRAP_ADMIN_PASSWORD="$KEYCLOAK_ADMIN_PASSWORD" \
  --from-literal=NEXUSDRIVE_USER_SERVICE_SECRET="$USER_SERVICE_CLIENT_SECRET"

mk user-secret \
  --from-literal=DATABASE_URL="$DB_URL" \
  --from-literal=KEYCLOAK_ADMIN_CLIENT_SECRET="$USER_SERVICE_CLIENT_SECRET"

mk chat-secret \
  --from-literal=DATABASE_URL="$DB_URL" \
  --from-literal=LIVEKIT_API_KEY="$LIVEKIT_API_KEY" \
  --from-literal=LIVEKIT_API_SECRET="$LIVEKIT_API_SECRET"

mk file-secret \
  --from-literal=AWS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" \
  --from-literal=AWS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"

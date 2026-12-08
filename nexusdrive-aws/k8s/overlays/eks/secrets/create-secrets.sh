#!/usr/bin/env bash
# Creates/updates every Secret NexusDrive needs on EKS. Safe to re-run.
# Needs (exported by up-eks.sh): RDS_ENDPOINT RDS_SECRET_ARN AWS_REGION. Needs: aws, kubectl, python3.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
NS=nexusdrive

[[ -f secrets.env ]] || { echo "error: $PWD/secrets.env is missing (cp secrets.env.example secrets.env)" >&2; exit 1; }
set -a; source secrets.env; set +a

for v in KEYCLOAK_ADMIN_PASSWORD USER_SERVICE_CLIENT_SECRET S3_ACCESS_KEY S3_SECRET_KEY RDS_ENDPOINT RDS_SECRET_ARN AWS_REGION; do
  [[ -n "${!v:-}" ]] || { echo "error: $v is empty" >&2; exit 1; }
done
[[ "$KEYCLOAK_ADMIN_PASSWORD$USER_SERVICE_CLIENT_SECRET" != *CHANGE_ME* ]] || { echo "error: replace the CHANGE_ME values in secrets.env" >&2; exit 1; }

# RDS generated password + username (stays out of any file)
RDS_JSON=$(aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$RDS_SECRET_ARN" --query SecretString --output text)
DB_USER=$(printf '%s' "$RDS_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["username"])')
DB_PASS=$(printf '%s' "$RDS_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["password"])')
# The generated password can contain characters that break a URL, so encode it for DATABASE_URL.
DB_PASS_ENC=$(printf '%s' "$DB_PASS" | python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.stdin.read(),safe=""))')
# RDS Postgres 15+ forces SSL; no-verify = encrypted without checking the RDS CA (pg driver).
DB_URL="postgres://${DB_USER}:${DB_PASS_ENC}@${RDS_ENDPOINT}:5432/nexusdrive?sslmode=no-verify"

mk() {
  local name=$1; shift
  kubectl create secret generic "$name" -n "$NS" "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "secret/$name: ok"
}

mk rds-admin-secret --from-literal=PGPASSWORD="$DB_PASS"

mk keycloak-secret \
  --from-literal=KC_DB_PASSWORD="$DB_PASS" \
  --from-literal=KC_BOOTSTRAP_ADMIN_PASSWORD="$KEYCLOAK_ADMIN_PASSWORD" \
  --from-literal=NEXUSDRIVE_USER_SERVICE_SECRET="$USER_SERVICE_CLIENT_SECRET"

mk user-secret \
  --from-literal=DATABASE_URL="$DB_URL" \
  --from-literal=KEYCLOAK_ADMIN_CLIENT_SECRET="$USER_SERVICE_CLIENT_SECRET"

# base/platform/livekit.yml runs --dev, which only accepts these two exact values.
mk chat-secret \
  --from-literal=DATABASE_URL="$DB_URL" \
  --from-literal=LIVEKIT_API_KEY=devkey \
  --from-literal=LIVEKIT_API_SECRET=secret

mk file-secret \
  --from-literal=AWS_ACCESS_KEY_ID="$S3_ACCESS_KEY" \
  --from-literal=AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY"

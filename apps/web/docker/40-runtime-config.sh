#!/bin/sh
# Runs at container start: the nginx image's entrypoint runs /docker-entrypoint.d/*.sh,
# then starts nginx. Writes config.js from env vars, so one image works in every environment.
# Unset vars become '' and the app falls back to its defaults (src/config.ts uses ||).
set -eu

CONFIG_FILE=/usr/share/nginx/html/config.js

cat > "$CONFIG_FILE" <<EOF
window.__NEXUSDRIVE_CONFIG__ = {
  keycloakUrl: '${KEYCLOAK_URL:-}',
  realm: '${KEYCLOAK_REALM:-}',
  clientId: '${KEYCLOAK_CLIENT_ID:-}',
  drawioUrl: '${DRAWIO_URL:-}',
};
EOF

echo "$0: wrote $CONFIG_FILE (keycloak=${KEYCLOAK_URL:-default}, drawio=${DRAWIO_URL:-default})"
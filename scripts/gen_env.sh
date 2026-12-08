#!/usr/bin/env bash
# Generates .env with random secrets. Refuses to overwrite an existing one.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -e .env ] && { echo ".env already exists, leaving it alone"; exit 0; }
r() { openssl rand -hex 24; }
cat > .env <<EOF
POSTGRES_PASSWORD=$(r)
AUTHENTICATOR_PASSWORD=$(r)
AUTH_ADMIN_PASSWORD=$(r)
GAME_BACKEND_PASSWORD=$(r)
JWT_SECRET=$(openssl rand -hex 32)
PUBLIC_URL=http://localhost:8080
HTTP_PORT=8080
EOF
chmod 600 .env
echo "wrote .env"

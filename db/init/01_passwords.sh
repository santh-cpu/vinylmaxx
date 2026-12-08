#!/bin/sh
# Sets role passwords from environment variables at first boot.
set -e
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<EOSQL
alter role authenticator       with password '${AUTHENTICATOR_PASSWORD}';
alter role supabase_auth_admin with password '${AUTH_ADMIN_PASSWORD}';
alter role game_backend        with password '${GAME_BACKEND_PASSWORD}';
EOSQL

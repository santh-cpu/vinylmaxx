#!/usr/bin/env bash
# Spins up a throwaway Postgres 16, applies roles + schema + seed, runs the scenario test, tears down.
# Needs the postgres server binaries (no Docker). Works as root by dropping to the `postgres` OS user.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)}"
PORT="${PGPORT:-55432}"
DATA="$(mktemp -d)"
run() { if [ "$(id -u)" = 0 ]; then runuser -u postgres -- "$@"; else "$@"; fi; }
[ "$(id -u)" = 0 ] && chown postgres "$DATA"
cleanup() { run "$PGBIN/pg_ctl" -D "$DATA" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DATA"; }
trap cleanup EXIT

run "$PGBIN/initdb" -D "$DATA" -U postgres --auth=trust >/dev/null
run "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c listen_addresses=''" -l "$DATA/log" -w start >/dev/null

PSQL=(psql -h /tmp -p "$PORT" -U postgres -v ON_ERROR_STOP=1 -q)
"${PSQL[@]}" -f "$ROOT/db/init/00_roles.sql"
# Stand-in for the table GoTrue creates (only the columns the schema uses).
"${PSQL[@]}" -c "create table auth.users (id uuid primary key, email text, raw_user_meta_data jsonb default '{}');"
# What GoTrue's first migration does: create auth.uid()/auth.role() AS supabase_auth_admin.
# Regression test for "must be owner of function uid": schema.sql must replace it as superuser.
"${PSQL[@]}" -c "set role supabase_auth_admin; create function auth.uid() returns uuid language sql stable as \$\$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid \$\$;"
"${PSQL[@]}" -f "$ROOT/db/schema.sql"
"${PSQL[@]}" -f "$ROOT/db/seed.sql"
"${PSQL[@]}" -f "$ROOT/scripts/test_schema.sql"

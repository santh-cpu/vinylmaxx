-- Runs once, on first boot of the Postgres container (docker-entrypoint-initdb.d).
-- Recreates the small slice of Supabase's Postgres image that GoTrue and PostgREST expect.
-- Passwords come from the compose environment via the shell wrapper in 01_passwords.sh.

create role anon          nologin noinherit;
create role authenticated nologin noinherit;
create role authenticator login noinherit;      -- PostgREST connects as this, then SET ROLE
grant anon, authenticated to authenticator;

create role supabase_auth_admin login noinherit createrole;  -- GoTrue
create role game_backend login bypassrls;                              -- Go service (least privilege)

create schema auth authorization supabase_auth_admin;
grant usage on schema auth to anon, authenticated, game_backend;
grant usage on schema public to anon, authenticated, game_backend;

-- NOTE: auth.uid() is deliberately NOT created here. GoTrue's own first migration creates
-- auth.uid()/auth.role() as supabase_auth_admin and fails ("must be owner of function uid")
-- if postgres already owns them. db/schema.sql replaces auth.uid() afterwards, as superuser.

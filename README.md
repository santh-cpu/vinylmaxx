# Vinyl Crate

Competitive multiplayer vinyl-collecting game. Postgres holds the rules; Go only creates rooms, streams events and reaps dead rooms.

    browser -> nginx -> static pixel-canvas client
                     -> /auth  GoTrue   (Supabase auth)
                     -> /rest  PostgREST (RPCs: join_room, start_room, buy_record, pass_turn, tick_room, ...)
                     -> /api   Go backend (POST /api/rooms, SSE /api/rooms/{id}/events, reaper)
                     all -> Postgres 16

## Run
    ./scripts/gen_env.sh
    docker compose up --build
    open http://localhost:8080

## If you already tried an older version
`db/init/*` only runs on an empty database volume, so wipe it first: `docker compose down -v` (or `podman compose down -v`, or `podman volume rm vinyl-crate_pgdata`).

## Podman
Works in principle, but `podman-compose` may ignore `depends_on: condition: service_completed_successfully`. `rest` and `backend` restart on failure and `schema.sql` ends with `notify pgrst, 'reload schema'`, so they should recover once `migrate` finishes. If the Podman VM itself dies ("connection refused" on the socket), that is the machine, not this project: `podman machine stop && podman machine start`.

## Test the schema (no Docker needed, uses local Postgres 16 binaries)
    ./scripts/test_schema.sh

## Content
- Edit `db/seed.sql` (records, pressings, goals). Goal rules: `genre_count`, `artist_count`.
- Put hand-drawn covers in `web/covers/<cover_key>.png`. Missing covers fall back to a generated sleeve.
- One palette for everything: `web/palette.js`.

## Status: what was and was not verified
Verified: schema + RLS + privacy rules (scripts/test_schema.sql, 40ish assertions on a real Postgres 16); `compose config`; gofmt; frontend in headless Chromium against mocked endpoints (renders, buy button, no XSS via display names).
Found and fixed from your log: init script created `auth.uid()` owned by postgres, so GoTrue's own migration failed (`must be owner of function uid`) and the schema never loaded. Regression-tested in `scripts/test_schema.sh`.
NOT verified: Go build (dependencies could not be downloaded where this was written; the Dockerfile runs `go mod tidy`), the docker images and tags (written from memory), GoTrue/PostgREST/nginx running together, SSE through nginx, the signup trigger against real GoTrue.
Expect small fixes on first `docker compose up`.

## Known gaps
- SSE passes the JWT in the query string (EventSource cannot set headers), so it appears in nginx access logs.
- Rate limiting is nginx `limit_req` plus an in-memory per-user limiter in Go. Redis is not wired in yet.
- No TLS in the compose file; add it at nginx for any public deploy.
- Goals/auctions/trading beyond the basics are not built.

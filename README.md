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

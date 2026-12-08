-- Vinyl crate-digging game: Postgres schema (Supabase flavour: auth.users, auth.uid()).
-- Applied by the `migrate` service AFTER GoTrue has created auth.users.
-- Tested against Postgres 16 with scripts/test_schema.sh.
--
-- Design rules:
--   1. Clients never write game tables directly. They only call the RPCs at the bottom.
--   2. Every RPC locks the room row (FOR UPDATE), so actions in one room are serialized.
--   3. All randomness and all outcomes are decided inside Postgres.
--   4. `actions` is an append-only log with gap-free per-room sequence numbers.
--   5. Privacy: cash and inventory (with conditions) are private to each player.
--      Public: the action log (who bought which pressing, no price/condition),
--      goal progress, and net worth once the game is finished.
--      The shop (crate_slots) is public, so condition/price of an item can be
--      inferred by watching who buys it. Accepted trade-off.

create extension if not exists pgcrypto;

-- Robust auth.uid(): works with both PostgREST claim styles (request.jwt.claims JSON, or the
-- legacy per-claim setting). Replaces GoTrue's older definition; needs superuser (the migrate service is).
create or replace function auth.uid() returns uuid
language sql stable as $$
  select coalesce(
    nullif(current_setting('request.jwt.claim.sub', true), ''),
    (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')
  )::uuid
$$;
grant execute on function auth.uid() to anon, authenticated;

-- ---------- types ----------
create type condition_grade as enum ('mint', 'vg_plus', 'vg', 'good', 'poor');
create type room_status     as enum ('lobby', 'active', 'finished');
create type rarity_tier     as enum ('common', 'uncommon', 'rare', 'grail');

-- ---------- static catalog (hand-made parody records; covers are hand-drawn) ----------
create table players (
  id           uuid primary key references auth.users(id) on delete cascade,
  display_name text not null check (length(display_name) between 2 and 24),
  created_at   timestamptz not null default now()
);

create table records (
  id           uuid primary key default gen_random_uuid(),
  cover_key    text unique,                       -- filename stem of the hand-drawn cover in web/covers/
  title        text not null,
  artist       text not null,
  release_year int,
  genre        text,
  base_value   int not null check (base_value > 0)  -- in-game coins
);

-- A signup creates a players row. Display name comes from signup metadata, else the email prefix.
create function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text;
begin
  n := coalesce(nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''),
                split_part(coalesce(new.email, 'player'), '@', 1));
  if length(n) < 2 then n := rpad(n, 2, '_'); end if;  -- rpad truncates, so only pad short names
  n := left(n, 24);
  insert into players (id, display_name) values (new.id, n) on conflict do nothing;
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function handle_new_user();

create table pressings (
  id         uuid primary key default gen_random_uuid(),
  record_id  uuid not null references records(id) on delete cascade,
  variant    text not null,                       -- first_press, reissue, colored, misprint
  rarity     rarity_tier not null,
  value_mult numeric(5,2) not null default 1 check (value_mult > 0),
  unique (record_id, variant)
);

-- Goals (set completion). Stub for v2: rule is interpreted by a Postgres function.
-- e.g. {"type":"genre_count","genre":"jazz","n":3}  or  {"type":"artist_count","artist":"...","n":4}
create table goals (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  rule        jsonb not null,
  bonus       int not null default 500
);

-- ---------- per-room game state ----------
create table rooms (
  id               uuid primary key default gen_random_uuid(),
  code             text not null unique,
  status           room_status not null default 'lobby',
  host_id          uuid not null references players(id),
  max_players      int  not null default 4 check (max_players between 2 and 8),
  max_rounds       int  not null default 10,
  starting_cash    int  not null default 1000,
  turn_no          int  not null default 0,
  current_seat     int  not null default 0,
  turn_deadline    timestamptz,
  action_seq       bigint not null default 0,
  last_activity_at timestamptz not null default now(),
  created_at       timestamptz not null default now()
);
create index on rooms (last_activity_at);

create table room_players (
  room_id   uuid not null references rooms(id) on delete cascade,
  player_id uuid not null references players(id),
  seat      int  not null,
  primary key (room_id, player_id),
  unique (room_id, seat)
);

-- Private: RLS is row-level, so cash lives in its own table (own row only).
create table player_wallets (
  room_id   uuid not null,
  player_id uuid not null,
  cash      int  not null check (cash >= 0),
  primary key (room_id, player_id),
  foreign key (room_id, player_id) references room_players(room_id, player_id) on delete cascade
);

-- The shop: what is currently on offer in this room.
create table crate_slots (
  room_id     uuid not null references rooms(id) on delete cascade,
  slot        int  not null,
  pressing_id uuid not null references pressings(id),
  condition   condition_grade not null,
  price       int  not null check (price > 0),
  primary key (room_id, slot)
);

create table inventory (
  id            uuid primary key default gen_random_uuid(),
  room_id       uuid not null,
  player_id     uuid not null,
  pressing_id   uuid not null references pressings(id),
  condition     condition_grade not null,
  paid          int  not null,
  acquired_turn int  not null,
  foreign key (room_id, player_id) references room_players(room_id, player_id) on delete cascade
);
create index on inventory (room_id, player_id);

create table room_goals (
  room_id      uuid not null references rooms(id) on delete cascade,
  goal_id      uuid not null references goals(id),
  claimed_by   uuid references players(id),
  claimed_turn int,
  primary key (room_id, goal_id)
);

-- Append-only, public to room members. Payloads must never contain price, condition or cash.
create table actions (
  room_id    uuid   not null references rooms(id) on delete cascade,
  seq        bigint not null,
  player_id  uuid,
  type       text   not null,                     -- join, start, buy, pass, timeout, game_over
  payload    jsonb  not null default '{}',
  created_at timestamptz not null default now(),
  primary key (room_id, seq)
);

-- ---------- helpers (internal, not granted to clients) ----------
create function item_value(p_pressing uuid, p_cond condition_grade) returns int
language sql stable as $$
  select round(
           r.base_value * pr.value_mult *
           case p_cond when 'mint' then 1.0 when 'vg_plus' then 0.8
                       when 'vg'   then 0.6 when 'good'    then 0.4 else 0.2 end
         )::int
  from pressings pr join records r on r.id = pr.record_id
  where pr.id = p_pressing
$$;

-- Gap-free because every caller already holds the room row lock.
-- Also emits NOTIFY for the Go SSE gateway.
create function log_action(p_room uuid, p_player uuid, p_type text, p_payload jsonb)
returns void language plpgsql as $$
declare s bigint;
begin
  update rooms set action_seq = action_seq + 1, last_activity_at = now()
   where id = p_room returning action_seq into s;
  insert into actions (room_id, seq, player_id, type, payload)
  values (p_room, s, p_player, p_type, p_payload);
  -- Delivered on commit. The Go service LISTENs on this channel and fans out via SSE.
  perform pg_notify('room_events', p_room::text || ':' || s::text);
end $$;

-- Fill empty crate slots. Price is 60%-140% of true value: spotting bargains is the skill.
create function restock_room(p_room uuid, p_size int default 6) returns void
language plpgsql as $$
declare i int; roll float; t rarity_tier; pid uuid; c condition_grade; v int;
begin
  for i in 0 .. p_size - 1 loop
    continue when exists (select 1 from crate_slots where room_id = p_room and slot = i);
    roll := random();
    t := (case when roll < 0.60 then 'common'
               when roll < 0.88 then 'uncommon'
               when roll < 0.98 then 'rare'
               else 'grail' end)::rarity_tier;
    select id into pid from pressings where rarity = t order by random() limit 1;
    if pid is null then select id into pid from pressings order by random() limit 1; end if;
    c := (array['mint','vg_plus','vg','good','poor'])[1 + floor(random() * 5)::int]::condition_grade;
    v := item_value(pid, c);
    insert into crate_slots (room_id, slot, pressing_id, condition, price)
    values (p_room, i, pid, c, greatest(1, round(v * (0.6 + random() * 0.8))::int));
  end loop;
end $$;

-- Claims any unclaimed room goal the player has just completed (first to finish wins the bonus).
-- Caller holds the room lock, so two players cannot claim the same goal.
create function check_goals(p_room uuid, p_player uuid, p_turn int) returns void
language plpgsql as $$
declare g record;
begin
  for g in
    select rg.goal_id, gl.bonus, (gl.rule->>'n')::int as need,
           (select count(*) from inventory i
              join pressings pr  on pr.id  = i.pressing_id
              join records   rec on rec.id = pr.record_id
             where i.room_id = p_room and i.player_id = p_player
               and ((gl.rule->>'type' = 'genre_count'  and rec.genre  = gl.rule->>'genre')
                 or (gl.rule->>'type' = 'artist_count' and rec.artist = gl.rule->>'artist')))::int as have
      from room_goals rg
      join goals gl on gl.id = rg.goal_id
     where rg.room_id = p_room and rg.claimed_by is null
  loop
    if g.have >= g.need then
      update room_goals set claimed_by = p_player, claimed_turn = p_turn
       where room_id = p_room and goal_id = g.goal_id;
      update player_wallets set cash = cash + g.bonus
       where room_id = p_room and player_id = p_player;
      perform log_action(p_room, p_player, 'goal_claimed',
                         jsonb_build_object('goal_id', g.goal_id));
    end if;
  end loop;
end $$;

-- Lazily skips an expired turn, then ends the turn. Caller holds the room lock.
create function advance_turn(p_room uuid) returns void
language plpgsql as $$
declare r rooms; n int;
begin
  select * into r from rooms where id = p_room;
  select count(*) into n from room_players where room_id = p_room;

  if r.turn_no + 1 >= r.max_rounds * n then
    update rooms set status = 'finished', turn_no = turn_no + 1 where id = p_room;
    perform log_action(p_room, null, 'game_over', '{}');
    return;
  end if;

  update rooms
     set turn_no = turn_no + 1,
         current_seat = (current_seat + 1) % n,
         turn_deadline = now() + interval '60 seconds'
   where id = p_room;

  -- rotate stock: remove one random slot, then refill
  delete from crate_slots
   where (room_id, slot) in (select room_id, slot from crate_slots
                              where room_id = p_room order by random() limit 1);
  perform restock_room(p_room);
end $$;

-- Locks the room and verifies it is the caller's turn.
create function lock_my_turn(p_room uuid) returns room_players
language plpgsql as $$
declare r rooms; me room_players;
begin
  select * into r from rooms where id = p_room for update;
  if not found or r.status <> 'active' then raise exception 'room not active'; end if;
  select * into me from room_players where room_id = p_room and player_id = auth.uid();
  if not found then raise exception 'not in room'; end if;
  if me.seat <> r.current_seat then raise exception 'not your turn'; end if;
  return me;
end $$;

-- ---------- RPCs (the only write path for clients) ----------
-- Room creation is not an RPC: the Go backend inserts the rooms row (service role),
-- then the host calls join_room() like everyone else.

create function join_room(p_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare r rooms; n int;
begin
  select * into r from rooms where code = p_code for update;
  if not found then raise exception 'no such room'; end if;
  if r.status <> 'lobby' then raise exception 'game already started'; end if;
  select count(*) into n from room_players where room_id = r.id;
  if n >= r.max_players then raise exception 'room full'; end if;
  insert into room_players (room_id, player_id, seat)
  values (r.id, auth.uid(), n)
  on conflict do nothing;
  insert into player_wallets (room_id, player_id, cash)
  values (r.id, auth.uid(), r.starting_cash)
  on conflict do nothing;
  perform log_action(r.id, auth.uid(), 'join', '{}');
  return r.id;
end $$;

create function start_room(p_room uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; n int;
begin
  select * into r from rooms where id = p_room for update;
  if r.host_id <> auth.uid() then raise exception 'host only'; end if;
  if r.status <> 'lobby' then raise exception 'already started'; end if;
  select count(*) into n from room_players where room_id = p_room;
  if n < 2 then raise exception 'need at least 2 players'; end if;
  update rooms set status = 'active', turn_no = 0, current_seat = 0,
         turn_deadline = now() + interval '60 seconds' where id = p_room;
  perform restock_room(p_room);
  insert into room_goals (room_id, goal_id)
  select p_room, id from goals order by random() limit 3;
  perform log_action(p_room, auth.uid(), 'start', '{}');
end $$;

create function buy_record(p_room uuid, p_slot int) returns void
language plpgsql security definer set search_path = public as $$
declare me room_players; s crate_slots; r rooms; v_cash int;
begin
  me := lock_my_turn(p_room);
  select * into s from crate_slots where room_id = p_room and slot = p_slot for update;
  if not found then raise exception 'empty slot'; end if;
  select cash into v_cash from player_wallets
   where room_id = p_room and player_id = auth.uid() for update;
  if v_cash < s.price then raise exception 'insufficient cash'; end if;
  select * into r from rooms where id = p_room;

  update player_wallets set cash = cash - s.price
   where room_id = p_room and player_id = auth.uid();
  insert into inventory (room_id, player_id, pressing_id, condition, paid, acquired_turn)
  values (p_room, auth.uid(), s.pressing_id, s.condition, s.price, r.turn_no);
  delete from crate_slots where room_id = p_room and slot = p_slot;

  -- Public payload: which pressing, no price, no condition.
  perform log_action(p_room, auth.uid(), 'buy',
    jsonb_build_object('pressing_id', s.pressing_id));
  perform check_goals(p_room, auth.uid(), r.turn_no);
  perform advance_turn(p_room);
end $$;

create function pass_turn(p_room uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform lock_my_turn(p_room);
  perform log_action(p_room, auth.uid(), 'pass', '{}');
  perform advance_turn(p_room);
end $$;

-- Any member can call this; if the current turn's deadline has passed, it skips it.
create function tick_room(p_room uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where id = p_room for update;
  if not found or r.status <> 'active' or r.turn_deadline > now() then return; end if;
  if not exists (select 1 from room_players where room_id = p_room and player_id = auth.uid())
    then raise exception 'not in room'; end if;
  perform log_action(p_room, null, 'timeout', jsonb_build_object('seat', r.current_seat));
  perform advance_turn(p_room);
end $$;

-- ---------- scoring ----------
create function is_member(p_room uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from room_players where room_id = p_room and player_id = auth.uid())
$$;

-- Public goal progress: have/need per player per goal (reveals genre/artist counts by design).
create function goal_progress(p_room uuid)
returns table (player_id uuid, goal_id uuid, have int, need int)
language sql stable security definer set search_path = public as $$
  select rp.player_id, g.id,
         (count(i.id) filter (where
            (g.rule->>'type' = 'genre_count'  and rec.genre  = g.rule->>'genre')
         or (g.rule->>'type' = 'artist_count' and rec.artist = g.rule->>'artist')))::int,
         (g.rule->>'n')::int
  from room_goals rg
  join goals g          on g.id = rg.goal_id
  join room_players rp  on rp.room_id = rg.room_id
  left join inventory i on i.room_id = rp.room_id and i.player_id = rp.player_id
  left join pressings pr  on pr.id  = i.pressing_id
  left join records   rec on rec.id = pr.record_id
  where rg.room_id = p_room and is_member(p_room)
  group by rp.player_id, g.id, g.rule
$$;

-- Net worth is revealed only once the game is finished.
create function final_standings(p_room uuid)
returns table (player_id uuid, display_name text, cash int, collection_value int, net_worth int)
language sql stable security definer set search_path = public as $$
  select w.player_id, p.display_name, w.cash,
         coalesce(sum(item_value(i.pressing_id, i.condition)), 0)::int,
         (w.cash + coalesce(sum(item_value(i.pressing_id, i.condition)), 0))::int
  from player_wallets w
  join rooms r   on r.id = w.room_id and r.status = 'finished'
  join players p on p.id = w.player_id
  left join inventory i on i.room_id = w.room_id and i.player_id = w.player_id
  where w.room_id = p_room and is_member(p_room)
  group by w.player_id, p.display_name, w.cash
  order by 5 desc
$$;

-- ---------- security ----------
alter table players      enable row level security;
alter table records      enable row level security;
alter table pressings    enable row level security;
alter table goals        enable row level security;
alter table rooms        enable row level security;
alter table room_players enable row level security;
alter table crate_slots  enable row level security;
alter table inventory    enable row level security;
alter table player_wallets enable row level security;
alter table room_goals   enable row level security;
alter table actions      enable row level security;

-- Table privileges (plain Postgres has no Supabase default grants). RLS then narrows rows.
grant usage on schema public to anon, authenticated;
grant select on records, pressings, goals to anon, authenticated;
grant select on players, rooms, room_players, player_wallets, crate_slots,
                inventory, room_goals, actions to authenticated;
grant update (display_name) on players to authenticated;
-- The Go service bypasses RLS (role attribute) and needs only these:
grant select, insert, delete on rooms to game_backend;
grant select on room_players, actions to game_backend;

create policy read_catalog   on records   for select using (true);
create policy read_pressings on pressings for select using (true);
create policy read_goals     on goals     for select using (true);
create policy read_players   on players   for select using (true);
create policy own_player     on players   for update using (id = auth.uid());

-- Public to room members:
create policy read_room      on rooms        for select using (is_member(id) or status = 'lobby');
create policy read_seats     on room_players for select using (is_member(room_id));
create policy read_crate     on crate_slots  for select using (is_member(room_id));
create policy read_rgoals    on room_goals   for select using (is_member(room_id));
create policy read_actions   on actions      for select using (is_member(room_id));
-- Private: your own rows only.
create policy read_own_inventory on inventory       for select using (player_id = auth.uid());
create policy read_own_wallet    on player_wallets  for select using (player_id = auth.uid());

-- No insert/update/delete policies on game tables = clients cannot write them.
revoke insert, update, delete on rooms, room_players, player_wallets, crate_slots,
                                  inventory, room_goals, actions from anon, authenticated;

-- Internal helpers are not callable by clients.
revoke execute on function log_action, restock_room, advance_turn, lock_my_turn, item_value, check_goals
  from public, anon, authenticated;
revoke execute on function join_room, start_room, buy_record, pass_turn, tick_room,
                           goal_progress, final_standings, is_member, handle_new_user
  from public, anon;
grant execute on function join_room, start_room, buy_record, pass_turn, tick_room,
                          goal_progress, final_standings, is_member to authenticated;

-- ---------- cleanup ----------
-- No Supabase Realtime. Supabase is used for auth (GoTrue) and the PostgREST RPC layer only.
-- v1 clients poll: select * from actions where room_id = X and seq > last_seen.

-- Inactive rooms are deleted by the Go backend's reaper (cascades to everything).

-- Tell a running PostgREST to reload its schema cache (it may have started before this ran).
notify pgrst, 'reload schema';

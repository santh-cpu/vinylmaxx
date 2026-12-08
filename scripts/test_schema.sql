-- Scenario test. Run as superuser against a DB that already has roles, auth stub, schema and seed.
-- Each check raises an exception on failure; the script stops at the first one (ON_ERROR_STOP).
\set ON_ERROR_STOP on
\set A '11111111-1111-1111-1111-111111111111'
\set B '22222222-2222-2222-2222-222222222222'
\set C '33333333-3333-3333-3333-333333333333'
\set ROOM '99999999-9999-9999-9999-999999999999'

-- users (the signup trigger must create players rows)
insert into auth.users (id, email, raw_user_meta_data) values
  (:'A', 'alice@example.com', '{"display_name":"Alice"}'),
  (:'B', 'bob@example.com',   '{}'),
  (:'C', 'carol@example.com', '{}');
do $$ begin
  assert (select count(*) from players) = 3, 'signup trigger should create 3 players';
end $$;
do $$ begin
  assert (select display_name from players where id = '22222222-2222-2222-2222-222222222222') = 'bob',
         'display name falls back to email prefix';
end $$;

-- Go backend (bypassrls role) creates the room: 2 rounds x 2 players = 4 turns
set role game_backend;
insert into rooms (id, code, host_id, max_rounds) values (:'ROOM', 'TEST1', :'A', 2);
reset role;

-- clients cannot create or edit rooms/inventory directly
set role authenticated;
select set_config('request.jwt.claims', json_build_object('sub', :'A')::text, false);
do $$ begin
  begin insert into rooms (code, host_id) values ('HACK1', '11111111-1111-1111-1111-111111111111');
        raise exception 'client inserted a room'; exception when insufficient_privilege then null; end;
  begin update player_wallets set cash = 999999;
        raise exception 'client updated wallet'; exception when insufficient_privilege then null; end;
  begin perform restock_room('99999999-9999-9999-9999-999999999999');
        raise exception 'client called internal fn'; exception when insufficient_privilege then null; end;
end $$;

-- join + start
select join_room('TEST1');
select set_config('request.jwt.claims', json_build_object('sub', :'B')::text, false);
select join_room('TEST1');
do $$ begin
  begin perform start_room('99999999-9999-9999-9999-999999999999');
        raise exception 'non-host started room'; exception when raise_exception then
          if sqlerrm <> 'host only' then raise; end if; end;
end $$;
select set_config('request.jwt.claims', json_build_object('sub', :'A')::text, false);
select start_room(:'ROOM');

-- shop is visible, 6 slots
do $$ begin
  assert (select count(*) from crate_slots) = 6, 'shop should have 6 slots';
end $$;

-- B cannot act on A's turn
select set_config('request.jwt.claims', json_build_object('sub', :'B')::text, false);
do $$ begin
  begin perform pass_turn('99999999-9999-9999-9999-999999999999');
        raise exception 'out of turn pass allowed'; exception when raise_exception then
          if sqlerrm <> 'not your turn' then raise; end if; end;
end $$;

-- A buys the cheapest slot (turn 0)
select set_config('request.jwt.claims', json_build_object('sub', :'A')::text, false);
select buy_record(:'ROOM', (select slot from crate_slots order by price limit 1));
do $$ begin
  assert (select count(*) from inventory) = 1, 'A sees own 1 record';
  assert (select cash from player_wallets) < 1000, 'A cash decreased';
  assert (select count(*) from player_wallets) = 1, 'A sees only own wallet';
end $$;

-- B's turn: B sees NO inventory of A's, only own (empty) wallet
select set_config('request.jwt.claims', json_build_object('sub', :'B')::text, false);
do $$ begin
  assert (select count(*) from inventory) = 0, 'B must not see A inventory';
  assert (select count(*) from player_wallets) = 1, 'B sees only own wallet';
  assert (select cash from player_wallets) = 1000, 'B wallet untouched';
  assert (select count(*) from actions where type = 'buy') = 1, 'buy is in public log';
  assert not exists (select 1 from actions where payload ? 'price' or payload ? 'condition' or payload ? 'cash'),
         'public log leaks private fields';
  assert (select payload ? 'pressing_id' from actions where type = 'buy'), 'buy log names the pressing';
  assert (select count(*) from final_standings('99999999-9999-9999-9999-999999999999')) = 0,
         'net worth hidden while active';
  assert (select count(*) from goal_progress('99999999-9999-9999-9999-999999999999')) = 6,
         'goal progress: 3 goals x 2 players';
end $$;

-- outsider C sees nothing of the room and cannot act in it
select set_config('request.jwt.claims', json_build_object('sub', :'C')::text, false);
do $$ begin
  assert (select count(*) from actions) = 0, 'outsider sees no actions';
  assert (select count(*) from crate_slots) = 0, 'outsider sees no shop';
  assert (select count(*) from goal_progress('99999999-9999-9999-9999-999999999999')) = 0,
         'outsider gets no goal progress';
  begin perform pass_turn('99999999-9999-9999-9999-999999999999');
        raise exception 'outsider acted'; exception when raise_exception then
          if sqlerrm <> 'not in room' then raise; end if; end;
end $$;

-- B passes (turn 1), A passes (turn 2), B passes (turn 3) -> game over after 4 turns
select set_config('request.jwt.claims', json_build_object('sub', :'B')::text, false);
select pass_turn(:'ROOM');
select set_config('request.jwt.claims', json_build_object('sub', :'A')::text, false);
select pass_turn(:'ROOM');
select set_config('request.jwt.claims', json_build_object('sub', :'B')::text, false);
select pass_turn(:'ROOM');

do $$ begin
  assert (select status from rooms) = 'finished', 'room should be finished';
  assert (select count(*) from final_standings('99999999-9999-9999-9999-999999999999')) = 2,
         'final standings revealed at end';
  assert (select count(*) from actions where type = 'game_over') = 1, 'game_over logged';
  begin perform pass_turn('99999999-9999-9999-9999-999999999999');
        raise exception 'acted after game over'; exception when raise_exception then
          if sqlerrm <> 'room not active' then raise; end if; end;
end $$;

-- gap-free sequence numbers
reset role;
do $$ begin
  assert (select max(seq) from actions) = (select count(*) from actions), 'action seq has gaps';
  assert (select action_seq from rooms) = (select max(seq) from actions), 'rooms.action_seq matches';
end $$;

-- reaper query (what the Go service runs) cascades everything
update rooms set last_activity_at = now() - interval '3 hours';
delete from rooms where last_activity_at < now() - interval '2 hours';
do $$ begin
  assert (select count(*) from actions) = 0 and (select count(*) from inventory) = 0
     and (select count(*) from player_wallets) = 0 and (select count(*) from crate_slots) = 0,
         'cascade delete incomplete';
end $$;

select 'ALL SCHEMA CHECKS PASSED' as result;

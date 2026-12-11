-- Hand test of the tick rules with made-up actions. No model involved.
-- Runs in one transaction and rolls back, so it is safe on a live board.
--   docker exec -i supabase_db_gridwars psql -U postgres -v ON_ERROR_STOP=1 < supabase/tests/rules_test.sql

begin;

delete from bots;
update squares set owner = null;
update world set tick = 100, busy_until = null, tick_started_at = null,
  tunables = tunables || '{"death_blocked": 8}';

insert into bots (name, emoji, color, aggression, persuasion, honesty, sneakiness, alive, x, y, spawned_tick)
values
  ('Ann', 'A', '#111111', 5, 5, 5, 5, true, 5, 5, 0),
  ('Bob', 'B', '#222222', 5, 5, 5, 5, true, 7, 5, 0),
  ('Cat', 'C', '#333333', 5, 5, 5, 5, true, 10, 10, 0),
  ('Dan', 'D', '#444444', 5, 5, 5, 5, true, 11, 10, 0),
  ('Eve', 'E', '#555555', 5, 5, 5, 5, true, 15, 15, 0),
  ('Fay', 'F', '#666666', 5, 5, 5, 5, true, 20, 20, 0);

create function pg_temp.id(p_name text) returns uuid language sql as
  $$ select id from public.bots where name = p_name $$;
create function pg_temp.act(p_name text, p_action text, p_extra jsonb default '{}') returns jsonb language sql as
  $$ select jsonb_build_object('bot_id', pg_temp.id(p_name), 'action', p_action) || p_extra $$;
create function pg_temp.step(p_actions jsonb) returns jsonb language plpgsql as $$
declare v jsonb; r jsonb;
begin
  v := public.tick_begin(true);
  assert v ? 'bots', 'tick_begin did not start: ' || v::text;
  r := public.tick_resolve((v ->> 'tick')::int, p_actions);
  assert (r ->> 'ok')::boolean, 'resolve failed: ' || r::text;
  return r;
end $$;

-- 1. Move conflict, and moving into a square another bot is leaving.
do $$
begin
  perform pg_temp.step(jsonb_build_array(
    pg_temp.act('Ann', 'move', '{"direction":"e"}'),
    pg_temp.act('Bob', 'move', '{"direction":"w"}'),
    pg_temp.act('Cat', 'move', '{"direction":"e"}'),
    pg_temp.act('Dan', 'move', '{"direction":"e"}'),
    pg_temp.act('Fay', 'move', '{"direction":"up"}')));
  assert (select (x, y) = (5, 5) from bots where name = 'Ann'), 'Ann should stay';
  assert (select (x, y) = (7, 5) from bots where name = 'Bob'), 'Bob should stay';
  assert (select last_result like '%same square%' from bots where name = 'Ann'), 'Ann refusal reason';
  assert (select (x, y) = (10, 10) from bots where name = 'Cat'), 'Cat cannot enter a square Dan is leaving';
  assert (select (x, y) = (12, 10) from bots where name = 'Dan'), 'Dan should move';
  assert (select last_result like '%needs a direction%' from bots where name = 'Fay'), 'bad direction refused';
  raise notice 'ok 1: move conflict';
end $$;

-- 2. Two-step takeover.
do $$
begin
  update squares set owner = pg_temp.id('Ann') where (x, y) = (7, 5);
  perform pg_temp.step(jsonb_build_array(pg_temp.act('Bob', 'claim'), pg_temp.act('Ann', 'claim')));
  assert (select owner is null from squares where (x, y) = (7, 5)), 'first claim clears the flag';
  assert (select owner = pg_temp.id('Ann') from squares where (x, y) = (5, 5)), 'Ann claims neutral';
  perform pg_temp.step(jsonb_build_array(pg_temp.act('Bob', 'claim')));
  assert (select owner = pg_temp.id('Bob') from squares where (x, y) = (7, 5)), 'second claim takes it';
  assert (select squares = 1 and peak_squares = 1 from bots where name = 'Bob'), 'Bob score';
  raise notice 'ok 2: two-step takeover';
end $$;

-- 3. Truce: offer, accept, then the truce blocks a claim. Whisper range too.
do $$
declare r jsonb;
begin
  perform pg_temp.step(jsonb_build_array(
    pg_temp.act('Cat', 'propose_truce', '{"target":"dan","say":{"mode":"whisper","to":"Dan","text":"peace?"}}'),
    pg_temp.act('Ann', 'propose_truce', '{"target":"Dan","say":{"mode":"whisper","to":"Dan","text":"too far"}}'),
    pg_temp.act('Dan', 'accept_truce', '{"target":"Cat"}')));
  assert (select count(*) = 1 from offers), 'only the in-range offer stands';
  assert (select count(*) = 0 from truces), 'an offer cannot be accepted in the tick it was made';
  assert (select heard_by = array[pg_temp.id('Dan')] from messages where body = 'peace?'), 'whisper heard by Dan only';
  assert (select count(*) = 0 from messages where body = 'too far'), 'out of range whisper dropped';
  perform pg_temp.step(jsonb_build_array(pg_temp.act('Dan', 'accept_truce', '{"target":"Cat"}')));
  assert (select count(*) = 1 from truces), 'truce formed';
  update squares set owner = pg_temp.id('Cat') where (x, y) = (12, 10);
  r := pg_temp.step(jsonb_build_array(pg_temp.act('Dan', 'claim')));
  assert (select owner = pg_temp.id('Cat') from squares where (x, y) = (12, 10)), 'truce protects the square';
  assert (select last_result like '%truce with Cat protects%' from bots where name = 'Dan'), 'refusal reason';
  raise notice 'ok 3: truce blocks a claim';
end $$;

-- 4. Kill: Eve boxed in by Ann (6 flags) and Bob (2). Fay boxed in by her truce
--    partner survives. A spawn-protected bot survives.
do $$
declare r jsonb;
begin
  update squares set owner = pg_temp.id('Ann')
  where abs(x - 15) <= 1 and abs(y - 15) <= 1 and not (x = 15 and y = 15);
  update squares set owner = pg_temp.id('Bob') where (x, y) in ((14, 14), (16, 16));
  update squares set owner = pg_temp.id('Eve') where (x, y) in ((15, 15), (2, 2));
  -- Fay in a corner-ish spot ringed by Ann, with a truce.
  update squares set owner = pg_temp.id('Ann')
  where abs(x - 20) <= 1 and abs(y - 20) <= 1 and not (x = 20 and y = 20);
  insert into truces (a, b, start_tick, end_tick)
  values (least(pg_temp.id('Ann'), pg_temp.id('Fay')), greatest(pg_temp.id('Ann'), pg_temp.id('Fay')), 0, 100000);
  -- Cat ringed by Bob but freshly spawned.
  update squares set owner = pg_temp.id('Bob')
  where abs(x - 10) <= 1 and abs(y - 10) <= 1 and not (x = 10 and y = 10);
  update bots set spawned_tick = (select tick from world) where name = 'Cat';

  r := pg_temp.step('[]'::jsonb);
  assert (select not alive and deaths = 1 and x is null from bots where name = 'Eve'), 'Eve dies';
  assert (select count(*) = 0 from squares where owner = pg_temp.id('Eve')), 'Eve loses all squares';
  assert (select kills = 1 from bots where name = 'Ann'), 'Ann gets the kill';
  assert (select kills = 0 from bots where name = 'Bob'), 'Bob gets no credit';
  assert (select alive from bots where name = 'Fay'), 'truce partner flags do not block';
  assert (select alive from bots where name = 'Cat'), 'spawn protection holds';
  assert jsonb_array_length(r -> 'deaths') = 1, 'one death reported';
  assert (r -> 'deaths' -> 0 ->> 'squares_lost')::int = 2, 'squares lost reported';
  raise notice 'ok 4: kill, truce immunity, spawn protection: %', r -> 'deaths';
end $$;

-- 5. Respawn after respawn_ticks, inside the margin, and Cat dies once
--    protection runs out.
do $$
declare i int; v_respawn int;
begin
  select respawn_tick into v_respawn from bots where name = 'Eve';
  assert v_respawn = (select tick + 10 from world), 'respawn scheduled 10 ticks out';
  for i in 1..9 loop perform pg_temp.step('[]'::jsonb); end loop;
  assert (select not alive from bots where name = 'Eve'), 'still dead one tick early';
  assert (select not alive from bots where name = 'Cat'), 'Cat died when protection ended';
  perform pg_temp.step('[]'::jsonb);
  assert (select alive and x between 2 and 22 and y between 2 and 22 from bots where name = 'Eve'),
    'Eve respawned inside the margin';
  raise notice 'ok 5: respawn';
end $$;

-- 6. The lock: a second begin while a tick is open is skipped, and a stale
--    resolve is rejected.
do $$
declare v jsonb;
begin
  v := public.tick_begin(true);
  assert (public.tick_begin(true) ->> 'reason') = 'busy', 'overlapping tick skipped';
  assert (public.tick_resolve((v ->> 'tick')::int - 1, '[]') ->> 'ok')::boolean = false, 'stale resolve rejected';
  assert (public.tick_resolve((v ->> 'tick')::int, '[]') ->> 'ok')::boolean, 'resolve ok';
  assert (public.tick_begin() ->> 'reason') = 'not_due', 'not due yet without force';
  raise notice 'ok 6: tick lock';
end $$;

-- 7. The kill threshold is a tunable: at 6, six enemy flags are enough.
do $$
declare r jsonb;
begin
  update world set tunables = tunables || '{"death_blocked": 6}';
  update squares set owner = null;
  update bots set alive = true, x = 12, y = 12, spawned_tick = 0 where name = 'Dan';
  update squares set owner = pg_temp.id('Ann')
  where abs(x - 12) <= 1 and abs(y - 12) <= 1 and not (x = 12 and y = 12) and y <= 12;
  r := pg_temp.step('[]'::jsonb);
  assert (select alive from bots where name = 'Dan'), 'five blocked neighbours is survivable';
  update squares set owner = pg_temp.id('Ann') where (x, y) = (11, 13);
  r := pg_temp.step('[]'::jsonb);
  assert (select not alive from bots where name = 'Dan'), 'six blocked neighbours kills at threshold 6';
  raise notice 'ok 7: kill threshold tunable';
end $$;

-- 8. Reset wipes the board and scores and keeps the bots.
do $$
declare r jsonb;
begin
  r := public.gw_reset(false);
  assert (select tick = 0 from world), 'tick back to 0';
  assert (select count(*) = 0 from squares where owner is not null), 'board wiped';
  assert (select count(*) = 6 and bool_and(not alive and kills = 0 and deaths = 0) from bots), 'bots kept, scores zeroed';
  r := public.gw_remove_bot('ann');
  assert (r ->> 'removed')::boolean and (select count(*) = 5 from bots), 'bot removed';
  raise notice 'ok 8: reset and remove';
end $$;

-- 9. The number of house bots is a tunable: extra ones are benched and hidden.
do $$
declare r jsonb;
begin
  insert into bots (is_house, name, emoji, color, aggression, persuasion, honesty, sneakiness, alive, respawn_tick)
  values (true, 'House One', '1', '#aaaaaa', 5, 5, 5, 5, false, 1),
         (true, 'House Two', '2', '#bbbbbb', 5, 5, 5, 5, false, 1),
         (true, 'House Three', '3', '#cccccc', 5, 5, 5, 5, false, 1);
  update world set tunables = tunables || '{"house_bots": 1}';
  r := pg_temp.step('[]'::jsonb);
  assert (select alive and not benched from bots where name = 'House One'), 'first house bot plays';
  assert (select count(*) = 2 from bots where is_house and benched and not alive), 'the rest are benched';
  assert (select count(*) = 1 from jsonb_array_elements(public.get_world() -> 'bots') b where (b ->> 'house')::boolean),
    'benched bots are hidden from the page';
  update world set tunables = tunables || '{"house_bots": 3}';
  r := pg_temp.step('[]'::jsonb);
  assert (select count(*) = 3 from bots where is_house and alive and not benched), 'raising the number brings them back';
  raise notice 'ok 9: house bot count tunable';
end $$;

select 1 as done;

rollback;

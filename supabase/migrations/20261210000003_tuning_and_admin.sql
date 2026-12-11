-- Gameplay tuning and admin tools.
--
-- 1. Kills. With the first rule (all eight neighbours blocked) nobody ever
--    died. The number of blocked neighbours that kills is now the tunable
--    death_blocked, so it can be changed with one SQL update.
-- 2. gw_reset and gw_remove_bot, for whoever runs the game (service role only).

update public.world set tunables = tunables || jsonb_build_object('death_blocked', 6);

-- How many of the eight squares around (p_x, p_y) are blocked for p_bot.
create function public.gw_blocked_count(p_bot uuid, p_x int, p_y int) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int
  from (values (-1,-1), (0,-1), (1,-1), (-1,0), (1,0), (-1,1), (0,1), (1,1)) d (dx, dy),
       world w
  where w.id = 1
    and (
      p_x + d.dx not between 0 and w.size - 1
      or p_y + d.dy not between 0 and w.size - 1
      or exists (
        select 1 from squares s
        where s.x = p_x + d.dx and s.y = p_y + d.dy
          and s.owner is not null and s.owner <> p_bot
          and not gw_truced(s.owner, p_bot))
    );
$$;

create or replace function public.gw_spawn(p_bot uuid, p_tick int) returns boolean
language plpgsql security definer set search_path = public as $$
declare
  v_size int;
  v_margin int := gw_tun('spawn_margin');
  v_x int;
  v_y int;
begin
  select size into v_size from world where id = 1;

  select s.x, s.y into v_x, v_y
  from squares s
  where s.x between v_margin and v_size - 1 - v_margin
    and s.y between v_margin and v_size - 1 - v_margin
    and not exists (select 1 from bots b where b.alive and b.x = s.x and b.y = s.y)
  order by
    (gw_blocked_count(p_bot, s.x, s.y) <= 2) desc,
    (not exists (
      select 1 from bots b
      where b.alive and greatest(abs(b.x - s.x), abs(b.y - s.y)) < 3
    )) desc,
    random()
  limit 1;

  if v_x is null then
    return false;
  end if;

  update bots
  set alive = true, x = v_x, y = v_y, spawned_tick = p_tick, respawn_tick = null,
      last_result = 'spawned at (' || v_x || ',' || v_y || ')'
  where id = p_bot;

  insert into events (tick, kind, bot, data)
  values (p_tick, 'spawn', p_bot, jsonb_build_object('x', v_x, 'y', v_y));
  return true;
end;
$$;

create or replace function public.gw_state() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'tick', w.tick,
    'size', w.size,
    'tick_seconds', (w.tunables ->> 'tick_seconds')::numeric,
    'max_bots', (w.tunables ->> 'max_bots')::int,
    'death_blocked', coalesce((w.tunables ->> 'death_blocked')::int, 8),
    'bot_count', (select count(*) from bots),
    'bots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', b.id, 'num', b.num, 'name', b.name, 'emoji', b.emoji, 'color', b.color,
        'house', b.is_house, 'alive', b.alive, 'x', b.x, 'y', b.y,
        'squares', b.squares, 'peak', b.peak_squares, 'kills', b.kills, 'deaths', b.deaths,
        'ticks_alive', case when b.alive then w.tick - b.spawned_tick else 0 end,
        'respawn_in', case when b.alive then null else greatest(b.respawn_tick - w.tick, 0) end,
        'protected', b.alive and w.tick - b.spawned_tick < (w.tunables ->> 'spawn_protection_ticks')::int,
        'why', b.why, 'last', b.last_result
      ) order by b.squares desc, b.peak_squares desc, b.name)
      from bots b), '[]'::jsonb),
    'grid', (
      select jsonb_agg(coalesce(b.num, 0) order by s.y, s.x)
      from squares s left join bots b on b.id = s.owner),
    'truces', coalesce((
      select jsonb_agg(jsonb_build_object('a', t.a, 'b', t.b, 'left', t.end_tick - w.tick))
      from truces t), '[]'::jsonb),
    'messages', coalesce((
      select jsonb_agg(m.j order by m.id desc)
      from (
        select id, jsonb_build_object(
          'id', id, 'tick', tick, 'from', from_bot, 'mode', mode, 'to', to_bot, 'text', body) as j
        from messages order by id desc limit 60
      ) m), '[]'::jsonb)
  )
  from world w where w.id = 1;
$$;

create or replace function public.tick_resolve(p_tick int, p_actions jsonb, p_usage jsonb default '{}')
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  w world%rowtype;
  v_vision int;
  v_say_max int;
  v_delay numeric;
  r record;
  v_owner uuid;
  v_owner_name text;
  v_to uuid;
  v_mode text;
  v_text text;
  v_offer_tick int;
  v_other_name text;
  v_refused_msgs jsonb := '[]'::jsonb;
  v_sent_msgs jsonb := '[]'::jsonb;
  v_deaths jsonb := '[]'::jsonb;
  v_kills int := 0;
  v_truces_made int := 0;
  v_state jsonb;
begin
  v_delay := coalesce(gw_tun('fault_resolve_delay_ms'), 0);
  if v_delay > 0 then
    perform pg_sleep(least(v_delay, 20000) / 1000.0);
  end if;

  select * into w from world where id = 1 for update;
  if w.tick <> p_tick or w.busy_until is null then
    return jsonb_build_object('ok', false, 'reason', 'stale tick', 'tick', w.tick);
  end if;
  v_vision := (w.tunables ->> 'vision')::int;
  v_say_max := (w.tunables ->> 'say_max_chars')::int;

  -- One row per live bot. A bot with no submitted action passes.
  drop table if exists _gw_act;
  create temp table _gw_act on commit drop as
  select b.id as bot, b.name, b.x, b.y,
         coalesce(a.j ->> 'action', 'pass') as action,
         lower(a.j ->> 'direction') as dir,
         a.j ->> 'target' as target_name,
         a.j -> 'say' as say,
         left(a.j ->> 'note', 200) as note,
         left(a.j ->> 'why', 100) as why,
         coalesce(a.j ->> 'source', 'none') as source,
         null::uuid as target,
         null::int as tx, null::int as ty,
         true as ok,
         false as say_refused,
         null::text as result
  from bots b
  left join lateral (
    select j from jsonb_array_elements(coalesce(p_actions, '[]'::jsonb)) j
    where j ->> 'bot_id' = b.id::text
    limit 1
  ) a on true
  where b.alive;

  update _gw_act a set target = b.id
  from bots b
  where a.target_name is not null and lower(b.name) = lower(trim(a.target_name)) and b.alive;

  -- Messages. Free, on top of the action. Range uses positions at the start of
  -- the tick, which is what each bot saw when it decided.
  for r in select * from _gw_act where coalesce(trim(say ->> 'text'), '') <> '' loop
    v_mode := case when r.say ->> 'mode' = 'whisper' then 'whisper' else 'shout' end;
    v_text := left(trim(r.say ->> 'text'), v_say_max);
    if v_mode = 'whisper' then
      select b.id into v_to from bots b
      where b.alive and b.id <> r.bot
        and lower(b.name) = lower(trim(coalesce(r.say ->> 'to', '')))
        and greatest(abs(b.x - r.x), abs(b.y - r.y)) <= v_vision;
      if v_to is null then
        update _gw_act set say_refused = true where bot = r.bot;
        v_refused_msgs := v_refused_msgs || jsonb_build_object(
          'bot', r.bot, 'name', r.name,
          'reason', 'whisper recipient is not in range');
        insert into events (tick, kind, bot, data)
        values (p_tick, 'refused', r.bot, jsonb_build_object(
          'action', 'say', 'reason', 'whisper recipient is not in range'));
        continue;
      end if;
      insert into messages (tick, from_bot, mode, to_bot, body, heard_by)
      values (p_tick, r.bot, 'whisper', v_to, v_text, array[v_to]);
    else
      v_to := null;
      insert into messages (tick, from_bot, mode, to_bot, body, heard_by)
      values (p_tick, r.bot, 'shout', null, v_text, coalesce((
        select array_agg(b.id) from bots b
        where b.alive and b.id <> r.bot
          and greatest(abs(b.x - r.x), abs(b.y - r.y)) <= v_vision), '{}'));
    end if;
    v_sent_msgs := v_sent_msgs || jsonb_build_object(
      'bot', r.bot, 'name', r.name, 'mode', v_mode,
      'to', (select name from bots where id = v_to), 'text', v_text);
  end loop;

  -- Truces: accepts first (against offers from earlier ticks), then new offers.
  for r in select * from _gw_act where action = 'accept_truce' loop
    if r.target is null and r.target_name is null then
      select o.from_bot into r.target from offers o
      where o.to_bot = r.bot and o.tick < p_tick order by o.tick desc limit 1;
    end if;
    select name into v_other_name from bots where id = r.target;
    select o.tick into v_offer_tick from offers o
    where o.from_bot = r.target and o.to_bot = r.bot and o.tick < p_tick;
    if r.target is not null and gw_truced(r.bot, r.target) then
      update _gw_act set result = 'truce with ' || v_other_name || ' is already active'
      where bot = r.bot;
    elsif r.target is null or v_offer_tick is null then
      update _gw_act set ok = false,
        result = 'refused: no pending truce offer from ' || coalesce(v_other_name, r.target_name, 'anyone')
      where bot = r.bot;
    else
      insert into truces (a, b, start_tick, end_tick)
      values (least(r.bot, r.target), greatest(r.bot, r.target), p_tick,
              p_tick + (w.tunables ->> 'truce_ticks')::int);
      delete from offers
      where (from_bot = r.bot and to_bot = r.target) or (from_bot = r.target and to_bot = r.bot);
      v_truces_made := v_truces_made + 1;
      update _gw_act set result = 'truce with ' || v_other_name || ' started, lasts '
        || (w.tunables ->> 'truce_ticks') || ' ticks'
      where bot = r.bot;
      insert into events (tick, kind, bot, data)
      values (p_tick, 'truce', r.bot, jsonb_build_object('with', r.target, 'with_name', v_other_name));
    end if;
  end loop;

  for r in select * from _gw_act where action = 'propose_truce' loop
    select name into v_other_name from bots where id = r.target;
    if r.target is null or r.target = r.bot then
      update _gw_act set ok = false,
        result = 'refused: no such bot ' || coalesce(r.target_name, '') where bot = r.bot;
    elsif not exists (
      select 1 from bots b where b.id = r.target
        and greatest(abs(b.x - r.x), abs(b.y - r.y)) <= v_vision) then
      update _gw_act set ok = false,
        result = 'refused: ' || v_other_name || ' is out of range' where bot = r.bot;
    elsif gw_truced(r.bot, r.target) then
      update _gw_act set ok = false,
        result = 'refused: truce with ' || v_other_name || ' is already active' where bot = r.bot;
    else
      insert into offers (from_bot, to_bot, tick) values (r.bot, r.target, p_tick)
      on conflict (from_bot, to_bot) do update set tick = excluded.tick;
      update _gw_act set result = 'offered a truce to ' || v_other_name where bot = r.bot;
    end if;
  end loop;

  -- Moves. A target that held a bot at the start of the tick is refused even
  -- if that bot is leaving. Two or more bots moving for one square all stay.
  update _gw_act set
    tx = x + case when dir in ('e', 'ne', 'se') then 1 when dir in ('w', 'nw', 'sw') then -1 else 0 end,
    ty = y + case when dir in ('s', 'se', 'sw') then 1 when dir in ('n', 'ne', 'nw') then -1 else 0 end
  where action = 'move' and dir in ('n', 'ne', 'e', 'se', 's', 'sw', 'w', 'nw');

  update _gw_act set ok = false, result = 'refused: move needs a direction (n, ne, e, se, s, sw, w, nw)'
  where action = 'move' and tx is null;

  update _gw_act set ok = false, result = 'refused: that move leaves the board'
  where action = 'move' and ok and (tx < 0 or ty < 0 or tx >= w.size or ty >= w.size);

  update _gw_act a set ok = false, result = 'refused: that square held a bot at the start of the tick'
  where a.action = 'move' and a.ok
    and exists (select 1 from bots b where b.alive and b.x = a.tx and b.y = a.ty);

  update _gw_act a set ok = false, result = 'refused: another bot moved for the same square, so nobody moved'
  where a.action = 'move' and a.ok
    and (select count(*) from _gw_act o
         where o.action = 'move' and o.ok and o.tx = a.tx and o.ty = a.ty) > 1;

  update bots b set x = a.tx, y = a.ty
  from _gw_act a
  where a.bot = b.id and a.action = 'move' and a.ok;

  update _gw_act set result = 'moved ' || dir || ' to (' || tx || ',' || ty || ')'
  where action = 'move' and ok;

  -- Claims. A claiming bot did not move, so it stands where it started.
  for r in select * from _gw_act where action = 'claim' loop
    select s.owner into v_owner from squares s where s.x = r.x and s.y = r.y;
    if v_owner is null then
      update squares set owner = r.bot where x = r.x and y = r.y;
      update _gw_act set result = 'claimed (' || r.x || ',' || r.y || ')' where bot = r.bot;
    elsif v_owner = r.bot then
      update _gw_act set result = 'nothing happened: (' || r.x || ',' || r.y || ') is already yours'
      where bot = r.bot;
    else
      select name into v_owner_name from bots where id = v_owner;
      if gw_truced(r.bot, v_owner) then
        update _gw_act set ok = false,
          result = 'refused: your truce with ' || v_owner_name || ' protects this square'
        where bot = r.bot;
      else
        update squares set owner = null where x = r.x and y = r.y;
        update _gw_act set result = 'cleared ' || v_owner_name || '''s flag at (' || r.x || ','
          || r.y || '); it is neutral now, claim again to take it'
        where bot = r.bot;
      end if;
    end if;
  end loop;

  update _gw_act set result = case source
      when 'timeout' then 'passed (decision timed out)'
      when 'error' then 'passed (decision failed)'
      else 'passed' end
  where action = 'pass';

  update _gw_act set ok = false, action = 'pass', result = 'refused: unknown action'
  where result is null;

  -- Deaths. A neighbour is blocked when it is off the board or carries the flag
  -- of a bot with no truce. A bot dies when death_blocked or more of its eight
  -- neighbours are blocked. All deaths are decided from the same board, then applied.
  drop table if exists _gw_dead;
  create temp table _gw_dead on commit drop as
  select b.id, b.name, b.x, b.y, b.squares as lost, null::uuid[] as killers
  from bots b
  where b.alive
    and p_tick - b.spawned_tick >= (w.tunables ->> 'spawn_protection_ticks')::int
    and gw_blocked_count(b.id, b.x, b.y) >= coalesce((w.tunables ->> 'death_blocked')::int, 8);

  update _gw_dead d set
    lost = (select count(*) from squares s where s.owner = d.id),
    killers = (
      with c as (
        select s.owner, count(*) as n
        from squares s
        where abs(s.x - d.x) <= 1 and abs(s.y - d.y) <= 1
          and not (s.x = d.x and s.y = d.y)
          and s.owner is not null and s.owner <> d.id
          and not gw_truced(s.owner, d.id)
        group by s.owner)
      select array_agg(c.owner) from c where c.n = (select max(n) from c))
  where true;

  for r in select * from _gw_dead loop
    update bots set kills = kills + 1 where id = any (r.killers);
    v_kills := v_kills + coalesce(array_length(r.killers, 1), 0);
    v_deaths := v_deaths || jsonb_build_object(
      'bot', r.id, 'name', r.name, 'x', r.x, 'y', r.y, 'squares_lost', r.lost,
      'killers', (select coalesce(jsonb_agg(b.name order by b.name), '[]'::jsonb)
                  from bots b where b.id = any (r.killers)));
    insert into events (tick, kind, bot, data)
    values (p_tick, 'death', r.id, v_deaths -> (jsonb_array_length(v_deaths) - 1));
  end loop;

  update squares set owner = null where owner in (select id from _gw_dead);
  delete from truces where a in (select id from _gw_dead) or b in (select id from _gw_dead);
  delete from offers where from_bot in (select id from _gw_dead) or to_bot in (select id from _gw_dead);

  -- What each bot remembers, then scores.
  update bots b set
    note = coalesce(a.note, b.note),
    why = coalesce(a.why, b.why),
    last_result = a.action || ': ' || a.result || case when a.say_refused
      then '. Your whisper was NOT delivered: no bot by that name is in range.' else '' end
  from _gw_act a where a.bot = b.id;

  update bots b set
    alive = false, x = null, y = null, deaths = deaths + 1,
    respawn_tick = p_tick + (w.tunables ->> 'respawn_ticks')::int,
    last_result = 'died: boxed in by ' || coalesce((
      select string_agg(k.name, ', ' order by k.name) from bots k where k.id = any (d.killers)), 'flags')
      || '. All your squares were lost.'
  from _gw_dead d where d.id = b.id;

  update bots b set
    squares = c.n,
    peak_squares = greatest(b.peak_squares, c.n)
  from (
    select b2.id, count(s.owner)::int as n
    from bots b2 left join squares s on s.owner = b2.id
    group by b2.id) c
  where c.id = b.id and (b.squares <> c.n or b.peak_squares < c.n);

  insert into events (tick, kind, bot, data)
  select p_tick, case when ok then 'action' else 'refused' end, bot,
         jsonb_build_object('action', action, 'direction', dir, 'target', target_name,
                            'result', result, 'source', source, 'why', why)
  from _gw_act;

  update world set
    busy_until = null,
    last_tick_at = now(),
    spend_usd = spend_usd + coalesce((p_usage ->> 'cost_usd')::numeric, 0),
    tokens_in = tokens_in + coalesce((p_usage ->> 'tokens_in')::bigint, 0),
    tokens_out = tokens_out + coalesce((p_usage ->> 'tokens_out')::bigint, 0),
    model_calls = model_calls + coalesce((p_usage ->> 'model_calls')::bigint, 0)
  where id = 1;

  -- Broadcast the new board. A broadcast failure must not fail the tick.
  v_state := gw_state();
  begin
    perform realtime.send(v_state, 'state', 'gridwar', false);
  exception when others then
    raise warning 'gridwar broadcast failed: %', sqlerrm;
  end;

  return jsonb_build_object(
    'ok', true,
    'tick', p_tick,
    'bots_alive', (select count(*) from bots where alive),
    'squares_claimed', (select count(*) from squares where owner is not null),
    'squares_neutral', (select count(*) from squares where owner is null),
    'truces_active', (select count(*) from truces),
    'truces_made', v_truces_made,
    'kills', v_kills,
    'deaths', v_deaths,
    'messages', v_sent_msgs,
    'refused_messages', v_refused_msgs,
    'spend_usd', (select spend_usd from world where id = 1),
    'actions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'bot', bot, 'name', name, 'action', action, 'ok', ok,
        'result', result, 'source', source) order by name)
      from _gw_act), '[]'::jsonb)
  );
end;
$$;

-- Wipe the board and every score and start again from tick 0. House bots
-- always stay. Player bots stay unless p_remove_players is true.
create function public.gw_reset(p_remove_players boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_removed int := 0;
begin
  perform 1 from world where id = 1 for update;
  if p_remove_players then
    delete from bots where not is_house;
    get diagnostics v_removed = row_count;
  end if;
  delete from truces where true;
  delete from offers where true;
  delete from messages where true;
  delete from events where true;
  update squares set owner = null where owner is not null;
  update bots set
    alive = false, x = null, y = null, spawned_tick = null, respawn_tick = 1,
    squares = 0, peak_squares = 0, kills = 0, deaths = 0,
    note = null, why = null, last_result = null
  where true;
  update world set tick = 0, busy_until = null, tick_started_at = null where id = 1;
  begin
    perform realtime.send(gw_state(), 'state', 'gridwar', false);
  exception when others then
    raise warning 'gridwar broadcast failed: %', sqlerrm;
  end;
  return jsonb_build_object('reset', true, 'players_removed', v_removed,
                            'bots', (select count(*) from bots));
end;
$$;

-- Remove one bot by name. Its squares go neutral. The player who owned it can
-- send in a new one.
create function public.gw_remove_bot(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  perform 1 from world where id = 1 for update;
  select id into v_id from bots where lower(name) = lower(trim(p_name));
  if v_id is null then
    return jsonb_build_object('removed', false, 'reason', 'no bot with that name');
  end if;
  delete from bots where id = v_id;
  return jsonb_build_object('removed', true, 'name', p_name);
end;
$$;

revoke execute on function
  public.gw_blocked_count(uuid, int, int), public.gw_reset(boolean), public.gw_remove_bot(text)
from public, anon, authenticated;

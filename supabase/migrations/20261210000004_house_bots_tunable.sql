-- The number of house bots is a tunable (house_bots). House bots beyond that
-- number are benched: off the board, out of the leaderboard, never respawned,
-- and not counted against max_bots. Raising the number brings them back on the
-- next tick. House bots are used in the order they were seeded.

alter table public.bots add column benched boolean not null default false;

update public.world set tunables = tunables || jsonb_build_object('house_bots', 5);

create function public.gw_apply_house_bots(p_tick int) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_want int := coalesce(gw_tun('house_bots'), 5);
  r record;
begin
  for r in
    select id, benched, row_number() over (order by num) as rank
    from bots where is_house
  loop
    if r.rank <= v_want and r.benched then
      update bots set benched = false, respawn_tick = p_tick where id = r.id;
    elsif r.rank > v_want and not r.benched then
      update squares set owner = null where owner = r.id;
      delete from truces where a = r.id or b = r.id;
      delete from offers where from_bot = r.id or to_bot = r.id;
      update bots set benched = true, alive = false, x = null, y = null,
                      respawn_tick = null, squares = 0, last_result = 'benched'
      where id = r.id;
    end if;
  end loop;
end;
$$;

revoke execute on function public.gw_apply_house_bots(int) from public, anon, authenticated;

create or replace function public.tick_begin(p_force boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  w world%rowtype;
  v_tick int;
  v_secs numeric;
  r record;
begin
  select * into w from world where id = 1 for update;
  v_secs := (w.tunables ->> 'tick_seconds')::numeric;

  if w.busy_until is not null and w.busy_until > now() then
    return jsonb_build_object('skipped', true, 'reason', 'busy', 'tick', w.tick);
  end if;
  if not p_force and w.tick_started_at is not null
     and now() - w.tick_started_at < make_interval(secs => greatest(v_secs - 1, 0)) then
    return jsonb_build_object('skipped', true, 'reason', 'not_due', 'tick', w.tick);
  end if;

  v_tick := w.tick + 1;
  update world
  set tick = v_tick,
      tick_started_at = now(),
      busy_until = now() + make_interval(secs => greatest(v_secs * 2, 30))
  where id = 1;

  delete from truces where end_tick <= v_tick;
  delete from offers where v_tick - tick > (w.tunables ->> 'offer_ticks')::int;
  delete from events where tick < v_tick - 500;
  delete from messages where tick < v_tick - 500;

  perform gw_apply_house_bots(v_tick);

  for r in
    select id from bots where not alive and respawn_tick <= v_tick
    order by respawn_tick, random()
  loop
    perform gw_spawn(r.id, v_tick);
  end loop;

  return jsonb_build_object(
    'tick', v_tick,
    'size', w.size,
    'tunables', w.tunables,
    'spend_usd', w.spend_usd,
    'bots', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', b.id, 'name', b.name, 'x', b.x, 'y', b.y, 'squares', b.squares,
        'aggression', b.aggression, 'persuasion', b.persuasion,
        'honesty', b.honesty, 'sneakiness', b.sneakiness, 'orders', b.orders,
        'ticks_alive', v_tick - b.spawned_tick,
        'protected', v_tick - b.spawned_tick < (w.tunables ->> 'spawn_protection_ticks')::int,
        'note', b.note, 'last_result', b.last_result
      ) order by b.num)
      from bots b where b.alive), '[]'::jsonb),
    'squares', coalesce((
      select jsonb_agg(jsonb_build_array(s.x, s.y, s.owner))
      from squares s where s.owner is not null), '[]'::jsonb),
    'truces', coalesce((
      select jsonb_agg(jsonb_build_object('a', t.a, 'b', t.b, 'left', t.end_tick - v_tick))
      from truces t), '[]'::jsonb),
    'offers', coalesce((
      select jsonb_agg(jsonb_build_object('from', o.from_bot, 'to', o.to_bot, 'tick', o.tick))
      from offers o), '[]'::jsonb),
    'messages', coalesce((
      select jsonb_agg(jsonb_build_object(
        'tick', m.tick, 'from', m.from_bot, 'mode', m.mode, 'to', m.to_bot,
        'text', m.body, 'heard_by', to_jsonb(m.heard_by)) order by m.id)
      from messages m where m.tick >= v_tick - 3), '[]'::jsonb)
  );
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
    'bot_count', (select count(*) from bots where not benched),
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
      from bots b where not b.benched), '[]'::jsonb),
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

create or replace function public.create_my_bot(
  p_name text, p_emoji text, p_color text,
  p_aggression int, p_persuasion int, p_honesty int, p_sneakiness int,
  p_orders text default ''
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  w world%rowtype;
  v_name text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g');
begin
  if v_uid is null then
    raise exception 'Sign in first.' using errcode = '28000';
  end if;
  if v_name !~ '^[A-Za-z0-9][A-Za-z0-9 _-]{1,18}[A-Za-z0-9]$' then
    raise exception 'Name must be 3 to 20 letters, digits, spaces, dashes or underscores.';
  end if;
  if char_length(coalesce(p_emoji, '')) not between 1 and 16 then
    raise exception 'Pick an emoji.';
  end if;
  if coalesce(p_color, '') !~ '^#[0-9a-fA-F]{6}$' then
    raise exception 'Pick a colour.';
  end if;
  if char_length(coalesce(p_orders, '')) > 500 then
    raise exception 'Orders can be at most 500 characters.';
  end if;

  select * into w from world where id = 1 for update;
  if exists (select 1 from bots where owner = v_uid) then
    raise exception 'You already have a bot.';
  end if;
  if exists (select 1 from bots where lower(name) = lower(v_name)) then
    raise exception 'That name is taken.';
  end if;
  if (select count(*) from bots where not benched) >= (w.tunables ->> 'max_bots')::int then
    raise exception 'The board is full. You can still watch.';
  end if;

  insert into bots (owner, name, emoji, color, aggression, persuasion, honesty, sneakiness,
                    orders, alive, respawn_tick)
  values (v_uid, v_name, p_emoji, p_color,
          least(greatest(p_aggression, 0), 10), least(greatest(p_persuasion, 0), 10),
          least(greatest(p_honesty, 0), 10), least(greatest(p_sneakiness, 0), 10),
          coalesce(p_orders, ''), false, w.tick + 1);

  return gw_my_bot_json(v_uid);
end;
$$;

create or replace function public.gw_reset(p_remove_players boolean default false) returns jsonb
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
    alive = false, x = null, y = null, spawned_tick = null,
    respawn_tick = case when benched then null else 1 end,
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
                            'bots', (select count(*) from bots where not benched));
end;
$$;

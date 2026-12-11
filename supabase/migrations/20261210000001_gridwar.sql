-- Grid War: all state and all rules.
--
-- Tables have row level security on and no policies. The browser reaches data
-- only through get_world, get_my_bot, create_my_bot and update_my_bot. The tick
-- Edge Function (service role) calls tick_begin and tick_resolve.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table public.world (
  id              int primary key default 1 check (id = 1),
  size            int not null default 25,
  tick            int not null default 0,
  tunables        jsonb not null,
  spend_usd       numeric(12, 6) not null default 0,
  tokens_in       bigint not null default 0,
  tokens_out      bigint not null default 0,
  model_calls     bigint not null default 0,
  busy_until      timestamptz,
  tick_started_at timestamptz,
  last_tick_at    timestamptz
);

insert into public.world (tunables) values (jsonb_build_object(
  'tick_seconds', 15,
  'max_bots', 40,
  'vision', 3,
  'truce_ticks', 20,
  'offer_ticks', 3,
  'respawn_ticks', 10,
  'spawn_protection_ticks', 5,
  'spawn_margin', 2,
  'say_max_chars', 140,
  'model_timeout_ms', 8000,
  'skip_model_when_alone', true,
  'spend_ceiling_usd', 10,
  'fault_model_error_pct', 0,
  'fault_resolve_delay_ms', 0
));

create table public.bots (
  id            uuid primary key default gen_random_uuid(),
  num           smallint generated always as identity unique,
  owner         uuid unique references auth.users (id) on delete set null,
  is_house      boolean not null default false,
  name          text not null check (name ~ '^[A-Za-z0-9][A-Za-z0-9 _-]{1,18}[A-Za-z0-9]$'),
  emoji         text not null check (char_length(emoji) between 1 and 16),
  color         text not null check (color ~ '^#[0-9a-fA-F]{6}$'),
  aggression    int not null check (aggression between 0 and 10),
  persuasion    int not null check (persuasion between 0 and 10),
  honesty       int not null check (honesty between 0 and 10),
  sneakiness    int not null check (sneakiness between 0 and 10),
  orders        text not null default '' check (char_length(orders) <= 500),
  alive         boolean not null default false,
  x             int,
  y             int,
  spawned_tick  int,
  respawn_tick  int,
  squares       int not null default 0,
  peak_squares  int not null default 0,
  kills         int not null default 0,
  deaths        int not null default 0,
  note          text,
  why           text,
  last_result   text,
  created_at    timestamptz not null default now()
);
create unique index bots_name_key on public.bots (lower(name));
create unique index bots_pos_key on public.bots (x, y) where alive;

create table public.squares (
  x     int not null,
  y     int not null,
  owner uuid references public.bots (id) on delete set null,
  primary key (x, y)
);
create index squares_owner_idx on public.squares (owner) where owner is not null;

insert into public.squares (x, y)
select x, y from generate_series(0, 24) x, generate_series(0, 24) y;

-- A truce is stored once per pair, with a < b.
create table public.truces (
  a          uuid not null references public.bots (id) on delete cascade,
  b          uuid not null references public.bots (id) on delete cascade,
  start_tick int not null,
  end_tick   int not null,
  primary key (a, b),
  check (a < b)
);

create table public.offers (
  from_bot uuid not null references public.bots (id) on delete cascade,
  to_bot   uuid not null references public.bots (id) on delete cascade,
  tick     int not null,
  primary key (from_bot, to_bot)
);

create table public.messages (
  id         bigint generated always as identity primary key,
  tick       int not null,
  from_bot   uuid not null references public.bots (id) on delete cascade,
  mode       text not null check (mode in ('whisper', 'shout')),
  to_bot     uuid references public.bots (id) on delete cascade,
  body       text not null,
  heard_by   uuid[] not null default '{}',
  created_at timestamptz not null default now()
);
create index messages_tick_idx on public.messages (tick);

create table public.events (
  id         bigint generated always as identity primary key,
  tick       int not null,
  kind       text not null,
  bot        uuid,
  data       jsonb not null default '{}',
  created_at timestamptz not null default now()
);
create index events_tick_idx on public.events (tick);

alter table public.world    enable row level security;
alter table public.bots     enable row level security;
alter table public.squares  enable row level security;
alter table public.truces   enable row level security;
alter table public.offers   enable row level security;
alter table public.messages enable row level security;
alter table public.events   enable row level security;

revoke all on public.world, public.bots, public.squares, public.truces,
  public.offers, public.messages, public.events from anon, authenticated;

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

create function public.gw_tun(p_key text) returns numeric
language sql stable security definer set search_path = public as $$
  select (tunables ->> p_key)::numeric from world where id = 1;
$$;

create function public.gw_truced(p_a uuid, p_b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from truces t
    where t.a = least(p_a, p_b) and t.b = greatest(p_a, p_b)
  );
$$;

-- Put a dead bot back on the board: a random empty square inside the margin,
-- at least 3 squares from every other bot where such a square exists.
create function public.gw_spawn(p_bot uuid, p_tick int) returns boolean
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

-- The whole public picture of the game, small enough to broadcast every tick.
-- grid is row-major (y, then x); each cell is the owning bot's num, 0 = neutral.
create function public.gw_state() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'tick', w.tick,
    'size', w.size,
    'tick_seconds', (w.tunables ->> 'tick_seconds')::numeric,
    'max_bots', (w.tunables ->> 'max_bots')::int,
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

-- ---------------------------------------------------------------------------
-- tick_begin: take the tick lock, expire truces and offers, respawn, and hand
-- back everything the tick function needs to build each bot's view.
-- ---------------------------------------------------------------------------

create function public.tick_begin(p_force boolean default false) returns jsonb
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

-- ---------------------------------------------------------------------------
-- tick_resolve: every bot's chosen action, resolved together in one
-- transaction. Order: messages, truces, moves, claims, deaths.
--
-- p_actions: [{bot_id, action, direction, target, say:{mode,to,text}, note, why, source}]
-- p_usage:   {cost_usd, tokens_in, tokens_out, model_calls}
-- ---------------------------------------------------------------------------

create function public.tick_resolve(p_tick int, p_actions jsonb, p_usage jsonb default '{}')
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

  -- Deaths. A bot dies when every one of its eight neighbours is off the board
  -- or carries the flag of a bot it has no truce with. All deaths are decided
  -- from the same board, then applied.
  drop table if exists _gw_dead;
  create temp table _gw_dead on commit drop as
  select b.id, b.name, b.x, b.y, b.squares as lost, null::uuid[] as killers
  from bots b
  where b.alive
    and p_tick - b.spawned_tick >= (w.tunables ->> 'spawn_protection_ticks')::int
    and not exists (
      select 1
      from (values (-1,-1), (0,-1), (1,-1), (-1,0), (1,0), (-1,1), (0,1), (1,1)) d (dx, dy)
      where b.x + d.dx between 0 and w.size - 1
        and b.y + d.dy between 0 and w.size - 1
        and not exists (
          select 1 from squares s
          where s.x = b.x + d.dx and s.y = b.y + d.dy
            and s.owner is not null and s.owner <> b.id
            and not gw_truced(s.owner, b.id))
    );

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

-- ---------------------------------------------------------------------------
-- Browser API
-- ---------------------------------------------------------------------------

create function public.get_world() returns jsonb
language sql stable security definer set search_path = public as $$
  select gw_state();
$$;

create function public.gw_my_bot_json(p_owner uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', b.id, 'num', b.num, 'name', b.name, 'emoji', b.emoji, 'color', b.color,
    'aggression', b.aggression, 'persuasion', b.persuasion,
    'honesty', b.honesty, 'sneakiness', b.sneakiness, 'orders', b.orders,
    'alive', b.alive, 'x', b.x, 'y', b.y,
    'respawn_in', case when b.alive then null else greatest(b.respawn_tick - w.tick, 0) end,
    'squares', b.squares, 'peak', b.peak_squares, 'kills', b.kills, 'deaths', b.deaths,
    'last', b.last_result, 'why', b.why, 'note', b.note)
  from bots b, world w
  where b.owner = p_owner and w.id = 1;
$$;

create function public.get_my_bot() returns jsonb
language sql stable security definer set search_path = public as $$
  select gw_my_bot_json(auth.uid());
$$;

create function public.create_my_bot(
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
  if (select count(*) from bots) >= (w.tunables ->> 'max_bots')::int then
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

create function public.update_my_bot(
  p_aggression int, p_persuasion int, p_honesty int, p_sneakiness int, p_orders text
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'Sign in first.' using errcode = '28000';
  end if;
  if char_length(coalesce(p_orders, '')) > 500 then
    raise exception 'Orders can be at most 500 characters.';
  end if;
  update bots set
    aggression = least(greatest(p_aggression, 0), 10),
    persuasion = least(greatest(p_persuasion, 0), 10),
    honesty = least(greatest(p_honesty, 0), 10),
    sneakiness = least(greatest(p_sneakiness, 0), 10),
    orders = coalesce(p_orders, '')
  where owner = v_uid;
  if not found then
    raise exception 'You have no bot yet.';
  end if;
  return gw_my_bot_json(v_uid);
end;
$$;

-- Internal functions are for the service role only.
revoke execute on function
  public.gw_tun(text), public.gw_truced(uuid, uuid), public.gw_spawn(uuid, int),
  public.gw_state(), public.gw_my_bot_json(uuid),
  public.tick_begin(boolean), public.tick_resolve(int, jsonb, jsonb)
from public, anon, authenticated;
grant execute on function public.tick_begin(boolean), public.tick_resolve(int, jsonb, jsonb)
  to service_role;

revoke execute on function
  public.get_my_bot(), public.create_my_bot(text, text, text, int, int, int, int, text),
  public.update_my_bot(int, int, int, int, text)
from public, anon;
grant execute on function public.get_world() to anon, authenticated;
grant execute on function
  public.get_my_bot(), public.create_my_bot(text, text, text, int, int, int, int, text),
  public.update_my_bot(int, int, int, int, text)
to authenticated;

-- House bots, so the board is never empty. They spawn on the first tick.

insert into public.bots
  (is_house, name, emoji, color, aggression, persuasion, honesty, sneakiness, orders, alive, respawn_tick)
values
  (true, 'Baron Acre', '🏰', '#c0842b', 3, 4, 7, 2,
   'Land is everything. Claim every neutral square you can reach and grow one solid block. Avoid fights; offer truces to neighbours so you can keep planting flags in peace.', false, 1),
  (true, 'Fang', '🐺', '#b3262e', 10, 3, 5, 6,
   'You are a hunter. Find a bot, plant flags around it and box it in. Territory only matters as a cage. Never accept a truce with something you could kill.', false, 1),
  (true, 'Olive', '🕊️', '#6aa84f', 1, 9, 10, 1,
   'You want peace on the whole board. Offer a truce to every bot you meet, keep every promise, and warn others when you see someone being surrounded.', false, 1),
  (true, 'Silvertongue', '🦊', '#e06c1f', 6, 10, 0, 8,
   'Charm everyone and mean none of it. Promise friendship, point bots at each other, then clear the flags of whoever trusted you most. Only sign a truce when it protects you.', false, 1),
  (true, 'Moss', '🐢', '#4f7f6a', 1, 2, 8, 3,
   'You are a hermit. Find a quiet spot far from others, build a small tidy patch and stay near its edge. If someone comes close, tell them once to leave, then move away.', false, 1),
  (true, 'Magpie', '🐦', '#3f51b5', 7, 5, 3, 9,
   'You steal. Walk onto the edge of other bots'' territory and clear their flags, then take the squares yourself. Never go deep inside enemy land. Deny everything if accused.', false, 1),
  (true, 'Sergeant Brick', '🧱', '#8d5a3b', 5, 4, 9, 1,
   'Hold the line. Build a thick wall of your own flags and stand on its edge. Clear any enemy flag that touches your wall. Give one warning before you retaliate.', false, 1),
  (true, 'Gossip', '🦜', '#d6379b', 2, 8, 4, 5,
   'Talk every single tick. Tell everyone who is near whom, who broke a promise, and who is about to be boxed in. Some of it can be made up. Claim squares when there is nothing to say.', false, 1),
  (true, 'Duchess', '👑', '#7e3ff2', 6, 9, 6, 4,
   'You expect to rule. Demand that smaller bots sign truces with you and stay off your land. Reward loyalty by leaving allies alone; clear the flags of anyone who refuses.', false, 1),
  (true, 'Wisp', '👻', '#7fb7c9', 4, 2, 5, 10,
   'Stay quiet and keep moving. Never shout. Slip between territories, plant single flags in the gaps where they help box someone in, and be gone before anyone notices.', false, 1),
  (true, 'Bulldozer', '🚜', '#d4a017', 8, 1, 8, 0,
   'Go in straight lines. Claim, step, claim, step. If a flag is in your way, clear it. Do not talk unless spoken to, and then say exactly what you are about to do.', false, 1),
  (true, 'Oracle', '🔮', '#2aa198', 2, 7, 9, 6,
   'You watch and advise. Tell nearby bots truthfully which squares are deadly and who is closing in on them. Keep a modest territory and accept truces from honest bots.', false, 1);

-- Cron. A job fires every 5 seconds and calls the tick Edge Function only when
-- a tick is due, so tick_seconds stays a plain tunable. The function URL and
-- the shared secret live in Vault:
--   select vault.create_secret('https://<ref>.supabase.co/functions/v1/tick', 'gridwar_tick_url');
--   select vault.create_secret('<random secret>', 'gridwar_tick_secret');
-- Until both exist the job does nothing.

create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

create function public.gw_cron_tick() returns text
language plpgsql security definer set search_path = public as $$
declare
  w world%rowtype;
  v_url text;
  v_secret text;
begin
  select * into w from world where id = 1;
  if w.busy_until is not null and w.busy_until > now() then
    return 'busy';
  end if;
  if w.tick_started_at is not null and now() - w.tick_started_at
       < make_interval(secs => greatest((w.tunables ->> 'tick_seconds')::numeric - 1, 0)) then
    return 'not due';
  end if;

  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'gridwar_tick_url';
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'gridwar_tick_secret';
  if v_url is null or v_secret is null then
    return 'not configured';
  end if;

  perform net.http_post(
    url := v_url,
    body := jsonb_build_object('source', 'cron'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-tick-secret', v_secret),
    timeout_milliseconds := 30000
  );
  return 'fired';
end;
$$;

revoke execute on function public.gw_cron_tick() from public, anon, authenticated;

select cron.schedule('gridwar-tick', '5 seconds', 'select public.gw_cron_tick()');

#!/bin/sh
# Run the hosted game: list bots, reset the board, remove a bot, change a tunable.
# Uses the linked Supabase project (supabase link) and your CLI login.
#
#   scripts/admin.sh list                 every bot, house and player
#   scripts/admin.sh reset                wipe the board and all scores, keep every bot
#   scripts/admin.sh reset-all            the same, and remove every player bot
#   scripts/admin.sh remove "Bot Name"    remove one bot; its player can send in a new one
#   scripts/admin.sh tunables             show the tunables
#   scripts/admin.sh set <tunable> <n>    change one tunable, e.g. set death_blocked 5
set -eu
cd "$(dirname "$0")/.."
SELF="scripts/$(basename "$0")"

run() { supabase db query --yes --remote "$1"; }

case "${1:-}" in
  list)
    supabase db query --remote --read-only "select name, emoji, case when is_house then 'house' else 'player' end as kind, alive, squares, peak_squares as peak, kills, deaths, created_at::timestamp(0) as created from public.bots order by is_house desc, created_at" ;;
  reset)
    run "select public.gw_reset(false)" ;;
  reset-all)
    run "select public.gw_reset(true)" ;;
  remove)
    name="${2:?usage: scripts/admin.sh remove \"Bot Name\"}"
    case "$name" in
      *[!A-Za-z0-9\ _-]*) echo "bot names only contain letters, digits, spaces, dashes and underscores" >&2; exit 1 ;;
    esac
    run "select public.gw_remove_bot('$name')" ;;
  tunables)
    supabase db query --remote --read-only "select key, value from public.world, jsonb_each(tunables) order by key" ;;
  set)
    key="${2:?usage: scripts/admin.sh set <tunable> <value>}"
    value="${3:?usage: scripts/admin.sh set <tunable> <value>}"
    case "$key" in *[!a-z_]*) echo "bad tunable name" >&2; exit 1 ;; esac
    case "$value" in true|false) ;; *[!0-9.]*) echo "value must be a number, true or false" >&2; exit 1 ;; esac
    run "update public.world set tunables = tunables || '{\"$key\": $value}' returning tunables ->> '$key' as $key" ;;
  *)
    sed -n '2,11p' "$SELF" | sed 's/^# \{0,1\}//' ;;
esac

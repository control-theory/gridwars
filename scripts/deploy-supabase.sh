#!/bin/sh
# Deploy the database, the tick function and the cron secret to a Supabase project.
#
#   scripts/deploy-supabase.sh <project-ref>
#
# Reads two private files that are never committed:
#   .secrets/functions.env  ANTHROPIC_API_KEY=... and TICK_SECRET=...
#   .secrets/tick-secret    the same TICK_SECRET value on one line
# No secret is passed on a command line.
set -eu
cd "$(dirname "$0")/.."
REF="${1:?usage: scripts/deploy-supabase.sh <project-ref>}"

supabase link --project-ref "$REF"
supabase db push --remote --yes
supabase config push --yes
supabase secrets set --yes --env-file .secrets/functions.env
supabase functions deploy tick --yes

# Point the cron job at the function. Storing both Vault secrets starts the game.
umask 077
SQL=.secrets/vault.sql
{
  printf "delete from vault.secrets where name in ('gridwar_tick_url', 'gridwar_tick_secret');\n"
  printf "select vault.create_secret('https://%s.supabase.co/functions/v1/tick', 'gridwar_tick_url');\n" "$REF"
  printf "select vault.create_secret('%s', 'gridwar_tick_secret');\n" "$(cat .secrets/tick-secret)"
} > "$SQL"
supabase db query --yes --remote --file "$SQL" > /dev/null
rm -f "$SQL"
echo "Deployed. Ticks start within a few seconds."

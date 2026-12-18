#!/usr/bin/env bash
# Runs one SQL file on the hub through the Supabase API (needs SUPABASE_ACCESS_TOKEN and REF).
# - If the file starts with "-- needs-hub-version: N", waits up to 10 minutes for the hub (delivered by the
#   Job Tracker's deploy) to reach that version, so this app never runs ahead of the hub.
# - Tries again (up to 3 times) when the database reports a deadlock: someone was using the app at that moment,
#   and nothing was changed.
set -uo pipefail
f="$1"
api() { jq -n --rawfile q "$1" '{query:$q}' > /tmp/hq.json
  curl -sS -o /tmp/hout.json -w '%{http_code}' -X POST "https://api.supabase.com/v1/projects/$REF/database/query" \
    -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" -H "Content-Type: application/json" --data-binary @/tmp/hq.json; }
need=$(head -5 "$f" | sed -nE 's/^-- needs-hub-version: *([0-9]+).*/\1/p' | head -1)
if [ -n "$need" ]; then
  echo "select coalesce((select public.hub_version() where to_regprocedure('public.hub_version()') is not null), 0) as v" > /tmp/hv.sql
  for i in $(seq 1 21); do
    api /tmp/hv.sql >/dev/null; have=$(jq -r '.[0].v // 0' /tmp/hout.json 2>/dev/null || echo 0)
    [ "${have:-0}" -ge "$need" ] && { echo "Hub version $have (needs $need)"; break; }
    [ "$i" = 21 ] && { echo "The hub is at version ${have:-0} but $f needs $need. Deploy the Job Tracker first (it delivers the hub), then re-run this."; exit 1; }
    echo "Waiting for the Job Tracker deploy to bring the hub to version $need (now ${have:-0})..."; sleep 30
  done
fi
for try in 1 2 3; do
  code=$(api "$f")
  if [ "$code" -lt 300 ]; then echo "Ran $f"; exit 0; fi
  if grep -qi "deadlock\|40P01" /tmp/hout.json && [ "$try" -lt 3 ]; then echo "Deadlock (someone was using the app); nothing changed. Trying again in 20 seconds."; sleep 20; continue; fi
  cat /tmp/hout.json; echo; exit 1
done

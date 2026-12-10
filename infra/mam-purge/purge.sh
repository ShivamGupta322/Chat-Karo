#!/bin/sh
# Hourly MAM purge (ADR-029). Connection settings come from PGHOST/PGUSER/PGPASSWORD/PGDATABASE.
# `purge.sh once` runs a single pass. Logs counts only. /tmp/last_ok is the healthcheck's marker.
set -u
here=$(dirname "$0")

pass() {
  psql -X -q -A -t -v ON_ERROR_STOP=1 -f "$here/purge.sql" && touch /tmp/last_ok
}

if [ "${1:-}" = once ]; then
  pass
  exit $?
fi

trap 'exit 0' TERM INT
while :; do
  if pass; then delay=3600; else echo "mam_purge failed, retrying in 60 s" >&2; delay=60; fi
  # In the background so that the trap runs at once on `docker stop`.
  sleep "$delay" & wait $!
done

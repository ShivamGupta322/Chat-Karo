#!/usr/bin/env bash
# Tests the MAM purge in a throwaway Postgres container; never touches the real stack.
#   bash infra/mam-purge/test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
export MSYS_NO_PATHCONV=1
C="mam-purge-test-$$"
trap 'docker rm -f "$C" >/dev/null 2>&1 || true' EXIT

docker run -d --name "$C" -e POSTGRES_PASSWORD=test -e POSTGRES_USER=mim -e POSTGRES_DB=mim postgres:16-alpine >/dev/null
docker cp infra/mam-purge "$C:/purge" >/dev/null
docker cp infra/postgres/01-mongooseim-pg.sql "$C:/schema.sql" >/dev/null
for _ in $(seq 60); do
  # -h: the image's temporary init server listens on the socket only
  docker exec "$C" pg_isready -q -h 127.0.0.1 -U mim -d mim && break
  sleep 1
done
sql() { docker exec -i "$C" psql -X -q -A -t -v ON_ERROR_STOP=1 -U mim -d mim "$@"; }
run() { docker exec -e PGUSER=mim -e PGDATABASE="${1:-mim}" "$C" sh /purge/purge.sh once; }
check() { [ "$2" = "$3" ] && echo "ok   $1" || { echo "FAIL $1: expected [$2], got [$3]"; exit 1; }; }

sql -f /schema.sql >/dev/null
check "empty archive" "mam_purge deleted=0 undated=0" "$(run)"

sql <<'SQL'
CREATE FUNCTION mid(age interval, node int) RETURNS bigint LANGUAGE sql AS
  $$ SELECT (floor(extract(epoch FROM now() - age) * 1000000)::bigint << 8) + node $$;
INSERT INTO mam_muc_message (id, room_id, sender_id, nick_name, message) VALUES
  (mid('25 hours', 1), 1, 1, 'old', ''),
  (mid('24 hours 1 minute', 1), 1, 1, 'old', ''),
  (mid('30 days', 255), 2, 1, 'old', ''),
  (257, 1, 1, 'old', ''),
  (mid('23 hours 59 minutes', 255), 1, 1, 'fresh', ''),
  (mid('1 hour', 1), 2, 1, 'fresh', ''),
  (mid('0 hours', 1), 1, 1, 'fresh', '');
INSERT INTO mam_message (id, user_id, from_jid, remote_bare_jid, remote_resource, direction, is_groupchat, message)
  VALUES (257, 1, 'a', 'b', '', 'I', false, '');
SQL
check "old rows deleted, 1970 row counted" "mam_purge deleted=4 undated=1" "$(run)"
check "only fresh rows left" "fresh|3" "$(sql -c 'SELECT nick_name, count(*) FROM mam_muc_message GROUP BY 1')"
check "other archive untouched" "1" "$(sql -c 'SELECT count(*) FROM mam_message')"
check "second pass deletes nothing" "mam_purge deleted=0 undated=0" "$(run)"
for q in "SELECT message FROM mam_muc_message" "UPDATE mam_muc_message SET id = 1" \
         "DELETE FROM users" "SELECT * FROM users"; do
  if sql -c "SET ROLE mam_purge; $q" >/dev/null 2>&1; then echo "FAIL role may: $q"; exit 1; fi
  echo "ok   role may not: $q"
done
if run nosuchdb >/dev/null 2>&1; then echo "FAIL missing database must fail"; exit 1; fi
echo "ok   missing database fails"

# The loop: reports a pass, marks itself healthy and stops promptly on SIGTERM.
docker exec -d -e PGUSER=mim -e PGDATABASE=mim "$C" sh -c 'rm -f /tmp/last_ok; sh /purge/purge.sh >/tmp/loop.log 2>&1 & echo $! >/tmp/pid; wait; echo stopped >>/tmp/loop.log'
sleep 3
docker exec "$C" sh -c 'test -f /tmp/last_ok && kill -TERM $(cat /tmp/pid)'
sleep 2
check "loop ran and stopped on TERM" "mam_purge deleted=0 undated=0 stopped" \
  "$(docker exec "$C" cat /tmp/loop.log | tr '\n' ' ' | sed 's/ $//')"
echo "all passed"

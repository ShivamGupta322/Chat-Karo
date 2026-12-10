-- Delete archived room messages older than 24 h (ADR-029). Run hourly by purge.sh.
-- MongooseIM 6.2.1 has no MAM retention option. A MAM id is (send time in microseconds << 8) + node
-- id, so the age is in the id; tiny ids (1970, the bug in ADR-011) count as old: they are invisible
-- to the client's 24 h query anyway, and are reported as "undated".
-- The 24 h is a literal on purpose: a mistyped setting must not be able to empty the archive.
BEGIN;
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'mam_purge') THEN
    CREATE ROLE mam_purge NOLOGIN;
  END IF;
END
$$;
GRANT SELECT (id), DELETE ON mam_muc_message TO mam_purge;
-- Guard rail, not a security boundary: the session's login role could reset it.
SET LOCAL ROLE mam_purge;
WITH gone AS (
  DELETE FROM mam_muc_message
  WHERE id < (floor(extract(epoch FROM now() - interval '24 hours') * 1000000)::bigint << 8)
  RETURNING id
)
SELECT 'mam_purge deleted=' || count(*)
    || ' undated=' || count(*) FILTER (WHERE id < (1577836800000000::bigint << 8))
FROM gone;
COMMIT;

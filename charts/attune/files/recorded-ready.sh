#!/bin/sh
set -eu

ready=$(psql -w -XAtq -v ON_ERROR_STOP=1 \
    --dbname='service=attune-recorded sslmode=verify-full sslrootcert=/var/run/attune-postgres/ca.pem gssencmode=disable connect_timeout=5' \
    -v schema="$APP_SCHEMA" -v generation="$ROLLOUT_GENERATION" \
    -v api="$API_COUNT" -v executor="$EXECUTOR_COUNT" -v notifier="$NOTIFIER_COUNT" -v worker="$WORKER_COUNT" \
    2>/dev/null <<'SQL'
SET statement_timeout = '5s';
WITH evidence AS MATERIALIZED (
  SELECT :"schema".current_recorded_consumer_evidence(NULL::uuid) AS value
), members AS (
  SELECT member.* FROM evidence,
    jsonb_to_recordset(value->'expected'->'members') AS member(role text, instance uuid, boot uuid)
), observations AS (
  SELECT observation.* FROM evidence,
    jsonb_to_recordset(value->'observations') AS observation(role text, instance uuid, boot uuid)
), role_counts AS (
  SELECT role, count(*) AS count FROM members GROUP BY role
)
SELECT COALESCE(value->'expected'->'snapshot'->>'rollout_generation' = :'generation'
  AND (SELECT jsonb_object_agg(role, count) FROM role_counts) = jsonb_build_object(
    'api', :'api'::int, 'executor', :'executor'::int, 'notifier', :'notifier'::int, 'worker', :'worker'::int
  )
  AND NOT EXISTS (
    SELECT 1 FROM members LEFT JOIN observations USING (role, instance, boot)
    WHERE observations.instance IS NULL
  ), false)
FROM evidence;
SQL
)
[ "$ready" = t ]

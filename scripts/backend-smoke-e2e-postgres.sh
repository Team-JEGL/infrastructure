#!/usr/bin/env bash
# Reproduce the database constraints and outbox state transitions without Docker.
set -euo pipefail

if (( $# != 1 )); then
  echo 'Usage: bash scripts/backend-smoke-e2e-postgres.sh PINNED_BOOT_JAR_DIRECTORY' >&2
  exit 2
fi
jars=$(realpath "$1")
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/backend-smoke-e2e.sh
source scripts/backend-smoke-e2e.sh

bin=${PG_BIN_DIR:-$(pg_config --bindir)}
work=$(mktemp -d /tmp/backend-e2e-pg.XXXXXXXX)
cleanup() {
  if [[ -f "$work/pg/postmaster.pid" ]]; then
    timeout 20 "$bin/pg_ctl" -D "$work/pg" -m fast -w stop >/dev/null
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export PGHOST="$work"
export PGPORT=5432
export PGUSER
PGUSER=$(id -un)
unset PGDATABASE PGSERVICE PGOPTIONS
timeout 30 "$bin/initdb" -D "$work/pg" -A trust --no-locale >/dev/null
start_postgres() {
  timeout 20 "$bin/pg_ctl" -D "$work/pg" -l "$work/postgres.log" \
    -o "-c listen_addresses= -c unix_socket_directories='$work' -p $PGPORT" -w start >/dev/null || { cat "$work/postgres.log" >&2; return 1; }
}
start_postgres
e2e_sql() {
  local database=$1
  shift
  timeout 15 "$bin/psql" -XqAt -v ON_ERROR_STOP=1 -d "$database" "$@"
}

for service in user challenge reward notification; do
  e2e_sql postgres -c "CREATE DATABASE ${service}_db"
  unzip -Z1 "$jars/$service-service.jar" 'BOOT-INF/classes/db/migration/V*.sql' |
    sort -V | while IFS= read -r migration; do
      unzip -p "$jars/$service-service.jar" "$migration" | e2e_sql "${service}_db"
    done
done

test_user=01900000-0000-7000-8000-000000000001
participation=01900000-0000-7000-8000-000000000041
e2e_seed
e2e_sql challenge_db <<'SQL'
BEGIN;
INSERT INTO participation (id, challenge_id, user_id, completion_count, joined_at)
VALUES ('01900000-0000-7000-8000-000000000041','01900000-0000-7000-8000-000000000010',
        '01900000-0000-7000-8000-000000000001',1,now());
INSERT INTO completion VALUES ('01900000-0000-7000-8000-000000000042',
        '01900000-0000-7000-8000-000000000041',1,now());
INSERT INTO completion_outbox VALUES ('01900000-0000-7000-8000-000000000043',
        '01900000-0000-7000-8000-000000000041',1,'{}',now(),NULL);
COMMIT;
SQL
e2e_outbox_status NULL
printf 'OBSERVED pending outbox before PostgreSQL restart\n'

for attempt in 1 2; do
  inbox=$(e2e_sql reward_db -c "WITH claim AS (
    INSERT INTO reward_inbox(event_id) VALUES ('01900000-0000-7000-8000-000000000043')
    ON CONFLICT DO NOTHING RETURNING 1
  ) SELECT count(*) FROM claim")
  notification=$(e2e_sql notification_db -c "WITH delivery AS (
    INSERT INTO web_notification(notification_id,user_id,event_id,category,params)
    VALUES ('01900000-0000-7000-8000-00000000004$attempt','$test_user',
            '01900000-0000-7000-8000-000000000043','CHALLENGE_COMPLETED','{}')
    ON CONFLICT (event_id) DO NOTHING RETURNING 1
  ) SELECT count(*) FROM delivery")
  [[ $inbox == "$((2 - attempt))" && $notification == "$inbox" ]]
  printf 'OBSERVED attempt=%s new reward inbox rows=%s new notification rows=%s\n' "$attempt" "$inbox" "$notification"
done

timeout 20 "$bin/pg_ctl" -D "$work/pg" -m fast -w stop >/dev/null
start_postgres
e2e_outbox_status NULL
e2e_profile "$test_user" '1:0'
[[ $(e2e_sql challenge_db -c 'SELECT count(*) FROM completion') == 1 ]]
[[ $(e2e_sql reward_db -c 'SELECT count(*) FROM reward_inbox') == 1 ]]
[[ $(e2e_sql notification_db -c 'SELECT count(*) FROM web_notification') == 1 ]]
printf 'OBSERVED completion, pending outbox, User fixture, inbox and notification retained after PostgreSQL restart\n'
du -sk "$work/pg" | awk '{print "Observed PostgreSQL data footprint: " $1 " KiB"}'
ps -o rss= -p "$(head -1 "$work/pg/postmaster.pid")" |
  awk '{print "Observed PostgreSQL main process RSS: " $1 " KiB"}'

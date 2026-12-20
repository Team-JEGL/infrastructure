#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
[[ -f compose.data.yaml && -x scripts/postgres-backup.sh && -x scripts/postgres-restore.sh ]]

upgrade=scripts/postgres-upgrade-test.sh
# Pinned from PR 34 at 330ce9f64f2b89a8a8c0f90d7672157ec27eaea8.
expected=8eed7f807d6031813fa231119e478e96c6b3be14a2f363aeb29fe13bc19dad2e
actual=$(sha256sum "$upgrade")
echo "PostgreSQL upgrade expected=$expected actual=${actual%% *}"
[[ ${actual%% *} == "$expected" ]] || exit 1
upgrade_status=0
timeout 480 bash "$upgrade" || upgrade_status=$?
echo "PostgreSQL upgrade exit=$upgrade_status"
(( upgrade_status == 0 )) || exit "$upgrade_status"

project="phase02-$(cat /proc/sys/kernel/random/uuid)"
scratch=$(mktemp -d)
source=(docker compose --env-file .env.example -p "$project" -f compose.data.yaml)
target=(docker compose --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml)
legacy=(auth user reward challenge badge notification)
migration=(social content recommendation activity schedule deliberation moderation asset community commerce)
services=("${legacy[@]}")
export DATA_SECRET_DIR="$scratch/secrets"

cleanup() {
  local status=$?
  timeout 60 "${source[@]}" down --volumes || status=1
  timeout 60 "${target[@]}" down --volumes || status=1
  rm -rf -- "$scratch"
  exit "$status"
}
trap cleanup EXIT

mkdir -m 700 "$DATA_SECRET_DIR"
for name in postgres "${legacy[@]}" "${migration[@]}" redis; do
  openssl rand -hex 32 >"$DATA_SECRET_DIR/$name.password"
done
redis_hash=$(tr -d '\n' <"$DATA_SECRET_DIR/redis.password" | sha256sum)
printf 'user default on #%s ~* &* +@all -@dangerous +waitaof\n' "${redis_hash%% *}" >"$DATA_SECRET_DIR/redis.acl"
chmod 444 "$DATA_SECRET_DIR"/*

pg() {
  local role=$1 db=$2
  shift 2
  # The positional parameters and password lookup belong to the container shell.
  # shellcheck disable=SC2016
  timeout 30 "${active[@]}" exec -T postgres bash -ec '
    IFS= read -r PGPASSWORD
    export PGPASSWORD
    exec psql -X -q -v ON_ERROR_STOP=1 -h postgres -U "${1}_service" -d "$2" -Atc "$3"
  ' _ "$role" "$db" "$@" <"$DATA_SECRET_DIR/$role.password"
}

check_access() {
  local role db failure
  for role in "${services[@]}"; do
    [[ $(pg "$role" "${role}_db" 'SELECT current_user') == "${role}_service" ]]
    for db in "${services[@]/%/_db}" postgres template1; do
      [[ $db == "${role}_db" ]] && continue
      if failure=$(pg "$role" "$db" 'SELECT 1' 2>&1); then
        echo "Unexpected access for $role to $db" >&2
        return 1
      fi
      [[ $failure == *"permission denied for database"* ]] || { echo "$failure" >&2; return 1; }
    done
  done
}

check_admin_access() {
  local host failure
  [[ $(timeout 30 "${active[@]}" exec -T --user postgres postgres \
    psql -X -U postgres -d postgres -Atc 'SELECT current_user') == postgres ]]
  for host in postgres 127.0.0.1; do
    # Use the real fixture password so an authentication failure cannot pass.
    # shellcheck disable=SC2016
    if failure=$(timeout 30 "${active[@]}" exec -T postgres sh -ec '
      PGPASSWORD=$(cat /run/secrets/postgres.password)
      export PGPASSWORD
      exec psql -X -h "$1" -U postgres -d postgres -Atc "SELECT 1"
    ' _ "$host" 2>&1); then
      echo "Unexpected postgres superuser TCP access through $host" >&2
      return 1
    fi
    [[ $failure == *"pg_hba.conf rejects connection"* && $failure == *'user "postgres"'* ]] ||
      { echo "$failure" >&2; return 1; }
  done
}

redis() {
  timeout 30 "${source[@]}" exec -T redis sh -ec '
    IFS= read -r REDISCLI_AUTH
    export REDISCLI_AUTH
    exec redis-cli --raw -h redis "$@"
  ' _ "$@" <"$DATA_SECRET_DIR/redis.password"
}

check_rows() {
  local role
  for role in "${services[@]}"; do
    [[ $(pg "$role" "${role}_db" 'SELECT value FROM smoke') == "$project-$role" ]]
    [[ $(pg "$role" "${role}_db" "UPDATE smoke SET value = value RETURNING current_user") == "${role}_service" ]]
  done
}

admin() {
  timeout 30 "${active[@]}" exec -T --user postgres postgres \
    psql -X -q -v ON_ERROR_STOP=1 --username postgres --dbname postgres -Atc "$1"
}

check_inventory() {
  local expected_dbs expected_roles
  expected_dbs=$(printf '%s\n' postgres template0 template1 "${services[@]/%/_db}" | sort)
  expected_roles=$(printf '%s\n' "${services[@]/%/_service}" | sort)
  [[ $(admin 'SELECT datname FROM pg_database' | sort) == "$expected_dbs" ]]
  [[ $(admin "SELECT rolname FROM pg_roles WHERE rolcanlogin AND rolname <> 'postgres'" | sort) == "$expected_roles" ]]
}

catalog_snapshot() {
  admin "
    SELECT oid, datname, datdba, datacl, datallowconn FROM pg_database ORDER BY oid;
    SELECT oid, rolname, md5(rolpassword), rolcanlogin, rolsuper, rolcreatedb,
           rolcreaterole, rolreplication, rolbypassrls
    FROM pg_authid WHERE rolname LIKE '%_service' ORDER BY oid;"
}

provision() {
  timeout 200 bash scripts/postgres-provision.sh "$DATA_SECRET_DIR" \
    --env-file .env.example -p "$project" -f compose.data.yaml
}

expect_provision_failure() {
  local expected=$1 output
  if output=$(provision 2>&1); then
    echo "Provisioning unexpectedly accepted $expected" >&2
    return 1
  fi
  [[ $output == *"$expected"* ]] || { echo "$output" >&2; return 1; }
  [[ $(catalog_snapshot) == "$legacy_catalog" ]]
}

active=("${source[@]}")
timeout 180 "${source[@]}" up -d --wait --wait-timeout 150 postgres redis
check_inventory
check_access
check_admin_access
for role in "${services[@]}"; do
  pg "$role" "${role}_db" "CREATE TABLE smoke (value text NOT NULL); INSERT INTO smoke VALUES ('$project-$role');"
done
legacy_catalog=$(catalog_snapshot)

# Fail preflight on the last declaration entry, before any role or DB is added.
mv -- "$DATA_SECRET_DIR/commerce.password" "$scratch/commerce.password"
expect_provision_failure 'Missing or unreadable password file:'
printf 'first\nsecond\n' >"$DATA_SECRET_DIR/commerce.password"
expect_provision_failure 'Expected a non-empty single-line UTF-8 password:'
printf 'first\0second\n' >"$DATA_SECRET_DIR/commerce.password"
expect_provision_failure 'Unexpected NUL byte in password file:'
mv -f -- "$scratch/commerce.password" "$DATA_SECRET_DIR/commerce.password"

# Include SQL metacharacters in one generated credential to exercise quoting.
chmod u+w "$DATA_SECRET_DIR/social.password"
printf "%s'\\\\;\n" "$(openssl rand -hex 32)" >"$DATA_SECRET_DIR/social.password"
chmod 444 "$DATA_SECRET_DIR/social.password"
provision
upgraded_catalog=$(catalog_snapshot)
# The full pre-upgrade database and role entries must still be present.
[[ -z $(comm -23 <(sort <<<"$legacy_catalog") <(sort <<<"$upgraded_catalog")) ]]
check_rows
services+=("${migration[@]}")
check_inventory
check_access
check_admin_access
for role in "${migration[@]}"; do
  pg "$role" "${role}_db" "CREATE TABLE smoke (value text NOT NULL); INSERT INTO smoke VALUES ('$project-$role');"
done
provision
[[ $(catalog_snapshot) == "$upgraded_catalog" ]]
check_rows
echo 'Existing volume upgrade, secret validation, legacy preservation and provisioning rerun passed.'

[[ $(timeout 30 "${source[@]}" exec -T redis redis-cli --raw ping) == *NOAUTH* ]]
[[ $(redis PING) == PONG ]]
[[ $(redis SET phase02:smoke "$project") == OK ]]
[[ $(redis WAITAOF 1 0 5000 | head -n 1) == 1 ]]

for service in postgres redis; do
  before=$(timeout 30 "${source[@]}" ps -q "$service")
  timeout 180 "${source[@]}" up -d --force-recreate --wait --wait-timeout 150 "$service"
  after=$(timeout 30 "${source[@]}" ps -q "$service")
  [[ -n $before && -n $after && $before != "$after" ]]
done
provision
[[ $(catalog_snapshot) == "$upgraded_catalog" ]]
check_access
check_admin_access
check_rows
[[ $(redis GET phase02:smoke) == "$project" ]]
timeout 60 env KAFKA_NETWORK_NAME="$project-kafka-only" docker compose \
  --env-file .env.example -p "$project" -f compose.yaml -f compose.local.yaml down --volumes
check_rows
[[ $(redis GET phase02:smoke) == "$project" ]]
echo 'Database access matrix, authenticated Redis and volume persistence passed.'
echo 'Kafka cleanup left the PostgreSQL and Redis volumes intact.'

timeout 180 scripts/postgres-backup.sh "$scratch/backup" --env-file .env.example -p "$project" -f compose.data.yaml
timeout 180 "${target[@]}" up -d --wait --wait-timeout 150 postgres
active=("${target[@]}")
services=("${legacy[@]}")
[[ $(pg auth auth_db "SELECT to_regclass('public.smoke') IS NULL") == t ]]
timeout 180 scripts/postgres-restore.sh "$scratch/backup" --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml
check_rows
check_access
check_admin_access
echo 'All six PostgreSQL databases restored to a fresh project with data, ownership and isolation.'

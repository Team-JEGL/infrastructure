#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
[[ -f compose.data.yaml && -x scripts/postgres-backup.sh && -x scripts/postgres-restore.sh ]]

project="phase02-$(cat /proc/sys/kernel/random/uuid)"
scratch=$(mktemp -d)
source=(docker compose --env-file .env.example -p "$project" -f compose.data.yaml)
target=(docker compose --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml)
services=(auth user reward challenge badge notification)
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
for name in postgres "${services[@]}" redis; do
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
    PGPASSWORD=$(cat "/run/secrets/$1.password")
    export PGPASSWORD
    exec psql -X -q -v ON_ERROR_STOP=1 -h postgres -U "${1}_service" -d "$2" -Atc "$3"
  ' _ "$role" "$db" "$@"
}

check_access() {
  local role db failure
  for role in "${services[@]}"; do
    [[ $(pg "$role" "${role}_db" 'SELECT current_user') == "${role}_service" ]]
    for db in auth_db user_db reward_db challenge_db badge_db notification_db postgres template1; do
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

active=("${source[@]}")
timeout 180 "${source[@]}" up -d --wait --wait-timeout 150 postgres redis
check_access
check_admin_access
for role in "${services[@]}"; do
  pg "$role" "${role}_db" "CREATE TABLE smoke (value text NOT NULL); INSERT INTO smoke VALUES ('$project-$role');"
done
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
[[ $(pg auth auth_db "SELECT to_regclass('public.smoke') IS NULL") == t ]]
timeout 180 scripts/postgres-restore.sh "$scratch/backup" --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml
check_rows
check_access
check_admin_access
echo 'All six PostgreSQL databases restored to a fresh project with data, ownership and isolation.'

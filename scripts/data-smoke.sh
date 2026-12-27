#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
[[ -f compose.data.yaml && -x scripts/postgres-backup.sh && -x scripts/postgres-restore.sh ]]

# shellcheck source=scripts/postgres-databases.sh
source scripts/postgres-databases.sh
postgres_load_databases

project="phase02-$(cat /proc/sys/kernel/random/uuid)"
scratch=$(mktemp -d)
source=(docker compose --env-file .env.example -p "$project" -f compose.data.yaml)
target=(docker compose --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml)
legacy_target=(docker compose --env-file .env.example -p "$project-legacy-restore" -f compose.data.yaml -f compose.data.production.yaml)
legacy=("${POSTGRES_LEGACY_SERVICES[@]}")
migration=("${POSTGRES_PROVISION_SERVICES[@]}")
services=("${legacy[@]}")
export DATA_SECRET_DIR="$scratch/secrets"

cleanup() {
  local status=$?
  timeout 60 "${source[@]}" down --volumes || status=1
  timeout 60 "${target[@]}" down --volumes || status=1
  timeout 60 "${legacy_target[@]}" down --volumes || status=1
  rm -rf -- "$scratch"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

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
    psql -X -U postgres -d postgres -Atc 'SELECT current_user' </dev/null) == postgres ]]
  for host in postgres 127.0.0.1; do
    # Use the real fixture password so an authentication failure cannot pass.
    # shellcheck disable=SC2016
    if failure=$(timeout 30 "${active[@]}" exec -T postgres sh -ec '
      PGPASSWORD=$(cat /run/secrets/postgres.password)
      export PGPASSWORD
      exec psql -X -h "$1" -U postgres -d postgres -Atc "SELECT 1"
    ' _ "$host" </dev/null 2>&1); then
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

seed_rows() {
  local role
  for role in "$@"; do
    pg "$role" "${role}_db" \
      "CREATE TABLE smoke (id integer PRIMARY KEY, value text NOT NULL);
       INSERT INTO smoke VALUES (1, '$project-$role'), (2, '한글-$role');"
  done
}

check_rows() {
  local role
  for role in "${services[@]}"; do
    [[ $(pg "$role" "${role}_db" 'SELECT value FROM smoke WHERE id = 1') == "$project-$role" ]]
    [[ $(pg "$role" "${role}_db" 'SELECT value FROM smoke WHERE id = 2') == "한글-$role" ]]
    [[ $(pg "$role" "${role}_db" "UPDATE smoke SET value = value WHERE id = 1 RETURNING current_user") == "${role}_service" ]]
  done
}

data_snapshot() {
  local role
  for role in "${services[@]}"; do
    pg "$role" "${role}_db" "
      SELECT '${role}_db|owner|' || tableowner FROM pg_tables WHERE schemaname = 'public' AND tablename = 'smoke';
      SELECT '${role}_db|row|' || id || '|' || value FROM smoke ORDER BY id;"
  done
}

admin() {
  timeout 30 "${active[@]}" exec -T --user postgres postgres \
    psql -X -q -v ON_ERROR_STOP=1 --username postgres --dbname postgres -Atc "$1" </dev/null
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
seed_rows "${services[@]}"
data_snapshot >"$scratch/source-legacy.snapshot"
legacy_catalog=$(catalog_snapshot)

# Backup must fail clearly and leave no backup directory while provisioned DBs are absent.
if unprovisioned_output=$(timeout 180 scripts/postgres-backup.sh "$scratch/unprovisioned-backup" \
  --env-file .env.example -p "$project" -f compose.data.yaml 2>&1); then
  echo "Backup unexpectedly succeeded before provisioning declaration DBs" >&2
  exit 1
fi
[[ ! -e $scratch/unprovisioned-backup ]]
[[ $unprovisioned_output == *"Missing expected PostgreSQL database(s) (not provisioned):"* ]]
for role in "${migration[@]}"; do
  [[ $unprovisioned_output == *"${role}_db"* ]] || { echo "$unprovisioned_output" >&2; exit 1; }
done
echo 'Backup rejected unprovisioned cluster with full missing-DB report.'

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
seed_rows "${migration[@]}"
provision
[[ $(catalog_snapshot) == "$upgraded_catalog" ]]
check_rows
echo 'Existing volume upgrade, secret validation, legacy preservation and provisioning rerun passed.'

[[ $(timeout 30 "${source[@]}" exec -T redis redis-cli --raw ping </dev/null) == *NOAUTH* ]]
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

data_snapshot >"$scratch/source-all.snapshot"
timeout 180 scripts/postgres-backup.sh "$scratch/backup" --env-file .env.example -p "$project" -f compose.data.yaml
[[ $(wc -l <"$scratch/backup/SHA256SUMS") -eq ${#POSTGRES_DATABASES[@]} ]]
timeout 60 "${source[@]}" down --volumes

# Restore full backup into a fresh project: must fail before provisioning, then succeed after provisioning.
timeout 180 "${target[@]}" up -d --wait --wait-timeout 150 postgres
active=("${target[@]}")
if target_missing_output=$(timeout 180 scripts/postgres-restore.sh "$scratch/backup" \
  --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml 2>&1); then
  echo "Restore unexpectedly succeeded before target provisioning" >&2
  exit 1
fi
[[ $target_missing_output == *"Missing target PostgreSQL database(s) (not provisioned):"* ]]
for role in "${migration[@]}"; do
  [[ $target_missing_output == *"${role}_db"* ]] || { echo "$target_missing_output" >&2; exit 1; }
done
[[ $(pg auth auth_db "SELECT to_regclass('public.smoke') IS NULL") == t ]]
echo 'Restore rejected unprovisioned target before modifying any database.'

timeout 200 bash scripts/postgres-provision.sh "$DATA_SECRET_DIR" \
  --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml
services=("${legacy[@]}" "${migration[@]}")
for role in "${services[@]}"; do
  [[ $(pg "$role" "${role}_db" "SELECT to_regclass('public.smoke') IS NULL") == t ]]
done
timeout 180 scripts/postgres-restore.sh "$scratch/backup" --env-file .env.example -p "$project-restore" -f compose.data.yaml -f compose.data.production.yaml
data_snapshot >"$scratch/target-all.snapshot"
diff -u "$scratch/source-all.snapshot" "$scratch/target-all.snapshot"
check_inventory
check_rows
check_access
check_admin_access
timeout 60 "${target[@]}" down --volumes
echo "All ${#services[@]} PostgreSQL databases backed up and restored to a fresh project with verified content, ownership and isolation."

# Backward compatibility: restore a legacy 6-DB backup into an unprovisioned 6-DB target.
mkdir -m 700 "$scratch/legacy-backup"
for role in "${legacy[@]}"; do
  cp -- "$scratch/backup/${role}_db.dump" "$scratch/legacy-backup/${role}_db.dump"
done
(
  cd -- "$scratch/legacy-backup"
  sha256sum -- "${legacy[@]/%/_db.dump}" >SHA256SUMS
)
timeout 180 "${legacy_target[@]}" up -d --wait --wait-timeout 150 postgres
active=("${legacy_target[@]}")
services=("${legacy[@]}")
[[ $(pg auth auth_db "SELECT to_regclass('public.smoke') IS NULL") == t ]]
legacy_restore_err="$scratch/legacy-restore.err"
timeout 180 scripts/postgres-restore.sh "$scratch/legacy-backup" \
  --env-file .env.example -p "$project-legacy-restore" -f compose.data.yaml -f compose.data.production.yaml \
  2>"$legacy_restore_err"
grep -Fq "Note: older backup omits declared provisioned database(s):" "$legacy_restore_err"
for role in "${migration[@]}"; do
  grep -Fq "${role}_db" "$legacy_restore_err"
done
data_snapshot >"$scratch/legacy-target.snapshot"
diff -u "$scratch/source-legacy.snapshot" "$scratch/legacy-target.snapshot"
check_inventory
check_rows
check_access
check_admin_access
echo 'Legacy 6-DB backup restored to a fresh unprovisioned project with verified content, ownership and isolation.'

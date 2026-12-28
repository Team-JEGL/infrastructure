#!/usr/bin/env bash
set -euo pipefail
umask 077

inventory=default
if [[ ${1:-} == --launch-3db ]]; then
  inventory=launch
  shift
fi
if (( $# == 0 )); then
  echo "Usage: $0 [--launch-3db] NEW_BACKUP_DIRECTORY [docker compose options...]" >&2
  exit 2
fi

backup_dir=$1
shift
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/postgres-databases.sh
source "$script_dir/postgres-databases.sh"
postgres_load_backup_inventory "$inventory"

if [[ -e $backup_dir || -L $backup_dir ]]; then
  echo "Backup directory already exists: $backup_dir" >&2
  exit 1
fi

compose=(docker compose "$@")
existing_raw=$("${compose[@]}" exec -T --user postgres postgres \
  psql -X -q -v ON_ERROR_STOP=1 --username postgres --dbname postgres -Atc \
  'SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY datname' </dev/null)

declare -A existing_db_set=()
existing_dbs=()
while IFS= read -r database; do
  if [[ -n $database ]]; then
    existing_db_set[$database]=1
    existing_dbs+=("$database")
  fi
done <<<"$existing_raw"

missing_dbs=()
for database in "${POSTGRES_DATABASES[@]}"; do
  if [[ ! -v existing_db_set[$database] ]]; then
    missing_dbs+=("$database")
  fi
done

if (( ${#missing_dbs[@]} > 0 )); then
  echo "Missing expected PostgreSQL database(s) (not provisioned): ${missing_dbs[*]}" >&2
  echo "Run scripts/postgres-provision.sh before backing up, or verify config/postgres/provision-databases.txt." >&2
  exit 1
fi

declare -A managed_db_set=()
for database in "${POSTGRES_DATABASES[@]}"; do
  managed_db_set[$database]=1
done
unmanaged_dbs=()
for database in "${existing_dbs[@]}"; do
  if [[ $database != postgres && ! -v managed_db_set[$database] ]]; then
    unmanaged_dbs+=("$database")
  fi
done
if (( ${#unmanaged_dbs[@]} > 0 )); then
  echo "Warning: unmanaged PostgreSQL database(s) not included in backup: ${unmanaged_dbs[*]}" >&2
fi

mkdir -- "$backup_dir"

for database in "${POSTGRES_DATABASES[@]}"; do
  if ! "${compose[@]}" exec -T --user postgres postgres \
    pg_dump --username postgres --format custom --dbname "$database" </dev/null >"$backup_dir/$database.dump"; then
    echo "Backup failed while dumping database: $database (incomplete backup directory without SHA256SUMS: $backup_dir)" >&2
    exit 1
  fi
done

{
  printf 'format_version=2\n'
  for database in "${POSTGRES_DATABASES[@]}"; do
    printf 'database=%s\n' "$database"
  done
} >"$backup_dir/BACKUP_MANIFEST.incomplete"
mv -- "$backup_dir/BACKUP_MANIFEST.incomplete" "$backup_dir/BACKUP_MANIFEST"

(
  cd -- "$backup_dir"
  sha256sum -- BACKUP_MANIFEST "${POSTGRES_DATABASES[@]/%/.dump}" >SHA256SUMS.incomplete
  mv -- SHA256SUMS.incomplete SHA256SUMS
)
echo 'Backup complete.'

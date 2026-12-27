#!/usr/bin/env bash
set -euo pipefail

if (( $# == 0 )); then
  echo "Usage: $0 BACKUP_DIRECTORY [docker compose options...]" >&2
  exit 2
fi

backup_dir=$1
shift
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/postgres-databases.sh
source "$script_dir/postgres-databases.sh"
postgres_load_databases

if [[ ! -d $backup_dir ]]; then
  echo "Backup directory does not exist: $backup_dir" >&2
  exit 1
fi
if [[ ! -f $backup_dir/SHA256SUMS || ! -r $backup_dir/SHA256SUMS ]]; then
  echo "Incomplete or unreadable backup (missing SHA256SUMS): $backup_dir" >&2
  exit 1
fi

declare -A declared_db_set=()
for database in "${POSTGRES_DATABASES[@]}"; do
  declared_db_set[$database]=1
done

declare -A seen_backup_db=()
backup_databases=()
while IFS= read -r line || [[ -n $line ]]; do
  if [[ ! $line =~ ^[0-9a-f]{64}\ \ ([a-z][a-z0-9_]{0,54}_db)\.dump$ ]]; then
    echo "Invalid entry in $backup_dir/SHA256SUMS" >&2
    exit 1
  fi
  database=${BASH_REMATCH[1]}
  if [[ ! -v declared_db_set[$database] ]]; then
    echo "Unknown database in $backup_dir/SHA256SUMS: $database" >&2
    exit 1
  fi
  if [[ -v seen_backup_db[$database] ]]; then
    echo "Duplicate database in $backup_dir/SHA256SUMS: $database" >&2
    exit 1
  fi
  seen_backup_db[$database]=1
  backup_databases+=("$database")
done <"$backup_dir/SHA256SUMS"

if (( ${#backup_databases[@]} == 0 )); then
  echo "Empty SHA256SUMS in backup directory: $backup_dir" >&2
  exit 1
fi

missing_legacy_dbs=()
for database in "${POSTGRES_LEGACY_DATABASES[@]}"; do
  if [[ ! -v seen_backup_db[$database] ]]; then
    missing_legacy_dbs+=("$database")
  fi
done
if (( ${#missing_legacy_dbs[@]} > 0 )); then
  echo "Backup is missing required legacy PostgreSQL database(s): ${missing_legacy_dbs[*]}" >&2
  exit 1
fi

unverified_dumps=()
omitted_provision_dbs=()
for database in "${POSTGRES_PROVISION_DATABASES[@]}"; do
  if [[ ! -v seen_backup_db[$database] ]]; then
    if [[ -e $backup_dir/$database.dump || -L $backup_dir/$database.dump ]]; then
      unverified_dumps+=("$database.dump")
    else
      omitted_provision_dbs+=("$database")
    fi
  fi
done
if (( ${#unverified_dumps[@]} > 0 )); then
  echo "Unverified dump file(s) missing from SHA256SUMS: ${unverified_dumps[*]}" >&2
  exit 1
fi

# Keep the working directory for Compose file and env-file resolution.
(
  cd -- "$backup_dir"
  sha256sum -- "${backup_databases[@]/%/.dump}" | cmp - SHA256SUMS
)

compose=(docker compose "$@")
target_raw=$("${compose[@]}" exec -T --user postgres postgres \
  psql -X -q -v ON_ERROR_STOP=1 --username postgres --dbname postgres -Atc \
  'SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY datname' </dev/null)

declare -A target_db_set=()
while IFS= read -r database; do
  [[ -n $database ]] && target_db_set[$database]=1
done <<<"$target_raw"

missing_target_dbs=()
for database in "${backup_databases[@]}"; do
  if [[ ! -v target_db_set[$database] ]]; then
    missing_target_dbs+=("$database")
  fi
done
if (( ${#missing_target_dbs[@]} > 0 )); then
  echo "Missing target PostgreSQL database(s) (not provisioned): ${missing_target_dbs[*]}" >&2
  echo "Run scripts/postgres-provision.sh on the target instance before restoring." >&2
  exit 1
fi

if (( ${#omitted_provision_dbs[@]} > 0 )); then
  echo "Note: older backup omits declared provisioned database(s): ${omitted_provision_dbs[*]}" >&2
fi

for database in "${backup_databases[@]}"; do
  "${compose[@]}" exec -T --user postgres postgres \
    pg_restore --exit-on-error --single-transaction --username postgres --dbname "$database" \
    <"$backup_dir/$database.dump"
done

echo 'Restore complete.'

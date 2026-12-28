#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 [--legacy-6db | --launch-3db] BACKUP_DIRECTORY [docker compose options...]" >&2
  exit 2
}

inventory=default
allow_legacy_6db=false
while (( $# > 0 )); do
  case $1 in
    --launch-3db)
      inventory=launch
      shift
      ;;
    --legacy-6db)
      allow_legacy_6db=true
      shift
      ;;
    --)
      shift
      break
      ;;
    -*)
      usage
      ;;
    *)
      break
      ;;
  esac
done

if [[ $inventory == launch && $allow_legacy_6db == true ]] || (( $# == 0 )); then
  usage
fi

backup_dir=$1
shift
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/postgres-databases.sh
source "$script_dir/postgres-databases.sh"
postgres_load_backup_inventory "$inventory"
required_databases=("${POSTGRES_LEGACY_DATABASES[@]}")
if [[ $inventory == launch ]]; then
  required_databases=("${POSTGRES_DATABASES[@]}")
fi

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

declare -A legacy_db_set=()
for database in "${POSTGRES_LEGACY_DATABASES[@]}"; do
  legacy_db_set[$database]=1
done

manifest_file="$backup_dir/BACKUP_MANIFEST"
backup_databases=()
omitted_provision_dbs=()
declare -A expected_db_set=()

if [[ $allow_legacy_6db == true ]]; then
  if [[ -e $manifest_file || -L $manifest_file ]]; then
    echo "--legacy-6db cannot be used with a format_version=2 backup containing BACKUP_MANIFEST: $backup_dir" >&2
    exit 1
  fi

  declare -A seen_checksum_db=()
  checksum_databases=()
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ ! $line =~ ^[0-9a-f]{64}\ \ ([a-z][a-z0-9_]{0,54}_db)\.dump$ ]]; then
      echo "Invalid entry in legacy backup $backup_dir/SHA256SUMS" >&2
      exit 1
    fi
    database=${BASH_REMATCH[1]}
    if [[ ! -v legacy_db_set[$database] ]]; then
      echo "--legacy-6db only accepts the exact 6 initial databases (${POSTGRES_LEGACY_DATABASES[*]}); unexpected entry: $database" >&2
      exit 1
    fi
    if [[ -v seen_checksum_db[$database] ]]; then
      echo "Duplicate database in $backup_dir/SHA256SUMS: $database" >&2
      exit 1
    fi
    seen_checksum_db[$database]=1
    checksum_databases+=("$database")
  done <"$backup_dir/SHA256SUMS"

  missing_legacy_dbs=()
  for database in "${POSTGRES_LEGACY_DATABASES[@]}"; do
    if [[ ! -v seen_checksum_db[$database] ]]; then
      missing_legacy_dbs+=("$database")
    fi
  done
  if (( ${#missing_legacy_dbs[@]} > 0 )); then
    echo "--legacy-6db requires all 6 initial PostgreSQL database(s); missing: ${missing_legacy_dbs[*]}" >&2
    exit 1
  fi

  backup_databases=("${checksum_databases[@]}")
  for database in "${backup_databases[@]}"; do
    expected_db_set[$database]=1
  done
  omitted_provision_dbs=("${POSTGRES_PROVISION_DATABASES[@]}")

  shopt -s nullglob
  unverified_dumps=()
  for dump_path in "$backup_dir"/*_db.dump; do
    dump_file=${dump_path##*/}
    database=${dump_file%.dump}
    if [[ ! -v expected_db_set[$database] ]]; then
      unverified_dumps+=("$dump_file")
    fi
  done
  shopt -u nullglob
  if (( ${#unverified_dumps[@]} > 0 )); then
    echo "Unverified dump file(s) present in legacy backup directory: ${unverified_dumps[*]}" >&2
    exit 1
  fi

  for database in "${backup_databases[@]}"; do
    if [[ ! -f $backup_dir/$database.dump || ! -r $backup_dir/$database.dump ]]; then
      echo "Missing or unreadable dump file: $backup_dir/$database.dump" >&2
      exit 1
    fi
  done

  # Keep the working directory for Compose file and env-file resolution.
  (
    cd -- "$backup_dir"
    sha256sum -- "${backup_databases[@]/%/.dump}" | cmp - SHA256SUMS
  )
else
  if [[ ! -f $manifest_file || ! -r $manifest_file ]]; then
    echo "Missing backup metadata (BACKUP_MANIFEST): $backup_dir" >&2
    echo "If this is a legacy 6-DB backup created before format_version=2, re-run with --legacy-6db." >&2
    exit 1
  fi

  manifest_version=""
  manifest_databases=()
  declare -A seen_manifest_db=()
  line_no=0
  while IFS= read -r line || [[ -n $line ]]; do
    line_no=$((line_no + 1))
    if (( line_no == 1 )); then
      if [[ $line != "format_version=2" ]]; then
        echo "Unsupported or missing format_version in $manifest_file" >&2
        exit 1
      fi
      manifest_version=2
      continue
    fi
    if [[ ! $line =~ ^database=([a-z][a-z0-9_]{0,54}_db)$ ]]; then
      echo "Invalid entry in $manifest_file (line $line_no)" >&2
      exit 1
    fi
    database=${BASH_REMATCH[1]}
    if [[ ! -v declared_db_set[$database] ]]; then
      echo "Unknown database in $manifest_file: $database" >&2
      exit 1
    fi
    if [[ -v seen_manifest_db[$database] ]]; then
      echo "Duplicate database in $manifest_file: $database" >&2
      exit 1
    fi
    seen_manifest_db[$database]=1
    manifest_databases+=("$database")
  done <"$manifest_file"

  if [[ $manifest_version != 2 || ${#manifest_databases[@]} -eq 0 ]]; then
    echo "Invalid or empty backup metadata: $manifest_file" >&2
    exit 1
  fi

  missing_legacy_dbs=()
  for database in "${required_databases[@]}"; do
    if [[ ! -v seen_manifest_db[$database] ]]; then
      missing_legacy_dbs+=("$database")
    fi
  done
  if (( ${#missing_legacy_dbs[@]} > 0 )); then
    echo "Backup metadata is missing required initial PostgreSQL database(s): ${missing_legacy_dbs[*]}" >&2
    exit 1
  fi

  has_manifest_checksum=false
  declare -A seen_checksum_db=()
  checksum_databases=()
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ ^[0-9a-f]{64}\ \ BACKUP_MANIFEST$ ]]; then
      if [[ $has_manifest_checksum == true ]]; then
        echo "Duplicate BACKUP_MANIFEST entry in $backup_dir/SHA256SUMS" >&2
        exit 1
      fi
      has_manifest_checksum=true
      continue
    fi
    if [[ ! $line =~ ^[0-9a-f]{64}\ \ ([a-z][a-z0-9_]{0,54}_db)\.dump$ ]]; then
      echo "Invalid entry in $backup_dir/SHA256SUMS" >&2
      exit 1
    fi
    database=${BASH_REMATCH[1]}
    if [[ -v seen_checksum_db[$database] ]]; then
      echo "Duplicate database in $backup_dir/SHA256SUMS: $database" >&2
      exit 1
    fi
    seen_checksum_db[$database]=1
    checksum_databases+=("$database")
  done <"$backup_dir/SHA256SUMS"

  if [[ $has_manifest_checksum != true ]]; then
    echo "BACKUP_MANIFEST is not covered by $backup_dir/SHA256SUMS" >&2
    exit 1
  fi

  missing_in_checksums=()
  for database in "${manifest_databases[@]}"; do
    if [[ ! -v seen_checksum_db[$database] ]]; then
      missing_in_checksums+=("$database")
    fi
  done
  if (( ${#missing_in_checksums[@]} > 0 )); then
    echo "Database(s) listed in BACKUP_MANIFEST are missing from SHA256SUMS: ${missing_in_checksums[*]}" >&2
    exit 1
  fi

  extra_in_checksums=()
  for database in "${checksum_databases[@]}"; do
    if [[ ! -v seen_manifest_db[$database] ]]; then
      extra_in_checksums+=("$database")
    fi
  done
  if (( ${#extra_in_checksums[@]} > 0 )); then
    echo "Database(s) listed in SHA256SUMS are missing from BACKUP_MANIFEST: ${extra_in_checksums[*]}" >&2
    exit 1
  fi

  backup_databases=("${manifest_databases[@]}")
  for database in "${backup_databases[@]}"; do
    expected_db_set[$database]=1
  done

  missing_dumps=()
  for database in "${backup_databases[@]}"; do
    if [[ ! -f $backup_dir/$database.dump || ! -r $backup_dir/$database.dump ]]; then
      missing_dumps+=("$database.dump")
    fi
  done
  if (( ${#missing_dumps[@]} > 0 )); then
    echo "Missing or unreadable dump file(s) listed in BACKUP_MANIFEST: ${missing_dumps[*]}" >&2
    exit 1
  fi

  shopt -s nullglob
  unverified_dumps=()
  for dump_path in "$backup_dir"/*_db.dump; do
    dump_file=${dump_path##*/}
    database=${dump_file%.dump}
    if [[ ! -v expected_db_set[$database] ]]; then
      unverified_dumps+=("$dump_file")
    fi
  done
  shopt -u nullglob
  if (( ${#unverified_dumps[@]} > 0 )); then
    echo "Unverified dump file(s) not listed in BACKUP_MANIFEST: ${unverified_dumps[*]}" >&2
    exit 1
  fi

  for database in "${POSTGRES_PROVISION_DATABASES[@]}"; do
    if [[ ! -v expected_db_set[$database] ]]; then
      omitted_provision_dbs+=("$database")
    fi
  done

  # Keep the working directory for Compose file and env-file resolution.
  (
    cd -- "$backup_dir"
    sha256sum -- BACKUP_MANIFEST "${backup_databases[@]/%/.dump}" | cmp - SHA256SUMS
  )
fi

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

non_empty_target_dbs=()
for database in "${backup_databases[@]}"; do
  object_count=$("${compose[@]}" exec -T --user postgres postgres \
    psql -X -q -v ON_ERROR_STOP=1 --username postgres --dbname "$database" -Atc "
      SELECT count(*) FROM (
        SELECT 1
          FROM pg_namespace n
         WHERE n.nspname NOT IN ('public', 'pg_catalog', 'information_schema')
           AND n.nspname !~ '^pg_toast'
           AND n.nspname !~ '^pg_temp_'
        UNION ALL
        SELECT 1
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
           AND n.nspname !~ '^pg_toast'
           AND n.nspname !~ '^pg_temp_'
        UNION ALL
        SELECT 1
          FROM pg_proc p
          JOIN pg_namespace n ON n.oid = p.pronamespace
         WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
           AND n.nspname !~ '^pg_toast'
           AND n.nspname !~ '^pg_temp_'
        UNION ALL
        SELECT 1
          FROM pg_type t
          JOIN pg_namespace n ON n.oid = t.typnamespace
         WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
           AND n.nspname !~ '^pg_toast'
           AND n.nspname !~ '^pg_temp_'
      ) existing_objects
    " </dev/null)
  if [[ ! $object_count =~ ^[0-9]+$ ]]; then
    echo "Failed to inspect target PostgreSQL database state: $database" >&2
    exit 1
  fi
  if (( object_count > 0 )); then
    non_empty_target_dbs+=("$database")
  fi
done
if (( ${#non_empty_target_dbs[@]} > 0 )); then
  echo "Refusing to restore into non-empty target PostgreSQL database(s): ${non_empty_target_dbs[*]}" >&2
  echo "Restore only into a fresh PostgreSQL volume initialized with postgres-init.sh and postgres-provision.sh." >&2
  exit 1
fi

if [[ $allow_legacy_6db == true ]]; then
  echo "Note: restoring legacy 6-DB backup (--legacy-6db); omitted declared provisioned database(s): ${omitted_provision_dbs[*]}" >&2
elif (( ${#omitted_provision_dbs[@]} > 0 )); then
  echo "Note: format_version=2 backup omits currently declared provisioned database(s): ${omitted_provision_dbs[*]}" >&2
fi

restored_dbs=()
for database in "${backup_databases[@]}"; do
  if ! "${compose[@]}" exec -T --user postgres postgres \
    pg_restore --exit-on-error --single-transaction --username postgres --dbname "$database" \
    <"$backup_dir/$database.dump"; then
    echo "Restore failed on database: $database" >&2
    if (( ${#restored_dbs[@]} > 0 )); then
      echo "Partial restore state: already restored database(s): ${restored_dbs[*]}" >&2
      echo "Do not rerun restore against this partially restored volume; investigate and restore into a fresh volume." >&2
    else
      echo "No databases were restored before failure." >&2
    fi
    exit 1
  fi
  restored_dbs+=("$database")
done

echo 'Restore complete.'

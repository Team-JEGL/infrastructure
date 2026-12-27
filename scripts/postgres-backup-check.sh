#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets run in child shells on purpose.
# Offline checks for PostgreSQL backup/restore database inventory, unprovisioned
# DB failure reporting, and legacy backup compatibility. No Docker daemon needed.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT TERM

# shellcheck source=scripts/postgres-databases.sh
source scripts/postgres-databases.sh

failures=0
check() {
  local name=$1
  shift
  if "$@"; then
    printf 'PASS %s\n' "$name"
  else
    printf 'FAIL %s\n' "$name"
    failures=$((failures + 1))
  fi
}

# 1. Inventory consistency and single source of truth
postgres_load_databases

check 'provision-databases.txt matches POSTGRES_PROVISION_SERVICES' bash -c '
  source scripts/postgres-databases.sh
  postgres_load_databases
  diff -u config/postgres/provision-databases.txt <(printf "%s\n" "${POSTGRES_PROVISION_SERVICES[@]}")
'

check 'POSTGRES_DATABASES includes all legacy and provisioned databases (incl. community_db, social_db)' bash -c '
  source scripts/postgres-databases.sh
  postgres_load_databases
  expected=("${POSTGRES_LEGACY_SERVICES[@]/%/_db}" "${POSTGRES_PROVISION_SERVICES[@]/%/_db}")
  diff -u <(printf "%s\n" "${expected[@]}") <(printf "%s\n" "${POSTGRES_DATABASES[@]}")
  printf "%s\n" "${POSTGRES_DATABASES[@]}" | grep -Fxq community_db
  printf "%s\n" "${POSTGRES_DATABASES[@]}" | grep -Fxq social_db
'

check 'postgres-init.sh legacy loops match POSTGRES_LEGACY_SERVICES' bash -c '
  source scripts/postgres-databases.sh
  expected="for service in ${POSTGRES_LEGACY_SERVICES[*]}; do"
  count=$(grep -Fxc "$expected" scripts/postgres-init.sh)
  [[ $count -eq 2 ]]
  total=$(grep -Ec "^[[:space:]]*for service in " scripts/postgres-init.sh)
  [[ $total -eq 2 ]]
'

check 'provision, backup, restore, and data-smoke share postgres-databases.sh without hardcoded DB lists' bash -c '
  for script in scripts/postgres-provision.sh scripts/postgres-backup.sh scripts/postgres-restore.sh scripts/data-smoke.sh; do
    grep -Fq "postgres-databases.sh" "$script"
    ! grep -Eq "^[[:space:]]*(databases|migration|legacy)=\([^\"$]" "$script"
  done
  for script in scripts/postgres-backup.sh scripts/postgres-restore.sh; do
    ! grep -Eq "(auth_db|user_db|reward_db|challenge_db|badge_db|notification_db|social_db|community_db)" "$script"
  done
'

check 'adding a service to provision declaration automatically extends POSTGRES_DATABASES' bash -c '
  source scripts/postgres-databases.sh
  tmp=$1
  cp config/postgres/provision-databases.txt "$tmp"
  printf "analytics\n" >>"$tmp"
  postgres_load_databases_from "$tmp"
  printf "%s\n" "${POSTGRES_DATABASES[@]}" | grep -Fxq analytics_db
' _ "$work/provision-extended.txt"

check 'invalid, empty, legacy, and duplicate provision declarations are rejected' bash -c '
  source scripts/postgres-databases.sh
  dir=$1
  : >"$dir/empty.txt"
  ! postgres_load_provision_services_from "$dir/empty.txt" 2>/dev/null
  printf "Bad-Name\n" >"$dir/invalid.txt"
  ! postgres_load_provision_services_from "$dir/invalid.txt" 2>/dev/null
  printf "auth\n" >"$dir/legacy.txt"
  ! postgres_load_provision_services_from "$dir/legacy.txt" 2>/dev/null
  printf "social\nsocial\n" >"$dir/dup.txt"
  ! postgres_load_provision_services_from "$dir/dup.txt" 2>/dev/null
' _ "$work"

# 2. Fake docker CLI to exercise backup/restore preflight, format, and error paths
fake_bin="$work/bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/docker" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
# Expected invocation:
#   docker compose [opts...] exec -T --user postgres postgres <cmd> [args...]
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  if [[ ${args[$i]} == postgres && $((i + 1)) -lt ${#args[@]} ]]; then
    cmd=${args[$((i + 1))]}
    if [[ $cmd == psql || $cmd == pg_dump || $cmd == pg_restore ]]; then
      break
    fi
  fi
  i=$((i + 1))
done
cmd=${args[$((i + 1))]}
rest=("${args[@]:$((i + 2))}")

case $cmd in
  psql)
    printf '%s\n' "${FAKE_PG_DBS:-}" | tr ' ' '\n' | sed '/^$/d' | sort
    ;;
  pg_dump)
    db=""
    for ((j = 0; j < ${#rest[@]}; j++)); do
      if [[ ${rest[$j]} == --dbname ]]; then
        db=${rest[$((j + 1))]}
      fi
    done
    [[ -n $db ]] || { echo "missing --dbname" >&2; exit 2; }
    printf 'PGDMP-FAKE:%s\n' "$db"
    ;;
  pg_restore)
    db=""
    for ((j = 0; j < ${#rest[@]}; j++)); do
      if [[ ${rest[$j]} == --dbname ]]; then
        db=${rest[$((j + 1))]}
      fi
    done
    [[ -n $db ]] || { echo "missing --dbname" >&2; exit 2; }
    payload=$(cat)
    printf '%s=%s\n' "$db" "$payload" >>"$FAKE_RESTORE_LOG"
    ;;
  *)
    echo "Unexpected fake docker command: $*" >&2
    exit 99
    ;;
esac
SHIM
chmod +x "$fake_bin/docker"

legacy_dbs_str="${POSTGRES_LEGACY_DATABASES[*]}"
all_dbs_str="${POSTGRES_DATABASES[*]}"

check 'backup fails clearly without creating directory when provisioned DBs are missing' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  err=$3/backup-missing.err
  out_dir=$3/backup-missing
  ! scripts/postgres-backup.sh "$out_dir" -f compose.data.yaml 2>"$err"
  [[ ! -e $out_dir ]]
  grep -Fq "Missing expected PostgreSQL database(s) (not provisioned):" "$err"
  grep -Fq "social_db" "$err"
  grep -Fq "community_db" "$err"
  grep -Fq "commerce_db" "$err"
' _ "$fake_bin" "$legacy_dbs_str" "$work"

check 'backup fails clearly when a single provisioned DB (community_db) is missing' bash -c '
  export PATH="$1:$PATH"
  dbs=$(printf "%s\n" $2 | grep -vx community_db | tr "\n" " ")
  export FAKE_PG_DBS="postgres $dbs"
  err=$3/backup-one-missing.err
  out_dir=$3/backup-one-missing
  ! scripts/postgres-backup.sh "$out_dir" -f compose.data.yaml 2>"$err"
  [[ ! -e $out_dir ]]
  grep -Fq "community_db" "$err"
' _ "$fake_bin" "$all_dbs_str" "$work"

full_backup="$work/backup-full"
check 'backup dumps all 16 declared DBs and writes matching SHA256SUMS' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  scripts/postgres-backup.sh "$3" -f compose.data.yaml >/dev/null
  [[ -f $3/SHA256SUMS ]]
  [[ $(wc -l <"$3/SHA256SUMS") -eq 16 ]]
  for db in $2; do
    [[ -f $3/$db.dump ]]
    grep -Fq "  $db.dump" "$3/SHA256SUMS"
  done
  (cd "$3" && sha256sum -c SHA256SUMS >/dev/null)
' _ "$fake_bin" "$all_dbs_str" "$full_backup"

check 'backup warns when an unmanaged DB exists alongside managed DBs' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2 extra_custom_db"
  err=$3/backup-unmanaged.err
  scripts/postgres-backup.sh "$3/backup-unmanaged" -f compose.data.yaml >/dev/null 2>"$err"
  grep -Fq "Warning: unmanaged PostgreSQL database(s) not included in backup: extra_custom_db" "$err"
' _ "$fake_bin" "$all_dbs_str" "$work"

check 'restore restores all 16 DBs when target has all declared DBs' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-full.log
  : >"$FAKE_RESTORE_LOG"
  err=$4/restore-full.err
  scripts/postgres-restore.sh "$3" -f compose.data.yaml >/dev/null 2>"$err"
  [[ ! -s $err ]]
  [[ $(wc -l <"$FAKE_RESTORE_LOG") -eq 16 ]]
  for db in $2; do
    grep -Fxq "$db=PGDMP-FAKE:$db" "$FAKE_RESTORE_LOG"
  done
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'restore fails before pg_restore when target is missing provisioned DBs' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-target-missing.log
  : >"$FAKE_RESTORE_LOG"
  err=$4/restore-target-missing.err
  ! scripts/postgres-restore.sh "$3" -f compose.data.yaml 2>"$err"
  [[ ! -s $FAKE_RESTORE_LOG ]]
  grep -Fq "Missing target PostgreSQL database(s) (not provisioned):" "$err"
  grep -Fq "community_db" "$err"
  grep -Fq "social_db" "$err"
' _ "$fake_bin" "$legacy_dbs_str" "$full_backup" "$work"

legacy_backup="$work/backup-legacy"
mkdir -p "$legacy_backup"
for db in "${POSTGRES_LEGACY_DATABASES[@]}"; do
  cp -- "$full_backup/$db.dump" "$legacy_backup/$db.dump"
done
(
  cd -- "$legacy_backup"
  sha256sum -- "${POSTGRES_LEGACY_DATABASES[@]/%/.dump}" >SHA256SUMS
)

check 'restore accepts legacy 6-DB backup on 6-DB target and reports omitted provisioned DBs' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-legacy-6.log
  : >"$FAKE_RESTORE_LOG"
  err=$4/restore-legacy-6.err
  scripts/postgres-restore.sh "$3" -f compose.data.yaml >/dev/null 2>"$err"
  [[ $(wc -l <"$FAKE_RESTORE_LOG") -eq 6 ]]
  grep -Fq "Note: older backup omits declared provisioned database(s):" "$err"
  grep -Fq "community_db" "$err"
  grep -Fq "social_db" "$err"
' _ "$fake_bin" "$legacy_dbs_str" "$legacy_backup" "$work"

check 'restore accepts legacy 6-DB backup on 16-DB target and reports omitted provisioned DBs' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-legacy-16.log
  : >"$FAKE_RESTORE_LOG"
  err=$4/restore-legacy-16.err
  scripts/postgres-restore.sh "$3" -f compose.data.yaml >/dev/null 2>"$err"
  [[ $(wc -l <"$FAKE_RESTORE_LOG") -eq 6 ]]
  grep -Fq "Note: older backup omits declared provisioned database(s):" "$err"
' _ "$fake_bin" "$all_dbs_str" "$legacy_backup" "$work"

check 'restore rejects missing SHA256SUMS, tampered dump, missing legacy DB, unknown DB, unverified dump, and bad line' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$5/restore-bad.log
  : >"$FAKE_RESTORE_LOG"

  # Missing SHA256SUMS
  cp -r -- "$3" "$5/bad-no-sums"
  rm -- "$5/bad-no-sums/SHA256SUMS"
  ! scripts/postgres-restore.sh "$5/bad-no-sums" -f compose.data.yaml >/dev/null 2>&1

  # Tampered dump bytes
  cp -r -- "$3" "$5/bad-tampered"
  printf "corrupted\n" >>"$5/bad-tampered/community_db.dump"
  ! scripts/postgres-restore.sh "$5/bad-tampered" -f compose.data.yaml >/dev/null 2>&1

  # Missing legacy DB in SHA256SUMS
  cp -r -- "$4" "$5/bad-missing-legacy"
  rm -- "$5/bad-missing-legacy/notification_db.dump"
  grep -v "notification_db.dump" "$4/SHA256SUMS" >"$5/bad-missing-legacy/SHA256SUMS"
  ! scripts/postgres-restore.sh "$5/bad-missing-legacy" -f compose.data.yaml >/dev/null 2>&1

  # Unknown DB in SHA256SUMS
  cp -r -- "$4" "$5/bad-unknown"
  printf "PGDMP-FAKE:rogue_db\n" >"$5/bad-unknown/rogue_db.dump"
  (cd "$5/bad-unknown" && sha256sum -- rogue_db.dump >>SHA256SUMS)
  ! scripts/postgres-restore.sh "$5/bad-unknown" -f compose.data.yaml >/dev/null 2>&1

  # Unverified dump file present on disk but omitted from SHA256SUMS
  cp -r -- "$4" "$5/bad-unverified"
  cp -- "$3/community_db.dump" "$5/bad-unverified/community_db.dump"
  ! scripts/postgres-restore.sh "$5/bad-unverified" -f compose.data.yaml >/dev/null 2>&1

  # Path traversal / malformed entry
  cp -r -- "$4" "$5/bad-path"
  printf "0000000000000000000000000000000000000000000000000000000000000000  ../auth_db.dump\n" >>"$5/bad-path/SHA256SUMS"
  ! scripts/postgres-restore.sh "$5/bad-path" -f compose.data.yaml >/dev/null 2>&1

  [[ ! -s $FAKE_RESTORE_LOG ]]
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$legacy_backup" "$work"

if (( failures > 0 )); then
  printf '%s check(s) failed.\n' "$failures" >&2
  exit 1
fi
echo 'All PostgreSQL backup/restore offline checks passed.'

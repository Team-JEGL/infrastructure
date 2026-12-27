#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets run in child shells on purpose.
# Offline checks for PostgreSQL backup/restore database inventory, manifest
# integrity, unprovisioned/non-empty target protection, partial failure
# reporting, and explicit legacy 6-DB backup compatibility. No Docker daemon needed.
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

# 2. Fake docker CLI to exercise backup/restore preflight, manifest, and error paths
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

find_dbname() {
  local j
  for ((j = 0; j < ${#rest[@]}; j++)); do
    if [[ ${rest[$j]} == --dbname ]]; then
      printf '%s\n' "${rest[$((j + 1))]}"
      return 0
    fi
  done
  return 1
}

case $cmd in
  psql)
    db=$(find_dbname)
    if [[ $db == postgres ]]; then
      printf '%s\n' "${FAKE_PG_DBS:-}" | tr ' ' '\n' | sed '/^$/d' | sort
    else
      if [[ " ${FAKE_NONEMPTY_DBS:-} " == *" $db "* ]]; then
        printf '1\n'
      else
        printf '0\n'
      fi
    fi
    ;;
  pg_dump)
    db=$(find_dbname)
    if [[ -n ${FAKE_DUMP_FAIL_DB:-} && $db == "$FAKE_DUMP_FAIL_DB" ]]; then
      echo "simulated pg_dump error on $db" >&2
      exit 1
    fi
    printf 'PGDMP-FAKE:%s\n' "$db"
    ;;
  pg_restore)
    db=$(find_dbname)
    payload=$(cat)
    if [[ -n ${FAKE_RESTORE_FAIL_DB:-} && $db == "$FAKE_RESTORE_FAIL_DB" ]]; then
      echo "simulated pg_restore error on $db" >&2
      exit 1
    fi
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

check 'backup partial dump failure reports failing DB and leaves no manifest or SHA256SUMS' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_DUMP_FAIL_DB=community_db
  err=$3/backup-partial.err
  out_dir=$3/backup-partial
  ! scripts/postgres-backup.sh "$out_dir" -f compose.data.yaml 2>"$err"
  [[ ! -e $out_dir/BACKUP_MANIFEST && ! -e $out_dir/SHA256SUMS ]]
  grep -Fq "Backup failed while dumping database: community_db" "$err"
' _ "$fake_bin" "$all_dbs_str" "$work"

full_backup="$work/backup-full"
check 'backup writes format_version=2 BACKUP_MANIFEST, all 16 dumps, and matching SHA256SUMS' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  scripts/postgres-backup.sh "$3" -f compose.data.yaml >/dev/null
  [[ -f $3/BACKUP_MANIFEST && -f $3/SHA256SUMS ]]
  [[ $(head -n 1 "$3/BACKUP_MANIFEST") == "format_version=2" ]]
  [[ $(wc -l <"$3/BACKUP_MANIFEST") -eq 17 ]]
  [[ $(wc -l <"$3/SHA256SUMS") -eq 17 ]]
  grep -Fq "  BACKUP_MANIFEST" "$3/SHA256SUMS"
  for db in $2; do
    [[ -f $3/$db.dump ]]
    grep -Fxq "database=$db" "$3/BACKUP_MANIFEST"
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

check 'restore restores all 16 DBs from format_version=2 backup on empty target' bash -c '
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

check 'restore supports historical valid format_version=2 backup with fewer declared DBs and reports omitted ones' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-hist-v2.log
  : >"$FAKE_RESTORE_LOG"
  dir=$4/backup-hist-v2
  cp -r -- "$3" "$dir"
  rm -- "$dir/commerce_db.dump"
  grep -vx "database=commerce_db" "$3/BACKUP_MANIFEST" >"$dir/BACKUP_MANIFEST"
  (
    cd -- "$dir"
    dbs=()
    while IFS= read -r line; do
      [[ $line == database=* ]] && dbs+=("${line#database=}")
    done <BACKUP_MANIFEST
    sha256sum -- BACKUP_MANIFEST "${dbs[@]/%/.dump}" >SHA256SUMS
  )
  err=$4/restore-hist-v2.err
  scripts/postgres-restore.sh "$dir" -f compose.data.yaml >/dev/null 2>"$err"
  [[ $(wc -l <"$FAKE_RESTORE_LOG") -eq 15 ]]
  grep -Fq "Note: format_version=2 backup omits currently declared provisioned database(s): commerce_db" "$err"
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'regression: simultaneous omission of dump file and its SHA256SUMS line fails before any restore' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-both-omitted.log
  : >"$FAKE_RESTORE_LOG"
  dir=$4/bad-both-omitted
  cp -r -- "$3" "$dir"
  rm -- "$dir/community_db.dump"
  grep -v "  community_db.dump$" "$3/SHA256SUMS" >"$dir/SHA256SUMS"
  err=$4/restore-both-omitted.err
  ! scripts/postgres-restore.sh "$dir" -f compose.data.yaml >/dev/null 2>"$err"
  [[ ! -s $FAKE_RESTORE_LOG ]]
  grep -Fq "Database(s) listed in BACKUP_MANIFEST are missing from SHA256SUMS: community_db" "$err"
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'regression: missing BACKUP_MANIFEST metadata fails both without and with --legacy-6db on 16-DB backup' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-no-manifest.log
  : >"$FAKE_RESTORE_LOG"

  # Case A: BACKUP_MANIFEST file deleted while SHA256SUMS still mentions it
  dir_a=$4/bad-no-manifest-a
  cp -r -- "$3" "$dir_a"
  rm -- "$dir_a/BACKUP_MANIFEST"
  err_a=$4/restore-no-manifest-a.err
  ! scripts/postgres-restore.sh "$dir_a" -f compose.data.yaml >/dev/null 2>"$err_a"
  grep -Fq "Missing backup metadata (BACKUP_MANIFEST):" "$err_a"

  # Case B: Both BACKUP_MANIFEST file and its SHA256SUMS row deleted from 16-DB backup
  dir_b=$4/bad-no-manifest-b
  cp -r -- "$3" "$dir_b"
  rm -- "$dir_b/BACKUP_MANIFEST"
  grep -v "  BACKUP_MANIFEST$" "$3/SHA256SUMS" >"$dir_b/SHA256SUMS"
  ! scripts/postgres-restore.sh "$dir_b" -f compose.data.yaml >/dev/null 2>&1
  ! scripts/postgres-restore.sh --legacy-6db "$dir_b" -f compose.data.yaml >/dev/null 2>&1

  # Case C: Unsupported format_version or edited manifest without checksum match
  dir_c=$4/bad-version
  cp -r -- "$3" "$dir_c"
  sed "1s/^format_version=2$/format_version=99/" "$3/BACKUP_MANIFEST" >"$dir_c/BACKUP_MANIFEST"
  ! scripts/postgres-restore.sh "$dir_c" -f compose.data.yaml >/dev/null 2>&1

  dir_d=$4/bad-manifest-tampered
  cp -r -- "$3" "$dir_d"
  grep -vx "database=community_db" "$3/BACKUP_MANIFEST" >"$dir_d/BACKUP_MANIFEST"
  ! scripts/postgres-restore.sh "$dir_d" -f compose.data.yaml >/dev/null 2>&1

  # Case D: BACKUP_MANIFEST present but omitted from SHA256SUMS
  dir_e=$4/bad-manifest-unhashed
  cp -r -- "$3" "$dir_e"
  grep -v "  BACKUP_MANIFEST$" "$3/SHA256SUMS" >"$dir_e/SHA256SUMS"
  ! scripts/postgres-restore.sh "$dir_e" -f compose.data.yaml >/dev/null 2>&1

  [[ ! -s $FAKE_RESTORE_LOG ]]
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

check 'restore refuses non-empty target DB before touching any database' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_NONEMPTY_DBS="auth_db community_db"
  export FAKE_RESTORE_LOG=$4/restore-nonempty.log
  : >"$FAKE_RESTORE_LOG"
  err=$4/restore-nonempty.err
  ! scripts/postgres-restore.sh "$3" -f compose.data.yaml 2>"$err"
  [[ ! -s $FAKE_RESTORE_LOG ]]
  grep -Fq "Refusing to restore into non-empty target PostgreSQL database(s): auth_db community_db" "$err"
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'restore partial failure reports failed DB and already-restored DBs without hiding state' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_FAIL_DB=reward_db
  export FAKE_RESTORE_LOG=$4/restore-partial.log
  : >"$FAKE_RESTORE_LOG"
  err=$4/restore-partial.err
  ! scripts/postgres-restore.sh "$3" -f compose.data.yaml 2>"$err"
  grep -Fq "Restore failed on database: reward_db" "$err"
  grep -Fq "Partial restore state: already restored database(s): auth_db user_db" "$err"
  grep -Fq "Do not rerun restore against this partially restored volume" "$err"
  [[ $(wc -l <"$FAKE_RESTORE_LOG") -eq 2 ]]
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

legacy_backup="$work/backup-legacy"
mkdir -p "$legacy_backup"
for db in "${POSTGRES_LEGACY_DATABASES[@]}"; do
  cp -- "$full_backup/$db.dump" "$legacy_backup/$db.dump"
done
(
  cd -- "$legacy_backup"
  sha256sum -- "${POSTGRES_LEGACY_DATABASES[@]/%/.dump}" >SHA256SUMS
)

check 'legacy 6-DB backup is rejected without explicit --legacy-6db flag' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-legacy-implicit.log
  : >"$FAKE_RESTORE_LOG"
  err=$4/restore-legacy-implicit.err
  ! scripts/postgres-restore.sh "$3" -f compose.data.yaml >/dev/null 2>"$err"
  [[ ! -s $FAKE_RESTORE_LOG ]]
  grep -Fq "Missing backup metadata (BACKUP_MANIFEST):" "$err"
  grep -Fq -- "--legacy-6db" "$err"
' _ "$fake_bin" "$legacy_dbs_str" "$legacy_backup" "$work"

check 'explicit --legacy-6db restores exact 6-DB legacy backup on 6-DB and 16-DB targets' bash -c '
  export PATH="$1:$PATH"
  export FAKE_RESTORE_LOG=$5/restore-legacy-6.log
  : >"$FAKE_RESTORE_LOG"
  err6=$5/restore-legacy-6.err
  FAKE_PG_DBS="postgres $2" scripts/postgres-restore.sh --legacy-6db "$4" -f compose.data.yaml >/dev/null 2>"$err6"
  [[ $(wc -l <"$FAKE_RESTORE_LOG") -eq 6 ]]
  grep -Fq "Note: restoring legacy 6-DB backup (--legacy-6db); omitted declared provisioned database(s):" "$err6"
  grep -Fq "community_db" "$err6"
  grep -Fq "social_db" "$err6"

  export FAKE_RESTORE_LOG=$5/restore-legacy-16.log
  : >"$FAKE_RESTORE_LOG"
  err16=$5/restore-legacy-16.err
  FAKE_PG_DBS="postgres $3" scripts/postgres-restore.sh --legacy-6db "$4" -f compose.data.yaml >/dev/null 2>"$err16"
  [[ $(wc -l <"$FAKE_RESTORE_LOG") -eq 6 ]]
  grep -Fq "Note: restoring legacy 6-DB backup (--legacy-6db);" "$err16"
' _ "$fake_bin" "$legacy_dbs_str" "$all_dbs_str" "$legacy_backup" "$work"

check 'explicit --legacy-6db rejects v2 manifest backups, 5-DB backups, 7-DB backups, and extra dump files' bash -c '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$5/restore-legacy-bad.log
  : >"$FAKE_RESTORE_LOG"

  # v2 backup with BACKUP_MANIFEST
  ! scripts/postgres-restore.sh --legacy-6db "$3" -f compose.data.yaml >/dev/null 2>&1

  # 5-DB legacy backup (missing notification_db)
  cp -r -- "$4" "$5/legacy-5db"
  rm -- "$5/legacy-5db/notification_db.dump"
  grep -v "  notification_db.dump$" "$4/SHA256SUMS" >"$5/legacy-5db/SHA256SUMS"
  ! scripts/postgres-restore.sh --legacy-6db "$5/legacy-5db" -f compose.data.yaml >/dev/null 2>&1

  # 7-DB backup (6 legacy + social_db without manifest)
  cp -r -- "$4" "$5/legacy-7db"
  cp -- "$3/social_db.dump" "$5/legacy-7db/social_db.dump"
  (cd "$5/legacy-7db" && sha256sum -- social_db.dump >>SHA256SUMS)
  ! scripts/postgres-restore.sh --legacy-6db "$5/legacy-7db" -f compose.data.yaml >/dev/null 2>&1

  # 6-DB legacy backup with stray unverified community_db.dump
  cp -r -- "$4" "$5/legacy-stray"
  cp -- "$3/community_db.dump" "$5/legacy-stray/community_db.dump"
  ! scripts/postgres-restore.sh --legacy-6db "$5/legacy-stray" -f compose.data.yaml >/dev/null 2>&1

  [[ ! -s $FAKE_RESTORE_LOG ]]
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$legacy_backup" "$work"

check 'restore rejects missing SHA256SUMS, tampered dump, unknown DB, unverified dump, and bad line' bash -c '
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

  # Unknown DB in BACKUP_MANIFEST & SHA256SUMS
  cp -r -- "$3" "$5/bad-unknown"
  printf "PGDMP-FAKE:rogue_db\n" >"$5/bad-unknown/rogue_db.dump"
  printf "database=rogue_db\n" >>"$5/bad-unknown/BACKUP_MANIFEST"
  (cd "$5/bad-unknown" && sha256sum -- BACKUP_MANIFEST *_db.dump >SHA256SUMS)
  ! scripts/postgres-restore.sh "$5/bad-unknown" -f compose.data.yaml >/dev/null 2>&1

  # Unverified stray *_db.dump file on disk
  cp -r -- "$3" "$5/bad-stray"
  printf "PGDMP-FAKE:stray_db\n" >"$5/bad-stray/stray_db.dump"
  ! scripts/postgres-restore.sh "$5/bad-stray" -f compose.data.yaml >/dev/null 2>&1

  # Path traversal / malformed entry in SHA256SUMS
  cp -r -- "$4" "$5/bad-path"
  printf "0000000000000000000000000000000000000000000000000000000000000000  ../auth_db.dump\n" >>"$5/bad-path/SHA256SUMS"
  ! scripts/postgres-restore.sh --legacy-6db "$5/bad-path" -f compose.data.yaml >/dev/null 2>&1

  [[ ! -s $FAKE_RESTORE_LOG ]]
' _ "$fake_bin" "$all_dbs_str" "$full_backup" "$legacy_backup" "$work"

if (( failures > 0 )); then
  printf '%s check(s) failed.\n' "$failures" >&2
  exit 1
fi
echo 'All PostgreSQL backup/restore offline checks passed.'

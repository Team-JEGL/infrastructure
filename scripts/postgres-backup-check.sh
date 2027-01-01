#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets run in child shells on purpose.
# Offline checks for PostgreSQL backup/restore database inventory, manifest
# integrity, unprovisioned/non-empty target protection, partial failure
# reporting, and explicit legacy 6-DB backup compatibility. No Docker daemon needed.
set -euo pipefail
unset BASH_ENV

cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT TERM

# shellcheck source=scripts/postgres-databases.sh
source scripts/postgres-databases.sh

expect_fail() {
  local expected_rc=$1 out_file=$2 expected_msg=$3
  shift 3
  local rc=0
  if "$@" >"$out_file" 2>&1; then
    printf 'Unexpected success (expected exit %s): %s\n' "$expected_rc" "$*" >&2
    cat "$out_file" >&2
    return 1
  else
    rc=$?
  fi
  if [[ $rc -ne $expected_rc ]]; then
    printf 'Unexpected exit status %s (expected %s) for: %s\n' "$rc" "$expected_rc" "$*" >&2
    cat "$out_file" >&2
    return 1
  fi
  if [[ -n $expected_msg ]] && ! grep -Fq -- "$expected_msg" "$out_file"; then
    printf 'Missing expected error message %q in %s\n' "$expected_msg" "$out_file" >&2
    cat "$out_file" >&2
    return 1
  fi
}

# Use synthetic files to test both architectures without fetching release assets.
(
  mkdir "$work/age"
  cp scripts/age-archive.sh "$work/age/"
  cd "$work/age"
  # shellcheck disable=SC2329 # Called by the child Bash process via export -f.
  uname() { echo "$machine"; }
  export -f uname
  export machine
  for machine in aarch64 x86_64; do
    if [[ $machine == aarch64 ]]; then arch=arm64; else arch=amd64; fi
    archive="age-v1.2.1-linux-$arch.tar.gz"
    [[ $(bash age-archive.sh) == "$archive" ]]
    printf '%s' "$arch" >"$archive"
    sha256sum "$archive" >>age.sha256
    bash age-archive.sh .
    echo damaged >>"$archive"
    if bash age-archive.sh . >/dev/null 2>&1; then exit 1; fi
  done
  machine=unknown
  expect_fail 1 "$work/unsupported" 'Unsupported age architecture' bash age-archive.sh
)

expect_restore_fail() {
  local expected_rc=$1 expected_calls=$2 out_file=$3 expected_msg=$4
  shift 4
  : >"$FAKE_RESTORE_LOG"
  expect_fail "$expected_rc" "$out_file" "$expected_msg" "$@"
  if grep -Fq -- 'Restore complete.' "$out_file"; then
    printf 'Unexpected Restore complete. output on failure for: %s\n' "$*" >&2
    cat "$out_file" >&2
    return 1
  fi
  local actual_calls
  actual_calls=$(wc -l <"$FAKE_RESTORE_LOG")
  if [[ $actual_calls -ne $expected_calls ]]; then
    printf 'Unexpected pg_restore call count %s (expected %s) for: %s\n' \
      "$actual_calls" "$expected_calls" "$*" >&2
    cat "$FAKE_RESTORE_LOG" >&2
    return 1
  fi
}

assert_no_match() {
  local pattern=$1 file=$2
  if grep -Eq -- "$pattern" "$file"; then
    printf 'Unexpected match for %q in %s\n' "$pattern" "$file" >&2
    return 1
  fi
}

export -f expect_fail expect_restore_fail assert_no_match

failures=0
check() {
  local name=$1 body=$2
  shift 2
  if bash -euo pipefail -c "$body" _ "$@"; then
    printf 'PASS %s\n' "$name"
  else
    printf 'FAIL %s\n' "$name"
    failures=$((failures + 1))
  fi
}

# 1. Inventory consistency and single source of truth
postgres_load_databases

check 'provision-databases.txt matches POSTGRES_PROVISION_SERVICES' '
  source scripts/postgres-databases.sh
  postgres_load_databases
  diff -u config/postgres/provision-databases.txt <(printf "%s\n" "${POSTGRES_PROVISION_SERVICES[@]}")
'

check 'POSTGRES_DATABASES includes all legacy and provisioned databases (incl. community_db, social_db)' '
  source scripts/postgres-databases.sh
  postgres_load_databases
  expected=("${POSTGRES_LEGACY_SERVICES[@]/%/_db}" "${POSTGRES_PROVISION_SERVICES[@]/%/_db}")
  diff -u <(printf "%s\n" "${expected[@]}") <(printf "%s\n" "${POSTGRES_DATABASES[@]}")
  printf "%s\n" "${POSTGRES_DATABASES[@]}" | grep -Fxq community_db
  printf "%s\n" "${POSTGRES_DATABASES[@]}" | grep -Fxq social_db
'

check 'postgres-init.sh legacy loops match POSTGRES_LEGACY_SERVICES' '
  source scripts/postgres-databases.sh
  expected="for service in ${POSTGRES_LEGACY_SERVICES[*]}; do"
  count=$(grep -Fxc "$expected" scripts/postgres-init.sh)
  [[ $count -eq 2 ]]
  total=$(grep -Ec "^[[:space:]]*for service in " scripts/postgres-init.sh)
  [[ $total -eq 2 ]]
'

check 'provision, backup, restore, and data-smoke share postgres-databases.sh without hardcoded DB lists' '
  for script in scripts/postgres-provision.sh scripts/postgres-backup.sh scripts/postgres-restore.sh scripts/data-smoke.sh; do
    grep -Fq "postgres-databases.sh" "$script"
    assert_no_match "^[[:space:]]*(databases|migration|legacy)=\([^\"$]" "$script"
  done
  for script in scripts/postgres-backup.sh scripts/postgres-restore.sh; do
    assert_no_match "(auth_db|user_db|reward_db|challenge_db|badge_db|notification_db|social_db|community_db)" "$script"
  done
'

check 'adding a service to provision declaration automatically extends POSTGRES_DATABASES' '
  source scripts/postgres-databases.sh
  tmp=$1
  cp config/postgres/provision-databases.txt "$tmp"
  printf "analytics\n" >>"$tmp"
  postgres_load_databases_from "$tmp"
  printf "%s\n" "${POSTGRES_DATABASES[@]}" | grep -Fxq analytics_db
' "$work/provision-extended.txt"

check 'invalid, empty, legacy, and duplicate provision declarations are rejected' '
  source scripts/postgres-databases.sh
  dir=$1
  : >"$dir/empty.txt"
  expect_fail 1 "$dir/empty.err" "Empty provisioning declaration" \
    postgres_load_provision_services_from "$dir/empty.txt"
  printf "Bad-Name\n" >"$dir/invalid.txt"
  expect_fail 1 "$dir/invalid.err" "Invalid service name in provisioning declaration" \
    postgres_load_provision_services_from "$dir/invalid.txt"
  printf "auth\n" >"$dir/legacy.txt"
  expect_fail 1 "$dir/legacy.err" "Legacy service is outside the provisioning declaration: auth" \
    postgres_load_provision_services_from "$dir/legacy.txt"
  printf "social\nsocial\n" >"$dir/dup.txt"
  expect_fail 1 "$dir/dup.err" "Duplicate service in provisioning declaration: social" \
    postgres_load_provision_services_from "$dir/dup.txt"
' "$work"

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

check 'backup fails clearly without creating directory when provisioned DBs are missing' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  err=$3/backup-missing.err
  out_dir=$3/backup-missing
  expect_fail 1 "$err" "Missing expected PostgreSQL database(s) (not provisioned):" \
    scripts/postgres-backup.sh "$out_dir" -f compose.data.yaml
  [[ ! -e $out_dir ]]
  grep -Fq "social_db" "$err"
  grep -Fq "community_db" "$err"
  grep -Fq "commerce_db" "$err"
  assert_no_match "Backup complete\." "$err"
' "$fake_bin" "$legacy_dbs_str" "$work"

check 'backup fails clearly when a single provisioned DB (community_db) is missing' '
  export PATH="$1:$PATH"
  dbs=$(printf "%s\n" $2 | grep -vx community_db | tr "\n" " ")
  export FAKE_PG_DBS="postgres $dbs"
  err=$3/backup-one-missing.err
  out_dir=$3/backup-one-missing
  expect_fail 1 "$err" "Missing expected PostgreSQL database(s) (not provisioned): community_db" \
    scripts/postgres-backup.sh "$out_dir" -f compose.data.yaml
  [[ ! -e $out_dir ]]
  assert_no_match "Backup complete\." "$err"
' "$fake_bin" "$all_dbs_str" "$work"

check 'backup partial dump failure reports failing DB and leaves no manifest or SHA256SUMS' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_DUMP_FAIL_DB=community_db
  err=$3/backup-partial.err
  out_dir=$3/backup-partial
  expect_fail 1 "$err" "Backup failed while dumping database: community_db" \
    scripts/postgres-backup.sh "$out_dir" -f compose.data.yaml
  [[ ! -e $out_dir/BACKUP_MANIFEST && ! -e $out_dir/SHA256SUMS ]]
  assert_no_match "Backup complete\." "$err"
' "$fake_bin" "$all_dbs_str" "$work"

full_backup="$work/backup-full"
check 'backup writes format_version=2 BACKUP_MANIFEST, all 16 dumps, and matching SHA256SUMS' '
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
' "$fake_bin" "$all_dbs_str" "$full_backup"

check 'backup warns when an unmanaged DB exists alongside managed DBs' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2 extra_custom_db"
  err=$3/backup-unmanaged.err
  scripts/postgres-backup.sh "$3/backup-unmanaged" -f compose.data.yaml >/dev/null 2>"$err"
  grep -Fq "Warning: unmanaged PostgreSQL database(s) not included in backup: extra_custom_db" "$err"
' "$fake_bin" "$all_dbs_str" "$work"

check 'restore restores all 16 DBs from format_version=2 backup on empty target' '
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
' "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'restore supports historical valid format_version=2 backup with fewer declared DBs and reports omitted ones' '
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
' "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'regression: simultaneous omission of dump file and its SHA256SUMS line fails before any restore' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-both-omitted.log
  dir=$4/bad-both-omitted
  cp -r -- "$3" "$dir"
  rm -- "$dir/community_db.dump"
  grep -v "  community_db.dump$" "$3/SHA256SUMS" >"$dir/SHA256SUMS"
  expect_restore_fail 1 0 "$4/restore-both-omitted.err" \
    "Database(s) listed in BACKUP_MANIFEST are missing from SHA256SUMS: community_db" \
    scripts/postgres-restore.sh "$dir" -f compose.data.yaml
' "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'regression: missing BACKUP_MANIFEST metadata fails both without and with --legacy-6db on 16-DB backup' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-no-manifest.log

  # Case A: BACKUP_MANIFEST file deleted while SHA256SUMS still mentions it
  dir_a=$4/bad-no-manifest-a
  cp -r -- "$3" "$dir_a"
  rm -- "$dir_a/BACKUP_MANIFEST"
  expect_restore_fail 1 0 "$4/restore-no-manifest-a.err" \
    "Missing backup metadata (BACKUP_MANIFEST):" \
    scripts/postgres-restore.sh "$dir_a" -f compose.data.yaml

  # Case B: Both BACKUP_MANIFEST file and its SHA256SUMS row deleted from 16-DB backup
  dir_b=$4/bad-no-manifest-b
  cp -r -- "$3" "$dir_b"
  rm -- "$dir_b/BACKUP_MANIFEST"
  grep -v "  BACKUP_MANIFEST$" "$3/SHA256SUMS" >"$dir_b/SHA256SUMS"
  expect_restore_fail 1 0 "$4/restore-no-manifest-b1.err" \
    "Missing backup metadata (BACKUP_MANIFEST):" \
    scripts/postgres-restore.sh "$dir_b" -f compose.data.yaml
  expect_restore_fail 1 0 "$4/restore-no-manifest-b2.err" \
    "--legacy-6db only accepts the exact 6 initial databases" \
    scripts/postgres-restore.sh --legacy-6db "$dir_b" -f compose.data.yaml

  # Case C: Unsupported format_version
  dir_c=$4/bad-version
  cp -r -- "$3" "$dir_c"
  sed "1s/^format_version=2$/format_version=99/" "$3/BACKUP_MANIFEST" >"$dir_c/BACKUP_MANIFEST"
  expect_restore_fail 1 0 "$4/restore-bad-version.err" \
    "Unsupported or missing format_version in" \
    scripts/postgres-restore.sh "$dir_c" -f compose.data.yaml

  # Case D: Edited manifest (missing DB still present in SHA256SUMS)
  dir_d=$4/bad-manifest-tampered
  cp -r -- "$3" "$dir_d"
  grep -vx "database=community_db" "$3/BACKUP_MANIFEST" >"$dir_d/BACKUP_MANIFEST"
  expect_restore_fail 1 0 "$4/restore-manifest-tampered.err" \
    "Database(s) listed in SHA256SUMS are missing from BACKUP_MANIFEST: community_db" \
    scripts/postgres-restore.sh "$dir_d" -f compose.data.yaml

  # Case E: Manifest content altered (reordered DBs) without matching SHA256SUMS hash
  dir_e=$4/bad-manifest-reordered
  cp -r -- "$3" "$dir_e"
  {
    head -n 1 "$3/BACKUP_MANIFEST"
    tail -n +2 "$3/BACKUP_MANIFEST" | tac
  } >"$dir_e/BACKUP_MANIFEST"
  expect_restore_fail 1 0 "$4/restore-manifest-reordered.err" \
    "SHA256SUMS differ:" \
    scripts/postgres-restore.sh "$dir_e" -f compose.data.yaml

  # Case F: BACKUP_MANIFEST present but omitted from SHA256SUMS
  dir_f=$4/bad-manifest-unhashed
  cp -r -- "$3" "$dir_f"
  grep -v "  BACKUP_MANIFEST$" "$3/SHA256SUMS" >"$dir_f/SHA256SUMS"
  expect_restore_fail 1 0 "$4/restore-manifest-unhashed.err" \
    "BACKUP_MANIFEST is not covered by" \
    scripts/postgres-restore.sh "$dir_f" -f compose.data.yaml
' "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'restore fails before pg_restore when target is missing provisioned DBs' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-target-missing.log
  err=$4/restore-target-missing.err
  expect_restore_fail 1 0 "$err" \
    "Missing target PostgreSQL database(s) (not provisioned):" \
    scripts/postgres-restore.sh "$3" -f compose.data.yaml
  grep -Fq "community_db" "$err"
  grep -Fq "social_db" "$err"
' "$fake_bin" "$legacy_dbs_str" "$full_backup" "$work"

check 'restore refuses non-empty target DB before touching any database' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_NONEMPTY_DBS="auth_db community_db"
  export FAKE_RESTORE_LOG=$4/restore-nonempty.log
  expect_restore_fail 1 0 "$4/restore-nonempty.err" \
    "Refusing to restore into non-empty target PostgreSQL database(s): auth_db community_db" \
    scripts/postgres-restore.sh "$3" -f compose.data.yaml
' "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

check 'restore partial failure reports failed DB and already-restored DBs without hiding state' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_FAIL_DB=reward_db
  export FAKE_RESTORE_LOG=$4/restore-partial.log
  err=$4/restore-partial.err
  expect_restore_fail 1 2 "$err" \
    "Restore failed on database: reward_db" \
    scripts/postgres-restore.sh "$3" -f compose.data.yaml
  grep -Fq "Partial restore state: already restored database(s): auth_db user_db" "$err"
  grep -Fq "Do not rerun restore against this partially restored volume" "$err"
' "$fake_bin" "$all_dbs_str" "$full_backup" "$work"

legacy_backup="$work/backup-legacy"
mkdir -p "$legacy_backup"
for db in "${POSTGRES_LEGACY_DATABASES[@]}"; do
  cp -- "$full_backup/$db.dump" "$legacy_backup/$db.dump"
done
(
  cd -- "$legacy_backup"
  sha256sum -- "${POSTGRES_LEGACY_DATABASES[@]/%/.dump}" >SHA256SUMS
)

check 'legacy 6-DB backup is rejected without explicit --legacy-6db flag' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$4/restore-legacy-implicit.log
  err=$4/restore-legacy-implicit.err
  expect_restore_fail 1 0 "$err" \
    "Missing backup metadata (BACKUP_MANIFEST):" \
    scripts/postgres-restore.sh "$3" -f compose.data.yaml
  grep -Fq -- "--legacy-6db" "$err"
' "$fake_bin" "$legacy_dbs_str" "$legacy_backup" "$work"

check 'explicit --legacy-6db restores exact 6-DB legacy backup on 6-DB and 16-DB targets' '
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
' "$fake_bin" "$legacy_dbs_str" "$all_dbs_str" "$legacy_backup" "$work"

check 'explicit --legacy-6db rejects v2 manifest backups, 5-DB backups, 7-DB backups, and extra dump files' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$5/restore-legacy-bad.log

  # v2 backup with BACKUP_MANIFEST
  expect_restore_fail 1 0 "$5/legacy-v2.err" \
    "--legacy-6db cannot be used with a format_version=2 backup containing BACKUP_MANIFEST:" \
    scripts/postgres-restore.sh --legacy-6db "$3" -f compose.data.yaml

  # 5-DB legacy backup (missing notification_db)
  cp -r -- "$4" "$5/legacy-5db"
  rm -- "$5/legacy-5db/notification_db.dump"
  grep -v "  notification_db.dump$" "$4/SHA256SUMS" >"$5/legacy-5db/SHA256SUMS"
  expect_restore_fail 1 0 "$5/legacy-5db.err" \
    "--legacy-6db requires all 6 initial PostgreSQL database(s); missing: notification_db" \
    scripts/postgres-restore.sh --legacy-6db "$5/legacy-5db" -f compose.data.yaml

  # 7-DB backup (6 legacy + social_db without manifest)
  cp -r -- "$4" "$5/legacy-7db"
  cp -- "$3/social_db.dump" "$5/legacy-7db/social_db.dump"
  (cd "$5/legacy-7db" && sha256sum -- social_db.dump >>SHA256SUMS)
  expect_restore_fail 1 0 "$5/legacy-7db.err" \
    "--legacy-6db only accepts the exact 6 initial databases" \
    scripts/postgres-restore.sh --legacy-6db "$5/legacy-7db" -f compose.data.yaml

  # 6-DB legacy backup with stray unverified community_db.dump
  cp -r -- "$4" "$5/legacy-stray"
  cp -- "$3/community_db.dump" "$5/legacy-stray/community_db.dump"
  expect_restore_fail 1 0 "$5/legacy-stray.err" \
    "Unverified dump file(s) present in legacy backup directory: community_db.dump" \
    scripts/postgres-restore.sh --legacy-6db "$5/legacy-stray" -f compose.data.yaml
' "$fake_bin" "$all_dbs_str" "$full_backup" "$legacy_backup" "$work"

check 'restore rejects missing SHA256SUMS, tampered dump, unknown DB, unverified dump, and bad line' '
  export PATH="$1:$PATH"
  export FAKE_PG_DBS="postgres $2"
  export FAKE_RESTORE_LOG=$5/restore-bad.log

  # Missing SHA256SUMS
  cp -r -- "$3" "$5/bad-no-sums"
  rm -- "$5/bad-no-sums/SHA256SUMS"
  expect_restore_fail 1 0 "$5/bad-no-sums.err" \
    "Incomplete or unreadable backup (missing SHA256SUMS):" \
    scripts/postgres-restore.sh "$5/bad-no-sums" -f compose.data.yaml

  # Tampered dump bytes
  cp -r -- "$3" "$5/bad-tampered"
  printf "corrupted\n" >>"$5/bad-tampered/community_db.dump"
  expect_restore_fail 1 0 "$5/bad-tampered.err" \
    "SHA256SUMS differ:" \
    scripts/postgres-restore.sh "$5/bad-tampered" -f compose.data.yaml

  # Unknown DB in BACKUP_MANIFEST & SHA256SUMS
  cp -r -- "$3" "$5/bad-unknown"
  printf "PGDMP-FAKE:rogue_db\n" >"$5/bad-unknown/rogue_db.dump"
  printf "database=rogue_db\n" >>"$5/bad-unknown/BACKUP_MANIFEST"
  (cd "$5/bad-unknown" && sha256sum -- BACKUP_MANIFEST *_db.dump >SHA256SUMS)
  expect_restore_fail 1 0 "$5/bad-unknown.err" \
    "Unknown database in" \
    scripts/postgres-restore.sh "$5/bad-unknown" -f compose.data.yaml

  # Unverified stray *_db.dump file on disk
  cp -r -- "$3" "$5/bad-stray"
  printf "PGDMP-FAKE:stray_db\n" >"$5/bad-stray/stray_db.dump"
  expect_restore_fail 1 0 "$5/bad-stray.err" \
    "Unverified dump file(s) not listed in BACKUP_MANIFEST: stray_db.dump" \
    scripts/postgres-restore.sh "$5/bad-stray" -f compose.data.yaml

  # Path traversal / malformed entry in SHA256SUMS
  cp -r -- "$4" "$5/bad-path"
  printf "0000000000000000000000000000000000000000000000000000000000000000  ../auth_db.dump\n" >>"$5/bad-path/SHA256SUMS"
  expect_restore_fail 1 0 "$5/bad-path.err" \
    "Invalid entry in legacy backup" \
    scripts/postgres-restore.sh --legacy-6db "$5/bad-path" -f compose.data.yaml
' "$fake_bin" "$all_dbs_str" "$full_backup" "$legacy_backup" "$work"

if (( failures > 0 )); then
  printf '%s check(s) failed.\n' "$failures" >&2
  exit 1
fi
echo 'All PostgreSQL backup/restore offline checks passed.'

if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  shellcheck scripts/postgres-offsite-check.sh scripts/age-archive.sh
  timeout 360 bash scripts/postgres-offsite-check.sh
fi

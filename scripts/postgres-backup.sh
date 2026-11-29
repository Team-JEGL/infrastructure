#!/usr/bin/env bash
set -euo pipefail
umask 077

if (( $# == 0 )); then
  echo "Usage: $0 NEW_BACKUP_DIRECTORY [docker compose options...]" >&2
  exit 2
fi

backup_dir=$1
shift
compose=(docker compose "$@")
mkdir -- "$backup_dir"
databases=(auth_db user_db reward_db challenge_db badge_db notification_db)

for database in "${databases[@]}"; do
  "${compose[@]}" exec -T --user postgres postgres \
    pg_dump --username postgres --format custom --dbname "$database" >"$backup_dir/$database.dump"
done

(
  cd -- "$backup_dir"
  sha256sum -- "${databases[@]/%/.dump}" >SHA256SUMS.incomplete
  mv -- SHA256SUMS.incomplete SHA256SUMS
)
echo 'Backup complete.'

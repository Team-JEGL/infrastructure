#!/usr/bin/env bash
set -euo pipefail

if (( $# == 0 )); then
  echo "Usage: $0 BACKUP_DIRECTORY [docker compose options...]" >&2
  exit 2
fi

backup_dir=$1
shift
compose=(docker compose "$@")
databases=(auth_db user_db reward_db challenge_db badge_db notification_db)

# Keep the working directory for Compose file and env-file resolution.
(
  cd -- "$backup_dir"
  sha256sum -- "${databases[@]/%/.dump}" | cmp - SHA256SUMS
)

for database in "${databases[@]}"; do
  "${compose[@]}" exec -T --user postgres postgres \
    pg_restore --exit-on-error --single-transaction --username postgres --dbname "$database" \
    <"$backup_dir/$database.dump"
done

echo 'Restore complete.'

#!/usr/bin/env bash
# Usage: launch-monitor.sh POSTGRES_CONTAINER KAFKA_CONTAINER ADMIN_PROPERTIES_IN_BROKER
# 0 healthy, 1 threshold exceeded, 2 unavailable. Only aggregate metrics on stdout.
set -Eeuo pipefail
trap 'echo "Launch monitor unavailable" >&2; exit 2' ERR
pg=${1:?postgres container} broker=${2:?kafka container} admin=${3:?admin properties}
max_count=${MAX_PENDING-100} max_age=${MAX_AGE_SECONDS-120} window=${DLT_WINDOW_SECONDS-300}
interval=60
for value in "$max_count" "$max_age" "$window"; do
  [[ $value =~ ^(0|[1-9][0-9]{0,8})$ ]] || {
    echo "Invalid launch monitor threshold" >&2
    exit 2
  }
done
(( window >= 2 * interval )) || {
  echo "DLT_WINDOW_SECONDS must cover at least two 60-second checks" >&2
  exit 2
}
status=0
report() {
  local metric=$1 count=$2 age=$3 recent=$4
  [[ $metric =~ ^[a-z._-]+$ && $count =~ ^[0-9]+$ && $age =~ ^[0-9]+$ && $recent =~ ^[0-9]+$ ]] || exit 2
  printf '%s count=%s oldest_seconds=%s recent_dlt=%s\n' "$metric" "$count" "$age" "$recent"
  if [[ $metric == dlt.* ]]; then
    if (( recent > 0 )); then status=1; fi
  elif (( count > max_count || age > max_age )); then
    status=1
  fi
}
queue() {
  local row count age recent pending pending_age stalled unknown extra=''
  if [[ $2 == delivery_inbox ]]; then
    extra=", count(*) FILTER (WHERE state='FAILED' AND updated_at >= now()-interval '$window seconds'),
      count(*) FILTER (WHERE state='READY'),
      greatest(0, floor(extract(epoch from now()-(min(created_at) FILTER (WHERE state='READY')))))::bigint,
      count(*) FILTER (WHERE state='SENDING'
        AND updated_at < now()-interval '$max_age seconds'
        AND updated_at >= now()-interval '$max_age seconds'-interval '$window seconds'),
      count(*) FILTER (WHERE state='SENDING'
        AND (failure_reason='ACCEPTANCE_UNKNOWN' OR updated_at < now()-interval '$max_age seconds'))"
  fi
  row=$(timeout 15 docker exec --user postgres -e PGOPTIONS=-cdefault_transaction_read_only=on "$pg" \
    psql -XqAt -v ON_ERROR_STOP=1 -d "$1" -c \
    "SELECT count(*), greatest(0, floor(extract(epoch from now()-min($3))))::bigint $extra FROM $2 WHERE $4" 2>/dev/null)
  IFS='|' read -r count age recent pending pending_age stalled unknown <<<"$row"
  if [[ $2 == delivery_inbox ]]; then
    local field
    for field in "$count" "$age" "$recent" "$pending" "$pending_age" "$stalled" "$unknown"; do
      [[ $field =~ ^[0-9]+$ ]] || exit 2
    done
    printf 'delivery_inbox count=%s oldest_seconds=%s recent_failed=%s retrying=%s recent_stalled=%s sending_unknown=%s\n' "$count" "$age" "$recent" "$pending" "$stalled" "$unknown"
    if (( recent > 0 || stalled > 0 || pending > max_count || pending_age > max_age )); then status=1; fi
    return 0
  fi
  report "$2" "$count" "$age" 0
}
queue auth_db verification_email_outbox created_at true
queue auth_db activation_outbox occurred_at 'published_at IS NULL'
queue notification_db email_request created_at 'published_at IS NULL'
queue notification_db delivery_inbox created_at "state IN ('FAILED','SENDING') OR (state='READY' AND failure_reason IS NOT NULL)"
queue user_db profile_outbox "(payload::jsonb->>'time')::timestamptz" 'published_at IS NULL'
metrics=$(timeout 90 docker exec "$broker" java -Xmx96m -cp '/opt/launch:/opt/kafka/libs/*' LaunchLag "$admin" "$window" 2>/dev/null)
rows=0
while read -r name count age recent; do
  [[ $name == dlt.* || $name == user-service-* || $name == notification-service.* ]] || continue
  report "$name" "$count" "$age" "$recent"
  rows=$((rows + 1))
done <<<"$metrics"
[[ $rows == 11 ]] || exit 2
exit "$status"

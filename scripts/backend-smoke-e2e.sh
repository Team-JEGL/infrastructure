#!/usr/bin/env bash
# shellcheck shell=bash
# Loaded by backend-smoke.sh after it creates private fixtures.
# shellcheck disable=SC2154 # Uses the smoke entry point's Compose and address arrays.
# shellcheck disable=SC2034 # The MN56 exit trap reads the recovery flags.

e2e_init() {
  # The pinned Auth client appends /api/v1/emails itself.
  sed -i 's|^auth.account.notification-url=.*|auth.account.notification-url=http://notification-service:8080|' \
    "$RESOURCE_FIXTURES/auth-service/application.properties"
  cat >>"$RESOURCE_FIXTURES/reward-service/application.properties" <<'PROPERTIES'
reward.level-policy.version=1
reward.level-policy.levels[0].level=1
reward.level-policy.levels[0].required-total-experience=0
reward.level-policy.levels[1].level=2
reward.level-policy.levels[1].required-total-experience=7
# Bound each listener attempt while the transient-failure case blocks reward_db.
spring.datasource.hikari.connection-timeout=2000
PROPERTIES
}

e2e_sql() {
  local database=$1
  shift
  timeout 15 "${compose[@]}" exec -T --user postgres postgres \
    psql -XqAt -v ON_ERROR_STOP=1 -d "$database" "$@"
}

e2e_wait() {
  local description=$1 deadline=$((SECONDS + ${e2e_wait_seconds:-90}))
  shift
  local status
  while true; do
    if "$@"; then return 0; else status=$?; fi
    if [[ $1 == e2e_dlt_count ]] && (( status == 4 )); then return 4; fi
    if (( SECONDS >= deadline )); then
      printf 'Timed out: %s\n' "$description" >&2
      return 1
    fi
    sleep 2
  done
}

e2e_api() {
  local service=$1 method=$2 path=$3 expected=$4 status
  shift 4
  status=$(curl "${curl_args[@]}" -H "@${e2e_bearer_header:-$RESOURCE_FIXTURES/bearer.header}" \
    -X "$method" -o "$RESOURCE_FIXTURES/body.json" -w '%{http_code}' \
    "http://${addresses[$service]}:8080/api/v1/$path" "$@") || return
  if [[ $status != "$expected" ]]; then
    printf '%s %s %s: HTTP %s, expected %s\n' "$service" "$method" "$path" "$status" "$expected" >&2
    return 1
  fi
  cat "$RESOURCE_FIXTURES/body.json"
}

e2e_seed() {
  if [[ ${1:-} == seed-profile ]]; then
    e2e_sql user_db -c "INSERT INTO profile
    (user_id, locale, time_zone, level, total_experience, created_at, updated_at)
    VALUES ('$test_user', 'en', 'UTC', 1, 0, now(), now())"
  fi
  e2e_sql challenge_db -v first="$first" -v second="$second" -v third="$third" <<'SQL'
INSERT INTO challenge (id, version, definition, status, created_at, updated_at)
SELECT id, 1, '{
  "title":"Integration E2E","description":"","type":"COMPLETION","participationMode":"MANUAL",
  "progressMode":"MANUAL","period":{"kind":"ALWAYS","startsAt":null,"endsAt":null},
  "target":null,"rewards":[{"kind":"EXPERIENCE","amount":7},{"kind":"POINT","amount":3}]
}', 'PUBLISHED', now(), now()
FROM (VALUES (:'first'::uuid), (:'second'::uuid), (:'third'::uuid)) AS fixture(id);
SQL
}

e2e_join() {
  local challenge=$1 join_key=$2
  e2e_api challenge-service POST "challenges/$challenge/participations" 201 \
    -H "Idempotency-Key: $join_key" |
    jq -er --arg user "$test_user" --arg challenge "$challenge" '
      select(.userId == $user and .challengeId == $challenge and .status == "ACTIVE")
      | .participationId | select(test("^[0-9a-f-]{36}$"))'
}

e2e_complete() {
  local challenge=$1 join_key=$2 complete_key=$3
  participation=$(e2e_join "$challenge" "$join_key") || return
  complete_path="participations/$participation/completions"
  completion=$(e2e_api challenge-service POST "$complete_path" 201 -H "Idempotency-Key: $complete_key" |
    jq -er 'select(.completionSequence == 1).completionId | select(test("^[0-9a-f-]{36}$"))')
}

e2e_balance() {
  e2e_api reward-service GET rewards/me 200 |
    jq -e --arg user "$test_user" --argjson xp "$1" --argjson points "$2" '
      .userId == $user and .totalExperience == $xp and .pointBalance == $points and .level == 2' >/dev/null
}

e2e_notification() {
  local category=$1 key=$2 value=$3
  e2e_api notification-service GET notifications 200 |
    jq -er --arg category "$category" --arg key "$key" --argjson value "$value" '
      [.items[] | select(.category == $category and .params[$key] == $value and .read == false)]
      | select(length == 1) | .[0].notificationId'
}

e2e_kafka() {
  local command=$1
  shift
  timeout 25 "${compose[@]}" exec -T -e KAFKA_HEAP_OPTS=-Xmx128m kafka \
    "/opt/kafka/bin/kafka-$command.sh" --bootstrap-server kafka:29092 "$@"
}

# Publish like the pinned relays: Reward rejects completion events without this header,
# so a headerless replay would be dead-lettered rather than deduplicated.
e2e_publish() {
  local topic=$1 key=$2 payload=$3
  printf 'content-type:application/cloudevents+json; charset=UTF-8\t%s\t%s\n' "$key" "$payload" |
    e2e_kafka console-producer --topic "$topic" --sync \
      --reader-property parse.headers=true --reader-property parse.key=true \
      --command-property acks=all --command-property delivery.timeout.ms=15000 \
      --command-property request.timeout.ms=10000
}

# Matching records as KEY<TAB>VALUE lines (see e2e_kafka_scan).
e2e_kafka_records() {
  local records
  records=$(e2e_kafka_scan "$@") || return
  [[ -z $records ]] || cut -f2- <<<"$records"
}

# Read a bounded snapshot of each topic partition. The console consumer can
# return success after a timeout, so also verify the number of records read.
# Prints PARTITION<TAB>KEY<TAB>VALUE for each record whose value matches the
# jq filter, partition by partition in offset order.
# Bash command substitution drops NUL bytes, so byte comparisons of keys and
# values assume values without NUL (producers publish JSON).
e2e_kafka_scan() {
  local topic=$1 filter=$2 earliest latest row partition offset count records line key value
  local -A starts=()
  earliest=$(e2e_kafka get-offsets --topic "$topic" --time earliest) || return 4
  latest=$(e2e_kafka get-offsets --topic "$topic" --time latest) || return 4
  [[ -n $earliest && -n $latest ]] || return 4
  while IFS=: read -r row partition offset; do
    [[ $row == "$topic" && $partition =~ ^[0-9]+$ && $offset =~ ^[0-9]+$ ]] || return 4
    starts[$partition]=$offset
  done <<<"$earliest"
  while IFS=: read -r row partition offset; do
    [[ $row == "$topic" && $partition =~ ^[0-9]+$ && $offset =~ ^[0-9]+$ ]] || return 4
    [[ -v starts[$partition] ]] || return 4
    count=$((offset - starts[partition]))
    (( count >= 0 )) || return 4
    if (( count > 0 )); then
      records=$(e2e_kafka console-consumer --topic "$topic" --partition "$partition" \
        --offset "${starts[$partition]}" --max-messages "$count" --timeout-ms 8000 \
        --formatter-property print.key=true --formatter-property 'key.separator=|' </dev/null) || return 4
      [[ -n $records && $(wc -l <<<"$records") == "$count" ]] || return 4
      while IFS= read -r line; do
        key=${line%%|*}
        value=${line#*|}
        if jq -e "$filter" <<<"$value" >/dev/null 2>&1; then
          printf '%s\t%s\t%s\n' "$partition" "$key" "$value"
        fi
      done <<<"$records"
    fi
    unset 'starts[$partition]'
  done <<<"$latest"
  [[ ${#starts[@]} == 0 ]] || return 4
}

e2e_dlt_count() {
  local topic=$1 filter=$2 expected=$3 records count=0
  if ! records=$(e2e_kafka_records "$topic" "$filter"); then
    printf 'DLT lookup failed: %s\n' "$topic" >&2
    return 4
  fi
  if [[ -n $records ]]; then count=$(wc -l <<<"$records"); fi
  [[ $count == "$expected" ]]
}

e2e_caught_up() {
  local group=$1
  e2e_kafka consumer-groups --describe --group "$group" |
    awk '$2 == "challenge.participation.events" && $5 ~ /^[0-9]+$/ && $5 > 0 {
      seen++; if ($4 != $5) behind++
    } END { exit !(seen && !behind) }'
}

e2e_replay() {
  local key=$1
  e2e_api challenge-service POST "$complete_path" 201 -H "Idempotency-Key: $key" |
    jq -e --arg id "$completion" '.completionId == $id and .completionSequence == 1' >/dev/null
}

e2e_duplicate() {
  local record event_id
  record=$(e2e_sql challenge_db -c "SELECT payload FROM completion_outbox WHERE participation_id = '$participation'")
  event_id=$(jq -er '.id | select(test("^[0-9a-f-]{36}$"))' <<<"$record")
  e2e_publish challenge.participation.events "$participation" "$(jq -c . <<<"$record")"
  e2e_wait 'Reward group acknowledged replay' e2e_caught_up reward-service
  e2e_wait 'Notification group acknowledged replay' e2e_caught_up ops01a-notification.web
  [[ $(e2e_sql reward_db -c "SELECT count(*) FROM reward_inbox WHERE event_id = '$event_id'") == 1 ]]
  [[ $(e2e_sql notification_db -c "SELECT count(*) FROM web_notification WHERE event_id = '$event_id'") == 1 ]]
  # A rejected replay also leaves one row; prove the copy was deduplicated, not dead-lettered.
  e2e_dlt_count "$reward_dlt" ".id == \"$event_id\"" 0
  e2e_dlt_count "$notification_dlt" ".eventId == \"$event_id\"" 0
  e2e_balance 7 3
  printf 'PASS duplicate: event=%s, both groups caught up, one inbox row, one notification, no DLT record, XP=7 points=3\n' "$event_id"
}

# Non-retryable poison record: both consumers must dead-letter it and keep consuming.
e2e_poison() {
  local poison record dead
  poison=$(e2e_uuid)
  record=$(e2e_sql challenge_db -c "SELECT payload FROM completion_outbox WHERE participation_id = '$participation'")
  record=$(jq -c --arg id "$poison" '.id = $id | .data.userId = "not-a-uuid"' <<<"$record")
  e2e_publish challenge.participation.events "$participation" "$record"
  e2e_wait 'Reward group passed the poison record' e2e_caught_up reward-service
  e2e_wait 'Notification group passed the poison record' e2e_caught_up ops01a-notification.web
  e2e_wait 'Reward DLT copy of the poison record' \
    e2e_dlt_count "$reward_dlt" ".id == \"$poison\" and .data.userId == \"not-a-uuid\"" 1
  dead=$(e2e_kafka_records "$reward_dlt" ".id == \"$poison\"")
  [[ ${dead%%$'\t'*} == "$participation" ]]
  e2e_wait 'Notification DLT pointer for the poison record' e2e_dlt_count "$notification_dlt" \
    ".eventId == \"$poison\" and .reason == \"INVALID_EVENT\" and .topic == \"challenge.participation.events\"" 1
  [[ $(e2e_sql reward_db -c "SELECT count(*) FROM reward_inbox WHERE event_id = '$poison'") == 0 ]]
  [[ $(e2e_sql notification_db -c "SELECT count(*) FROM web_notification WHERE event_id = '$poison'") == 0 ]]
  e2e_balance 14 6
  printf 'PASS DLT poison: event=%s dead-lettered by Reward (original key/value) and Notification (INVALID_EVENT pointer); no inbox or notification row, XP=14 points=6\n' "$poison"
}

e2e_reward_db() {
  e2e_sql postgres -c "ALTER DATABASE reward_db ALLOW_CONNECTIONS $1"
  if [[ $1 == false ]]; then
    e2e_sql postgres -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
      WHERE datname = 'reward_db' AND pid <> pg_backend_pid()" >/dev/null
  fi
}

# Retryable failure: Reward exhausts its retries while reward_db refuses connections,
# then an operator replays the dead-lettered record. A second replay must be a no-op.
e2e_dead_letter_replay() {
  local record event_id dead key value replay
  e2e_restore_reward=true
  e2e_reward_db false
  if ! e2e_complete "$third" "$join_third" "$complete_third"; then
    e2e_reward_db true
    return 1
  fi
  e2e_wait 'third outbox published' e2e_outbox_status 'NOT NULL'
  record=$(e2e_sql challenge_db -c "SELECT payload FROM completion_outbox WHERE participation_id = '$participation'")
  event_id=$(jq -er '.id' <<<"$record")
  e2e_wait_seconds=150 e2e_wait 'Reward retries exhausted into DLT' e2e_dlt_count "$reward_dlt" ".id == \"$event_id\"" 1
  e2e_reward_db true
  e2e_restore_reward=false
  printf 'Observed Reward dead-lettered event=%s after retries while reward_db refused connections\n' "$event_id"
  e2e_wait 'third challenge notification (Notification unaffected)' \
    e2e_notification CHALLENGE_COMPLETED challengeId "\"$third\""
  e2e_wait 'Reward reachable again with unchanged balance' e2e_balance 14 6
  [[ $(e2e_sql reward_db -c "SELECT count(*) FROM reward_inbox WHERE event_id = '$event_id'") == 0 ]]

  dead=$(e2e_kafka_records "$reward_dlt" ".id == \"$event_id\"")
  key=${dead%%$'\t'*}
  value=${dead#*$'\t'}
  [[ $key == "$participation" ]]
  [[ $(jq -cS . <<<"$value") == "$(jq -cS . <<<"$record")" ]]
  for replay in 1 2; do
    e2e_publish challenge.participation.events "$key" "$value"
    e2e_wait "Reward group consumed DLT replay $replay" e2e_caught_up reward-service
    e2e_wait "balance after DLT replay $replay" e2e_balance 21 9
    [[ $(e2e_sql reward_db -c "SELECT count(*) FROM reward_inbox WHERE event_id = '$event_id'") == 1 ]]
  done
  e2e_wait 'Notification group consumed DLT replays' e2e_caught_up ops01a-notification.web
  [[ $(e2e_sql notification_db -c "SELECT count(*) FROM web_notification WHERE event_id = '$event_id'") == 1 ]]
  e2e_dlt_count "$reward_dlt" ".id == \"$event_id\"" 1
  e2e_wait 'User XP projection after replay' e2e_profile "$test_user" '2:21'
  printf 'PASS DLT replay: event=%s replayed twice from %s; one inbox row, one notification, still one DLT record, XP=21 points=9, User XP=21\n' "$event_id" "$reward_dlt"
}

e2e_stream() {
  exec curl --noproxy '*' --silent --show-error --max-time 45 --fail --no-buffer \
    -H "@$RESOURCE_FIXTURES/bearer.header" -H 'Accept: text/event-stream' \
    -D "$RESOURCE_FIXTURES/sse.headers" \
    "http://${addresses[notification-service]}:8080/api/v1/notification-stream" \
    "$@" >"$RESOURCE_FIXTURES/sse.events"
}

e2e_stream_ready() {
  [[ -f $RESOURCE_FIXTURES/sse.events ]] &&
    grep -Eq '^: *ping' "$RESOURCE_FIXTURES/sse.events" &&
    grep -Eiq '^content-type: text/event-stream' "$RESOURCE_FIXTURES/sse.headers"
}

e2e_stream_received() {
  awk -v expected="$1" '
    { sub(/\r$/, "") }
    /^id:/ { id=$0; sub(/^id: */, "", id) }
    /^event:/ { event=$0; sub(/^event: */, "", event) }
    /^$/ { if (id == expected && event == "notification.created") found=1; id=event="" }
    END { exit !found }
  ' "$RESOURCE_FIXTURES/sse.events"
}

# The caller declares notification_id so it can correlate the live frame with DB evidence.
e2e_notification_sse() {
  local category=$1 param=$2 value=$3 stream_pid rc=0
  shift 3
  : >"$RESOURCE_FIXTURES/sse.events"
  : >"$RESOURCE_FIXTURES/sse.headers"
  (e2e_stream) &
  stream_pid=$!
  if e2e_wait 'SSE connection heartbeat' e2e_stream_ready &&
    "$@" &&
    notification_id=$(e2e_wait "$category notification" e2e_notification "$category" "$param" "$value") &&
    e2e_wait "live SSE notification $notification_id" e2e_stream_received "$notification_id"; then
    printf 'PASS SSE live: notification.created id=%s\n' "$notification_id"
  else
    rc=1
  fi
  kill "$stream_pid" 2>/dev/null || true
  wait "$stream_pid" 2>/dev/null || true
  return "$rc"
}

e2e_notification_reconnect() {
  local cursor=$1 notification_id=$2 stream_pid rc=0
  : >"$RESOURCE_FIXTURES/sse.events"
  (e2e_stream -H "Last-Event-ID: $cursor") &
  stream_pid=$!
  e2e_wait "SSE replay of $notification_id" e2e_stream_received "$notification_id" || rc=1
  kill "$stream_pid" 2>/dev/null || true
  wait "$stream_pid" 2>/dev/null || true
  (( rc == 0 )) || return "$rc"
  printf 'PASS SSE reconnect: notification=%s replayed after cursor=%s\n' "$notification_id" "$cursor"
}

e2e_legacy_badge_and_sse() {
  local event award badge
  event=$(e2e_uuid)
  award=$(e2e_uuid)
  badge=$(e2e_uuid)
  local payload notification_id
  payload=$(jq -cn --arg id "$event" --arg award "$award" --arg badge "$badge" --arg user "$test_user" \
    --arg now "$(date -u +%FT%TZ)" '{
      specversion:"1.0", id:$id, type:"badge.award.granted.v1", source:"/badge-service",
      subject:("award/" + $award), time:$now, datacontenttype:"application/json",
      dataschema:"urn:team-jegl:contracts:badge-service:event:badge.award.granted.v1",
      partitionkey:$award, data:{awardId:$award,badgeId:$badge,userId:$user,tier:1,
        badgeVisibility:"PUBLIC",awardSequence:1,source:{type:"ADMIN_GRANT",id:$award},grantedAt:$now}
    }')
  e2e_notification_sse BADGE_AWARDED badgeId "\"$badge\"" e2e_publish badge.award.events "$award" "$payload"
  printf 'PARTIAL badge: synthetic Kafka event=%s produced notification=%s\n' "$event" "$notification_id"
  local cursor
  cursor=$(e2e_api notification-service GET notifications 200 | jq -er '.items[1].notificationId')
  e2e_notification_reconnect "$cursor" "$notification_id"
}

e2e_outbox_status() {
  [[ $(e2e_sql challenge_db -c "SELECT count(*) FROM completion_outbox
    WHERE participation_id = '$participation' AND published_at IS $1") == 1 ]]
}

e2e_snapshot() {
  e2e_api reward-service GET rewards/me 200 | jq -cS .
  e2e_api reward-service GET experience-ledger-entries 200 | jq -cS .
  e2e_api reward-service GET point-ledger-entries 200 | jq -cS .
  e2e_api notification-service GET notifications 200 | jq -cS .
}

e2e_profile() {
  [[ $(e2e_sql user_db -c "SELECT level || ':' || total_experience FROM profile WHERE user_id = '$1'") == "$2" ]]
}

e2e_auth_post() {
  local path=$1 expected=$2 status
  : >"$RESOURCE_FIXTURES/auth-status"
  status=$(curl "${curl_args[@]}" --cacert "$RESOURCE_FIXTURES/auth.cer" \
    --resolve "auth-service:8443:${addresses[auth-service]}" \
    -H "@$RESOURCE_FIXTURES/registration.header" -H 'Content-Type: application/json' --data-binary @- \
    -o "$RESOURCE_FIXTURES/auth-body.json" -w '%{http_code}' \
    "https://auth-service:8443/api/v1/$path") || return
  printf '%s\n' "$status" >"$RESOURCE_FIXTURES/auth-status"
  if [[ $status != "$expected" ]]; then
    printf 'Auth POST %s: HTTP %s, expected %s\n' "$path" "$status" "$expected" >&2
    return 1
  fi
}

e2e_mail_token() {
  local email=$1 mailpit="http://${addresses[mailpit]}:8025/api/v1" id
  id=$(curl "${curl_args[@]}" --fail "$mailpit/messages" |
    jq -er --arg email "$email" '[.messages[] | select(any(.To[]; .Address == $email))] | first | .ID | strings') || return
  curl "${curl_args[@]}" --fail "$mailpit/message/$id" |
    jq -er '[.Text, .HTML | strings | scan("token=([A-Za-z0-9_-]{43})(?![A-Za-z0-9_-])") | .[0]] | unique |
      select(length == 1) | first'
}

# Returns 0 = PASS, 3 = BLOCKED for a direct registration HTTP 401, 1 = FAIL.
# A missing verification email is a failure with correlated Auth outbox evidence.
e2e_registration() {
  local email="e2e-$project@example.test" token account pending failed status outbox_ids outbox_id warnings
  # Model the BFF credential with the private fixture key. The Auth → Notification
  # service token must still be obtained and sent by the application under test.
  if ! jq -er '.n, .d' "$RESOURCE_FIXTURES/auth-service/signing.jwk" |
    timeout 20 java scripts/backend-smoke-registration-token.java >"$RESOURCE_FIXTURES/registration.header"; then
    echo 'FAIL registration: could not create the test caller credential' >&2
    return 1
  fi
  if ! e2e_auth_post accounts 202 < <(jq -cn --arg email "$email" --arg password "E2e-$(openssl rand -hex 16)" \
    '{email:$email,password:$password}'); then
    status=$(cat "$RESOURCE_FIXTURES/auth-status")
    if [[ $status == 401 ]]; then
      echo 'BLOCKED registration [dependency: isolated-environment sign-up 401 task]: POST /api/v1/accounts returned HTTP 401 to the test caller' >&2
      return 3
    fi
    printf 'FAIL registration: POST /api/v1/accounts returned HTTP %s\n' "${status:-none}" >&2
    return 1
  fi
  if ! jq -e '.status == "VERIFICATION_PENDING"' "$RESOURCE_FIXTURES/auth-body.json" >/dev/null; then
    echo 'FAIL registration: account response is not VERIFICATION_PENDING' >&2
    return 1
  fi
  if ! token=$(e2e_wait 'Mailpit verification message' e2e_mail_token "$email"); then
    outbox_ids=$(e2e_sql auth_db -c "SELECT o.id FROM verification_email_outbox o
      JOIN account a ON a.id = o.account_id WHERE a.email = '$email' AND a.activated_at IS NULL") || outbox_ids=
    pending=0
    failed=0
    while read -r outbox_id; do
      [[ $outbox_id =~ ^[0-9a-f-]{36}$ ]] || continue
      pending=$((pending + 1))
      warnings=$(timeout 15 "${compose[@]}" logs --no-color auth-service 2>/dev/null |
        grep -Fc "Verification email delivery failed for outbox entry $outbox_id") || warnings=0
      failed=$((failed + warnings))
    done <<<"$outbox_ids"
    printf 'FAIL registration: Mailpit message absent, pending Auth outbox rows=%s, Auth delivery-failure warnings=%s; downstream HTTP status unverified\n' \
      "$pending" "$failed" >&2
    return 1
  fi
  # Verify activation and profile projection once the email arrives.
  if ! e2e_auth_post email-verifications 204 < <(printf '%s\n' "$token" | jq -Rc '{token:.}') ||
    ! account=$(e2e_sql auth_db -c "SELECT id FROM account WHERE email = '$email' AND activated_at IS NOT NULL") ||
    [[ ! $account =~ ^[0-9a-f-]{36}$ ]]; then
    echo 'FAIL registration: email verification did not activate the account' >&2
    return 1
  fi
  if ! e2e_wait 'User profile created by activation event' e2e_profile "$account" '1:0'; then
    printf 'FAIL registration: no User profile for activated account=%s\n' "$account" >&2
    return 1
  fi
  printf 'PASS registration: Mailpit verification, activated account and projected User profile=%s\n' "$account"
}

e2e_uuid() {
  local timestamp random
  printf -v timestamp '%012x' "$(date +%s%3N)"
  random=$(openssl rand -hex 9)
  printf '%s-%s-7%s-8%s-%s\n' "${timestamp:0:8}" "${timestamp:8:4}"     "${random:0:3}" "${random:3:3}" "${random:6:12}"
}

e2e_core() {
  local test_user=$1 seed_mode=${2:-}
  local first second third join_first complete_first join_second complete_second join_third complete_third
  first=$(e2e_uuid)
  second=$(e2e_uuid)
  third=$(e2e_uuid)
  join_first=$(e2e_uuid)
  complete_first=$(e2e_uuid)
  join_second=$(e2e_uuid)
  complete_second=$(e2e_uuid)
  join_third=$(e2e_uuid)
  complete_third=$(e2e_uuid)
  local participation complete_path completion before after service
  local reward_dlt=challenge.participation.events.reward-service.dlt notification_dlt=ops01a.notification.dlt
  # The pinned User growth consumer dead-letters to <topic>.user-service.dlt, which the
  # shared stack does not declare and the broker will not auto-create.
  broker --create --if-not-exists --partitions 3 --replication-factor 1 --topic reward.level.events.user-service.dlt
  broker --create --if-not-exists --partitions 3 --replication-factor 1 --topic reward.experience.events.user-service.dlt
  e2e_seed "$seed_mode"

  echo 'CASE challenge rewards and level notification'
  e2e_complete "$first" "$join_first" "$complete_first"
  e2e_wait 'initial XP and point balance' e2e_balance 7 3
  e2e_wait 'challenge notification' e2e_notification CHALLENGE_COMPLETED challengeId "\"$first\""
  echo 'PASS challenge: joined, completed, XP=7, points=3, one unread completion notification'
  e2e_wait 'level notification' e2e_notification LEVEL_INCREASED newLevel 2
  e2e_wait 'User profile level and XP projection' e2e_profile "$test_user" '2:7'
  echo 'PASS level: Reward and User level=2, User XP=7, one level notification'

  echo 'CASE HTTP idempotency and broker replay'
  e2e_replay "$complete_first"
  e2e_duplicate

  echo 'CASE Kafka outage and recovery'
  e2e_restore_kafka=true
  timeout 45 "${compose[@]}" stop kafka
  [[ $(timeout 10 docker inspect -f '{{.State.Running}}' "${ids[kafka]}") == false ]]
  e2e_complete "$second" "$join_second" "$complete_second"
  e2e_outbox_status NULL
  e2e_balance 7 3
  [[ $(e2e_sql notification_db -c "SELECT count(*) FROM web_notification WHERE params->>'challengeId' = '$second'") == 0 ]]
  printf 'Observed Kafka stopped, completion=%s persisted, publication pending and balance unchanged\n' "$completion"
  start kafka
  e2e_restore_kafka=false
  e2e_wait 'outbox published timestamp' e2e_outbox_status 'NOT NULL'
  e2e_wait 'recovered balance' e2e_balance 14 6
  e2e_wait 'recovered challenge notification' e2e_notification CHALLENGE_COMPLETED challengeId "\"$second\""
  echo 'PASS Kafka recovery: outbox published, XP=14, points=6, one recovered notification'

  echo 'CASE DLT: non-retryable poison record'
  e2e_poison

  echo 'CASE DLT: retry exhaustion, replay and idempotent reprocessing'
  e2e_dead_letter_replay

  # The MN56 stack can have locally supplied Compose overrides. Leave its app
  # containers configured as started. The Kafka recovery case already ran.
  if [[ $seed_mode != seed-profile ]]; then
    # shellcheck source=scripts/mn56-challenge-e2e.sh
    source scripts/mn56-challenge-e2e.sh
    e2e_mn56_challenges
    return
  fi

  echo 'CASE legacy badge consumer and SSE'
  e2e_legacy_badge_and_sse

  echo 'CASE restart and persistence'
  before=$(e2e_snapshot)
  timeout 45 "${compose[@]}" stop "${apps[@]}" postgres
  start postgres
  for service in "${apps[@]}"; do start "$service"; done
  after=$(e2e_snapshot)
  [[ $before == "$after" ]]
  e2e_replay "$complete_third"
  e2e_profile "$test_user" '2:21'
  echo 'PASS restart: identical ledger, balances and notifications after app/PostgreSQL restart; same completion ID and User projection'
  echo 'Resource snapshot (per-container CPU and memory after restart):'
  timeout 20 docker stats --no-stream --format '{{.Name}} CPU={{.CPUPerc}} RAM={{.MemUsage}}' "${ids[@]}" ||
    echo 'UNAVAILABLE container CPU and memory snapshot' >&2
  echo 'PostgreSQL database sizes (bytes):'
  e2e_sql postgres -c "SELECT datname, pg_database_size(datname) FROM pg_database
    WHERE datname IN ('auth_db','user_db','challenge_db','reward_db','notification_db') ORDER BY datname" ||
    echo 'UNAVAILABLE PostgreSQL database sizes' >&2
  echo 'Kafka mounted data footprint (KiB):'
  timeout 15 "${compose[@]}" exec -T kafka du -sk /var/lib/kafka/data ||
    echo 'UNAVAILABLE Kafka data footprint' >&2

}

e2e_run() {
  local registration=0
  [[ $stack_started == true && $project == backend-smoke-* ]]
  printf 'Authorization: Bearer %s\n' "$(cat "$RESOURCE_FIXTURES/smoke.token")" >"$RESOURCE_FIXTURES/bearer.header"
  e2e_core 01900000-0000-7000-8000-000000000001 seed-profile

  echo 'CASE registration (depends on the isolated-environment sign-up 401 task)'
  e2e_registration || registration=$?

  echo 'SUMMARY'
  echo 'PASS core: rewards, level sync, SSE, HTTP/broker idempotency, Kafka outage, DLT poison, DLT replay, restart'
  case $registration in
    0) echo 'PASS registration' ;;
    3) echo 'BLOCKED registration: direct registration request returned HTTP 401' ;;
    *) echo 'FAIL registration: see the observed registration, delivery, activation or profile evidence' ;;
  esac
  echo 'INCOMPLETE scenarios 5 and 8: run the MN56 Auth E2E with --core on current service revisions'
  # 1 = product failure; 3 = core passed, dependency-blocked or upstream-incomplete items remain.
  (( registration == 0 || registration == 3 )) || return 1
  return 3
}

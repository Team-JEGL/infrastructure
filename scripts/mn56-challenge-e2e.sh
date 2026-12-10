#!/usr/bin/env bash
# shellcheck shell=bash
# Loaded by backend-smoke-e2e.sh for the current MN56 service revisions.
# shellcheck disable=SC2154 # Uses the smoke entry point's private fixtures.

e2e_challenge_admin() {
  # e2e_api reads this override from the caller.
  # shellcheck disable=SC2034
  local e2e_bearer_header=$admin_dir/challenge-admin.header
  e2e_api challenge-service "$@"
}

e2e_publish_challenge() {
  local title=$1 type=$2 mode=$3 target=$4 rewards=$5 definition
  definition=$(jq -cn --arg title "$title" --arg type "$type" --arg mode "$mode" \
    --argjson target "$target" --argjson rewards "$rewards" '{
      title:$title, description:"", type:$type, participationMode:"MANUAL", progressMode:$mode,
      period:{kind:"ALWAYS",startsAt:null,endsAt:null}, target:$target, rewards:$rewards
    }') || return
  challenge=$(e2e_challenge_admin POST challenges 201 -H "Idempotency-Key: $(e2e_uuid)" \
    -H 'Content-Type: application/json' --data-binary "$definition" |
    jq -er 'select(.status == "DRAFT").challengeId | select(test("^[0-9a-f-]{36}$"))') || return
  e2e_challenge_admin POST "challenges/$challenge/publish" 200 |
    jq -e --arg id "$challenge" '.challengeId == $id and .status == "PUBLISHED"' >/dev/null
}

e2e_lifecycle_progress() {
  e2e_challenge_admin POST "challenges/$challenge/progress" 204 -H "Idempotency-Key: $1" \
    -H 'Content-Type: application/json' --data-binary "{\"userId\":\"$test_user\",\"increment\":1}"
}

e2e_lifecycle_payout() {
  [[ $(e2e_sql reward_db -c "SELECT count(*) || ':' ||
    count(*) FILTER (WHERE user_id = '$test_user' AND asset = 'POINT' AND change = 'POINT_CREDIT' AND amount = 3)
    FROM reward_ledger_entry WHERE source_type = 'CHALLENGE_COMPLETION' AND source_id = '$completion'") == '1:1' ]]
}

e2e_challenge_lifecycle() {
  local challenge participation completion last_key record event_id
  echo 'CASE 5 challenge draft, publication, cumulative progress and idempotent payout'
  e2e_publish_challenge 'MN56 cumulative challenge' CUMULATIVE SYSTEM_EVENT 2 '[{"kind":"POINT","amount":3}]'
  participation=$(e2e_join "$challenge" "$(e2e_uuid)")
  e2e_lifecycle_progress "$(e2e_uuid)"
  [[ $(e2e_sql challenge_db -c "SELECT progress_current || ':' || completion_count
    FROM participation WHERE id = '$participation'") == '1:0' ]]
  last_key=$(e2e_uuid)
  e2e_lifecycle_progress "$last_key"
  e2e_lifecycle_progress "$last_key"
  [[ $(e2e_sql challenge_db -c "SELECT progress_current || ':' || completion_count
    FROM participation WHERE id = '$participation'") == '2:1' ]]
  completion=$(e2e_sql challenge_db -c "SELECT id FROM completion WHERE participation_id = '$participation' AND sequence = 1" |
    jq -eRr 'select(test("^[0-9a-f-]{36}$"))')
  e2e_wait 'scenario 5 completion outbox published' e2e_outbox_status 'NOT NULL'
  e2e_wait 'scenario 5 single point payout' e2e_lifecycle_payout
  record=$(e2e_kafka_records challenge.participation.events \
    ".type == \"challenge.participation.completed.v1\" and .data.participationId == \"$participation\"")
  [[ $record != *$'\n'* && ${record%%$'\t'*} == "$participation" ]]
  event_id=$(jq -er --arg user "$test_user" --arg challenge "$challenge" --arg completion "$completion" '
    select(.data.userId == $user and .data.challengeId == $challenge and .data.completionId == $completion
      and .data.completionSequence == 1 and .data.rewards == [{kind:"POINT",amount:3}]) |
    .id | select(test("^[0-9a-f-]{36}$"))' <<<"${record#*$'\t'}")
  e2e_lifecycle_payout
  printf 'PASS scenario 5: challenge=%s, participation=%s, completion=%s, Kafka event=%s (one record), ledger=one 3-point payout\n' \
    "$challenge" "$participation" "$completion" "$event_id"
}

e2e_challenge_badge() {
  # e2e_complete sets complete_path for callers that replay the completion.
  # shellcheck disable=SC2034
  local challenge participation complete_path completion badge rewards cursor notification_id award record event_id
  echo 'CASE 8 badge challenge award and live notification'
  badge=$(e2e_uuid)
  rewards=$(jq -cn --arg badge "$badge" '[{kind:"BADGE",badgeId:$badge}]')
  e2e_publish_challenge 'MN56 badge challenge' COMPLETION MANUAL null "$rewards"
  cursor=$(e2e_api notification-service GET notifications 200 | jq -er '.items[0].notificationId')
  e2e_notification_sse BADGE_AWARDED badgeId "\"$badge\"" \
    e2e_complete "$challenge" "$(e2e_uuid)" "$(e2e_uuid)"
  award=$(e2e_sql reward_db -c "SELECT id FROM badge_award WHERE user_id = '$test_user' AND badge_id = '$badge'
    AND source_type = 'CHALLENGE_COMPLETION' AND source_id = '$completion' AND award_sequence = 1")
  [[ $award =~ ^[0-9a-f-]{36}$ ]]
  record=$(e2e_kafka_records badge.award.events \
    ".type == \"badge.award.granted.v1\" and .data.badgeId == \"$badge\" and .data.userId == \"$test_user\"")
  [[ $record != *$'\n'* && ${record%%$'\t'*} == "$award" ]]
  event_id=$(jq -er --arg award "$award" --arg completion "$completion" '
    select(.data.awardId == $award and .data.awardSequence == 1
      and .data.source == {type:"CHALLENGE_COMPLETION",id:$completion}) |
    .id | select(test("^[0-9a-f-]{36}$"))' <<<"${record#*$'\t'}")
  [[ $(e2e_sql notification_db -c "SELECT notification_id FROM web_notification
    WHERE user_id = '$test_user' AND event_id = '$event_id' AND category = 'BADGE_AWARDED'
    AND params->>'badgeId' = '$badge'") == "$notification_id" ]]
  e2e_notification_reconnect "$cursor" "$notification_id"
  printf 'PASS scenario 8: challenge=%s, completion=%s, badge=%s, award=%s, Kafka event=%s, BADGE_AWARDED notification=%s with live SSE\n' \
    "$challenge" "$completion" "$badge" "$award" "$event_id" "$notification_id"
}

e2e_mn56_challenges() (
  local admin_dir
  umask 077
  admin_dir=$(mktemp -d "$RESOURCE_FIXTURES/challenge-e2e.XXXXXX")
  trap 'rm -f -- "$admin_dir/challenge-admin.header"; rmdir -- "$admin_dir"' EXIT
  jq -er '.n, .d' "$RESOURCE_FIXTURES/auth-service/signing.jwk" |
    timeout 20 java scripts/mn56-challenge-e2e.java "$(e2e_uuid)" "$(e2e_uuid)" >"$admin_dir/challenge-admin.header"
  e2e_challenge_lifecycle
  e2e_challenge_badge
)

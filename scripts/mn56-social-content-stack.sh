#!/usr/bin/env bash

# Shared with mn56-auth-e2e.sh. Call after mn56_ports and before Guard.
mn56_social_content_compose() {
  local state_dir=$1 port_offset=$2
  mn56_social_content_mode=
  if [[ ! -e $state_dir/social-content-mode ]]; then
    return 0
  fi
  mn56_social_content_mode=$(cat "$state_dir/social-content-mode")
  case $mn56_social_content_mode in
    user|admin) ;;
    *) echo 'Invalid MN56 Social/Content state mode.' >&2; return 2 ;;
  esac
  export MN56_PORT_18087=$((18087 + port_offset)) MN56_PORT_18088=$((18088 + port_offset))
  compose+=(-f compose.mn56-social-content.yaml)
}

mn56_social_content_provision_topics() {
  local topics topic
  local -a topic_names
  # user.profile.events is already provisioned by the base stack.
  topics=$(jq -er '
    [.plannedTopics[].name | select(. == "social.relationship.events" or . == "content.catalog.events" or . == "content.preference.events")] |
    unique | if length == 3 then .[] else error("Missing MN56 Social/Content topic contract") end
  ' config/kafka/topic-contracts.json) || return
  mapfile -t topic_names <<<"$topics"
  for topic in "${topic_names[@]}"; do
    broker --create --if-not-exists --partitions 3 --replication-factor 1 --topic "$topic" || return
  done
}

mn56_social_content_start() {
  local service=$1 path=$2 deadline
  start "$service" || return
  deadline=$((SECONDS + 90))
  until http "$service" 8080 "$path" 401; do
    # ids is populated by resource-stack.sh start.
    # shellcheck disable=SC2154
    if (( SECONDS >= deadline )) ||
       [[ $(timeout 10 docker inspect -f '{{.State.Running}}' "${ids[$service]}") != true ]]; then
      printf 'Readiness failed for %s\n' "$service" >&2
      return 1
    fi
    sleep 1
  done
}

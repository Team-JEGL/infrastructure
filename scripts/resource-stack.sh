#!/usr/bin/env bash
# Shared Compose lifecycle and readiness checks for disposable backend stacks.
# shellcheck disable=SC2034 # Arrays are consumed by the entry points.
stack_init() {
  umask 077
  export RESOURCE_FIXTURES
  RESOURCE_FIXTURES=$(mktemp -d)
  export DATA_SECRET_DIR="$RESOURCE_FIXTURES/data"
  export SEAWEED_S3_CONFIG="$RESOURCE_FIXTURES/seaweed.json"
  project="$1-$(cat /proc/sys/kernel/random/uuid)"
  export KAFKA_NETWORK_NAME="$project-kafka"
  compose=(docker compose --env-file .env.example -p "$project"
    -f compose.yaml -f compose.data.yaml -f compose.mail-storage.yaml
    -f compose.resources.measure.yaml -f compose.resources.yaml "${@:2}")

  trap stack_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

stack_cleanup() {
  local rc=$?
  if [[ ${stack_started:-false} == true ]]; then
    if (( rc != 0 )); then
      timeout 15 "${compose[@]}" ps -a >&2 || true
    fi
    timeout 60 "${compose[@]}" down --volumes --remove-orphans || rc=1
  fi
  rm -rf -- "$RESOURCE_FIXTURES"
  exit "$rc"
}
infra=(kafka kafka-ui postgres redis mailpit seaweedfs)
apps=(auth-service user-service challenge-service reward-service notification-service web-bff)
declare -A ids addresses ready_ms

http() {
  local service=$1 port=$2 path=$3 expected=$4 scheme=${5:-http}
  local status
  status=$(curl --silent --noproxy "*" --insecure --max-time 3 --output /dev/null --write-out '%{http_code}' \
    "$scheme://${addresses[$service]}:$port$path") && [[ $status == "$expected" ]]
}

broker() {
  timeout 15 "${compose[@]}" exec -T -e KAFKA_HEAP_OPTS=-Xmx128m kafka \
    /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:29092 "$@"
}

smoke() {
  case $1 in
    kafka) broker --list ;;
    kafka-ui) http "$1" 8080 "${kafka_ui_base_path:-}/actuator/health" 200 ;;
    postgres)
      timeout 5 "${compose[@]}" exec -T --user postgres postgres \
        psql -XAt -v ON_ERROR_STOP=1 -d auth_db -c 'SELECT 1' | grep -Fxq 1 ;;
    redis)
      timeout 5 "${compose[@]}" exec -T redis sh -ec '
        IFS= read -r REDISCLI_AUTH
        export REDISCLI_AUTH
        exec redis-cli --raw ping
      ' <"$DATA_SECRET_DIR/redis.password" | grep -Fxq PONG ;;
    mailpit) http "$1" 8025 /readyz 200 ;;
    seaweedfs) http "$1" 8333 /readyz 200 ;;
    auth-service) http "$1" 8443 /.well-known/openid-configuration 200 https ;;
    user-service) http "$1" 8080 /api/v1/profiles/me 401 ;;
    challenge-service) http "$1" 8080 /api/v1/challenges 200 ;;
    reward-service) http "$1" 8080 /api/v1/rewards/me 401 ;;
    notification-service) http "$1" 8080 /api/v1/notifications 401 ;;
    web-bff) http "$1" 8080 /api/v1/session 200 ;;
    oauth-client-jwks) http "$1" 80 /jwks.json 200 ;;
  esac
}

start() {
  local service=$1 id observed deadline ready=false
  printf 'Starting %s\n' "$service"
  timeout 45 "${compose[@]}" up -d --no-deps "$service"
  id=$(timeout 10 "${compose[@]}" ps -q "$service")
  ids[$service]=$id
  addresses[$service]=$(timeout 10 docker inspect -f '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{end}}' "$id" | awk 'NF && !found { print; found=1 }')
  deadline=$((SECONDS + 90))
  while (( SECONDS < deadline )); do
    if [[ $service == kafka || $service == postgres || $service == redis ]]; then
      observed=$(timeout 10 docker inspect -f '{{.State.Health.Status}}' "$id")
      if [[ $observed == healthy ]]; then ready=true; break; fi
    elif smoke "$service"; then
      ready=true
      break
    fi
    [[ $(timeout 10 docker inspect -f '{{.State.Running}}' "$id") == true ]] || break
    sleep 1
  done
  if [[ $ready != true ]] || [[ $(timeout 10 docker inspect -f '{{.State.Running}}' "$id") != true ]]; then
    printf 'Readiness failed for %s\n' "$service" >&2
    return 1
  fi
  ready_ms[$service]=$(date +%s%3N)
}

start_infra() {
  local service
  # The measure Lint job runs shellcheck without -x; backend-smoke follows it with -x.
  # shellcheck source=scripts/mn56-test-guard.sh disable=SC1091
  source scripts/mn56-test-guard.sh
  guard_begin oneshot "$project"
  guard_mark_started
  for service in "${infra[@]}"; do start "$service"; done
  provision_topics
}

provision_topics() {
  local topics topic
  local -a topic_names
  topics=$(jq -r '[.topics[], .deadLetters[] | .name // empty] |
    unique[]' config/kafka/topic-contracts.json)
  readarray -t topic_names <<< "$topics"
  for topic in "${topic_names[@]}" user.profile.events ops01a.notification.delivery ops01a.notification.dlt ops01a.user.dlt; do
    broker --create --if-not-exists --partitions 3 --replication-factor 1 --topic "$topic"
  done
}


# Persist the selected port range through the state directory.
mn56_ports() {
  local offset=$1 port name
  [[ $offset =~ ^(0|[1-9][0-9]{0,4})$ && $offset -le 47092 ]] || {
    echo 'MN56 port offset must be an integer from 0 to 47092.' >&2
    return 2
  }
  # Validate all variants before exporting anything, including Social/Content.
  local -a bases=(18025 18080 18081 18082 18083 18084 18085 18086 18087 18088 18333 18443)
  local candidate
  for port in "${bases[@]}"; do
    name=MN56_PORT_$port
    for candidate in "${!name:-$port}" "$((port + offset))"; do
      if [[ ! $candidate =~ ^[1-9][0-9]{0,4}$ || $candidate -gt 65535 ||
            $candidate == 8080 || $candidate == 29081 ]]; then
        printf '%s: reserved or invalid host port.\n' "$name" >&2
        return 2
      fi
    done
  done
  for port in "${bases[@]}"; do
    name=MN56_PORT_$port
    printf -v "$name" '%d' "$((port + offset))"
    export "${name?}"
  done
}

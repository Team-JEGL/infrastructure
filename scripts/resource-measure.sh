#!/usr/bin/env bash
set -euo pipefail

jars=$(realpath "${1:?Supply bootJar directory}")
out=$(realpath -m "${2:?Supply report directory}")
[[ $(uname -sm) == 'Linux x86_64' && -f /sys/fs/cgroup/cgroup.controllers ]]
cd "$(dirname "${BASH_SOURCE[0]}")/.."
umask 077
export RESOURCE_FIXTURES
RESOURCE_FIXTURES=$(mktemp -d)
export DATA_SECRET_DIR="$RESOURCE_FIXTURES/data"
export SEAWEED_S3_CONFIG="$RESOURCE_FIXTURES/seaweed.json"
project="ops01a-$(cat /proc/sys/kernel/random/uuid)"
export KAFKA_NETWORK_NAME="$project-kafka"
compose=(docker compose --env-file .env.example -p "$project"
  -f compose.yaml -f compose.data.yaml -f compose.mail-storage.yaml
  -f compose.resources.measure.yaml -f compose.resources.yaml)

cleanup() {
  local rc=$?
  if (( rc != 0 )); then
    timeout 15 "${compose[@]}" ps -a >&2 || true
  fi
  timeout 60 "${compose[@]}" down --volumes --remove-orphans || rc=1
  rm -rf -- "$RESOURCE_FIXTURES"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$out"
report="$out/results.md"
cat >"$report" <<'REPORT'
# D1 resource measurements

GitHub-hosted Ubuntu 24.04 x86-64 in CI. ARM (OCI) measurement was not run.

Images and jars are loaded before timing. Startup is container StartedAt to
the first successful readiness check. Containers start sequentially.
RSS is cgroup v2 anonymous resident memory (`memory.stat` anon), excluding
file-backed pages such as page cache. Idle follows a 20-second quiet period
with all services running. Post-smoke RSS is sampled after each service's
five sequential requests. This is a single smoke run.

| Service | Budget (MiB) | Startup (s) | Idle RSS (MiB) | Post-smoke RSS (MiB) |
| --- | ---: | ---: | ---: | ---: |
REPORT
cp scripts/resource-revisions.tsv "$out/source-revisions.tsv"

timeout 60 bash scripts/resource-fixtures.sh "$jars" "$RESOURCE_FIXTURES"
infra=(kafka kafka-ui postgres redis mailpit seaweedfs)
apps=(auth-service user-service challenge-service reward-service notification-service web-bff)
services=("${infra[@]}" "${apps[@]}")
declare -A ids addresses startup idle
config=$("${compose[@]}" config --format json)
timeout 180 "${compose[@]}" pull

http() {
  local service=$1 port=$2 path=$3 expected=$4 scheme=${5:-http}
  local status
  status=$(curl --silent --insecure --max-time 3 --output /dev/null --write-out '%{http_code}' \
    "$scheme://${addresses[$service]}:$port$path") && [[ $status == "$expected" ]]
}

broker() {
  timeout 15 "${compose[@]}" exec -T -e KAFKA_HEAP_OPTS=-Xmx128m kafka \
    /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:29092 "$@"
}

smoke() {
  case $1 in
    kafka) broker --list ;;
    kafka-ui) http "$1" 8080 /actuator/health 200 ;;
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
  esac
}

start() {
  local service=$1 id observed started deadline
  printf 'Starting %s\n' "$service"
  timeout 45 "${compose[@]}" up -d --no-deps "$service"
  id=$("${compose[@]}" ps -q "$service")
  ids[$service]=$id
  addresses[$service]=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{end}}' "$id" | sed -n '1p')
  deadline=$((SECONDS + 90))
  while (( SECONDS < deadline )); do
    if [[ $service == kafka || $service == postgres || $service == redis ]]; then
      observed=$(docker inspect -f '{{.State.Health.Status}}' "$id")
      [[ $observed == healthy ]] && break
    elif smoke "$service"; then
      break
    fi
    [[ $(docker inspect -f '{{.State.Running}}' "$id") == true ]] || break
    sleep 1
  done
  if (( SECONDS >= deadline )) || [[ $(docker inspect -f '{{.State.Running}}' "$id") != true ]]; then
    printf 'Readiness failed for %s\n' "$service" >&2
    return 1
  fi
  started=$(date -d "$(docker inspect -f '{{.State.StartedAt}}' "$id")" +%s%3N)
  startup[$service]=$(awk -v ms="$(date +%s%3N)" -v started="$started" 'BEGIN {printf "%.2f", (ms-started)/1000}')
}

rss() {
  local id=$1 pid cgroup
  pid=$(docker inspect -f '{{.State.Pid}}' "$id")
  (( pid > 0 ))
  cgroup=$(awk -F: '$1 == 0 {print $3}' "/proc/$pid/cgroup")
  [[ $cgroup == /* && $cgroup != / ]]
  awk '$1 == "anon" {printf "%.2f", $2 / 1048576; found=1} END {exit !found}' \
    "/sys/fs/cgroup$cgroup/memory.stat"
}

for service in "${infra[@]}"; do start "$service"; done
topics=$(jq -r '[.topics[], .deadLetters[] | .name // empty] |
  unique[]' config/kafka/topic-contracts.json)
readarray -t topic_names <<< "$topics"
for topic in "${topic_names[@]}" user.profile.events ops01a.notification.delivery ops01a.notification.dlt ops01a.user.dlt; do
  broker --create --if-not-exists --partitions 3 --replication-factor 1 --topic "$topic"
done
for service in "${apps[@]}"; do start "$service"; done

sleep 20
for service in "${services[@]}"; do
  idle[$service]=$(rss "${ids[$service]}")
done
for service in "${services[@]}"; do
  for (( request=0; request<5; request++ )); do smoke "$service" >/dev/null; done
  post=$(rss "${ids[$service]}")
  limit=$(docker inspect -f '{{.HostConfig.Memory}}' "${ids[$service]}")
  expected=$(jq -er --arg service "$service" '.services[$service].mem_limit | tonumber' <<< "$config")
  [[ $limit == "$expected" && $limit -gt 0 ]]
  [[ $(docker inspect -f '{{.State.OOMKilled}}:{{.RestartCount}}' "${ids[$service]}") == false:0 ]]
  printf '| %s | %d | %s | %s | %s |\n' "$service" "$((limit / 1048576))" \
    "${startup[$service]}" "${idle[$service]}" "$post" >>"$report"
done
cat "$report"

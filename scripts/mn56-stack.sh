#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
  echo 'Usage: bash scripts/mn56-stack.sh {init STATE BOOT_JAR_DIRECTORY|interface STATE DOCS_COMMIT|check STATE|provision STATE|start STATE|status STATE|measure STATE|stop STATE|reset STATE}'
  echo 'Stop preserves volumes. Reset removes containers for this project, networks and volumes, keeping its fixture directory.'
}

case ${1:-} in
  -h|--help) usage; exit 0 ;;
  init|interface) [[ $# == 3 ]] || { usage >&2; exit 2; } ;;
  check|provision|start|status|measure|stop|reset) [[ $# == 2 ]] || { usage >&2; exit 2; } ;;
  *) usage >&2; exit 2 ;;
esac
action=$1
state=$(realpath -m -- "$2")
if [[ $action == init ]]; then jars=$(realpath -- "$3"); fi
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/resource-stack.sh
source scripts/resource-stack.sh

# Select one local engine explicitly so lifecycle commands cannot inherit a
# remote context. Use an already authorized Unix socket via DOCKER_HOST.
endpoint=${DOCKER_HOST:-unix:///var/run/docker.sock}
[[ $endpoint == unix:///* && $(uname -s) == Linux ]] || {
  echo 'Use a local Linux Docker Engine Unix socket on the approved host.' >&2
  exit 2
}
unset DOCKER_CONTEXT COMPOSE_ENV_FILES COMPOSE_PROFILES
export DOCKER_HOST="$endpoint"

if [[ $action == init ]]; then
  for service in "${apps[@]}"; do
    [[ -s $jars/$service.jar ]] || { printf 'Missing bootJar: %s\n' "$service" >&2; exit 2; }
  done
  mkdir -- "$state"
  exec 9>"$state/.lock"
  flock -n 9
  timeout 90 bash scripts/resource-fixtures.sh "$jars" "$state" mn56
  cat /proc/sys/kernel/random/uuid >"$state/project-id"
  printf '%s\n' "$endpoint" >"$state/docker-endpoint"
  openssl rand -base64 16 | tr '+/' '_-' | tr -d '=\n' >"$state/kafka-id"
  (cd "$state"; sha256sum -- */app.jar >boot-jars.sha256)
  echo 'Fixture generation complete.'
else
  [[ -d $state && -O $state && $(stat -c %a "$state") == 700 && -f $state/.lock ]] || {
    echo 'Use an initialized, private state directory owned by the current user.' >&2
    exit 2
  }
  exec 9<>"$state/.lock"
  flock -n 9 || { echo 'Another lifecycle operation is active.' >&2; exit 2; }
fi

uuid=$(cat "$state/project-id")
kafka_id=$(cat "$state/kafka-id")
[[ $uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ &&
   $kafka_id =~ ^[A-Za-z0-9_-]{22}$ && $endpoint == "$(cat "$state/docker-endpoint")" ]] || {
  echo 'Invalid state or Docker socket differs from the one recorded at init.' >&2
  exit 2
}
project="mn56-test-$uuid"
export RESOURCE_FIXTURES="$state" DATA_SECRET_DIR="$state/data" SEAWEED_S3_CONFIG="$state/seaweed.json"
export KAFKA_NETWORK_NAME="${project}_kafka" KAFKA_CLUSTER_ID="$kafka_id"
compose=(docker compose --env-file /dev/null -p "$project"
  -f compose.yaml -f compose.data.yaml -f compose.mail-storage.yaml
  -f compose.resources.measure.yaml -f compose.resources.yaml
  -f compose.backend-smoke.yaml -f compose.mn56.yaml)

if [[ $action == interface ]]; then
  revision=$(git rev-parse --verify --end-of-options "$3^{commit}")
  if [[ -d $state/interface ]]; then
    [[ $(cat "$state/interface/revision") == "$revision" ]] || {
      echo 'Use a fresh test state for a different interface revision.' >&2
      exit 2
    }
  else
    staging=$(mktemp -d "$state/interface.XXXXXX")
    trap 'rm -rf -- "$staging"' EXIT
    timeout 30 git archive "$revision" docs/integration/api | tar -x -C "$staging" --strip-components=2
    package=$(timeout 90 npm pack --silent --pack-destination "$staging" swagger-ui-dist@5.36.0)
    mkdir "$staging/api/swagger-ui"
    tar -xzf "$staging/$package" -C "$staging/api/swagger-ui" --strip-components=1 \
      package/swagger-ui-bundle.js package/swagger-ui.css
    rm -- "$staging/$package"
    printf '%s\n' "$revision" >"$staging/revision"
    chmod -R a+rX "$staging/api"
    mv -- "$staging" "$state/interface"
    trap - EXIT
  fi
fi

service_count=12
port_count=9
kafka_ui_base_path=
if [[ -d $state/interface ]]; then
  compose+=(-f compose.mn56-interface.yaml)
  service_count=13
  port_count=10
  kafka_ui_base_path=/integration/kafka-ui
fi

check_config() {
  timeout 20 "${compose[@]}" config --format json |
    jq -e --arg project "$project" --argjson services "$service_count" --argjson ports "$port_count" '
      .name == $project and (.services | length == $services) and
      all(.services[]; (.image | test("@sha256:[a-f0-9]{64}$")) and
        (all(.ports[]?; .host_ip == "127.0.0.1")) and
        (.privileged // false | not) and
        (.network_mode // "" | . != "host")) and
      ([.services[].ports[]?] | length == $ports) and
      all(.networks[], .volumes[];
        (.external // false | not) and (.name | startswith($project + "_"))) and
      .networks.data.internal and
      (.services.postgres.networks | keys == ["data"]) and
      (.services.redis.networks | keys == ["data"])
    ' >/dev/null
  printf 'Isolation checks passed for %s.\n' "$project"
}

host_sample() {
  local docker_root idle_before ticks_before idle_after ticks_after
  docker_root=$(timeout 10 docker info --format '{{.DockerRootDir}}')
  date -Is
  printf 'Logical CPUs: '; nproc
  printf 'Load (1/5/15 min): '; cut -d ' ' -f 1-3 /proc/loadavg
  read -r idle_before ticks_before < <(cpu_ticks)
  sleep 1
  read -r idle_after ticks_after < <(cpu_ticks)
  awk -v idle="$((idle_after - idle_before))" -v total="$((ticks_after - ticks_before))" \
    'BEGIN {if (total > 0) printf "CPU idle over 1s: %.1f%%\n", 100 * idle / total}'
  awk '/^Mem(Total|Available):/ {print}' /proc/meminfo
  df -PB1 "$state"
  if ! df -PB1 "$docker_root" 2>/dev/null; then
    printf 'Docker filesystem needs an authorized df reading for %s.\n' "$docker_root"
  fi
}

cpu_ticks() {
  # User and nice already include guest time.
  awk '$1 == "cpu" {for (i = 2; i <= 9; i++) total += $i; print $5, total; exit}' /proc/stat
}

measure() {
  local service id target
  local -a running=()
  host_sample
  for service in "${infra[@]}" "${apps[@]}"; do
    id=$(timeout 10 "${compose[@]}" ps -q "$service")
    if [[ -z $id ]]; then
      printf '%s is not running.\n' "$service" >&2
      return 1
    fi
    running+=("$id")
    timeout 30 docker inspect --size -f '{{.Name}} writable-layer-bytes={{.SizeRw}}' "$id"
    case $service in
      kafka) target=/var/lib/kafka/data ;;
      postgres) target=/var/lib/postgresql ;;
      redis|seaweedfs|mailpit) target=/data ;;
      *) continue ;;
    esac
    printf '%s volume KiB: ' "$service"
    timeout 20 "${compose[@]}" exec -T --user 0 "$service" du -sk "$target"
  done
  if [[ -n $kafka_ui_base_path ]]; then
    id=$(timeout 10 "${compose[@]}" ps -q integration-interface)
    running+=("${id:?Start the integration interface first}")
    timeout 30 docker inspect --size -f '{{.Name}} writable-layer-bytes={{.SizeRw}}' "$id"
  fi
  timeout 30 docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "${running[@]}"
  printf 'Fixture directory KiB: '; du -sk -- "$state"
}

probe_ports() {
  local port path expected actual service
  timeout 10 curl --noproxy '*' --fail --silent --show-error --cacert "$state/auth.cer" \
    https://127.0.0.1:18443/.well-known/openid-configuration |
    jq -e '.issuer == "https://auth-service:8443"' >/dev/null
  timeout 10 curl --noproxy '*' --fail --silent --show-error -o /dev/null \
    "http://127.0.0.1:18080$kafka_ui_base_path/actuator/health"
  while read -r port path expected; do
    actual=$(timeout 10 curl --noproxy '*' --silent --show-error -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port$path")
    [[ $actual == "$expected" ]] || {
      printf 'Loopback probe failed on %s%s: expected %s, got %s.\n' "$port" "$path" "$expected" "$actual" >&2
      return 1
    }
  done <<'PROBES'
18025 /readyz 200
18333 /readyz 200
18081 /api/v1/profiles/me 401
18082 /api/v1/challenges 200
18083 /api/v1/rewards/me 401
18084 /api/v1/notifications 401
18085 /api/v1/session 200
PROBES
  for service in "${infra[@]}"; do smoke "$service" >/dev/null; done
  echo 'All loopback and infrastructure probes passed.'
}

start_interface() {
  local path
  timeout 45 "${compose[@]}" up -d --no-deps integration-interface
  for path in /integration/api/ /integration/api/openapi/user.json /integration/kafka-ui/actuator/health; do
    timeout 10 curl --noproxy '*' --fail --silent --show-error --retry 3 --retry-all-errors -o /dev/null "http://127.0.0.1:18086$path"
  done
  echo 'Integration API documentation and Kafka UI proxy are ready on port 18086.'
}

check_config
case $action in
  init|check) exit 0 ;;
esac
engine=$(timeout 15 docker version --format '{{.Server.Version}}')
printf 'Docker Engine %s\n' "$engine"
case $action in
  start|interface)
    # Earlier Docker versions can expose localhost bindings to L2 neighbors.
    [[ $engine =~ ^[0-9]+\. && ${engine%%.*} -ge 28 ]] || {
      echo 'Docker Engine 28 or later is required for loopback publishing.' >&2
      exit 2
    }
    ;;
esac
case $action in
  interface)
    timeout 120 "${compose[@]}" pull integration-interface
    start kafka-ui
    start_interface
    ;;
  start)
    (cd "$state"; timeout 60 sha256sum --quiet -c boot-jars.sha256)
    if [[ ! -e $state/host-before.txt ]]; then
      host_sample >"$state/host-before.tmp"
      mv -- "$state/host-before.tmp" "$state/host-before.txt"
    fi
    timeout 300 "${compose[@]}" pull
    start_infra
    for service in "${apps[@]}"; do start "$service"; done
    probe_ports
    if [[ -n $kafka_ui_base_path ]]; then start_interface; fi
    measure | tee "$state/stack-after.txt"
    ;;
  provision) provision_topics ;;
  status) timeout 20 "${compose[@]}" ps -a ;;
  measure) measure ;;
  stop) timeout 90 "${compose[@]}" stop ;;
  reset)
    timeout 90 "${compose[@]}" down --volumes
    rm -f -- "$state/host-before.txt" "$state/stack-after.txt"
    ;;
esac

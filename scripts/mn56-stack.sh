#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
  echo 'Usage: bash scripts/mn56-stack.sh {init STATE BOOT_JAR_DIRECTORY|interface STATE DOCS_COMMIT|check STATE|provision STATE|start STATE|status STATE|measure STATE|signup STATE|stop STATE|reset STATE}'
  echo '       bash scripts/mn56-stack.sh init-social-content STATE BOOT_JAR_DIRECTORY [--admin-delegation]'
  echo 'Stop preserves volumes. Reset removes containers for this project, networks and volumes, keeping its fixture directory.'
}

case ${1:-} in
  -h|--help) usage; exit 0 ;;
  init-social-content)
    [[ $# == 3 || ( $# == 4 && $4 == --admin-delegation ) ]] || { usage >&2; exit 2; } ;;
  init|interface) [[ $# == 3 ]] || { usage >&2; exit 2; } ;;
  check|provision|start|status|measure|signup|stop|reset) [[ $# == 2 ]] || { usage >&2; exit 2; } ;;
  *) usage >&2; exit 2 ;;
esac
action=$1
state=$(realpath -m -- "$2")
social_content_init=
if [[ $action == init-social-content ]]; then
  social_content_init=user
  if [[ ${4:-} == --admin-delegation ]]; then social_content_init='admin'; fi
  action=init
fi
if [[ $action == init ]]; then jars=$(realpath -- "$3"); fi
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/resource-stack.sh
source scripts/resource-stack.sh
# shellcheck source=scripts/mn56-social-content-stack.sh
source scripts/mn56-social-content-stack.sh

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
  required_apps=("${apps[@]}")
  if [[ -n $social_content_init ]]; then required_apps+=(social-service content-service); fi
  for service in "${required_apps[@]}"; do
    [[ -s $jars/$service.jar ]] || { printf 'Missing bootJar: %s\n' "$service" >&2; exit 2; }
  done
  mn56_ports "${MN56_PORT_OFFSET:-0}"
  mkdir -- "$state"
  printf '%s\n' "${MN56_PORT_OFFSET:-0}" >"$state/port-offset"
  exec 9>"$state/.lock"
  flock -n 9
  timeout 90 bash scripts/resource-fixtures.sh "$jars" "$state" mn56
  if [[ -n $social_content_init ]]; then
    timeout 30 bash scripts/mn56-social-content-fixtures.sh "$jars" "$state" "$social_content_init"
    printf '%s\n' "$social_content_init" >"$state/social-content-mode"
  fi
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

offset=0
if [[ -f $state/port-offset ]]; then offset=$(cat "$state/port-offset"); fi
# Legacy states may collide. Stop/down select by project and never publish ports.
case $action in stop|reset) offset=0 ;; esac
mn56_ports "$offset"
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

service_count=14
port_count=9
kafka_ui_base_path=
mn56_social_content_compose "$state" "$offset"
if [[ -n $mn56_social_content_mode ]]; then
  # Run the new resource servers before the BFF, which relays to them.
  apps=("${apps[@]:0:${#apps[@]}-1}" social-service content-service web-bff)
  service_count=$((service_count + 2))
  port_count=$((port_count + 2))
  # Host MemAvailable dropped by up to 3,676 MiB in the second Social/Content
  # run (docs/mn56-test-guard.md); the 14-service set keeps 4,096.
  guard_min_available_default=6144
fi
if [[ -d $state/interface ]]; then
  compose+=(-f compose.mn56-interface.yaml)
  service_count=$((service_count + 1))
  port_count=$((port_count + 1))
  kafka_ui_base_path=/integration/kafka-ui
fi

# One test environment per host, owner labels and cleanup: docs/mn56-test-guard.md
# shellcheck source=scripts/mn56-test-guard.sh
source scripts/mn56-test-guard.sh
case $action in
  start|interface) guard_action=$action; guard_begin long "$project"; guard_traps ;;
  init|check) ;;
  *) guard_reuse ;;
esac

check_config() {
  timeout 20 "${compose[@]}" config --format json |
    jq -e --arg project "$project" --argjson services "$service_count" --argjson ports "$port_count" '
      .name == $project and (.services | length == $services) and
      all(.services[]; (.image | test("@sha256:[a-f0-9]{64}$")) and
        (all(.ports[]?; .host_ip == "127.0.0.1" and
          (.published | tonumber | . > 0 and . != 8080 and . != 29081))) and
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
  id=$(timeout 10 "${compose[@]}" ps -q oauth-client-jwks)
  running+=("${id:?Start the test OAuth client JWKS first}")
  timeout 30 docker inspect --size -f '{{.Name}} writable-layer-bytes={{.SizeRw}}' "$id"
  if [[ -n $kafka_ui_base_path ]]; then
    id=$(timeout 10 "${compose[@]}" ps -q integration-interface)
    running+=("${id:?Start the integration interface first}")
    timeout 30 docker inspect --size -f '{{.Name}} writable-layer-bytes={{.SizeRw}}' "$id"
  fi
  id=$(timeout 10 "${compose[@]}" ps -q backchannel-relay)
  running+=("${id:?Start the MN56 back-channel relay first}")
  timeout 30 docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "${running[@]}"
  printf 'Fixture directory KiB: '; du -sk -- "$state"
}

# mn56_ports dynamically exports these existing loopback port variables.
# shellcheck disable=SC2153
probe_ports() {
  local port path expected actual service
  timeout 10 curl --noproxy '*' --fail --silent --show-error --cacert "$state/auth.cer" \
    "https://127.0.0.1:${MN56_PORT_18443}/.well-known/openid-configuration" |
    jq -e '.issuer == "https://auth-service:8443"' >/dev/null
  timeout 10 curl --noproxy '*' --fail --silent --show-error -o /dev/null \
    "http://127.0.0.1:${MN56_PORT_18080}$kafka_ui_base_path/actuator/health"
  while read -r port path expected; do
    actual=$(timeout 10 curl --noproxy '*' --silent --show-error -o /dev/null -w '%{http_code}' "http://127.0.0.1:$((port + offset))$path")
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

# shellcheck disable=SC2153
start_interface() {
  local path
  timeout 45 "${compose[@]}" up -d --no-deps integration-interface
  for path in /integration/api/ /integration/api/openapi/user.json /integration/kafka-ui/actuator/health; do
    timeout 10 curl --noproxy '*' --fail --silent --show-error --retry 3 --retry-all-errors -o /dev/null "http://127.0.0.1:${MN56_PORT_18086}$path"
  done
  printf 'Integration API documentation and Kafka UI proxy are ready on port %s.\n' "$MN56_PORT_18086"
}

sql() {
  # Reads the statement from stdin so psql interpolates :'variables'.
  local database=$1
  shift
  timeout 15 "${compose[@]}" exec -T --user postgres postgres \
    psql -XAt -v ON_ERROR_STOP=1 -d "$database" "$@"
}

# Registration through the test-only web-bff OAuth client, verification email,
# activation and User profile creation. Never prints tokens or the password.
# SC2015: result records failures itself. SC2153: mn56_ports exports the port.
# shellcheck disable=SC2015,SC2153
signup_e2e() (
  local issuer=https://auth-service:8443 auth=https://127.0.0.1:${MN56_PORT_18443} mailpit=http://127.0.0.1:${MN56_PORT_18025}
  local work status email account message claims deadline profile=0 failed=0
  work=$(mktemp -d "$state/signup.XXXXXX")
  trap 'rm -rf -- "$work"' EXIT
  call() { timeout 15 curl --noproxy '*' --silent --show-error --cacert "$state/auth.cer" "$@"; }
  result() { printf '%-4s %s\n' "$1" "$2"; [[ $1 == PASS ]] || failed=1; }
  token_request() {
    timeout 30 java scripts/mn56-client-assertion.java "$state/web-bff/signing.jwk" "$issuer" >"$work/assertion"
    call -o "$work/token.json" -w '%{http_code}' "$auth/oauth2/token" \
      --data grant_type=client_credentials --data client_id=web-bff --data-urlencode "scope=$1" \
      --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
      --data-urlencode "client_assertion@$work/assertion"
  }

  status=$(call -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    --data '{"email":"anonymous@example.test","password":"not-used-anonymous"}' "$auth/api/v1/accounts")
  [[ $status == 401 ]] && result PASS "Anonymous registration rejected (HTTP $status)" ||
    result FAIL "Anonymous registration expected 401, got $status"

  status=$(token_request notification.email:send)
  status="$status $(jq -r '.error // empty' "$work/token.json")"
  [[ $status == '400 invalid_scope' ]] && result PASS "Scope outside the web-bff client allowlist rejected ($status)" ||
    result FAIL "Unapproved scope expected 400 invalid_scope, got $status"

  status=$(token_request auth.account:register)
  if [[ $status != 200 ]]; then
    result FAIL "Client credentials token for auth.account:register: HTTP $status $(jq -c '{error}' "$work/token.json" 2>/dev/null)"
    return 1
  fi
  jq -r '"Authorization: Bearer " + .access_token' "$work/token.json" >"$work/bearer.header"
  claims=$(jq -r '.access_token | split(".")[1] | gsub("-"; "+") | gsub("_"; "/") |
    . + ("=" * ((4 - length % 4) % 4))' "$work/token.json" | base64 -d | jq -c '{sub, client_id, aud, scope, roles}')
  result PASS "Client credentials token issued: $claims"

  email="mn56-signup-$(openssl rand -hex 6)@example.test"
  openssl rand -base64 24 | jq -R --arg email "$email" '{email: $email, password: .}' >"$work/registration.json"
  status=$(call -o "$work/register.json" -w '%{http_code}' -H @"$work/bearer.header" -H 'Content-Type: application/json' \
    --data @"$work/registration.json" "$auth/api/v1/accounts")
  if [[ $status != 202 ]]; then
    result FAIL "Registration of $email: HTTP $status"
    return 1
  fi
  result PASS "Registration of $email accepted: HTTP $status $(jq -c . "$work/register.json")"
  account=$(sql auth_db -v email="$email" <<<"select id from account where email = :'email' and activated_at is null")
  [[ $account =~ ^[0-9a-f-]{36}$ ]] && result PASS "Pending account $account stored" ||
    result FAIL "Pending account row missing"

  deadline=$((SECONDS + 30))
  message=
  while (( SECONDS < deadline )); do
    message=$(timeout 10 curl --noproxy '*' --silent --fail -G "$mailpit/api/v1/search" \
      --data-urlencode "query=to:\"$email\"" | jq -r '.messages[0].ID // empty')
    [[ -n $message ]] && break
    sleep 2
  done
  if [[ -z $message ]]; then
    result FAIL "No verification email for $email in Mailpit within 30 s"
    printf '     Auth outbox entries still pending: %s\n' \
      "$(sql auth_db -v account="$account" <<<"select count(*) from verification_email_outbox where account_id = :'account'")"
    printf '     Auth log "Verification email delivery failed" lines (last 5 min): %s\n' \
      "$(timeout 15 "${compose[@]}" logs --no-color --since 5m auth-service | grep -c 'Verification email delivery failed' || true)"
    printf '     Notification email requests stored: %s\n' \
      "$(sql notification_db <<<"select count(*) from email_request" 2>/dev/null || echo unknown)"
    echo "Signup E2E stopped before email verification; see the evidence above."
    return 3
  fi
  result PASS "Verification email delivered to Mailpit (message $message)"

  timeout 10 curl --noproxy '*' --silent --fail "$mailpit/api/v1/message/$message" |
    jq -r '[.Text, .HTML] | join("\n")' | grep -oE 'verify\?token=[A-Za-z0-9._~%-]+' | head -n 1 |
    sed 's/^verify?token=//' >"$work/verification.token" || true
  if [[ ! -s "$work/verification.token" ]]; then
    result FAIL "Verification link not found in the email body"
    return 1
  fi
  jq -n --rawfile token "$work/verification.token" '{token: ($token | rtrimstr("\n"))}' >"$work/verify.json"
  status=$(call -o /dev/null -w '%{http_code}' -H @"$work/bearer.header" -H 'Content-Type: application/json' \
    --data @"$work/verify.json" "$auth/api/v1/email-verifications")
  [[ $status == 204 ]] && result PASS "Email verification accepted (HTTP $status)" ||
    result FAIL "Email verification expected 204, got $status"
  [[ $(sql auth_db -v account="$account" <<<"select activated_at is not null from account where id = :'account'") == t ]] &&
    result PASS "Account activated in Auth" || result FAIL "Account not activated"

  deadline=$((SECONDS + 30))
  while (( SECONDS < deadline )); do
    profile=$(sql user_db -v account="$account" <<<"select count(*) from profile where user_id = :'account'")
    [[ $profile == 1 ]] && break
    sleep 2
  done
  [[ $profile == 1 ]] && result PASS "User profile created from auth.account.events" ||
    result FAIL "User profile not created within 30 s"
  return "$failed"
)

check_config
if [[ $action == start ]]; then
  if [[ ! -r $state/backchannel-relay/version ||
        $(<"$state/backchannel-relay/version") != 1 ||
        ! -s $state/backchannel-relay/Mn56BackchannelRelay.class ||
        ! -s $state/backchannel-relay/tls.p12 || ! -s $state/backchannel-relay/tls.password ]]; then
    echo 'Use init with a fresh state to generate the MN56 back-channel relay fixture.' >&2
    exit 2
  fi
  if [[ ! -r $state/oauth-client/jwks.json || ! -r $state/oauth-client/notification.json ||
        ! -r $state/auth-service/notification-client.jwk || ! -r $state/auth-service/trust.jks ]] ||
    ! jq -e 'any(.keys[]; .kid == "web-bff" and .n and .e and (has("d") | not))' \
      "$state/oauth-client/jwks.json" >/dev/null 2>&1 ||
    ! grep -Fxq 'auth.oauth.clients[0].service-scopes=auth.account:register' \
      "$state/auth-service/application.properties"; then
    echo 'This MN56 state predates the test OAuth client or its fixtures are incomplete.' >&2
    echo 'Use init with a new state directory, then start it. Use stop on the old state to free loopback ports and preserve its volumes.' >&2
    exit 2
  fi
fi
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
    guard_interface_precheck || exit
    timeout 120 "${compose[@]}" pull integration-interface
    guard_mark_started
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
    if [[ -n $mn56_social_content_mode ]]; then mn56_social_content_provision_topics; fi
    start oauth-client-jwks
    for service in "${apps[@]}"; do
      case $service in
        social-service) mn56_social_content_start "$service" /api/v1/me/following ;;
        content-service) mn56_social_content_start "$service" /api/v1/categories ;;
        *) start "$service" ;;
      esac
    done
    timeout 45 "${compose[@]}" up -d --no-deps backchannel-relay
    probe_ports
    if [[ -n $kafka_ui_base_path ]]; then start_interface; fi
    measure | tee "$state/stack-after.txt"
    ;;
  provision)
    provision_topics
    if [[ -n $mn56_social_content_mode ]]; then mn56_social_content_provision_topics; fi
    ;;
  status) timeout 20 "${compose[@]}" ps -a ;;
  measure) measure ;;
  signup) signup_e2e ;;
  stop) timeout 90 "${compose[@]}" stop ;;
  reset)
    timeout 90 "${compose[@]}" down --volumes
    rm -f -- "$state/host-before.txt" "$state/stack-after.txt"
    ;;
esac

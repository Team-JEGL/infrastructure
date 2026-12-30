#!/usr/bin/env bash
# Checks the first-release definition in compose.launch.yaml.
#   launch-check.sh static                        configuration only, no containers
#   launch-check.sh flow|tls|jwks|restart|edge|signup RELEASE_DIR  disposable stack, GitHub Actions only
# The stack uses the production files unchanged. Only secrets, the mail provider (a local receiver
# under the name api.resend.com) and the project and network names differ.
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
mode=${1:?Supply static, flow, tls, jwks, restart, edge or signup}
files=(-f compose.launch-data.yaml -f compose.launch.yaml)

static_check() {
  bash scripts/launch-monitor-test.sh
  python3 scripts/launch-jwks-test.py
  bash scripts/launch-web-test.sh
  node scripts/launch-signup-browser-test.mjs
  bash scripts/launch-check-cleanup-test.sh
  bash scripts/launch-install-test.sh
  bash scripts/launch-edge-mock.sh
  systemd-analyze verify docs/systemd/launch-edge-recover.{service,timer}
  local config variable error
  export LAUNCH_SECRET_DIR=/nonexistent/secrets LAUNCH_RELEASE_DIR=/nonexistent/release LAUNCH_MAIL_FROM=no-reply@example.test
  export LAUNCH_MONITOR_DIR=/nonexistent/monitor KAFKA_CLUSTER_ID=check KAFKA_CONFIG_DIR=/nonexistent/config KAFKA_SECRET_DIR=/nonexistent/kafka
  export LAUNCH_WEB_DIR=/nonexistent/web
  local -a required=(LAUNCH_SECRET_DIR LAUNCH_RELEASE_DIR LAUNCH_MAIL_FROM LAUNCH_WEB_DIR)
  for variable in AUTH USER NOTIFICATION BFF; do
    export "LAUNCH_${variable}_REVISION=check" "LAUNCH_${variable}_SHA256=check"
    required+=("LAUNCH_${variable}_REVISION" "LAUNCH_${variable}_SHA256")
  done
  # Keep the shell from overriding the synthetic OPS.env inputs.
  unset BFF_REGISTRATION_TOTAL_LIMIT
  config=$(docker compose --env-file /dev/null "${files[@]}" config --format json)
  jq -e '.services["web-bff"].environment.BFF_REGISTRATION_TOTAL_LIMIT == "300"' <<<"$config" >/dev/null
  (
    local ops
    ops=$(mktemp)
    trap 'unlink "$ops"' EXIT
    printf 'BFF_REGISTRATION_TOTAL_LIMIT=731\n' >"$ops"
    docker compose --env-file /dev/null --env-file "$ops" "${files[@]}" --profile tunnel config --format json |
      jq -e '.services["web-bff"].environment.BFF_REGISTRATION_TOTAL_LIMIT == "731"' >/dev/null
  )
  # Starting everything must not connect the tunnel.
  jq -e '.services | has("nginx") and (has("cloudflared") | not)' <<<"$config" >/dev/null
  config=$(docker compose --env-file /dev/null "${files[@]}" --profile tunnel config --format json)
  python3 scripts/launch-ipam-check.py <<<"$config"
  if jq 'del(.networks["relay-link"].ipam.config[0].ip_range)' <<<"$config" |
    python3 scripts/launch-ipam-check.py 2>/dev/null; then
    echo 'Missing dynamic pool accepted' >&2
    exit 1
  fi
  for variable in "${required[@]}"; do
    if error=$(env "$variable=" docker compose --env-file /dev/null "${files[@]}" config 2>&1); then
      echo "An empty $variable was accepted" >&2
      exit 1
    fi
    [[ $error == *"$variable"* ]]
  done
  jq -e '
    def need($ok; $message): if $ok then . else error($message) end;
    ["auth-service", "client-jwks", "cloudflared", "mail-relay", "nginx", "notification-service", "user-service", "web-bff"] as $new |
    need((.services | keys) == ($new + ["postgres", "redis"] | sort); "unexpected services") |
    need(all(.services[]; (.ports // []) == [] and .restart == "unless-stopped" and .healthcheck != null and
      (.image | test("@sha256:[0-9a-f]{64}$"))); "ports, restart, healthcheck or image pin") |
    need(all(.services[$new[]]; .read_only and .cap_drop == ["ALL"] and .privileged != true and
      .security_opt == ["no-new-privileges:true"] and (.user | test("^1000[1-57-9]:")) and .cpus > 0 and .pids_limit > 0 and
      (.mem_limit | tonumber) > 0 and .mem_limit == .memswap_limit); "hardening or limits") |
    need(([.services[$new[]].user] | unique | length) == ($new | length); "services must not share a user") |
    need((.networks | with_entries(select(.key | IN("launch-mail", "launch-kafka", "edge-out") | not)) | all(.[]; .internal)); "internal networks") |
    need(.services["web-bff"].environment.BFF_TRUSTED_PROXIES == .services.nginx.networks["edge-bff"].ipv4_address; "trusted proxy") |
    need((.services.nginx.extra_hosts | sort) == ["auth-service.internal=" + .services["auth-service"].networks["edge-auth"].ipv4_address,
      "web-bff.internal=" + .services["web-bff"].networks["edge-bff"].ipv4_address]; "BFF and Auth addresses") |
    need((.services | map_values(.network_mode // empty)) == {"cloudflared": "service:nginx"}; "network namespace") |
    need(all(.services[].volumes[]?; (.source // "" | test("docker[.]sock") | not)); "Docker socket") |
    need(all(.services.nginx.volumes[]; .read_only); "nginx mounts") |
    need((.services | map_values((.networks // {}) | keys)) == {
      "postgres":["launch-data"], "redis":["launch-redis"], "client-jwks":["launch-keys"],
      "mail-relay":["launch-mail","relay-link"],
      "auth-service":["auth-bff","auth-mail","auth-user","edge-auth","launch-data","launch-kafka","launch-keys"],
      "notification-service":["auth-mail","launch-data","launch-kafka","relay-link"],
      "user-service":["auth-user","launch-data","launch-kafka","user-bff"],
      "nginx":["edge-auth","edge-bff","edge-out"], "cloudflared":[],
      "web-bff":["auth-bff","edge-bff","launch-redis","user-bff"]
    }; "unexpected service network membership")
  ' <<<"$config" >/dev/null
  # Every service reads exactly the files that the manifest assigns to it.
  diff <(jq -r '.services | to_entries[] | .key as $s | .value.secrets[]?.source | "\(.) \($s)"' <<<"$config" | sort) \
    <(awk -F'\t' '!/^#/ { if ($5 == "all") $5 = "auth-service client-jwks nginx notification-service postgres redis user-service web-bff"
      n = split($5, readers, " "); for (i = 1; i <= n; i++) print $1, readers[i] }' config/launch/secrets.tsv | sort)

  # Production runs the image that the routing checks use.
  local image
  image=$(sed -n 's/^image=nginx@//p' scripts/web-edge-check.sh)
  [[ -n $image && $(jq -r .services.nginx.image <<<"$config") == *"@$image" ]] ||
    { echo 'nginx differs from the image in scripts/web-edge-check.sh' >&2; exit 1; }
  for variable in web-bff auth-service; do
    grep -Fxq 'server.ssl.client-auth=need' "config/launch/apps/$variable.properties"
  done
  # Auth must not take the host or the scheme of a redirect from a header.
  grep -Fxq 'server.forward-headers-strategy=none' config/launch/apps/auth-service.properties

  local kafka
  kafka=$(docker compose --env-file /dev/null -f compose.production.yaml -f compose.launch-kafka.yaml config --format json)
  jq -e --argjson apps "$config" '.networks.default.internal and (.services.kafka.ports // []) == [] and
    .networks.default.name == $apps.networks["launch-kafka"].name' <<<"$kafka" >/dev/null

  local scopes=openid,auth.session:manage,user.profile:read,user.profile:write
  grep -Fxq "auth.oauth.clients[0].user-scopes=$scopes" config/launch/apps/auth-service.properties
  grep -Fxq "bff.scopes=$scopes" config/launch/apps/web-bff.properties
  diff <(grep -E '^auth[.]oauth[.]clients\[[0-9]+\][.](id|service-scopes)=' config/launch/apps/auth-service.properties) - <<'CLIENTS'
auth.oauth.clients[0].id=web-bff
auth.oauth.clients[0].service-scopes=auth.account:register
auth.oauth.clients[1].id=svc-auth-service
auth.oauth.clients[1].service-scopes=notification.email:send
CLIENTS
  # The Kafka contract was reviewed at the revisions that the release builds.
  local service revision
  while read -r service revision _; do
    [[ $revision == "$(jq -er --arg s "$service" '.sourceRevisions[$s]' config/launch/kafka-acls.json)"* ]] ||
      { echo "Review config/launch/kafka-acls.json for $service $revision" >&2; exit 1; }
  done <scripts/launch-revisions.tsv
  echo 'Launch configuration checks passed'
}
if [[ $mode == static ]]; then static_check; exit; fi

[[ $mode =~ ^(flow|tls|jwks|restart|edge|signup)$ ]] || { echo "Unknown mode: $mode" >&2; exit 2; }
[[ ${GITHUB_ACTIONS:-} == true ]] || { echo 'Container checks run in GitHub Actions only.' >&2; exit 2; }
LAUNCH_RELEASE_DIR=$(realpath -- "${2:?Supply the release directory}")
export LAUNCH_RELEASE_DIR
# e2e_wait and e2e_sql
# shellcheck source=scripts/backend-smoke-e2e.sh
source scripts/backend-smoke-e2e.sh
# mn56_redirect_config
# shellcheck source=scripts/mn56-backchannel-e2e.sh
source scripts/mn56-backchannel-e2e.sh
# mn56_sc_password_login and mn56_sc_bff_login
# shellcheck source=scripts/mn56-social-content-e2e.sh
source scripts/mn56-social-content-e2e.sh

work=$(mktemp -d)
src=$work/src
export LAUNCH_MONITOR_DIR=$work/monitor
install -D -m 0444 "$LAUNCH_RELEASE_DIR/LaunchLag.class" "$LAUNCH_MONITOR_DIR/LaunchLag.class"
project="launch-$(cat /proc/sys/kernel/random/uuid)"
export LAUNCH_SECRET_DIR=$work/secrets LAUNCH_CHECK_MAIL_DIR=$work/mail LAUNCH_KAFKA_NETWORK=$project-kafka
export LAUNCH_WEB_DIR=$work/web
install -d -m 0755 "$LAUNCH_WEB_DIR"
export LAUNCH_MAIL_FROM=no-reply@example.test
export KAFKA_CLUSTER_ID=MkU3OEVBNTcwNTJENDM2Qk KAFKA_CONFIG_DIR=$work/kafka-config KAFKA_SECRET_DIR=$work/kafka-secrets
compose=(docker compose --env-file "$LAUNCH_RELEASE_DIR/release.env" -p "$project" "${files[@]}" -f compose.launch-check.yaml)
kafka=(docker compose --env-file /dev/null -p "$project-kafka" -f compose.production.yaml -f compose.launch-kafka.yaml)
apps=(auth-service user-service notification-service web-bff)
cleanup_log_suppression=

cleanup() {
  local status=$?
  trap - EXIT ERR
  if (( status != 0 )); then
    local reason=${cleanup_log_suppression:-}
    # Requests can leave sensitive data in logs before any privacy check runs.
    if [[ -z $reason && ( $mode == signup || $mode == edge ) ]]; then
      reason=$mode-check-failed
    fi
    if [[ -n $reason ]]; then
      printf 'Launch check %s cleanup: container logs suppressed (reason=%s status=%d)\n' \
        "$mode" "$reason" "$status" >&2
      # Only fixed service names and container states are printed; never raw logs, commands, or errors.
      timeout 20 "${compose[@]}" ps -a --format '{{.Service}} {{.State}} {{.Health}}' 2>/dev/null |
        sed 's/[[:space:]]*$//' |
        grep -E '^(auth-service|user-service|notification-service|web-bff|nginx|client-jwks|redis|postgres|mail-relay|mail-receiver|cloudflared) (created|restarting|running|removing|paused|exited|dead)( (starting|healthy|unhealthy))?$' |
        sed 's/^/Launch check container state: /' >&2 || true
    else
      timeout 20 "${compose[@]}" ps -a >&2 || true
      # Values are synthetic. Keep the output short all the same.
      timeout 30 "${compose[@]}" logs --no-color --tail 40 "${apps[@]}" nginx client-jwks redis 2>&1 | cut -c1-600 >&2 || true
      timeout 30 "${kafka[@]}" logs --no-color --tail 30 2>&1 | cut -c1-400 >&2 || true
    fi
  fi
  timeout 90 "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || status=1
  timeout 60 "${kafka[@]}" down -v >/dev/null 2>&1 || status=1
  # Service users own the installed secret files.
  sudo rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'echo "Launch check $mode failed at line $LINENO" >&2' ERR
step() { printf '[%4ds] %s\n' "$SECONDS" "$*"; }

bash scripts/launch-fixtures.sh "$work"
sudo bash scripts/launch-secrets-check.sh "$LAUNCH_SECRET_DIR"

container() { # NAME
  if [[ $1 == kafka ]]; then "${kafka[@]}" ps -aq kafka; else "${compose[@]}" ps -aq "$1"; fi
}
address() { # NAME: any address, every container network is reachable from the host
  docker inspect -f '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{end}}' "$(container "$1")" |
    awk 'NF && !found { print; found = 1 }'
}
# Certificate file, port and verified name of every TLS server.
declare -A tls=(
  [postgres]='postgres 5432 postgres' [redis]='redis 6379 redis' [kafka]='kafka 29092 kafka'
  [auth-service]='auth 443 auth.ggyaal.com' [user-service]='user 8443 user-service.internal'
  [notification-service]='notification 8443 notification-service.internal'
  [web-bff]='web-bff 29081 web-bff.internal' [client-jwks]='client-jwks 8443 client-jwks.internal'
  [mail-receiver]='mail 443 api.resend.com')

declare -a sc_bff_curl
issuer=https://auth.ggyaal.com
redirect=https://ggyaal.com/api/v1/auth/callback
sc_bff=https://web-bff.internal:29081
# web-bff and Auth accept only clients of their own CA. These checks use the certificate of nginx.
edge_client=(--cert "$src/edge-client.crt" --key "$src/edge-client.key")
curl_args=(--noproxy '*' --silent --show-error --max-time 20 --cacert "$src/ca.crt")
# Addresses can change when containers restart. nginx will send the same Host header.
refresh_addresses() {
  auth_address=$(address auth-service)
  sc_bff_curl=(curl "${curl_args[@]}" "${edge_client[@]}" --resolve "web-bff.internal:29081:$(address web-bff)" -H 'Host: ggyaal.com')
}
auth_call() { curl "${curl_args[@]}" "${edge_client[@]}" --resolve "auth.ggyaal.com:443:$auth_address" "$@"; }

expect_status() { # EXPECTED ACTUAL DESCRIPTION
  [[ $1 == "$2" ]] || { echo "$3: HTTP $2, expected $1" >&2; return 1; }
}
bff_api() { # SESSION METHOD PATH EXPECTED [CURL ARGS]
  local session=$work/$1 method=$2 path=$3 expected=$4 status
  shift 4
  status=$("${sc_bff_curl[@]}" -b "$session/bff.cookies" -H 'Origin: https://ggyaal.com' -H "@$session/bff-csrf.header" \
    -X "$method" -o "$work/body" -w '%{http_code}' "$sc_bff/api/v1/$path" "$@") || return
  expect_status "$expected" "$status" "BFF $method $path" || return
  cat "$work/body"
}
anonymous_session() { # SESSION
  mkdir -p "$work/$1"
  "${sc_bff_curl[@]}" --fail -c "$work/$1/bff.cookies" "$sc_bff/api/v1/session" |
    jq -er 'select(.authenticated == false) | "X-CSRF-Token: " + .csrfToken' >"$work/$1/bff-csrf.header"
}
register() { # SESSION EMAIL EXPECTED
  local key
  key="01900000-0000-7000-8000-$(openssl rand -hex 6)"
  [[ -s $work/password ]] || openssl rand -hex 24 | tr -d '\n' >"$work/password"
  jq -cn --arg email "$2" --rawfile password "$work/password" '{email: $email, password: $password, locale: "ko-KR"}' |
    bff_api "$1" POST registrations "$3" -H "Idempotency-Key: $key" -H 'Content-Type: application/json' --data-binary @-
}
received() {
  curl "${curl_args[@]}" --fail --resolve "api.resend.com:443:$(address mail-receiver)" https://api.resend.com/emails
}
mail_token() { # EMAIL
  received | jq -er --arg email "$1" --arg from "$LAUNCH_MAIL_FROM" '
    [.[] | select(.to == [$email] and .from == $from) | .text | scan("https://ggyaal[.]com/verify[?]token=([A-Za-z0-9_-]+)") | .[0]] |
    select(length == 1) | .[0]'
}
verify() { # SESSION EMAIL
  e2e_wait "verification mail for $2" mail_token "$2" >"$work/token"
  jq -cn --rawfile token "$work/token" '{token: ($token | rtrimstr("\n"))}' >"$work/token.json"
  bff_api "$1" POST email-verifications 204 -H 'Content-Type: application/json' --data-binary "@$work/token.json"
}
login() { # SESSION EMAIL
  # shellcheck disable=SC2034 # Read by mn56_sc_bff_login.
  sc_work=$work/$1 sc_email=$2
  mkdir -p "$sc_work"
  cp "$work/password" "$sc_work/target.password"
  rm -f "$sc_work"/*.cookies
  mn56_sc_bff_login
}
bff_status() { # SESSION PATH EXPECTED: quiet, for polling
  [[ $("${sc_bff_curl[@]}" -b "$work/$1/bff.cookies" -o /dev/null -w '%{http_code}' "$sc_bff/api/v1/$2" 2>/dev/null) == "$3" ]]
}
signup() { # SESSION EMAIL: registration through a readable profile
  anonymous_session "$1-anonymous"
  register "$1-anonymous" "$2" 202 | jq -e '.status == "VERIFICATION_PENDING"' >/dev/null
  verify "$1-anonymous" "$2"
  login "$1" "$2"
  e2e_wait "profile of $2" bff_status "$1" me/profile 200
}
patch_bio() { # SESSION TEXT
  local etag
  bff_api "$1" GET me/profile 200 -D "$work/headers" >/dev/null
  etag=$(awk 'tolower($1) == "etag:" { sub(/\r$/, "", $2); print $2 }' "$work/headers")
  [[ -n $etag ]]
  bff_api "$1" PATCH me/profile 200 -H "If-Match: $etag" -H 'Content-Type: application/merge-patch+json' \
    --data-binary "{\"bio\":\"$2\"}" | jq -e --arg bio "$2" '.bio == $bio' >/dev/null
}
bio_is() { bff_api "$1" GET me/profile 200 | jq -e --arg bio "$2" '.bio == $bio' >/dev/null; }

client_token() { # OUTPUT CURL_ARGS...: token request as web-bff, prints the status
  local output=$1
  shift
  timeout 20 java scripts/mn56-client-assertion.java "$src/web-bff-signing.jwk" "$issuer" >"$work/assertion"
  auth_call -o "$output" -w '%{http_code}' "$issuer/oauth2/token" --data client_id=web-bff \
    --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
    --data-urlencode "client_assertion@$work/assertion" "$@"
}
authorize() { # SCOPE CHALLENGE CURL_ARGS...: prints the redirect target
  local scope=$1 challenge=$2
  shift 2
  auth_call -o /dev/null -w '%{redirect_url}' -G "$issuer/oauth2/authorize" --data response_type=code \
    --data client_id=web-bff --data-urlencode "redirect_uri=$redirect" --data-urlencode "scope=$scope" \
    --data "code_challenge=$challenge" --data code_challenge_method=S256 --data state=check \
    -H 'Accept: text/html' "$@"
}
user_token() { # SCOPE EMAIL OUTPUT: writes an Authorization header file for a narrower grant
  local verifier challenge location status
  sc_work=$work/direct
  mkdir -p "$sc_work"
  verifier=$(openssl rand -hex 32)
  challenge=$(printf %s "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '/+' '_-' | tr -d '=')
  rm -f "$sc_work/op.cookies"
  location=$(authorize "$1" "$challenge" -c "$sc_work/op.cookies")
  [[ $location == "$issuer/login" ]]
  mn56_sc_password_login "$sc_work/op.cookies" "$2" "$work/password"
  location=$(authorize "$1" "$challenge" -b "$sc_work/op.cookies")
  [[ $location == "$redirect?"*code=* ]]
  location=${location#*code=}
  status=$(client_token "$sc_work/token.json" --data grant_type=authorization_code --data "code=${location%%&*}" \
    --data-urlencode "redirect_uri=$redirect" --data "code_verifier=$verifier")
  expect_status 200 "$status" 'code exchange'
  jq -er '"Authorization: Bearer " + .access_token' "$sc_work/token.json" >"$3"
}
user_api() { # TOKEN_FILE METHOD EXPECTED [CURL ARGS]
  local token=$1 method=$2 expected=$3 status
  shift 3
  status=$(curl "${curl_args[@]}" --resolve "user-service.internal:8443:$(address user-service)" -H "@$token" -X "$method" \
    -o "$work/body" -w '%{http_code}' https://user-service.internal:8443/api/v1/profiles/me "$@") || return
  expect_status "$expected" "$status" "user-service $method" || return
  cat "$work/body"
}
revoke_all_sessions() { # EMAIL
  local status
  user_token 'openid auth.session:manage' "$1" "$work/manager.header"
  status=$(auth_call -X DELETE -H "@$work/manager.header" -o /dev/null -w '%{http_code}' "$issuer/api/v1/sessions")
  expect_status 204 "$status" 'revoke sessions'
}
logged() { # SERVICE REGEX. Reads the whole log, so grep never closes the pipe early.
  "${compose[@]}" logs --no-color "$1" 2>&1 | grep -E "$2" >/dev/null
}
forbid_logged() { # SERVICE REGEX DESCRIPTION
  local service=$1 pattern=$2 description=$3
  local -a result=(0 0)
  # Drain the stream and distinguish grep's no-match from a failed producer.
  "${compose[@]}" logs --no-color "$service" 2>&1 | grep -E "$pattern" >/dev/null 2>&1 ||
    result=("${PIPESTATUS[@]}")
  if (( result[0] != 0 || result[1] > 1 )); then
    cleanup_log_suppression=privacy-check-failed
    echo "Cannot check logs for $service" >&2
    return 1
  fi
  if (( result[1] == 0 )); then
    cleanup_log_suppression=sensitive-data-detected
    echo "Forbidden log match in $service: $description" >&2
    return 1
  fi
}
sql_is() { [[ $(e2e_sql "$1" -c "$2") == "$3" ]]; }
all_healthy() {
  docker inspect "$@" | jq -e 'all(.[]; .State.Running and (.State.Health == null or .State.Health.Status == "healthy"))' >/dev/null
}

start_infrastructure() {
  local id
  timeout 180 "${kafka[@]}" up -d --wait --wait-timeout 170 &
  id=$!
  timeout 180 "${compose[@]}" up -d --wait --wait-timeout 170 postgres redis client-jwks
  wait "$id"
}
prepare_kafka() { bash scripts/launch-kafka.sh "$(container kafka)" /etc/kafka/secrets/admin.properties; }
start_apps() {
  timeout 300 "${compose[@]}" up -d --wait --wait-timeout 290
  refresh_addresses
}
start_all() { start_infrastructure; prepare_kafka; start_apps; }

check_containers() {
  local service error
  for service in "${apps[@]}" client-jwks mail-relay nginx; do
    docker inspect "$(container "$service")" | jq -e '.[0] | .HostConfig.ReadonlyRootfs and
      .HostConfig.CapDrop == ["ALL"] and .HostConfig.SecurityOpt == ["no-new-privileges:true"] and
      (.HostConfig.PortBindings // {}) == {} and .HostConfig.Memory > 0 and .HostConfig.MemorySwap == .HostConfig.Memory and
      .HostConfig.NanoCpus > 0 and .HostConfig.PidsLimit > 0 and .HostConfig.RestartPolicy.Name == "unless-stopped" and
      .State.Health.Status == "healthy" and .RestartCount == 0' >/dev/null ||
      { echo "Unexpected container state: $service" >&2; return 1; }
  done
  # A container refuses a JAR that is not the pinned one. user-service has no fixed address, so a
  # second container can start next to it.
  if error=$(timeout 60 "${compose[@]}" run --rm --no-deps -T -e "APP_SHA256=$(printf '0%.0s' {1..64})" user-service 2>&1); then
    echo 'A JAR with another digest started' >&2
    return 1
  fi
  [[ $error == *'app.jar does not match the pinned digest'* ]] || { echo "$error" | tail -n 3 | cut -c1-300 >&2; return 1; }
}
check_no_leaks() {
  local -a ids
  local previous=${cleanup_log_suppression:-}
  cleanup_log_suppression=privacy-check-failed
  cat "$src"/*.password "$src"/*.secret "$src/tunnel.token" "$work/token" >"$work/values"
  # The account password file has no final newline.
  { cat "$work/password"; echo; } >>"$work/values"
  mapfile -t ids < <("${compose[@]}" ps -aq)
  { docker inspect "${ids[@]}"; "${compose[@]}" logs --no-color 2>&1; } >"$work/output"
  if grep -Fq -f "$work/values" "$work/output"; then
    cleanup_log_suppression=sensitive-data-detected
    echo 'A secret value appears in container metadata or logs' >&2
    return 1
  fi
  cleanup_log_suppression=$previous
}

run_flow() {
  local email=flow@example.test account session groups location service status
  start_infrastructure
  # Before Flyway creates the queues, psql must fail and produce monitor status 2.
  status=0
  monitor >"$work/unavailable" 2>&1 || status=$?
  [[ $status == 2 ]]
  grep -q 'Launch monitor unavailable' "$work/unavailable"
  step 'PASS missing DB table returns monitor status 2'
  prepare_kafka
  start_apps
  step 'all containers healthy'
  check_containers
  # Positive control from the same namespace before testing blocked destinations.
  local pid
  pid=$(docker inspect -f '{{.State.Pid}}' "$(container notification-service)")
  sudo nsenter -t "$pid" -n curl "${curl_args[@]}" --resolve "api.resend.com:443:${LAUNCH_RELAY_PREFIX:-172.29.254}.2" https://api.resend.com/emails --fail >/dev/null
  for host in "$(address mail-receiver)" 192.0.2.1; do
    if sudo nsenter -t "$pid" -n ip route get "$host"; then return 1; fi
  done
  step 'PASS notification cannot route directly to provider or another external address'
  step 'PASS container hardening and artifact digest'

  anonymous_session probe
  session=$(awk '$6 == "__Host-session" { print $7 }' "$work/probe/bff.cookies" | base64 -d)
  # shellcheck disable=SC2016
  [[ $("${compose[@]}" exec -T redis sh -ec 'read -r REDISCLI_AUTH; export REDISCLI_AUTH
    exec redis-cli -h redis --tls --cacert /run/secrets/ca.crt --user web-bff --raw EXISTS "$1"' _ \
    "spring:session:sessions:$session" <"$src/web-bff.password") == 1 ]]
  step 'PASS web-bff stores sessions in Redis over TLS with its own ACL user'

  signup owner "$email"
  account=$(e2e_sql auth_db -c "SELECT id FROM account WHERE email = '$email' AND activated_at IS NOT NULL")
  bff_api owner GET session 200 | jq -e --arg id "$account" '.authenticated and .user.userId == $id' >/dev/null
  bff_api owner-anonymous POST email-verifications 400 -H 'Content-Type: application/json' \
    --data-binary "@$work/token.json" | jq -e '.code == "AUTH_VERIFICATION_TOKEN_INVALID"' >/dev/null
  step 'PASS registration, received mail, one-time verification and login'
  patch_bio owner 'first edit'
  bio_is owner 'first edit'
  step 'PASS own profile read and edit'

  diff <(e2e_sql auth_db -c "SELECT authorized_scopes FROM oauth2_authorization WHERE principal_name = '$account'" |
    tr -s ', ' '\n' | sort -u) <(printf '%s\n' auth.session:manage openid user.profile:read user.profile:write)
  user_token 'openid user.profile:read' "$email" "$work/reader.header"
  user_api "$work/reader.header" GET 200 | jq -e '.bio == "first edit"' >/dev/null
  user_api "$work/reader.header" PATCH 403 -H 'Content-Type: application/merge-patch+json' --data-binary '{"bio":"denied"}' |
    jq -e '.code == "AUTH_INSUFFICIENT_SCOPE"' >/dev/null
  bio_is owner 'first edit'
  location=$(authorize 'openid activity.record:read' "$(printf 'a%.0s' {1..43})")
  [[ $location == "$redirect?"*error=invalid_scope* ]]
  status=$(client_token "$work/body" --data grant_type=client_credentials --data scope=notification.email:send)
  expect_status 400 "$status" 'scope of another client'
  jq -e '.error == "invalid_scope"' "$work/body" >/dev/null
  step 'PASS session has exactly the four declared scopes, read-only token gets 403, undeclared scopes are refused'

  bff_api owner POST auth/logout 200 | jq -e '.redirectTo == "https://ggyaal.com/"' >/dev/null
  bff_api owner GET me/profile 401 >/dev/null
  location=$(auth_call --config "$work/owner/authorize.curl" -H 'Accept: text/html' -b "$work/owner/bff-op.cookies" \
    -o /dev/null -w '%{redirect_url}')
  [[ $location == "$issuer/login" ]]
  step 'PASS logout ends the BFF session and the Auth login'

  login again "$email"
  bff_api again GET me/profile 200 >/dev/null
  revoke_all_sessions "$email"
  e2e_wait 'back-channel logout reaches web-bff' bff_status again me/profile 401
  e2e_wait 'back-channel outbox drained' sql_is auth_db 'SELECT count(*) FROM backchannel_logout_outbox' 0
  step 'PASS sessions revoked at Auth end in web-bff through the back channel'

  e2e_wait 'profile events published' sql_is user_db \
    'SELECT count(*) >= 2 AND count(*) = count(published_at) FROM profile_outbox' t
  groups=$("${kafka[@]}" exec -T kafka /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server kafka:29092 \
    --command-config /etc/kafka/secrets/admin.properties --list | sort)
  diff <(echo "$groups") <(printf '%s\n' notification-service notification-service.web user-service-growth user-service-profile)
  for service in auth-service user-service notification-service; do
    if logged "$service" 'AuthorizationException|UNKNOWN_TOPIC_OR_PARTITION'; then
      echo "Kafka access problem in $service" >&2
      return 1
    fi
  done
  step 'PASS only the four expected consumer groups exist and no Kafka access was denied'
  check_no_leaks
  step 'PASS no secret value in container metadata or logs'
  check_recent_failures
}

probe_tls() { # NAME [HOST]: verifies the chain, and the name when HOST is given
  local name=$1 host=${2:-} port
  local -a options=()
  read -r _ port _ <<<"${tls[$name]}"
  if [[ $name == postgres ]]; then options+=(-starttls postgres); fi
  if [[ $name =~ ^(web-bff|auth-service)$ ]]; then options+=(-cert "$src/edge-client.crt" -key "$src/edge-client.key"); fi
  if [[ -n $host ]]; then options+=(-verify_hostname "$host"); fi
  timeout 10 openssl s_client -connect "$(address "$name"):$port" -CAfile "$src/ca.crt" -verify_return_error \
    "${options[@]}" </dev/null >"$work/tls.log" 2>&1
}
# Writes in place to keep the owner, mode and mounted inode.
# shellcheck disable=SC2024 # This user owns the sources, only the targets need sudo.
install_certificate() { # NAME right|wrong
  local base from
  read -r base _ <<<"${tls[$1]}"
  from=$base
  if [[ $2 == wrong ]]; then from=wrong; fi
  case $1 in
    kafka) cat "$src/$from.key" "$src/$from.crt" | sudo tee "$KAFKA_SECRET_DIR/broker.pem" >/dev/null ;;
    mail-receiver) sudo tee "$LAUNCH_CHECK_MAIL_DIR/tls.p12" <"$src/$from.p12" >/dev/null ;;
    *)
      sudo tee "$LAUNCH_SECRET_DIR/$base.key" <"$src/$from.key" >/dev/null
      sudo tee "$LAUNCH_SECRET_DIR/$base.crt" <"$src/$from.crt" >/dev/null
      ;;
  esac
}
# The server runs and its chain is trusted, so only the name decides.
expect_certificate() { # NAME right|wrong
  local host
  read -r _ _ host <<<"${tls[$1]}"
  e2e_wait_seconds=180 e2e_wait "$1 answers TLS" probe_tls "$1"
  if [[ $2 == right ]]; then
    probe_tls "$1" "$host"
  elif probe_tls "$1" "$host"; then
    echo "$1 still has the right name" >&2
    return 1
  else
    grep -Fq 'hostname mismatch' "$work/tls.log"
  fi
}
swap() { # NAME right|wrong
  install_certificate "$1" "$2"
  if [[ $1 == kafka ]]; then
    timeout 60 "${kafka[@]}" restart kafka
  else
    timeout 60 "${compose[@]}" restart --no-deps "$1"
  fi
  expect_certificate "$1" "$2"
  if [[ $1 == auth-service || $1 == web-bff ]]; then refresh_addresses; fi
}

# Every server starts with a certificate from the trusted CA for another name. Each rung shows the
# client refusing it, replaces only that certificate, and continues with what then works.
monitor() {
  MAX_PENDING=0 bash scripts/launch-monitor.sh "$(container postgres)" "$(container kafka)" /etc/kafka/secrets/admin.properties
}
check_recent_failures() {
  local status=0 result
  # A single statement fixes now() for both fixtures and the real monitor query.
  bash scripts/launch-monitor-test.sh "$work/inbox.sql"
  result=$(e2e_sql notification_db -c "WITH delivery_inbox(state,failure_reason,created_at,updated_at) AS (
    SELECT state,reason,now()-interval '1 day',now()-age*interval '1 second'
    FROM (VALUES ('SENDING','ACCEPTANCE_UNKNOWN',120),
                 ('SENDING','ACCEPTANCE_UNKNOWN',121),
                 ('SENDING',NULL,240),
                 ('SENDING','ACCEPTANCE_UNKNOWN',240),
                 ('SENDING','ACCEPTANCE_UNKNOWN',241),
                 ('READY','ACCEPTANCE_UNKNOWN',10),
                 ('READY',NULL,10),
                 ('SENT','ACCEPTANCE_UNKNOWN',150)) AS cases(state,reason,age))
    $(cat "$work/inbox.sql")")
  [[ $result == '6|86400|0|1|86400|3|5' ]]
  step 'PASS retry and stalled mail window boundaries'
  e2e_wait 'no pending work before failure fixtures' monitor
  e2e_sql notification_db -c "INSERT INTO delivery_inbox(event_id,state,created_at)
    VALUES (gen_random_uuid(),'FAILED',now()-interval '1 day')"
  monitor >"$work/mail-alert" || status=$?
  [[ $status == 1 ]]
  grep -Eq '^delivery_inbox count=1 .*recent_failed=1 ' "$work/mail-alert"
  e2e_sql notification_db -c "UPDATE delivery_inbox SET updated_at=created_at WHERE state='FAILED'"
  monitor >"$work/mail-old"
  grep -Eq '^delivery_inbox count=1 .*recent_failed=0 ' "$work/mail-old"
  step 'PASS only recent terminal mail failures alert'

  printf 'fixture\n' | timeout 60 "${kafka[@]}" exec -T kafka /opt/kafka/bin/kafka-console-producer.sh \
    --bootstrap-server kafka:29092 --command-config /etc/kafka/secrets/admin.properties \
    --topic auth.account.events.user-service.dlt --producer-property acks=all
  status=0
  monitor >"$work/dlt-alert" || status=$?
  [[ $status == 1 ]]
  grep -Eq '^dlt[.]auth[.]account[.]events[.]user-service[.]dlt count=1 .*recent_dlt=1$' "$work/dlt-alert"
  sleep 121
  DLT_WINDOW_SECONDS=120 monitor >"$work/dlt-old"
  grep -Eq '^dlt[.]auth[.]account[.]events[.]user-service[.]dlt count=1 .*recent_dlt=0$' "$work/dlt-old"
  step 'PASS retained DLT still counted after alert window closes'
}

mismatch() {
  e2e_wait "$1 refused $2" logged "$1" "No subject alternative DNS name matching ${2//./[.]} found"
  step "PASS $1 reports a name mismatch for $2"
}

run_tls() {
  export LAUNCH_TEST_DEBUG=-Djavax.net.debug=ssl
  local email=tls@example.test name service status
  # Establish the same successful requests with fresh caches before injecting faults.
  start_all
  signup control "$email"
  revoke_all_sessions "$email"
  e2e_wait 'control logout' bff_status control me/profile 401
  step 'PASS valid-name baseline for registration, mail, login, profile and back channel'
  timeout 120 "${compose[@]}" down -v
  timeout 90 "${kafka[@]}" down -v
  timeout 180 "${kafka[@]}" up -d --wait --wait-timeout 170
  prepare_kafka
  swap kafka wrong
  for name in postgres redis client-jwks auth-service user-service notification-service mail-receiver; do
    install_certificate "$name" wrong
  done
  "${compose[@]}" up -d --no-deps postgres redis client-jwks mail-receiver mail-relay
  for name in postgres redis client-jwks mail-receiver; do expect_certificate "$name" wrong; done
  step 'servers run with a trusted chain and the wrong name'

  "${compose[@]}" up -d --no-deps auth-service user-service notification-service
  for service in auth-service user-service notification-service; do
    e2e_wait "$service rejects PostgreSQL" logged "$service" 'hostname postgres could not be verified'
  done
  swap postgres right
  for service in auth-service user-service notification-service; do expect_certificate "$service" wrong; done
  step 'PASS PostgreSQL: three services refuse the wrong name and start with the right one'

  "${compose[@]}" up -d --no-deps web-bff
  e2e_wait 'web-bff rejects the issuer' logged web-bff 'No subject alternative DNS name matching auth[.]ggyaal[.]com found'
  swap auth-service right
  expect_certificate web-bff right
  refresh_addresses
  step 'PASS issuer: web-bff refuses the wrong name and starts with the right one'

  status=$("${sc_bff_curl[@]}" -o /dev/null -w '%{http_code}' "$sc_bff/api/v1/session")
  expect_status 503 "$status" 'session while Redis has the wrong name'
  logged web-bff 'SESSION_STORE_FAILED failure=CONNECTION'
  mismatch web-bff redis
  swap redis right
  mkdir "$work/none"
  : >"$work/none/bff.cookies"
  e2e_wait 'web-bff reconnects to Redis' bff_status none session 200
  step 'PASS Redis: web-bff refuses the wrong name'

  anonymous_session tls-anonymous
  register tls-anonymous "$email" 503 >/dev/null
  mismatch auth-service client-jwks.internal
  swap client-jwks right
  register tls-anonymous "$email" 202 >/dev/null
  step 'PASS client keys: Auth refuses the wrong name'

  e2e_wait 'Auth cannot hand over the mail' logged auth-service 'Verification email delivery failed'
  sql_is auth_db 'SELECT count(*) FROM verification_email_outbox' 1
  sql_is notification_db 'SELECT count(*) FROM email_request' 0
  mismatch auth-service notification-service.internal
  swap notification-service right
  e2e_wait 'Notification accepts the mail' sql_is notification_db 'SELECT count(*) FROM email_request' 1
  step 'PASS Notification: Auth refuses the wrong name and delivers later'

  for service in auth-service user-service notification-service; do
    e2e_wait "$service rejects Kafka" logged "$service" 'SSL handshake failed'
    mismatch "$service" kafka
  done
  sql_is notification_db 'SELECT count(published_at) FROM email_request' 0
  sql_is auth_db 'SELECT count(published_at) FROM activation_outbox' 0
  for service in user-service notification-service; do
    if logged "$service" 'partitions assigned'; then
      echo "$service consumed from Kafka under the wrong name" >&2
      return 1
    fi
  done
  swap kafka right
  for service in user-service notification-service; do
    e2e_wait "$service consumers recover without a restart" logged "$service" 'partitions assigned'
  done
  status=0
  monitor >"$work/stalled" || status=$?
  cat "$work/stalled"
  [[ $status == 1 ]]
  grep -Eq '^(email_request|activation_outbox) count=[1-9]' "$work/stalled"
  step 'PASS producers still stalled after broker repair and consumer reassignment'
  # The Kafka producer loses its first producer ID request when that meets a TLS error, and never
  # sends again. docs/launch-services.md tells operators to restart the producers.
  timeout 120 "${compose[@]}" restart --no-deps auth-service user-service notification-service
  for service in auth-service notification-service; do expect_certificate "$service" right; done
  expect_certificate user-service wrong
  refresh_addresses
  e2e_wait 'mail job published' sql_is notification_db 'SELECT count(published_at) FROM email_request' 1
  e2e_wait 'account event published' sql_is auth_db 'SELECT count(published_at) FROM activation_outbox' 1
  monitor >"$work/recovered" || [[ $? == 1 ]]
  for name in activation_outbox email_request; do
    grep -q "^$name count=0 " "$work/recovered"
  done
  step 'PASS monitor sees both producers drain after application restart'
  step 'PASS Kafka: three services refuse the wrong name and publish later'

  e2e_wait 'provider connection refused' sql_is notification_db \
    "SELECT state || ':' || failure_reason FROM delivery_inbox" READY:ACCEPTANCE_UNKNOWN
  mismatch notification-service api.resend.com
  swap mail-receiver right
  e2e_wait_seconds=150 verify tls-anonymous "$email"
  step 'PASS mail provider: Notification refuses the wrong name and sends later'

  login tls "$email"
  # The profile arrives through Kafka. Reading it still needs the right user-service name.
  e2e_wait 'profile created' sql_is user_db 'SELECT count(*) FROM profile' 1
  bff_api tls GET me/profile 503 >/dev/null
  mismatch web-bff user-service.internal
  swap user-service right
  e2e_wait 'web-bff reads the profile' bff_status tls me/profile 200
  step 'PASS user-service: web-bff refuses the wrong name'

  swap web-bff wrong
  revoke_all_sessions "$email"
  e2e_wait 'Auth cannot deliver the logout' sql_is auth_db \
    "SELECT count(*) > 0 FROM backchannel_logout_outbox WHERE last_error = 'relying party could not be reached'" t
  mismatch auth-service web-bff.internal
  swap web-bff right
  e2e_wait 'back-channel outbox drained' sql_is auth_db 'SELECT count(*) FROM backchannel_logout_outbox' 0
  bff_api tls GET me/profile 401 >/dev/null
  e2e_wait 'all queues drained' monitor
  step 'PASS back channel: Auth refuses the wrong web-bff name and delivers later'
}

# Force fresh decoders so a cached signing key cannot mask a failed JWKS fetch.
run_jwks() {
  export LAUNCH_TEST_DEBUG=-Djavax.net.debug=ssl
  local email=jwks@example.test phase user_status mail_status service
  start_all
  signup keys "$email"
  user_token 'openid user.profile:read' "$email" "$work/user.header"
  sed 's/web-bff/svc-auth-service/g' scripts/mn56-client-assertion.java >"$work/Assertion.java"
  timeout 20 java "$work/Assertion.java" "$src/auth-notification.jwk" "$issuer" >"$work/assertion"
  auth_call --fail "$issuer/oauth2/token" --data client_id=svc-auth-service --data grant_type=client_credentials \
    --data scope=notification.email:send --data-urlencode "client_assertion@$work/assertion" \
    --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer |
    jq -er '"Authorization: Bearer " + .access_token' >"$work/mail.header"
  for phase in baseline wrong right; do
    if [[ $phase != baseline ]]; then swap auth-service "$phase"; fi
    timeout 120 "${compose[@]}" restart --no-deps user-service notification-service
    for service in user-service notification-service; do expect_certificate "$service" right; done
    user_status=$(curl "${curl_args[@]}" --resolve "user-service.internal:8443:$(address user-service)" \
      -H "@$work/user.header" -o /dev/null -w '%{http_code}' https://user-service.internal:8443/api/v1/profiles/me)
    # Invalid body reaches validation only after successful JWT authentication.
    mail_status=$(curl "${curl_args[@]}" --resolve "notification-service.internal:8443:$(address notification-service)" \
      -H "@$work/mail.header" --json '{}' -o "$work/mail-response" -w '%{http_code}' https://notification-service.internal:8443/api/v1/emails)
    if [[ $phase == wrong ]]; then
      [[ $user_status =~ ^(401|500|503)$ && $mail_status =~ ^(401|500|503)$ ]]
      mismatch user-service auth.ggyaal.com
      mismatch notification-service auth.ggyaal.com
    else
      expect_status 200 "$user_status" profile
      expect_status 400 "$mail_status" mail
      jq -e '.code == "VALIDATION_FAILED"' "$work/mail-response" >/dev/null
    fi
    step "PASS cold Auth JWKS $phase: User $user_status Notification $mail_status"
  done
}

restart_docker() { # IDS: every container on this machine
  # Never restart a shared or self-hosted Docker daemon.
  [[ ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == Linux ]]
  diff <(printf '%s\n' "$@" | sort) <(docker ps -aq --no-trunc | sort)
  [[ $(docker info --format '{{.LiveRestoreEnabled}}') == false ]]
  timeout 120 sudo systemctl restart docker
}

run_restart() {
  local email=restart@example.test
  local -a ids
  start_all
  signup before "$email"
  patch_bio before 'kept across restarts'
  step 'baseline account, session and profile ready'

  timeout 120 "${compose[@]}" down
  timeout 60 "${kafka[@]}" down
  start_infrastructure
  bash scripts/launch-kafka.sh "$(container kafka)" /etc/kafka/secrets/admin.properties --verify-only
  prepare_kafka
  # Allocate the dynamic address before the relay even exists.
  "${compose[@]}" up -d --no-deps notification-service
  expect_certificate notification-service right
  [[ -z $(container mail-relay) ]]
  docker inspect "$(container notification-service)" | jq -e '
    .[0].NetworkSettings.Networks | to_entries | any(.[]; (.key | endswith("_relay-link")) and
      (.value.IPAddress | split(".") | last | tonumber | . >= 4 and . <= 6))' >/dev/null
  start_apps
  signup firstmail firstmail@example.test
  step 'PASS notification starts before relay and mail arrives'
  bio_is before 'kept across restarts'
  step 'PASS recreated containers keep the session, profile, topics and ACLs'

  # A host reboot starts every container at once, without the documented order.
  mapfile -t ids < <("${compose[@]}" ps -aq; container kafka)
  timeout 120 docker stop "${ids[@]}" >/dev/null
  printf '%s\n' "${ids[@]}" | xargs -P 0 -n 1 docker start >/dev/null
  e2e_wait_seconds=300 e2e_wait 'all containers healthy after an unordered start' all_healthy "${ids[@]}"
  refresh_addresses
  bio_is before 'kept across restarts'
  bff_api before POST auth/logout 200 >/dev/null
  bff_api before GET me/profile 401 >/dev/null
  login after "$email"
  patch_bio after 'edited after restart'
  signup second second@example.test
  step 'PASS after an unordered start: session kept, logout, login, edit and a new registration'

  restart_docker "${ids[@]}"
  e2e_wait_seconds=300 e2e_wait 'healthy after Docker daemon restart' all_healthy "${ids[@]}"
  refresh_addresses
  signup reboot reboot@example.test
  step 'PASS Docker daemon restart and mail delivery'
}

# The stand-in for cloudflared shares the namespace of nginx, like the real tunnel.
in_tunnel() { "${compose[@]}" exec -T cloudflared "$@"; }
edge() { # PORT PATH [CURL ARGS]: request as the tunnel sends it, for the visitor in $visitor
  local port=$1 path=$2
  shift 2
  in_tunnel curl --silent --path-as-is --max-time 25 --noproxy '*' -H "Host: ${edge_host:-ggyaal.com}" -H 'X-Forwarded-Proto: https' \
    -H 'CF-Ray: check' -H "CF-Connecting-IP: ${visitor:-8.8.8.8}" "$@" "http://127.0.0.1:$port$path"
}
edge_status() { # EXPECTED PATH [CURL ARGS]
  local expected=$1 path=$2 status
  shift 2
  status=$(edge 8080 "$path" -o /dev/null -w '%{http_code}' "$@") ||
    { local code=$?; echo "edge $path: curl exit $code" >&2; return "$code"; }
  expect_status "$expected" "$status" "edge $path"
}
site_is() { [[ $(edge 8080 /) == "$1" ]]; }
up_edge() { timeout 120 "${compose[@]}" up -d --wait --wait-timeout 110 --force-recreate nginx cloudflared; }
pid_of() { docker inspect -f '{{.State.Pid}}' "$(container "$1")"; }
edge_address() { # NAME [NETWORK]
  docker inspect "$(container "$1")" | jq -er --arg network "_${2:-edge-bff}" \
    '.[0].NetworkSettings.Networks | to_entries[] | select(.key | endswith($network)) | .value.IPAddress'
}
from() { # host|SERVICE COMMAND...: runs in that network namespace
  local where=$1
  shift
  if [[ $where == host ]]; then "$@"; else sudo nsenter -t "$(pid_of "$where")" -n "$@"; fi
}
# shellcheck disable=SC2016 # Expanded by the inner shell.
connects() { from "$1" timeout 5 bash -c ': <"/dev/tcp/$0/$1"' "$2" "$3" 2>/dev/null; } # WHERE ADDRESS PORT
bff_call() { # WHERE [CURL ARGS]: sets the curl exit code and the HTTP status separately
  local where=$1 address url=https://web-bff.internal:29081/api/v1/session host=ggyaal.com
  shift
  bff_name=web-bff.internal:29081
  if [[ ${mtls_server:-web-bff} == auth-service ]]; then
    url=https://auth.ggyaal.com/oauth2/jwks host=auth.ggyaal.com bff_name=auth.ggyaal.com:443
    address=$(edge_address auth-service edge-auth)
  else
    address=$(edge_address web-bff)
  fi
  bff_exit=0
  bff_status=$(from "$where" curl "${curl_args[@]}" --resolve "$bff_name:$address" \
    -H "Host: $host" -o /dev/null -w '%{http_code}' "$@" "$url" \
    2>"$work/bff.error") || bff_exit=$?
}
bff_accepts() { # WHERE [CURL ARGS]
  bff_call "$@"
  [[ $bff_exit == 0 && $bff_status == 200 ]] || { bff_report "$1" 'did not accept'; return 1; }
}
# Only an alert about the client certificate counts. Every other failure means nothing was tested.
bff_refuses() { # WHERE [CURL ARGS]
  bff_call "$@"
  if [[ ! $bff_exit =~ ^(35|55|56)$ || $bff_status != 000 ]] ||
    ! grep -Eiq 'alert (certificate required|bad certificate|certificate unknown|unknown ca)' "$work/bff.error"; then
    bff_report "$1" 'did not refuse the certificate of'
    return 1
  fi
}
bff_report() { echo "$bff_name $2 $1: curl exit $bff_exit, HTTP $bff_status, $(cut -c1-200 "$work/bff.error")" >&2; }

check_isolation() {
  local where address listener
  local -a addresses
  mapfile -t addresses < <(docker inspect -f '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{end}}' \
    "$(container nginx)" | awk NF)
  [[ ${#addresses[@]} == 3 ]]
  # The probe must notice a listener that is not limited to the loopback.
  sudo nsenter -t "$(pid_of nginx)" -n timeout 12 python3 -m http.server 8082 --bind 0.0.0.0 --directory "$LAUNCH_WEB_DIR" >/dev/null 2>&1 &
  listener=$!
  for where in host web-bff; do
    e2e_wait "control listener seen from $where" connects "$where" "$(edge_address nginx)" 8082
  done
  wait "$listener" || true # It ends by its time limit.
  connects cloudflared 127.0.0.1 8080
  # A failure to enter a namespace must not look like a blocked connection.
  for where in web-bff client-jwks user-service; do from "$where" true; done
  for address in 127.0.0.1 "${addresses[@]}"; do
    for where in host web-bff client-jwks user-service; do
      if connects "$where" "$address" 8080; then
        echo "$where reaches nginx at $address" >&2
        return 1
      fi
    done
  done
}
# Failures that never reach a certificate decision must not pass as a refusal.
not_a_refusal() { # CURL_EXIT HOST:PORT [CURL ARGS]
  local expected=$1 target=$2
  shift 2
  if bff_refuses host --connect-to "web-bff.internal:29081:$target" "$@" 2>"$work/control"; then
    echo "Counted as a refusal: $target" >&2
    return 1
  fi
  [[ $bff_exit == "$expected" ]] || { cat "$work/control" >&2; return 1; }
}
check_refusal_controls() {
  local servers port code=0
  # One server accepts connections and stays silent, the other answers without TLS.
  timeout 30 python3 -c '
import http.server, socket, threading
silent = socket.create_server(("127.0.0.1", 29097))
threading.Thread(target=http.server.HTTPServer(("127.0.0.1", 29098), http.server.SimpleHTTPRequestHandler).serve_forever).start()
' >/dev/null 2>&1 &
  servers=$!
  for port in 29097 29098; do e2e_wait "control server $port" connects host 127.0.0.1 "$port"; done
  not_a_refusal 28 127.0.0.1:29097 --max-time 2
  not_a_refusal 35 127.0.0.1:29098
  not_a_refusal 7 127.0.0.1:29099
  not_a_refusal 6 missing.invalid:29081
  kill "$servers" || true
  wait "$servers" || true
  # A valid certificate is not a refusal either.
  if bff_refuses host "${edge_client[@]}" 2>/dev/null; then return 1; fi
  # The status check passes the curl failure on, even when the expected status is 000.
  edge_status 000 / --connect-to '::127.0.0.1:29099' 2>/dev/null || code=$?
  [[ $code == 7 ]]
}
check_client_certificates() { # For web-bff, or for the service in $mtls_server
  local where name
  for where in host cloudflared; do
    bff_accepts "$where" "${edge_client[@]}"
    bff_refuses "$where"
    # The same subject from another CA, and a server certificate from the internal CA.
    for name in rogue user; do
      bff_refuses "$where" --cert "$src/$name.crt" --key "$src/$name.key"
    done
  done
  if in_tunnel test -e /etc/nginx/web-bff-client.key; then return 1; fi
  "${compose[@]}" exec -T nginx test -r /etc/nginx/web-bff-client.key
}

# A second nginx with the production site files, where only the port and the log differ.
start_open_edge() {
  # shellcheck disable=SC2016 # Expanded in the container.
  # The issuer copy also takes the name that it expects from Auth out of a test header.
  "${compose[@]}" exec -T nginx sh -ec '
    sed -e "s/127[.]0[.]0[.]1:8080/127.0.0.1:8081/" -e "s#/var/log/nginx/web-edge.log#/tmp/open.log#" \
      -e "s#proxy_ssl_name auth.ggyaal.com;#proxy_ssl_name \$http_x_test_name;#" /launch/auth.conf >/tmp/open-auth.conf
    grep -q "http_x_test_name" /tmp/open-auth.conf
    sed -e "s/127[.]0[.]0[.]1:8080/127.0.0.1:8081/" -e "s#/var/log/nginx/web-edge.log#/tmp/open.log#" \
      /launch/ggyaal.conf >/tmp/open-site.conf
    sed -e "s#/launch/ggyaal.conf#/tmp/open-site.conf#" -e "s#/launch/auth.conf#/tmp/open-auth.conf#" -e "s#/tmp/nginx.pid#/tmp/open.pid#" \
      -e "s#/dev/stderr#/tmp/open-error.log#" /launch/edge.conf >/tmp/open.conf
    nginx -c /tmp/open.conf'
}
visitor_session() { # Sets the cookie and token of a new anonymous session.
  edge 8080 /api/v1/session -D - >"$work/visitor"
  cookie=$(grep -io '__Host-session=[^;]*' "$work/visitor")
  csrf=$(tr -d '\r' <"$work/visitor" | sed '1,/^$/d' | jq -er .csrfToken)
}
verification() { # EXPECTED VISITOR [CURL ARGS]
  local expected=$1 visitor=$2 status
  shift 2
  status=$(edge 8080 /api/v1/email-verifications -X POST -H "Cookie: $cookie" -H "X-CSRF-Token: $csrf" \
    -H 'Origin: https://ggyaal.com' -H 'Content-Type: application/json' -o /dev/null -w '%{http_code}' \
    --data '{"token":"synthetic-invalid-token"}' "$@")
  expect_status "$expected" "$status" 'email-verifications'
}
check_visitor_address() {
  local cookie csrf
  # The verification route shows which address web-bff counts.
  bash scripts/launch-web.sh signup verify-only
  visitor_session
  for _ in 1 2 3; do verification 400 8.8.8.8; done
  verification 429 8.8.8.8
  # A new session and forged headers stay in the exhausted source.
  visitor_session
  verification 429 8.8.8.8 -H 'X-Forwarded-For: 1.1.1.1'
  verification 429 8.8.8.8 -H 'X-Forwarded-For: 1.1.1.1' -H 'X-Real-IP: 1.1.1.1' -H 'Forwarded: for=1.1.1.1'
  verification 403 8.8.8.8 -H 'CF-Connecting-IP: 1.1.1.1'
  # Another visitor is not affected, so the limit is not shared by everyone behind nginx.
  verification 400 1.1.1.1 -H 'X-Forwarded-For: 8.8.8.8'
  # A peer other than nginx is counted by its own address, whatever it claims.
  local address status
  for address in 9.9.9.1 9.9.9.2 9.9.9.3 9.9.9.4; do
    status=$(curl "${curl_args[@]}" "${edge_client[@]}" --resolve "web-bff.internal:29081:$(edge_address web-bff)" \
      -X POST -H 'Host: ggyaal.com' -H "Cookie: $cookie" -H "X-CSRF-Token: $csrf" -H 'Origin: https://ggyaal.com' \
      -H 'Content-Type: application/json' -H "X-Forwarded-For: $address" --data '{"token":"synthetic-invalid-token"}' \
      -o /dev/null -w '%{http_code}' https://web-bff.internal:29081/api/v1/email-verifications)
    if [[ $address == 9.9.9.4 ]]; then expect_status 429 "$status" 'untrusted peer'; else expect_status 400 "$status" 'untrusted peer'; fi
  done
  bash scripts/launch-web.sh signup close
  verification 404 1.1.1.1
}
check_closed_routes() {
  local path image=/api/v1/profiles/00000000-0000-7000-8000-000000000001/image
  edge_status 200 /api/v1/session
  edge_status 401 /api/v1/me/profile
  # web-bff itself asks for a login here, so the 404 comes from nginx.
  bff_api probe GET "${image#/api/v1/}" 401 >/dev/null
  edge_status 404 "$image"
  for path in registrations email-verifications auth/backchannel-logout; do
    edge_status 404 "/api/v1/$path" -X POST -H 'Content-Type: application/json' --data '{}'
  done
}

# The issuer as a browser reaches it. Every answer is checked: who gave it, where it redirects,
# its cookie and its security headers. A failed connection ends the check with the curl exit code.
auth_edge() { # EXPECTED nginx|auth TARGET [CURL ARGS]: keeps the cookie in op_cookie, sets redirected
  local expected=$1 by=$2 target=$3 status origin=nginx cookie name code=0
  local -a cookies=()
  shift 3
  if [[ -n ${op_cookie:-} ]]; then cookies=(-H "Cookie: $op_cookie"); fi
  edge_host=auth.ggyaal.com edge 8080 / --request-target "$target" -D - "${cookies[@]}" "$@" >"$work/answer" || code=$?
  [[ $code == 0 ]] || { echo "auth $target: curl exit $code" >&2; return "$code"; }
  sed '/^\r*$/q' "$work/answer" | tr -d '\r' >"$work/answer.headers"
  status=$(awk 'NR == 1 { print $2 }' "$work/answer.headers")
  [[ $status =~ ^($expected)$ ]] || { echo "auth $target: HTTP $status, expected $expected" >&2; return 1; }
  # Only Auth sets this header, so an answer of nginx cannot pass for one of Auth.
  if grep -iq '^x-frame-options: deny$' "$work/answer.headers"; then origin=auth; fi
  [[ $origin == "$by" ]] || { echo "auth $target: HTTP $status came from $origin, expected $by" >&2; return 1; }
  redirected=$(sed -n 's/^location: *//Ip' "$work/answer.headers")
  if [[ -n $redirected ]]; then
    [[ $redirected =~ ^(https://(auth[.])?ggyaal[.]com)?/([^/]|$) ]] || { echo "auth $target redirects elsewhere" >&2; return 1; }
    if [[ $redirected == /* ]]; then redirected=$issuer$redirected; fi
    { grep -oE '(code|state)=[^&]{16,}' <<<"$redirected" || true; } | cut -d= -f2- >>"$work/private"
  fi
  cookie=$(sed -n 's/^set-cookie: *//Ip' "$work/answer.headers")
  if [[ -n $cookie ]]; then
    [[ $cookie =~ ^JSESSIONID=[0-9A-F]{32}\; && $cookie != *$'\n'* && ! ${cookie,,} =~ domain= ]]
    for name in Path=/ Secure HttpOnly SameSite=Lax; do
      [[ "$cookie;" == *"; $name;"* ]] || { echo "Session cookie without $name" >&2; return 1; }
    done
    op_cookie=${cookie%%;*}
    echo "${op_cookie#*=}" >>"$work/private"
  fi
  # nginx answers a malformed request before it selects a site.
  if [[ $status == 400 && $by == nginx ]]; then return; fi
  for name in 'cache-control: no-store' 'x-content-type-options: nosniff' 'referrer-policy: strict-origin' \
    "content-security-policy: default-src 'none'; style-src 'self'; form-action 'self' https://ggyaal.com; base-uri 'none'; frame-ancestors 'none'"; do
    [[ $(grep -i "^${name%%:*}:" "$work/answer.headers" | tr '[:upper:]' '[:lower:]') == "$name" ]] ||
      { echo "auth $target: unexpected ${name%%:*}" >&2; return 1; }
  done
}
no_cookie() { # nginx answers the landing page itself, so the last answer must not touch the session.
  if grep -i '^set-cookie' "$work/answer.headers" >/dev/null; then echo 'The landing redirect sets a cookie' >&2; return 1; fi
}
open_login() { # A new browser on the login page
  op_cookie=
  auth_edge 200 auth /login
  csrf=$(sed -n 's/.*name="_csrf"[^>]*value="\([^"]*\)".*/\1/p' "$work/answer")
  [[ -n $csrf && -n $op_cookie ]]
  echo "$csrf" >>"$work/private"
}
submit_login() { # EXPECTED EMAIL PASSWORD_FILE [CSRF]
  jq -jn --arg user "$2" --rawfile password "$3" --arg csrf "${4-$csrf}" \
    '"username=\($user | @uri)&password=\($password | @uri)" + if $csrf == "" then "" else "&_csrf=\($csrf | @uri)" end' >"$work/form"
  auth_edge "$1" auth /login --data-binary @- <"$work/form"
}
logins() { e2e_sql auth_db -c 'SELECT count(*) FROM op_login'; }
authorize_target() { # STATE [REDIRECT_URI]
  jq -jn --arg state "$1" --arg uri "${2:-$redirect}" '"/oauth2/authorize?response_type=code&client_id=web-bff" +
    "&redirect_uri=\($uri | @uri)&scope=\("openid user.profile:read" | @uri)&state=\($state)" +
    "&code_challenge=\("a" * 43)&code_challenge_method=S256"'
}
auth_accounts() { # One registered account, and copies with the same password
  anonymous_session accounts
  register accounts login@example.test 202 >/dev/null
  e2e_wait 'verification mail' mail_token login@example.test >"$work/token"
  e2e_sql auth_db -c "UPDATE account SET activated_at = now() WHERE email = 'login@example.test'"
  e2e_sql auth_db -c "INSERT INTO account(id, email, password_hash, activated_at, administrator)
    SELECT gen_random_uuid(), name || '@example.test', password_hash, now(), name = 'admin'
    FROM account, (VALUES ('locked'), ('admin')) AS copies(name) WHERE email = 'login@example.test'"
  sql_is auth_db 'SELECT count(*) FROM account WHERE activated_at IS NOT NULL' 3
  openssl rand -hex 24 | tr -d '\n' >"$work/wrong.password"
  { cat "$work/password"; echo; cat "$work/wrong.password"; echo; } >>"$work/private"
}
check_auth_login() {
  local site before op_cookie='' csrf='' redirected=''
  # From the site through the login and back, as a browser does it.
  edge 8080 '/api/v1/auth/login?returnTo=%2F' -D - -o /dev/null | tr -d '\r' >"$work/site"
  site=$(grep -io '__Host-session=[^;]*' "$work/site")
  redirected=$(sed -n 's/^location: *//Ip' "$work/site")
  [[ $redirected == "$issuer/oauth2/authorize?"* ]]
  auth_edge 302 auth "${redirected#"$issuer"}" -H 'Accept: text/html'
  [[ $redirected == "$issuer/login" ]]
  auth_edge 200 auth /login
  csrf=$(sed -n 's/.*name="_csrf"[^>]*value="\([^"]*\)".*/\1/p' "$work/answer")
  # The page loads nothing but the one open file.
  [[ $(grep -oE '(href|src|action)="[^"]*"' "$work/answer" | sort) == $'action="/login"\nhref="/default-ui.css"' ]]
  auth_edge 200 auth /default-ui.css
  grep -iq '^content-type: text/css' "$work/answer.headers"
  submit_login 302 login@example.test "$work/password"
  [[ $redirected == "$issuer/oauth2/authorize?"* ]]
  auth_edge 302 auth "${redirected#"$issuer"}" -H 'Accept: text/html'
  [[ $redirected == "$redirect?"*code=* ]]
  edge 8080 "${redirected#https://ggyaal.com}" -H "Cookie: $site" -D - -o /dev/null | tr -d '\r' >"$work/site"
  grep -Eiq '^location: (https://ggyaal[.]com)?/$' "$work/site"
  site=$(grep -io '__Host-session=[^;]*' "$work/site" || echo "$site")
  echo "${site#*=}" >>"$work/private"
  edge 8080 /api/v1/session -H "Cookie: $site" | jq -e .authenticated >/dev/null
  step 'PASS login from the site through nginx and Auth and back'

  before=$(logins)
  open_login
  submit_login 302 login@example.test "$work/wrong.password"
  [[ $redirected == "$issuer/login?error" ]]
  auth_edge 200 auth '/login?error'
  grep -Fq 'Invalid credentials' "$work/answer"
  submit_login 302 nobody@example.test "$work/password"
  [[ $redirected == "$issuer/login?error" ]]

  # No token, a wrong token, and the right token without its session.
  submit_login 403 login@example.test "$work/password" ''
  submit_login 403 login@example.test "$work/password" wrong
  op_cookie=
  submit_login 403 login@example.test "$work/password"
  [[ $(logins) == "$before" ]]
  open_login
  submit_login 302 login@example.test "$work/password"
  [[ $redirected != *error* && $(logins) == $((before + 1)) ]]
  step 'PASS wrong passwords and missing or foreign CSRF tokens are refused'

  [[ $redirected == "$issuer/" || $redirected == "$issuer/?"* ]]
  auth_edge 302 nginx "${redirected#"$issuer"}"
  [[ $redirected == https://ggyaal.com/ ]]
  no_cookie
  edge_status 200 /
  step 'PASS direct login lands on the site home page'
}
check_auth_lock() {
  local visitor=1.1.1.1 before attempt op_cookie='' csrf='' redirected=''
  local locked="SELECT coalesce(locked_until > now(), false) FROM account WHERE email = 'locked@example.test'"
  before=$(logins)
  open_login
  # The fifth wrong password locks, no earlier one.
  for attempt in {1..5}; do
    sql_is auth_db "$locked" f || { echo "Locked before wrong password $attempt" >&2; return 1; }
    submit_login 302 locked@example.test "$work/wrong.password"
    [[ $redirected == "$issuer/login?error" ]]
  done
  sql_is auth_db "$locked" t || { echo 'Five wrong passwords did not lock the account' >&2; return 1; }
  submit_login 302 locked@example.test "$work/password"
  [[ $redirected == "$issuer/login?error" && $(logins) == "$before" ]]
  # Only the lock stood in the way.
  e2e_sql auth_db -c "UPDATE account SET locked_until = now() - interval '1 second' WHERE email = 'locked@example.test'"
  submit_login 302 locked@example.test "$work/password"
  [[ $redirected != *error* && $(logins) == $((before + 1)) ]]
  step 'PASS five wrong passwords lock the account, also for the right one'
}
check_auth_administrator() {
  local visitor=1.0.0.1 before status op_cookie='' csrf='' redirected=''
  before=$(logins)
  open_login
  submit_login 302 admin@example.test "$work/password"
  [[ $redirected == "$issuer/login/mfa" ]]
  auth_edge 404 nginx /login/mfa
  auth_edge 404 nginx /login/mfa --data 'action=verify&code=000000'
  # Auth itself has the page, so the 404 comes from nginx.
  status=$(auth_call -H "Cookie: $op_cookie" -o /dev/null -w '%{http_code}' "$issuer/login/mfa")
  expect_status 503 "$status" 'second factor without a configured key'
  # The password alone gives no login: Auth asks again instead of issuing a code.
  auth_edge 302 auth "$(authorize_target synthetic-administrator-state)" -H 'Accept: text/html'
  [[ $redirected == "$issuer/login" && $(logins) == "$before" ]]
  step 'PASS an administrator password gives no login and no code, the second factor stays closed'
}
auth_closed() { # Reads "METHOD TARGET" lines and sends them in one go. nginx must refuse every one.
  local method target
  local -a arguments=() targets=() results
  while read -r method target; do
    targets+=("$method $target")
    if (( ${#arguments[@]} )); then arguments+=(--next); fi
    if [[ $method == HEAD ]]; then arguments+=(--head); else arguments+=(--request "$method"); fi
    arguments+=(--silent --path-as-is --max-time 5 --noproxy '*' --output /dev/null --request-target "$target"
      -H 'Host: auth.ggyaal.com' -H 'X-Forwarded-Proto: https' -H 'CF-Ray: check' -H 'CF-Connecting-IP: 8.8.8.8'
      --write-out '%{exitcode} %{http_code} [%header{x-frame-options}%header{location}]\n' http://127.0.0.1:8080/)
  done
  # curl's own exit code covers the last request only. The results hold the code of each.
  mapfile -t results < <(in_tunnel curl "${arguments[@]}" </dev/null)
  [[ ${#targets[@]} -gt 0 && ${#results[@]} == "${#targets[@]}" ]] || { echo "${#results[@]} answers to ${#targets[@]} requests" >&2; return 1; }
  for method in "${!targets[@]}"; do
    [[ ${results[method]} =~ ^0\ (400|404|405)\ \[\]$ ]] || { echo "${targets[method]}: ${results[method]}" >&2; return 1; }
    # Only a malformed request or TRACE, which nginx refuses itself, may differ from 404.
    if [[ ${results[method]} == '0 405 '* && ${targets[method]} != TRACE* ]]; then echo "${targets[method]}: 405" >&2; return 1; fi
    if [[ ${results[method]} == '0 400 '* && ! ${targets[method]} =~ [%.\\#] ]]; then echo "${targets[method]}: 400" >&2; return 1; fi
  done
}
check_auth_routes() {
  local path method status op_cookie='' redirected=''
  # Auth answers these itself, so the 404 below come from nginx.
  for path in /oauth2/jwks /.well-known/openid-configuration; do
    status=$(auth_call -o /dev/null -w '%{http_code}' "$issuer$path")
    expect_status 200 "$status" "Auth $path"
  done
  # One request with all header checks, then the rest together.
  auth_edge 404 nginx /oauth2/token -X POST
  for path in / '/?continue' '/?next=//evil.example' '/?continue=https://evil.example/private-landing-query'; do
    auth_edge 302 nginx "$path" -H 'X-Forwarded-Host: evil.example'
    [[ $redirected == https://ggyaal.com/ ]]
    no_cookie
  done
  echo private-landing-query >>"$work/private"
  auth_edge 404 nginx / -X POST
  {
    printf 'GET %s\n' // //evil.example/ /./ /x/../ https://auth.ggyaal.com/ https://evil.example/
    for path in /login/mfa /oauth2/token /oauth2/revoke /oauth2/introspect /oauth2/jwks /oauth2/register \
      /oauth2/device_authorization /oauth2/device_verification /oauth2/par /userinfo /connect/logout /connect/register \
      /logout /error /.well-known/openid-configuration /.well-known/oauth-authorization-server /actuator /actuator/health \
      /api/v1/accounts /api/v1/email-verifications /api/v1/sessions /api/v1/internal/ai-accounts \
      /login/webauthn.js /favicon.ico /index.html /.edge-ready; do
      printf '%s\n' "GET $path" "POST $path"
    done
    for path in / /login /oauth2/authorize /default-ui.css; do
      for method in HEAD PUT PATCH DELETE OPTIONS TRACE; do echo "$method $path"; done
    done
    printf 'POST %s\n' /oauth2/authorize /default-ui.css
    printf 'GET %s\n' /LOGIN /Login /login/ //login /./login /x/../login /login/. /login/../login /%6cogin /%6Cogin /login%2f \
      /login%20 /login%00 /login%0a /login%3ferror '/login;x' '/login;x=/../../oauth2/token' '/login#x' '/login\..\oauth2\token' \
      /login/%6dfa /login%2fmfa /login//mfa /LOGIN/mfa /login/../oauth2/token /login/..%2foauth2%2ftoken '/login/..;/oauth2/token' \
      /login%252fmfa /OAuth2/authorize /oauth2//authorize /oauth2/./authorize /oauth2/authorize/ /oauth2/%61uthorize \
      /oauth2%2fauthorize '/oauth2/authorize;a=b' /oauth2/authorize/../token /oauth2/authorize%2f..%2ftoken \
      /default-ui.css/../oauth2/token /DEFAULT-UI.CSS /default-uiXcss https://auth.ggyaal.com/oauth2/token
  } >"$work/closed"
  auth_closed <"$work/closed"
  # Headers cannot name another host, scheme or path, and foreign redirect targets are refused.
  auth_edge 302 auth "$(authorize_target synthetic-forwarded-state)" -H 'Accept: text/html' -H 'X-Forwarded-Host: evil.example' \
    -H 'X-Forwarded-Port: 8443' -H 'Forwarded: host=evil.example;proto=http' -H 'X-Original-URL: /oauth2/token' -H 'X-Rewrite-URL: /oauth2/token'
  [[ $redirected == "$issuer/login" ]]
  auth_edge 400 auth "$(authorize_target synthetic-foreign-state https://evil.example/)" -H 'Accept: text/html'
  [[ -z $redirected ]]
  auth_edge 403 nginx /login -H 'CF-Connecting-IP: 1.1.1.1'
  head -c 9000 /dev/zero | tr '\0' a >"$work/large"
  auth_edge 413 nginx /login --data-binary @- <"$work/large"
  auth_edge 413 nginx /login --data-binary @- -H 'Transfer-Encoding: chunked' <"$work/large"
  # The certificate of Auth must carry its name. The wrong name goes first, because nginx may keep a
  # connection that it has verified and use it again.
  for path in 'wrong.internal 502' 'auth.ggyaal.com 200'; do
    status=$(edge_host=auth.ggyaal.com edge 8081 /login -H "X-Test-Name: ${path% *}" -o /dev/null -w '%{http_code}')
    expect_status "${path#* }" "$status" "Auth expected as ${path% *}"
  done
  step 'PASS only the login paths and methods are open, whatever the spelling or the headers'
}
limited() { # VISITOR COUNT ACCEPTED [CURL ARGS]: prints how many of COUNT requests got 429
  local visitor=$1 count=$2 accepted=$3
  shift 3
  # curl repeats the request for each fragment and never sends it. Auth has no page for an unknown query.
  edge_host=auth.ggyaal.com edge 8080 "/login#[1-$count]" -o /dev/null -w '%{http_code} %header{retry-after}\n' "$@" >"$work/codes"
  # Anything else, such as a failed connection, is neither accepted nor limited.
  [[ $(grep -Ecx "$accepted |429 60" "$work/codes") == "$count" ]] || { sort "$work/codes" | uniq -c >&2; return 1; }
  grep -c '^429' "$work/codes" || true
}
limited_between() { # MINIMUM MAXIMUM LIMITED_ARGS...: one attempt returns every 6 s, so allow a little
  local minimum=$1 maximum=$2 count
  shift 2
  count=$(limited "$@")
  (( count >= minimum && count <= maximum )) || { echo "$1: $count of $2 limited, expected $minimum to $maximum" >&2; return 1; }
}
check_auth_limits() {
  # Without a token Auth refuses with 403 before it looks at a password.
  local -a post=(403 -X POST)
  limited_between 6 9 9.9.9.10 40 "${post[@]}"
  limited_between 8 10 9.9.9.10 10 "${post[@]}" -H 'X-Forwarded-For: 1.1.1.1' -H 'X-Real-IP: 1.1.1.1' -H 'Forwarded: for=1.1.1.1' \
    -H 'True-Client-IP: 1.1.1.1' -H 'CF_Connecting_IP: 1.1.1.1' -H 'Cookie: JSESSIONID=synthetic-cookie-marker'
  limited_between 8 10 ::ffff:9.9.9.10 10 "${post[@]}"
  limited_between 0 0 9.9.9.11 10 "${post[@]}" -H 'X-Forwarded-For: 9.9.9.10'
  # The login page itself stays available.
  limited_between 0 0 9.9.9.10 5 200
  # An IPv6 visitor is a /64.
  limited_between 6 9 2001:4860:4860:1::1 40 "${post[@]}"
  limited_between 8 10 2001:4860:4860:1:ffff:ffff:ffff:ffff 10 "${post[@]}"
  limited_between 0 0 2001:4860:4860:2::1 10 "${post[@]}"
  # Pages have their own, wider limit.
  limited_between 15 39 9.9.9.12 140 200
  step 'PASS login attempts are limited per visitor, forged headers do not help'
}
check_auth_privacy() {
  local status=0 previous=${cleanup_log_suppression:-}
  cleanup_log_suppression=privacy-check-failed
  # The markers of the requests above, and every real code, state, cookie, token and password.
  printf '%s\n' synthetic-administrator-state synthetic-forwarded-state synthetic-foreign-state synthetic-cookie-marker \
    login@example.test locked@example.test admin@example.test nobody@example.test >>"$work/private"
  if grep -qx '' "$work/private"; then echo 'Empty value in the privacy list' >&2; return 1; fi
  "${compose[@]}" logs --no-color nginx auth-service >"$work/output" 2>&1
  grep -Eq 'nginx.* auth-[a-z]+ [a-z]+$' "$work/output"
  grep -q 'auth-service' "$work/output"
  grep -Fq -f "$work/private" "$work/output" || status=$?
  [[ $status == 1 ]] || {
    if [[ $status == 0 ]]; then cleanup_log_suppression=sensitive-data-detected; fi
    echo 'A code, state, cookie, address or password appears in a log' >&2
    return 1
  }
  cleanup_log_suppression=$previous
}
check_auth_log_privacy() {
  local previous=${cleanup_log_suppression:-}
  cleanup_log_suppression=privacy-check-failed
  e2e_wait 'login in the access log' logged nginx ' 302 302 [0-9.]+ [0-9.]+ POST auth-login ok$'
  logged nginx ' 302 - - [0-9.]+ GET auth-home ok$'
  logged nginx ' 429 - - [0-9.]+ POST auth-login ok$'
  logged nginx ' 404 - - [0-9.]+ GET auth-other ok$'
  # No closed path was passed on.
  forbid_logged nginx ' [0-9]+ [0-9]+ [0-9.]+ [0-9.]+ [A-Za-z]+ auth-other ' 'proxied closed auth path'
  forbid_logged nginx '9[.]9[.]9[.]|1[.]0[.]0[.]1|4860' 'visitor address or internal port'
  check_auth_privacy
  cleanup_log_suppression=$previous
}
check_auth() {
  start_open_edge
  auth_accounts
  check_auth_login
  check_auth_lock
  check_auth_administrator
  check_auth_routes
  check_auth_limits
  check_auth_log_privacy
  step 'PASS logs hold no query, cookie, password, account or address of a login'
}

site_release() { # NAME REVISION
  mkdir -p "$work/dist-$1/assets"
  echo "$1" >"$work/dist-$1/index.html"
  echo "$1" >"$work/dist-$1/assets/$1.js"
  bash scripts/launch-web.sh add "$work/dist-$1" "$2"
}
check_releases() { # Release one is live.
  local two
  two=$(printf '2%.0s' {1..40})
  site_release two "$two"
  site_is one
  bash scripts/launch-web.sh approve "$two"
  bash scripts/launch-web.sh switch "$two"
  site_is two
  edge_status 200 /assets/two.js
  edge_status 200 /assets/one.js
  bash scripts/launch-web.sh rollback
  site_is one
  chmod u+w "$LAUNCH_WEB_DIR/releases/$two/index.html"
  echo damaged >>"$LAUNCH_WEB_DIR/releases/$two/index.html"
  if bash scripts/launch-web.sh switch "$two"; then return 1; fi
  site_is one
  bash scripts/launch-web.sh close
  edge_status 503 /
  edge_status 503 /api/v1/session
  auth_edge 503 nginx /login
  bash scripts/launch-web.sh rollback
  site_is one
  edge_status 200 /api/v1/session
}

# Checks the pinned program, user and options. Without a network it cannot contact Cloudflare.
check_cloudflared() {
  local definition image error
  local -a arguments
  definition=$(docker compose --env-file "$LAUNCH_RELEASE_DIR/release.env" "${files[@]}" --profile tunnel config --format json |
    jq -e .services.cloudflared)
  image=$(jq -er .image <<<"$definition")
  mapfile -t arguments < <(jq -er '.command[]' <<<"$definition")
  local -a run=(timeout 60 docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges:true
    --user "$(jq -er .user <<<"$definition")" -v "$LAUNCH_SECRET_DIR/tunnel.token:/run/secrets/tunnel.token:ro" "$image")
  timeout 120 docker pull --quiet "$image"
  if error=$("${run[@]}" "${arguments[@]}" 2>&1); then return 1; fi
  echo "$error" | cut -c1-300
  [[ $error == *'token is not valid'* ]]
  mapfile -t arguments < <(jq -er '.healthcheck.test[2:][]' <<<"$definition")
  if error=$("${run[@]}" "${arguments[@]}" 2>&1); then return 1; fi
  echo "$error" | cut -c1-300
  [[ $error == *'connection refused'* ]]
}

recreate_bff() { timeout 200 "${compose[@]}" up -d --no-deps --wait --wait-timeout 190 --force-recreate web-bff; }
# shellcheck disable=SC2024 # This user owns the sources, only the targets need sudo.
install_edge_client() { # SOURCE
  local kind
  for kind in crt key; do sudo tee "$LAUNCH_SECRET_DIR/edge-client.$kind" <"$src/$1.$kind" >/dev/null; done
}

check_edge_log_privacy() {
  local previous=${cleanup_log_suppression:-}
  cleanup_log_suppression=privacy-check-failed
  e2e_wait 'access log' logged nginx '200 200 [0-9.]+ [0-9.]+ GET api ok$'
  forbid_logged nginx '8[.]8[.]8[.]8|1[.]1[.]1[.]1|synthetic-query' 'visitor address or query string'
  cleanup_log_suppression=$previous
}

# shellcheck disable=SC2024 # As above.
run_edge() {
  # Three verification attempts per address are enough to tell the sources apart.
  export LAUNCH_TEST_VERIFICATION_LIMIT=3
  local one id code op_cookie='' redirected=''
  local -a ids
  one=$(printf '1%.0s' {1..40})
  check_cloudflared
  step 'PASS the pinned cloudflared reads its token file and refuses the synthetic value'
  start_all
  [[ -z $(container cloudflared) ]]
  export COMPOSE_PROFILES=tunnel
  up_edge
  check_containers
  edge_status 503 /
  edge_status 503 /api/v1/session
  auth_edge 503 nginx /login
  site_release one "$one"
  edge_status 503 /
  bash scripts/launch-web.sh approve "$one"
  bash scripts/launch-web.sh switch "$one"
  site_is one
  edge 8080 '/api/v1/session?synthetic-query' | jq -e '.authenticated == false' >/dev/null
  step 'PASS a plain start leaves the tunnel out, the site answers 503 until a release is approved'
  check_isolation
  step 'PASS neither the host nor another network reaches nginx'
  check_refusal_controls
  step 'PASS timeouts, closed ports, unknown names and plain HTTP do not count as a refused certificate'
  check_client_certificates
  mtls_server=auth-service check_client_certificates
  step 'PASS web-bff and Auth refuse callers without a certificate or with one from another CA'
  anonymous_session probe
  check_closed_routes
  step 'PASS profile images, registration and verification stay closed'
  check_visitor_address
  step 'PASS forged address headers do not change the source that web-bff counts'
  check_auth
  check_releases
  step 'PASS release switch, rollback, damaged release and closed site'
  check_edge_log_privacy
  step 'PASS the access log has request classes but no addresses or queries'

  # The CA rotation in docs/launch-edge.md: trust both, then only one.
  cat "$src/bff-client-ca.crt" "$src/rogue-ca.crt" | sudo tee "$LAUNCH_SECRET_DIR/bff-client-ca.crt" >/dev/null
  sudo bash scripts/launch-secrets-check.sh "$LAUNCH_SECRET_DIR"
  recreate_bff
  edge_status 200 /api/v1/session
  bff_accepts host --cert "$src/rogue.crt" --key "$src/rogue.key"
  step 'PASS nginx reconnects to a recreated web-bff without a reload, which trusts two client CAs'
  sudo tee "$LAUNCH_SECRET_DIR/bff-client-ca.crt" <"$src/bff-client-ca.crt" >/dev/null
  recreate_bff
  edge_status 200 /api/v1/session
  bff_refuses host --cert "$src/rogue.crt" --key "$src/rogue.key"
  step 'PASS web-bff refuses the removed client CA'

  # A restarted owner gets a new namespace. The tunnel keeps the old one and must not work.
  timeout 60 docker restart "$(container nginx)" >/dev/null
  e2e_wait 'nginx healthy again' all_healthy "$(container nginx)"
  code=0
  edge 8080 / -o /dev/null || code=$?
  [[ $code == 7 ]] || { echo "Tunnel after a restart of nginx alone: curl exit $code, expected 7" >&2; return 1; }
  id=$(container nginx)
  bash scripts/launch-edge-ci.sh "${compose[@]}"
  [[ $(container nginx) != "$id" ]]
  [[ $(docker inspect -f '{{.HostConfig.NetworkMode}}' "$(container cloudflared)") == "container:$(container nginx)" ]]
  site_is one
  edge_status 200 /api/v1/session
  check_isolation
  step 'PASS recreating nginx and the tunnel together reconnects both'

  # nginx with a certificate from another CA cannot use the API.
  install_edge_client rogue
  up_edge
  site_is one
  edge_status 502 /api/v1/session
  auth_edge 502 nginx "$(authorize_target synthetic-administrator-state)"
  check_auth_privacy
  install_edge_client edge-client
  up_edge
  edge_status 200 /api/v1/session
  auth_edge 200 auth /login
  step 'PASS nginx with a foreign certificate gets 502 and recovers with the right one'

  check_no_leaks
  step 'PASS no secret value in container metadata or logs'

  # Like a host reboot. Docker may leave the tunnel stopped or in a dead namespace, so the
  # documented command follows.
  mapfile -t ids < <("${compose[@]}" ps -aq; container kafka)
  restart_docker "${ids[@]}"
  mapfile -t ids < <(for id in "${apps[@]}" nginx; do container "$id"; done)
  e2e_wait_seconds=300 e2e_wait 'applications healthy after the Docker restart' all_healthy "${ids[@]}"
  docker inspect -f 'tunnel after the Docker restart: {{.State.Status}}' "$(container cloudflared)"
  up_edge
  site_is one
  edge_status 200 /api/v1/session
  auth_edge 200 auth /login
  step 'PASS nginx and the tunnel recover after a Docker restart'
}

signup_call() { # EXPECTED nginx|CODE PATH [CURL ARGS]: body on stdin, uses cookie, csrf, origin and type
  local expected=$1 code=$2 path=$3 answer status
  shift 3
  answer=$(edge 8080 "/api/v1/$path" -X POST -H "Cookie: $cookie" -H "X-CSRF-Token: $csrf" -H "Origin: ${origin-https://ggyaal.com}" \
    -H "Content-Type: ${type-application/json}" -w '\n%{http_code}' --data-binary @- "$@")
  status=${answer##*$'\n'}
  expect_status "$expected" "$status" "sign-up $path"
  answer=${answer%$'\n'*}
  # The body tells who answered: a page of nginx, or the code or status of web-bff.
  if [[ $code == nginx ]]; then
    [[ $answer == *'<center>nginx</center>'* ]]
  elif [[ $code == empty ]]; then
    [[ -z $answer ]]
  else
    jq -e --arg code "$code" '(.code // .status) == $code' <<<"$answer" >/dev/null 2>&1
  fi || { echo "sign-up $path: HTTP $status did not come from $code" >&2; return 1; }
}
check_signup_routes() { # The production site file with the real web-bff and Auth
  local cookie csrf email=signup-http@example.test key header
  # Starts the last group with a letter, so that the upper-case spelling differs.
  key="01900000-0000-7000-8000-a$(openssl rand -hex 6 | cut -c2-)"
  header="Idempotency-Key: $key"
  openssl rand -hex 24 | tr -d '\n' >"$work/password"
  jq -cn --arg email "$email" --rawfile password "$work/password" '{email: $email, password: $password, locale: "ko-KR"}' >"$work/account.json"
  echo '{"token":"synthetic-invalid-token"}' >"$work/invalid.json"
  visitor_session
  signup_call 404 nginx registrations -H "$header" <"$work/account.json"
  signup_call 404 nginx email-verifications <"$work/invalid.json"
  step 'PASS both sign-up routes are closed by default'

  bash scripts/launch-web.sh signup open
  origin=https://evil.example signup_call 403 BFF_ORIGIN_NOT_ALLOWED registrations -H "$header" <"$work/account.json"
  origin=https://evil.example signup_call 403 BFF_ORIGIN_NOT_ALLOWED email-verifications <"$work/invalid.json"
  csrf=wrong signup_call 403 BFF_CSRF_INVALID registrations -H "$header" <"$work/account.json"
  csrf=wrong signup_call 403 BFF_CSRF_INVALID email-verifications <"$work/invalid.json"
  type=text/plain signup_call 400 VALIDATION_FAILED registrations -H "$header" <"$work/account.json"
  type=text/plain signup_call 400 VALIDATION_FAILED email-verifications <"$work/invalid.json"
  signup_call 400 nginx registrations <"$work/account.json"
  signup_call 400 nginx registrations -H "$header" -H "$header" <"$work/account.json"
  signup_call 400 nginx registrations -H "${header^^}" <"$work/account.json"
  for size in 5000 9000; do head -c "$size" /dev/zero | tr '\0' a >"$work/$size"; done
  signup_call 400 VALIDATION_FAILED registrations -H "$header" <"$work/5000"
  signup_call 413 nginx registrations -H "$header" <"$work/9000"
  signup_call 413 nginx email-verifications <"$work/9000"
  signup_call 404 nginx registrations -X PUT -H "$header" <"$work/account.json"
  signup_call 404 nginx registrations/ -H "$header" <"$work/account.json"
  signup_call 404 nginx accounts -H "$header" <"$work/account.json"
  sql_is auth_db 'SELECT count(*) FROM account' 0
  step 'PASS nginx and web-bff refuse foreign origins, missing tokens, wrong types, keys, sizes and methods'

  signup_call 202 VERIFICATION_PENDING registrations -H "$header" <"$work/account.json"
  # The same key is answered without another mail. mail_token accepts exactly one.
  signup_call 202 VERIFICATION_PENDING registrations -H "$header" <"$work/account.json"
  e2e_wait "verification mail for $email" mail_token "$email" >"$work/token"
  jq -cn --rawfile token "$work/token" '{token: ($token | rtrimstr("\n"))}' >"$work/token.json"
  bash scripts/launch-web.sh signup verify-only
  signup_call 404 nginx registrations -H "$header" <"$work/account.json"
  signup_call 204 empty email-verifications <"$work/token.json"
  signup_call 400 AUTH_VERIFICATION_TOKEN_INVALID email-verifications <"$work/token.json"
  mail_token "$email" >/dev/null
  sql_is auth_db 'SELECT count(*) FROM account WHERE activated_at IS NOT NULL' 1
  step 'PASS with registration closed, a mail sent before still verifies its address once'

  bash scripts/launch-web.sh signup open
  bash scripts/launch-web.sh close
  signup_call 503 nginx registrations -H "$header" <"$work/account.json"
  signup_call 503 nginx email-verifications <"$work/invalid.json"
  bash scripts/launch-web.sh rollback
  signup_call 404 nginx registrations -H "$header" <"$work/account.json"
  signup_call 400 AUTH_VERIFICATION_TOKEN_INVALID email-verifications <"$work/invalid.json"
  step 'PASS closing the site closes both, and registration stays closed afterwards'
  # For check_no_leaks. The browser check replaces the token file.
  cp "$work/token" "$src/first-verification.secret"
  { cat "$work/token" "$work/password"; printf '\n%s\n' "$email" "$key" "${cookie#*=}" "$csrf"; } >>"$work/private"
}
# TLS for the browser, as Cloudflare provides it. It runs next to nginx and passes requests on like
# the tunnel. Its own log keeps whole URLs, to show what a provider in front of nginx would see.
start_tls_edge() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ggyaal.com -addext 'subjectAltName=DNS:ggyaal.com,DNS:auth.ggyaal.com' \
    -keyout "$work/browser.key" -out "$work/browser.crt" 2>/dev/null
  cat "$work/browser.key" "$work/browser.crt" | "${compose[@]}" exec -T nginx sh -ec 'umask 077; cat >/tmp/tls.pem'
  "${compose[@]}" exec -T nginx sh -ec 'cat >/tmp/tls.conf; nginx -c /tmp/tls.conf' <<'NGINX'
pid /tmp/tls.pid;
error_log /tmp/tls-error.log;
events {}
http {
    client_body_temp_path /tmp/tls-body;
    proxy_temp_path /tmp/tls-proxy;
    fastcgi_temp_path /tmp/tls-fastcgi;
    uwsgi_temp_path /tmp/tls-uwsgi;
    scgi_temp_path /tmp/tls-scgi;
    log_format full '$request_method $host$request_uri $status referer=$http_referer';
    access_log /tmp/tls-access.log full;
    server {
        listen 443 ssl;
        ssl_certificate /tmp/tls.pem;
        ssl_certificate_key /tmp/tls.pem;
        location / {
            proxy_set_header Host $http_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header CF-Ray check;
            proxy_set_header CF-Connecting-IP 8.8.4.4;
            proxy_pass http://127.0.0.1:8080;
        }
    }
}
NGINX
}
check_signup_browser() {
  local email=signup-browser@example.test account
  bash scripts/launch-web.sh signup open
  start_tls_edge
  EDGE_ADDRESS=$(edge_address nginx) MAIL_ADDRESS=$(address mail-receiver) MAIL_CA=$src/ca.crt \
    ACCOUNT_EMAIL=$email PASSWORD_FILE=$work/password TOKEN_FILE=$work/token \
    timeout 240 node scripts/launch-signup-browser.mjs "$LAUNCH_BROWSER_DIR/playwright-core"
  account=$(e2e_sql auth_db -c "SELECT id FROM account WHERE email = '$email' AND activated_at IS NOT NULL")
  [[ -n $account ]]
  sql_is user_db "SELECT count(*) FROM profile WHERE bio = 'edited in the browser' AND appearance_mode = 'DARK'" 1
  { cat "$work/token"; echo "$email"; } >>"$work/private"
  "${compose[@]}" exec -T nginx cat /tmp/tls-access.log >"$work/tls-access.log"
  # The first request of the link carries the token. No later URL or Referer does.
  grep -F -f "$work/token" "$work/tls-access.log" >"$work/token-requests"
  [[ $(wc -l <"$work/token-requests") == 1 && $(cut -d' ' -f1,3- "$work/token-requests") == 'GET 200 referer=-' ]] ||
    { cleanup_log_suppression=sensitive-data-detected; echo 'The verification token was sent in another URL or Referer' >&2; return 1; }
  step 'PASS the token is in one request URL only, that of the link itself'
}
check_signup_privacy() {
  local status=0 previous=${cleanup_log_suppression:-}
  cleanup_log_suppression=privacy-check-failed
  e2e_wait 'verification in the access log' logged nginx ' 204 204 [0-9.]+ [0-9.]+ POST email-verification ok$'
  logged nginx ' 202 202 [0-9.]+ [0-9.]+ POST registration ok$'
  logged nginx ' 404 - - [0-9.]+ POST registration ok$'
  logged nginx ' 400 - - [0-9.]+ POST registration ok$'
  logged nginx ' 200 - - [0-9.]+ GET verification ok$'
  # An empty line would match everything.
  sed -i '/^$/d' "$work/private"
  # Standard output is the access log, standard error the error log.
  "${compose[@]}" logs --no-color nginx >"$work/output" 2>&1
  grep -Fq -f "$work/private" "$work/output" || status=$?
  [[ $status == 1 ]] || {
    if [[ $status == 0 ]]; then cleanup_log_suppression=sensitive-data-detected; fi
    echo 'A token, address, key, cookie or password appears in the log of nginx' >&2
    return 1
  }
  # No service may log a token or password either.
  check_no_leaks
  cleanup_log_suppression=$previous
}
run_signup() {
  local revision=${LAUNCH_BROWSER_REVISION:?Set the platform-web revision}
  LAUNCH_BROWSER_DIR=$(realpath -e -- "${LAUNCH_BROWSER_DIR:?Set the directory with dist and playwright-core}")
  start_all
  export COMPOSE_PROFILES=tunnel
  up_edge
  bash scripts/launch-web.sh add "$LAUNCH_BROWSER_DIR/dist" "$revision"
  bash scripts/launch-web.sh approve "$revision"
  bash scripts/launch-web.sh switch "$revision"
  edge_status 200 /signup
  check_signup_routes
  check_signup_browser
  step 'PASS sign-up, mail, verification, login, profile edit, theme persistence and logout with the real site in Chrome'
  check_signup_privacy
  step 'PASS no token, address, key, cookie or password in the logs of nginx, no token in any log'
}

timeout 240 "${kafka[@]}" pull --quiet
timeout 240 "${compose[@]}" pull --quiet
step 'images pulled'
"run_$mode"
step "Launch check $mode passed"

#!/usr/bin/env bash
# Checks the first-release definition in compose.launch.yaml.
#   launch-check.sh static                        configuration only, no containers
#   launch-check.sh flow|tls|jwks|restart RELEASE_DIR  disposable stack, GitHub Actions only
# The stack uses the production files unchanged. Only secrets, the mail provider (a local receiver
# under the name api.resend.com) and the project and network names differ.
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
mode=${1:?Supply static, flow, tls, jwks or restart}
files=(-f compose.launch-data.yaml -f compose.launch.yaml)

static_check() {
  bash scripts/launch-monitor-test.sh
  python3 scripts/launch-jwks-test.py
  local config variable error
  export LAUNCH_SECRET_DIR=/nonexistent/secrets LAUNCH_RELEASE_DIR=/nonexistent/release LAUNCH_MAIL_FROM=no-reply@example.test
  export LAUNCH_MONITOR_DIR=/nonexistent/monitor KAFKA_CLUSTER_ID=check KAFKA_CONFIG_DIR=/nonexistent/config KAFKA_SECRET_DIR=/nonexistent/kafka
  local -a required=(LAUNCH_SECRET_DIR LAUNCH_RELEASE_DIR LAUNCH_MAIL_FROM)
  for variable in AUTH USER NOTIFICATION BFF; do
    export "LAUNCH_${variable}_REVISION=check" "LAUNCH_${variable}_SHA256=check"
    required+=("LAUNCH_${variable}_REVISION" "LAUNCH_${variable}_SHA256")
  done
  config=$(docker compose --env-file /dev/null "${files[@]}" config --format json)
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
    ["auth-service", "client-jwks", "mail-relay", "notification-service", "user-service", "web-bff"] as $new |
    need((.services | keys) == ($new + ["postgres", "redis"] | sort); "unexpected services") |
    need(all(.services[]; (.ports // []) == [] and .restart == "unless-stopped" and .healthcheck != null and
      (.image | test("@sha256:[0-9a-f]{64}$"))); "ports, restart, healthcheck or image pin") |
    need(all(.services[$new[]]; .read_only and .cap_drop == ["ALL"] and .privileged != true and
      .security_opt == ["no-new-privileges:true"] and (.user | test("^1000[1-57]:")) and .cpus > 0 and .pids_limit > 0 and
      (.mem_limit | tonumber) > 0 and .mem_limit == .memswap_limit); "hardening or limits") |
    need(([.services[$new[]].user] | unique | length) == ($new | length); "services must not share a user") |
    need((.networks | with_entries(select(.key != "launch-mail" and .key != "launch-kafka")) | all(.[]; .internal)); "internal networks") |
    need((.services | map_values(.networks | keys)) == {
      "postgres":["launch-data"], "redis":["launch-redis"], "client-jwks":["launch-keys"],
      "mail-relay":["launch-mail","relay-link"],
      "auth-service":["auth-bff","auth-mail","auth-user","launch-data","launch-kafka","launch-keys"],
      "notification-service":["auth-mail","launch-data","launch-kafka","relay-link"],
      "user-service":["auth-user","launch-data","launch-kafka","user-bff"],
      "web-bff":["auth-bff","launch-redis","user-bff"]
    }; "unexpected service network membership")
  ' <<<"$config" >/dev/null
  # Every service reads exactly the files that the manifest assigns to it.
  diff <(jq -r '.services | to_entries[] | .key as $s | .value.secrets[]?.source | "\(.) \($s)"' <<<"$config" | sort) \
    <(awk -F'\t' '!/^#/ { if ($5 == "all") $5 = "auth-service client-jwks notification-service postgres redis user-service web-bff"
      n = split($5, readers, " "); for (i = 1; i <= n; i++) print $1, readers[i] }' config/launch/secrets.tsv | sort)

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
  while read -r service revision; do
    [[ $revision == "$(jq -er --arg s "$service" '.sourceRevisions[$s]' config/launch/kafka-acls.json)"* ]] ||
      { echo "Review config/launch/kafka-acls.json for $service $revision" >&2; exit 1; }
  done <scripts/launch-revisions.tsv
  echo 'Launch configuration checks passed'
}
if [[ $mode == static ]]; then static_check; exit; fi

[[ $mode =~ ^(flow|tls|jwks|restart)$ ]] || { echo "Unknown mode: $mode" >&2; exit 2; }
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
export LAUNCH_MAIL_FROM=no-reply@example.test
export KAFKA_CLUSTER_ID=MkU3OEVBNTcwNTJENDM2Qk KAFKA_CONFIG_DIR=$work/kafka-config KAFKA_SECRET_DIR=$work/kafka-secrets
compose=(docker compose --env-file "$LAUNCH_RELEASE_DIR/release.env" -p "$project" "${files[@]}" -f compose.launch-check.yaml)
kafka=(docker compose --env-file /dev/null -p "$project-kafka" -f compose.production.yaml -f compose.launch-kafka.yaml)
apps=(auth-service user-service notification-service web-bff)

cleanup() {
  local status=$?
  trap - EXIT ERR
  if (( status != 0 )); then
    timeout 20 "${compose[@]}" ps -a >&2 || true
    # Values are synthetic. Keep the output short all the same.
    timeout 30 "${compose[@]}" logs --no-color --tail 40 "${apps[@]}" client-jwks redis 2>&1 | cut -c1-600 >&2 || true
    timeout 30 "${kafka[@]}" logs --no-color --tail 30 2>&1 | cut -c1-400 >&2 || true
  fi
  timeout 90 "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || status=1
  timeout 60 "${kafka[@]}" down -v >/dev/null 2>&1 || status=1
  # Service users own the installed secret files.
  sudo rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'echo "Launch check $mode failed at line $LINENO: $BASH_COMMAND" >&2' ERR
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
curl_args=(--noproxy '*' --silent --show-error --max-time 20 --cacert "$src/ca.crt")
# Addresses can change when containers restart. nginx will send the same Host header.
refresh_addresses() {
  auth_address=$(address auth-service)
  sc_bff_curl=(curl "${curl_args[@]}" --resolve "web-bff.internal:29081:$(address web-bff)" -H 'Host: ggyaal.com')
}
auth_call() { curl "${curl_args[@]}" --resolve "auth.ggyaal.com:443:$auth_address" "$@"; }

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
  for service in "${apps[@]}" client-jwks mail-relay; do
    docker inspect "$(container "$service")" | jq -e '.[0] | .HostConfig.ReadonlyRootfs and
      .HostConfig.CapDrop == ["ALL"] and .HostConfig.SecurityOpt == ["no-new-privileges:true"] and
      (.HostConfig.PortBindings // {}) == {} and .HostConfig.Memory > 0 and .HostConfig.MemorySwap == .HostConfig.Memory and
      .HostConfig.NanoCpus > 0 and .HostConfig.PidsLimit > 0 and .HostConfig.RestartPolicy.Name == "unless-stopped" and
      .State.Health.Status == "healthy" and .RestartCount == 0' >/dev/null ||
      { echo "Unexpected container state: $service" >&2; return 1; }
  done
  # A container refuses a JAR that is not the pinned one.
  if error=$(timeout 60 "${compose[@]}" run --rm --no-deps -T -e "APP_SHA256=$(printf '0%.0s' {1..64})" auth-service 2>&1); then
    echo 'A JAR with another digest started' >&2
    return 1
  fi
  [[ $error == *'app.jar does not match the pinned digest'* ]]
}
check_no_leaks() {
  local -a ids
  cat "$src"/*.password "$src"/*.secret "$work/token" >"$work/values"
  # The account password file has no final newline.
  { cat "$work/password"; echo; } >>"$work/values"
  mapfile -t ids < <("${compose[@]}" ps -aq)
  { docker inspect "${ids[@]}"; "${compose[@]}" logs --no-color 2>&1; } >"$work/output"
  if grep -Fq -f "$work/values" "$work/output"; then
    echo 'A secret value appears in container metadata or logs' >&2
    return 1
  fi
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
  [[ $result == '6|86400|0|1|86400|3|4' ]]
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

  # Never restart a shared or self-hosted Docker daemon.
  [[ ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == Linux ]]
  diff <(printf '%s\n' "${ids[@]}" | sort) <(docker ps -aq --no-trunc | sort)
  [[ $(docker info --format '{{.LiveRestoreEnabled}}') == false ]]
  timeout 120 sudo systemctl restart docker
  e2e_wait_seconds=300 e2e_wait 'healthy after Docker daemon restart' all_healthy "${ids[@]}"
  refresh_addresses
  signup reboot reboot@example.test
  step 'PASS Docker daemon restart and mail delivery'
}

timeout 240 "${kafka[@]}" pull --quiet
timeout 240 "${compose[@]}" pull --quiet
step 'images pulled'
"run_$mode"
step "Launch check $mode passed"

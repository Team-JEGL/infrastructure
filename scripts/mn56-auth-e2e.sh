#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ $# == 0 || -z $1 ]]; then
  echo 'Usage: bash scripts/mn56-auth-e2e.sh STATE [--core] [--backchannel] [--social-content]' >&2
  exit 2
fi
state=$(realpath -- "$1")
shift
core=false
backchannel=false
social_content=false
for option in "$@"; do
  case $option in
    --core) core=true ;;
    --backchannel) backchannel=true ;;
    --social-content) social_content=true ;;
    *) printf 'Unknown MN56 E2E option: %s\n' "$option" >&2
       echo 'Usage: bash scripts/mn56-auth-e2e.sh STATE [--core] [--backchannel] [--social-content]' >&2
       exit 2 ;;
  esac
done
[[ -d $state && -O $state && $(stat -c %a "$state") == 700 ]]
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/resource-stack.sh
source scripts/resource-stack.sh
# shellcheck source=scripts/backend-smoke-e2e.sh
source scripts/backend-smoke-e2e.sh
# shellcheck source=scripts/mn56-backchannel-e2e.sh
source scripts/mn56-backchannel-e2e.sh
# shellcheck source=scripts/mn56-social-content-e2e.sh
source scripts/mn56-social-content-e2e.sh
uuid=$(cat "$state/project-id")
[[ $uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]
project="mn56-test-$uuid"
offset=0
if [[ -f $state/port-offset ]]; then offset=$(cat "$state/port-offset"); fi
mn56_ports "$offset"
endpoint=$(cat "$state/docker-endpoint")
[[ $endpoint == unix:///* && "${DOCKER_HOST:-$endpoint}" == "$endpoint" ]]
unset DOCKER_CONTEXT COMPOSE_ENV_FILES COMPOSE_PROFILES
export DOCKER_HOST="$endpoint"
[[ -r $state/.lock && -r $state/web-bff/signing.jwk ]]
exec 9<>"$state/.lock"
flock -n 9
# Same files as mn56-stack.sh start, Guard override last, so "start kafka" in
# the Kafka recovery case keeps the jegl.* labels and memswap_limit.
# shellcheck source=scripts/mn56-e2e-compose.sh
source scripts/mn56-e2e-compose.sh
mn56_e2e_compose "$state" "$project" "$offset"
if [[ $social_content == true && -z $mn56_social_content_mode ]]; then
  echo '--social-content requires a state initialized with mn56-stack.sh init-social-content.' >&2
  exit 2
fi
for service in auth-service user-service challenge-service reward-service notification-service web-bff mailpit kafka; do
  id=$(timeout 10 "${compose[@]}" ps -q "$service")
  [[ -n $id ]]
  ids[$service]=$id
  addresses[$service]=$(timeout 10 docker inspect -f '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{end}}' "$id" |
    awk 'NF && !found { print; found=1 }')
done
curl_args=(--noproxy '*' --silent --show-error --max-time 10)
issuer=https://auth-service:8443
redirect=https://browser.example.test/api/v1/auth/callback
work=$(mktemp -d "$state/auth-e2e.XXXXXX")
e2e_relay_sid=
e2e_restore_reward=false
e2e_restore_kafka=false
cleanup() {
  local status=$?
  trap - EXIT
  if [[ $e2e_restore_kafka == true ]]; then
    if ! timeout 20 "${compose[@]}" start kafka; then
      echo 'Cleanup failed to restart Kafka' >&2
      if (( status == 0 )); then status=1; fi
    fi
  fi
  if [[ $e2e_restore_reward == true ]]; then
    if ! e2e_reward_db true; then
      echo 'Cleanup failed to reopen reward_db' >&2
      if (( status == 0 )); then status=1; fi
    fi
  fi
  if ! mn56_backchannel_cleanup; then
    echo 'Cleanup failed to remove the captured logout delivery' >&2
    if (( status == 0 )); then status=1; fi
  fi
  rm -rf -- "$work"
  rm -f -- "$state/registration.header" "$state/auth-body.json" "$state/auth-status"
  if [[ $core == true ]]; then
    rm -f -- "$state/bearer.header" "$state/body.json" "$state/sse.events" "$state/sse.headers"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "MN56 Auth E2E failed at line %s\n" "$LINENO" >&2' ERR

auth_call() {
  curl "${curl_args[@]}" --cacert "$state/auth.cer" --resolve "auth-service:8443:${addresses[auth-service]}" "$@"
}

token_request() {
  local grant=$1 output=$2
  shift 2
  timeout 20 java scripts/mn56-client-assertion.java "$state/web-bff/signing.jwk" "$issuer" >"$work/assertion"
  auth_call -o "$output" -w '%{http_code}' "$issuer/oauth2/token" --data "grant_type=$grant" \
    --data client_id=web-bff --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
    --data-urlencode "client_assertion@$work/assertion" "$@"
}

jwt_claim() {
  node -e 'const raw = JSON.parse(require("node:fs").readFileSync(process.argv[1]));
    const value = JSON.parse(Buffer.from(raw.access_token.split(".")[1], "base64url"))[process.argv[2]];
    if (typeof value !== "string") process.exit(1); process.stdout.write(value);' "$1" "$2"
}

account_outbox_count() {
  [[ $(e2e_sql auth_db -c "SELECT count(*) FROM activation_outbox WHERE account_id='$account' AND published_at IS NOT NULL") == "$1" ]]
}

profile_row() {
  e2e_sql user_db -c "SELECT revision, coalesce(bio, '') FROM profile WHERE user_id='$1'"
}

# Return once the BFF has released the lock of the sc_work session. The BFF
# answers lock contention and dependency failures with the same 503, so the
# caller waits here before its next request instead of retrying a 503.
profile_bff_unlocked() {
  local keys remaining deadline=$((SECONDS + 10))
  # Keep the session ID out of child environments: a local inherits the caller's
  # export attribute, and an inherited allexport would set it again on assignment.
  local +x session
  session=$(awk '$6 == "__Host-session" { print $7 }' "$sc_work/bff.cookies" | base64 -d) || return
  export -n session
  [[ $session =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || return 1
  while remaining=$((deadline - SECONDS)); (( remaining > 0 )); do
    # An existing session key shows only that the cookie names a live session. The
    # lock key prefix comes from ProfileSessionLock.kt at both pinned BFF revisions.
    # Commands go through stdin to keep the session ID out of process arguments.
    # redis-cli can then exit 0 after an error, so only exact replies are accepted.
    keys=$({
      cat "$state/data/redis.password" &&
        printf 'EXISTS %s\n' "spring:session:sessions:$session" "web-bff:profile-lock:$session"
    } | timeout -k 1 "$remaining" "${compose[@]}" exec -T redis sh -ec '
      IFS= read -r REDISCLI_AUTH
      export REDISCLI_AUTH
      exec redis-cli --raw
    ') || { echo 'BFF session lock lookup failed or timed out' >&2; return 1; }
    case $keys in
      $'1\n0') if (( SECONDS < deadline )); then return 0; fi ;;
      $'1\n1') ;;
      *) echo 'BFF session lock state is unreadable' >&2; return 1 ;;
    esac
  done
  echo 'BFF session lock was not confirmed released in time' >&2
  return 1
}

# The direct Auth token covers auth.oauth.clients[0].user-scopes. The second
# account edits through a BFF session, which covers bff.scopes.
# shellcheck disable=SC2034 # The sourced BFF login helpers read the sc_* names.
mn56_profile_e2e() {
  local sc_work="$work/profile" sc_email other before
  local sc_bff="http://localhost:${MN56_PORT_18085:?missing guarded BFF port}"
  local -a sc_bff_curl=(curl "${curl_args[@]}" --resolve "localhost:$MN56_PORT_18085:127.0.0.1")
  local -a patch=(-H 'Content-Type: application/merge-patch+json' --data-binary)
  local e2e_bearer_header=$sc_work/writer.header
  mkdir -m 700 -- "$sc_work"
  sc_email="mn56-profile-e2e-$(openssl rand -hex 8)@example.test"
  openssl rand -hex 24 | tr -d '\n' >"$sc_work/target.password"
  e2e_auth_post accounts 202 < <(jq -cn --arg email "$sc_email" --rawfile password "$sc_work/target.password" \
    '{email:$email,password:$password}')
  other=$(e2e_sql auth_db -c "SELECT id FROM account WHERE email='$sc_email' AND activated_at IS NULL")
  [[ $other =~ ^[0-9a-f-]{36}$ && $other != "$account" ]]
  e2e_wait 'Mailpit verification for the second profile account' e2e_mail_token "$sc_email" >"$sc_work/mail-token"
  e2e_auth_post email-verifications 204 < <(jq -Rn 'input | {token:.}' <"$sc_work/mail-token")
  e2e_wait 'second User profile projected' e2e_profile "$other" '1:0'

  # Narrow one refresh to read only, then restore the full grant for later cases.
  [[ $(token_request refresh_token "$work/reader.json" --data-urlencode "refresh_token@$work/rotated" \
    --data-urlencode 'scope=openid user.profile:read') == 200 ]]
  [[ " $(jwt_claim "$work/reader.json" scope) " != *' user.profile:write '* ]]
  jq -jer '.refresh_token' "$work/reader.json" >"$work/refresh"
  [[ $(token_request refresh_token "$work/rotated.json" --data-urlencode "refresh_token@$work/refresh" \
    --data-urlencode "scope=$user_scopes") == 200 ]]
  jq -jer '.refresh_token' "$work/rotated.json" >"$work/rotated"
  jq -er '"Authorization: Bearer " + .access_token' "$work/rotated.json" >"$sc_work/writer.header"
  jq -er '"Authorization: Bearer " + .access_token' "$work/reader.json" >"$sc_work/reader.header"

  before=$(profile_row "$other")
  e2e_api user-service PATCH profiles/me 200 "${patch[@]}" '{"bio":"owner edited"}' |
    jq -e --arg user "$account" '.userId == $user and .bio == "owner edited"' >/dev/null
  e2e_api user-service GET profiles/me 200 |
    jq -e --arg user "$account" '.userId == $user and .bio == "owner edited"' >/dev/null
  e2e_api user-service PATCH "profiles/$other" 403 "${patch[@]}" '{"bio":"denied"}' |
    jq -e '.code == "AUTH_FORBIDDEN"' >/dev/null
  e2e_api user-service PATCH profiles/me 400 "${patch[@]}" "{\"userId\":\"$other\",\"bio\":\"denied\"}" |
    jq -e '.code == "VALIDATION_FAILED"' >/dev/null
  [[ $(profile_row "$other") == "$before" ]]
  before=$(profile_row "$account")
  e2e_bearer_header=$sc_work/reader.header
  e2e_api user-service GET profiles/me 200 >/dev/null
  e2e_api user-service PATCH profiles/me 403 "${patch[@]}" '{"bio":"denied"}' |
    jq -e '.code == "AUTH_INSUFFICIENT_SCOPE"' >/dev/null

  mn56_sc_bff_login
  mn56_sc_bff_api PATCH me/profile 200 "${patch[@]}" '{"bio":"BFF edited"}' |
    jq -e --arg user "$other" '.userId == $user and .bio == "BFF edited"' >/dev/null
  # BFF f8670c5 (mn56-revisions.tsv) locks the session for every profile request and
  # releases it after responding. BFF 798a4bb (mn56-social-content-revisions.tsv)
  # locks only token refresh and logout, so there the lock is normally already free.
  profile_bff_unlocked
  mn56_sc_bff_api GET me/profile 200 |
    jq -e --arg user "$other" '.userId == $user and .bio == "BFF edited"' >/dev/null
  profile_bff_unlocked
  mn56_sc_bff_api POST auth/logout 200 >/dev/null
  [[ $(profile_row "$account") == "$before" ]]
  echo 'PASS profile edit: owner PATCH and re-read by token and BFF; missing user.profile:write 403, another user 403/400 and unchanged'
}

email=$(printf 'mn56-auth-e2e-%s@example.test' "$(openssl rand -hex 8)")
openssl rand -hex 24 | tr -d '\n' >"$work/password"
[[ $(token_request client_credentials "$work/service.json" --data scope=auth.account:register) == 200 ]]
jq -er '"Authorization: Bearer " + .access_token' "$work/service.json" >"$state/registration.header"
e2e_auth_post accounts 202 < <(jq -cn --arg email "$email" --rawfile password "$work/password" '{email:$email,password:$password}')
account=$(e2e_sql auth_db -c "SELECT id FROM account WHERE email='$email' AND activated_at IS NULL")
[[ $account =~ ^[0-9a-f-]{36}$ ]]
e2e_wait 'Mailpit verification message' e2e_mail_token "$email" >"$work/mail-token"
e2e_wait 'Auth registered outbox published' account_outbox_count 1
e2e_dlt_count auth.account.events ".type == \"auth.account.registered.v1\" and .data.accountId == \"$account\"" 1
# For first registration Auth sends the account ID as its mail idempotency key.
delivery_sent() {
  local delivery
  delivery=$(e2e_sql notification_db -c "SELECT r.delivery_id FROM email_request r
    JOIN delivery_inbox i ON i.event_id = r.delivery_id WHERE r.client_id='svc-auth-service'
    AND r.idempotency_key='$account' AND r.published_at IS NOT NULL AND i.state='SENT'") || return
  [[ $delivery =~ ^[0-9a-f-]{36}$ ]] || return 1
  printf '%s\n' "$delivery"
}
delivery=$(e2e_wait 'Notification SENT for this account' delivery_sent)
[[ $delivery =~ ^[0-9a-f-]{36}$ ]]
e2e_dlt_count ops01a.notification.delivery ".deliveryId == \"$delivery\"" 1
echo 'PASS registration: HTTP 202, pending Auth account, registered and delivery Kafka events, Notification SENT and Mailpit message'


e2e_auth_post email-verifications 204 < <(jq -Rn 'input | {token:.}' <"$work/mail-token")
[[ $(e2e_sql auth_db -c "SELECT activated_at IS NOT NULL FROM account WHERE id='$account'") == t ]]
e2e_wait 'Auth registered and activated outbox published' account_outbox_count 2
e2e_dlt_count auth.account.events ".type == \"auth.account.activated.v1\" and .data.accountId == \"$account\"" 1
echo 'PASS verification: HTTP 204, activated Auth account and activated Kafka event'
e2e_wait 'User profile projected from activation' e2e_profile "$account" '1:0'
echo 'PASS profile: User row level=1 XP=0 for the activated account'

user_scopes='openid auth.session:manage user.profile:read user.profile:write challenge.participation:write reward:read notification:read'
if [[ $social_content == true ]]; then
  user_scopes+=' social.relationship:read social.relationship:write content.catalog:read content.catalog:write'
fi
verifier=$(openssl rand -hex 32)
challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '/+' '_-' | tr -d '=')
auth_call -c "$work/cookies" -b "$work/cookies" -o /dev/null -G "$issuer/oauth2/authorize" \
  --data response_type=code --data client_id=web-bff --data-urlencode "redirect_uri=$redirect" \
  --data-urlencode "scope=$user_scopes" \
  --data "code_challenge=$challenge" --data code_challenge_method=S256 --data state=mn56-e2e
auth_call -c "$work/cookies" -b "$work/cookies" --fail "$issuer/login" >"$work/login.html"
sed -n 's/.*name="_csrf"[^>]*value="\([^"]*\)".*/\1/p' "$work/login.html" | tr -d '\n' >"$work/csrf"
[[ -s $work/csrf ]]
[[ $(auth_call -c "$work/cookies" -b "$work/cookies" -o /dev/null -w '%{http_code}' "$issuer/login" \
  --data-urlencode "username=$email" --data-urlencode "password@$work/password" --data-urlencode "_csrf@$work/csrf") == 302 ]]
auth_call -b "$work/cookies" -D "$work/authorization.headers" -o /dev/null -G "$issuer/oauth2/authorize" \
  --data response_type=code --data client_id=web-bff --data-urlencode "redirect_uri=$redirect" \
  --data-urlencode "scope=$user_scopes" \
  --data "code_challenge=$challenge" --data code_challenge_method=S256 --data state=mn56-e2e
node - "$work/authorization.headers" "$redirect" >"$work/code" <<'JS'
const location = require("node:fs").readFileSync(process.argv[2], "utf8").match(/^location: (.+)\r?$/im);
const url = new URL(location?.[1].trim());
const code = url.searchParams.get("code");
if (url.origin + url.pathname !== process.argv[3] || url.searchParams.get("state") !== "mn56-e2e" || !code) process.exit(1);
process.stdout.write(code);
JS
status=$(token_request authorization_code "$work/login.json" --data-urlencode "code@$work/code" \
  --data-urlencode "redirect_uri=$redirect" --data "code_verifier=$verifier")
if [[ $status != 200 ]]; then
  error=$(jq -r '.error // "unknown" | select(test("^[a-z_]+$"))' "$work/login.json" 2>/dev/null || true)
  parameter=$(jq -r '.error_description // "" | capture("Parameter: (?<name>[a-z_]+)$") | .name'     "$work/login.json" 2>/dev/null || true)
  printf 'Auth authorization_code exchange HTTP %s (%s, parameter=%s)\n' "$status" "${error:-unknown}" "${parameter:-unknown}" >&2
  exit 1
fi
[[ $(jwt_claim "$work/login.json" sub) == "$account" ]]
sid=$(jwt_claim "$work/login.json" sid)
[[ $sid =~ ^[0-9a-f-]{36}$ ]]
jq -jer '.refresh_token' "$work/login.json" >"$work/refresh"
[[ $(token_request refresh_token "$work/rotated.json" --data-urlencode "refresh_token@$work/refresh") == 200 ]]
[[ $(jwt_claim "$work/rotated.json" sid) == "$sid" ]]
jq -jer '.refresh_token' "$work/rotated.json" >"$work/rotated"
if cmp -s "$work/refresh" "$work/rotated"; then
  echo 'Refresh token did not rotate' >&2
  exit 1
fi
[[ $(e2e_sql auth_db -c "SELECT count(*) FROM oauth2_authorization WHERE session_id='$sid' AND NOT session_revoked") == 1 ]]
echo 'PASS login: browser form, PKCE code, private_key_jwt exchange, refresh rotation and active Auth session'
mn56_profile_e2e

if [[ $core == true ]]; then
  jq -er '"Authorization: Bearer " + .access_token' "$work/rotated.json" >"$state/bearer.header"
  e2e_core "$account"
fi

if [[ $social_content == true ]]; then
  mn56_social_content_e2e
fi

if ! jq -jer '.id_token // empty' "$work/rotated.json" >"$work/id-token"; then
  jq -jer '.id_token' "$work/login.json" >"$work/id-token"
fi
status=$(auth_call -b "$work/cookies" -o "$work/logout-body" -w '%{http_code}' -G "$issuer/connect/logout" \
  --data-urlencode "id_token_hint@$work/id-token" --data-urlencode 'post_logout_redirect_uri=https://browser.example.test/')
if [[ $status != 302 ]]; then
  printf 'Auth OP logout HTTP %s\n' "$status" >&2
  exit 1
fi
[[ $(token_request refresh_token "$work/rejected.json" --data-urlencode "refresh_token@$work/rotated") == 400 ]]
jq -e '.error == "invalid_grant"' "$work/rejected.json" >/dev/null
[[ $(e2e_sql auth_db -c "SELECT session_revoked FROM oauth2_authorization WHERE session_id='$sid'") == t ]]
echo 'PASS logout: Auth session revoked and rotated refresh rejected'
if [[ $backchannel == true ]]; then
  mn56_backchannel_e2e
else
  echo 'SKIP BFF back-channel logout scenario (enable with --backchannel)'
fi

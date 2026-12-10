#!/usr/bin/env bash
# shellcheck shell=bash
# Loaded by mn56-auth-e2e.sh after the basic OP login/logout checks.
# shellcheck disable=SC2154,SC2016 # Runner variables and container-side shell expansion.

mn56_relay_exec() {
  timeout 10 "${compose[@]}" exec -T backchannel-relay "$@"
}

mn56_backchannel_cleanup() {
  [[ -n $e2e_relay_sid ]] || return 0
  mn56_relay_exec sh -ec '
    if [ -d "$1" ]; then
      mv -T -- "$1" "$1.retired"
    fi
    rm -rf -- "$1.retired"
  ' sh "/capture/$e2e_relay_sid"
}

mn56_redirect_config() {
  node - "$@" <<'JS'
const [file, expected, replacement] = process.argv.slice(2);
const headers = require("node:fs").readFileSync(file, "utf8");
const location = headers.match(/^location:[ \t]*([^\r\n]+)/im);
if (!location) process.exit(1);
let url;
try {
  url = new URL(location[1]);
} catch {
  process.stderr.write("Invalid redirect URL\n");
  process.exit(1);
}
if (url.origin + url.pathname !== expected || url.username || url.password || url.hash) process.exit(1);
if (replacement && (!url.searchParams.get("code") || !url.searchParams.get("state"))) process.exit(1);
process.stdout.write("url = " + JSON.stringify(replacement ? replacement + url.pathname + url.search : url.href) + "\n");
JS
}

mn56_read_delivery() {
  [[ $(e2e_sql auth_db -c "SELECT session_revoked AND NOT EXISTS
    (SELECT 1 FROM backchannel_logout_outbox WHERE session_id='$e2e_relay_sid')
    FROM oauth2_authorization WHERE session_id='$e2e_relay_sid'") == t ]] || return 1
  mn56_relay_exec sh -ec 'test -s "$1" && cat -- "$1"' sh "/capture/$e2e_relay_sid/delivery.form"
}

mn56_revocation_snapshot() {
  timeout 10 "${compose[@]}" exec -T redis sh -ec '
    IFS= read -r REDISCLI_AUTH
    export REDISCLI_AUTH
    redis-cli --raw MGET "$1" "$2"
    redis-cli --raw PEXPIRETIME "$1"
    redis-cli --raw PEXPIRETIME "$2"
  ' sh "$1" "$2" <"$state/data/redis.password"
}

mn56_backchannel_e2e() {
  # curl accepts Secure cookies for localhost. Keep the published BFF HTTP probe
  # and use the logical HTTPS browser origin for BFF redirect and origin checks.
  local bff="http://localhost:$MN56_PORT_18085" origin=https://browser.example.test
  local profile=/api/v1/me/profile receiver=/api/v1/auth/backchannel-logout
  local status jti issued namespace sid_hash jti_hash revoked_at replay_sid revocation_expiry replay_expiry
  local bff_curl=(curl "${curl_args[@]}" --resolve "localhost:$MN56_PORT_18085:127.0.0.1")

  [[ $(<"$state/backchannel-relay/version") == 1 ]]
  status=$("${bff_curl[@]}" -c "$work/rp-cookies" -D "$work/rp-login.headers" -o /dev/null     -w '%{http_code}' "$bff/api/v1/auth/login?returnTo=%2F")
  [[ $status == 302 ]]
  mn56_redirect_config "$work/rp-login.headers" "$issuer/oauth2/authorize" >"$work/rp-authorize.curl"
  # Start a fresh OP browser session, independent of the direct Auth scenario.
  [[ $(auth_call --config "$work/rp-authorize.curl" -c "$work/rp-op-cookies" -o /dev/null -w '%{http_code}') == 302 ]]
  auth_call -b "$work/rp-op-cookies" -c "$work/rp-op-cookies" --fail "$issuer/login" >"$work/rp-login.html"
  sed -n 's/.*name="_csrf"[^>]*value="\([^"]*\)".*/\1/p' "$work/rp-login.html" | tr -d '\n' >"$work/rp-op-csrf"
  [[ -s $work/rp-op-csrf ]]
  [[ $(auth_call -b "$work/rp-op-cookies" -c "$work/rp-op-cookies" -o /dev/null -w '%{http_code}' "$issuer/login" \
    --data-urlencode "username=$email" --data-urlencode "password@$work/password" \
    --data-urlencode "_csrf@$work/rp-op-csrf") == 302 ]]
  [[ $(auth_call --config "$work/rp-authorize.curl" -b "$work/rp-op-cookies" -D "$work/rp-code.headers" \
    -o /dev/null -w '%{http_code}') == 302 ]]
  mn56_redirect_config "$work/rp-code.headers" "$origin/api/v1/auth/callback" "$bff" >"$work/rp-callback.curl"
  [[ $("${bff_curl[@]}" --config "$work/rp-callback.curl" -b "$work/rp-cookies" -c "$work/rp-cookies" \
    -D "$work/rp-callback.headers" -o /dev/null -w '%{http_code}') == 302 ]]
  grep -Eiq '^location: /[[:space:]]*$' "$work/rp-callback.headers"
  awk '$4 == "TRUE" && $6 == "__Host-session" && length($7) { found=1 } END { exit !found }' "$work/rp-cookies"

  [[ $("${bff_curl[@]}" -b "$work/rp-cookies" -o "$work/rp-profile" -w '%{http_code}' "$bff$profile") == 200 ]]
  "${bff_curl[@]}" -b "$work/rp-cookies" --fail "$bff/api/v1/session" >"$work/rp-session"
  jq -er 'select(.authenticated) | .csrfToken | select(length > 0) | "X-CSRF-Token: " + .' \
    "$work/rp-session" >"$work/rp-csrf.header"
  echo 'PASS BFF login: secure session cookie and protected profile GET 200'

  # This account was registered for this run. The direct Auth grant is already revoked.
  e2e_relay_sid=$(e2e_sql auth_db -c "SELECT session_id FROM oauth2_authorization
    WHERE principal_name='$account' AND NOT session_revoked AND oidc_id_token_value IS NOT NULL")
  if [[ ! $e2e_relay_sid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]; then
    e2e_relay_sid=
    echo 'Expected exactly one active BFF Auth grant' >&2
    return 1
  fi
  e2e_sql auth_db -c "SELECT oidc_id_token_value FROM oauth2_authorization
    WHERE session_id='$e2e_relay_sid'" | tr -d '\n' >"$work/rp-id-token"
  [[ -s $work/rp-id-token ]]
  mn56_relay_exec sh -ec 'umask 077; mkdir -- "$1"' sh "/capture/$e2e_relay_sid"
  status=$(auth_call -b "$work/rp-op-cookies" -o /dev/null -w '%{http_code}' -G "$issuer/connect/logout" \
    --data-urlencode "id_token_hint@$work/rp-id-token" --data-urlencode "post_logout_redirect_uri=$origin/")
  [[ $status == 302 ]]
  e2e_wait 'Auth outbox delivered to BFF and cleared' mn56_read_delivery >"$work/rp-logout.form"
  node - "$work/rp-logout.form" "$e2e_relay_sid" "$issuer" >"$work/rp-delivery-claims" <<'JS'
const [file, sid, issuer] = process.argv.slice(2);
const form = new URLSearchParams(require("node:fs").readFileSync(file, "utf8"));
const token = form.get("logout_token");
let claims;
try {
  claims = JSON.parse(Buffer.from(token.split(".")[1], "base64url"));
} catch {
  process.stderr.write("Invalid logout token format\n");
  process.exit(1);
}
if (claims.sid !== sid || claims.iss !== issuer ||
    ![claims.aud].flat().includes("web-bff") || !Number.isSafeInteger(claims.iat) ||
    !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(claims.jti)) process.exit(1);
process.stdout.write(claims.jti + " " + claims.iat + "\n");
JS
  read -r jti issued <"$work/rp-delivery-claims"

  # PATCH first exercises the revoked-session branch before it deletes the Redis
  # session. GET then repeats the original cookie against the deleted session.
  [[ $("${bff_curl[@]}" -b "$work/rp-cookies" -X PATCH -H "Origin: $origin" -H "@$work/rp-csrf.header" \
    -H 'Content-Type: application/merge-patch+json' --data '{}' -o "$work/rp-patch" \
    -w '%{http_code}' "$bff$profile") == 401 ]]
  [[ $("${bff_curl[@]}" -b "$work/rp-cookies" -o "$work/rp-get" -w '%{http_code}' "$bff$profile") == 401 ]]
  jq -es 'all(.[]; .code == "BFF_SESSION_REQUIRED")' "$work/rp-patch" "$work/rp-get" >/dev/null
  echo 'PASS Auth OP logout: HTTP 302, Auth grant revoked, outbox delivered, same BFF cookie PATCH and GET 401'

  namespace=$(printf '%s' "$issuer|web-bff" | sha256sum)
  namespace="web-bff:logout:{${namespace%% *}}"
  sid_hash=$(printf '%s' "$e2e_relay_sid" | sha256sum)
  sid_hash=${sid_hash%% *}
  jti_hash=$(printf '%s' "$jti" | sha256sum)
  jti_hash=${jti_hash%% *}
  local revocation_key="$namespace:sid:$sid_hash" replay_key="$namespace:jti:$jti_hash"
  mn56_revocation_snapshot "$revocation_key" "$replay_key" >"$work/rp-redis-before"
  {
    read -r revoked_at
    read -r replay_sid
    read -r revocation_expiry
    read -r replay_expiry
  } <"$work/rp-redis-before"
  [[ $revoked_at == "$issued" && $replay_sid == "$sid_hash" &&
     $revocation_expiry =~ ^[1-9][0-9]+$ && $replay_expiry =~ ^[1-9][0-9]+$ ]]
  [[ $("${bff_curl[@]}" -H 'Content-Type: application/x-www-form-urlencoded' --data-binary "@$work/rp-logout.form" \
    -o /dev/null -w '%{http_code}' "$bff$receiver") == 200 ]]
  mn56_revocation_snapshot "$revocation_key" "$replay_key" >"$work/rp-redis-after"
  cmp -s "$work/rp-redis-before" "$work/rp-redis-after"
  echo 'PASS BFF logout replay: identical logout token HTTP 200, SID and JTI records and absolute expiries unchanged'
}

#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo 'Usage: bash scripts/backend-smoke.sh [--check-config] [--e2e] BOOT_JAR_DIRECTORY'
}

check_config=false
e2e=false
while [[ ${1:-} == -* ]]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --e2e) e2e=true ;;
    --check-config) check_config=true ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
if (( $# != 1 )); then usage >&2; exit 2; fi
jars=$(realpath "$1")
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/resource-stack.sh
source scripts/resource-stack.sh
stack_init backend-smoke -f compose.backend-smoke.yaml

for service in "${apps[@]}"; do
  if [[ ! -s "$jars/$service.jar" ]]; then
    printf 'Missing bootJar for %s in %s\n' "$service" "$jars" >&2
    exit 2
  fi
done

if [[ $check_config == false ]]; then
  if [[ -n ${DOCKER_CONTEXT:-} || -z ${DOCKER_HOST:-} ]]; then
    endpoint=$(timeout 10 docker context inspect --format '{{.Endpoints.docker.Host}}')
  else
    endpoint=$DOCKER_HOST
  fi
  if [[ $endpoint != unix:///* || $(uname -s) != Linux ]]; then
    echo 'A local Linux Docker Engine with accessible bridge addresses is required.' >&2
    exit 2
  fi
  timeout 15 docker info --format '{{.ServerVersion}}' >/dev/null
fi

timeout 60 bash scripts/resource-fixtures.sh "$jars" "$RESOURCE_FIXTURES" smoke
if [[ $e2e == true ]]; then
  # shellcheck source=scripts/backend-smoke-e2e.sh
  source scripts/backend-smoke-e2e.sh
  e2e_init
fi
printf 'Compose project: %s\n' "$project"
timeout 15 "${compose[@]}" config --format json |
  jq -e --arg project "$project" '
    .name == $project and
    (.services | length == 12) and
    all(.services[]; (.ports // [] | length) == 0 and (.container_name == null)) and
    all(.networks[]; .internal and (.external // false | not) and
      (.name | startswith($project + "-") or startswith($project + "_"))) and
    all(.volumes[]; (.external // false | not) and (.name | startswith($project + "_")))
  ' >/dev/null
echo 'Compose isolation checks passed.'
if [[ $check_config == true ]]; then exit 0; fi

timeout 180 "${compose[@]}" pull
start_infra
for service in "${apps[@]}"; do start "$service"; done
for service in "${infra[@]}" "${apps[@]}"; do
  if ! smoke "$service" >/dev/null; then
    printf 'Smoke probe failed for %s\n' "$service" >&2
    exit 1
  fi
  printf 'Ready: %s\n' "$service"
done

curl_args=(--noproxy '*' --silent --show-error --max-time 5)
bff="http://${addresses[web-bff]}:8080"
issuer=https://auth-service:8443
authorization_url=$(curl "${curl_args[@]}" --fail --cacert "$RESOURCE_FIXTURES/auth.cer" \
  --resolve "auth-service:8443:${addresses[auth-service]}" "$issuer/.well-known/openid-configuration" |
  jq -er --arg issuer "$issuer" 'select(.issuer == $issuer).authorization_endpoint')
headers="$RESOURCE_FIXTURES/http.headers"
curl "${curl_args[@]}" --fail -D "$headers" "$bff/api/v1/session" |
  jq -e '.authenticated == false and (.csrfToken | strings | length > 0)' >/dev/null
grep -iq '^set-cookie: __Host-session=' "$headers"
status=$(curl "${curl_args[@]}" -D "$headers" -o /dev/null -w '%{http_code}' "$bff/api/v1/auth/login?returnTo=%2Fme")
location=$(awk 'tolower($1) == "location:" { sub(/\r$/, "", $2); print $2 }' "$headers")
[[ $status == 302 && $location == "$authorization_url"?* && $location == *'client_id=web-bff'* &&
  $location == *'code_challenge_method=S256'* && $location == *'state='* ]]
echo 'BFF anonymous session and Auth OIDC/PKCE login redirect passed.'

# The owner can edit their own profile. A token without user.profile:write and
# edits aimed at another user are rejected and change nothing.
profile_owner=01900000-0000-7000-8000-000000000004
profile_other=01900000-0000-7000-8000-000000000005
timeout 15 "${compose[@]}" exec -T --user postgres postgres \
  psql -Xq -v ON_ERROR_STOP=1 -v owner="$profile_owner" -v other="$profile_other" -d user_db <<'SQL'
INSERT INTO profile (user_id, locale, time_zone, level, total_experience, created_at, updated_at)
VALUES (:'owner', 'en', 'UTC', 1, 0, now(), now()), (:'other', 'en', 'UTC', 1, 0, now(), now());
SQL
for name in writer reader; do
  printf 'Authorization: Bearer %s\n' "$(cat "$RESOURCE_FIXTURES/profile-$name.token")" >"$RESOURCE_FIXTURES/profile-$name.header"
done
profile_api() {
  local token=$1 method=$2 path=$3 expected=$4 code
  shift 4
  code=$(curl "${curl_args[@]}" -H "@$RESOURCE_FIXTURES/profile-$token.header" \
    -X "$method" -o "$RESOURCE_FIXTURES/body.json" -w '%{http_code}' \
    "http://${addresses[user-service]}:8080/api/v1/profiles/$path" "$@") || return
  if [[ $code != "$expected" ]]; then
    printf 'user-service %s profiles/%s with the %s token returned %s (expected %s)\n' \
      "$method" "$path" "$token" "$code" "$expected" >&2
    return 1
  fi
  cat "$RESOURCE_FIXTURES/body.json"
}
profile_rows() {
  timeout 15 "${compose[@]}" exec -T --user postgres postgres psql -XqAt -v ON_ERROR_STOP=1 -d user_db \
    -c "SELECT user_id, revision, coalesce(bio, '') FROM profile
        WHERE user_id IN ('$profile_owner', '$profile_other') ORDER BY user_id"
}
merge_patch=(-H 'Content-Type: application/merge-patch+json' --data-binary)
other_before=$(profile_rows | tail -n 1)
profile_api writer PATCH me 200 "${merge_patch[@]}" '{"bio":"smoke edited"}' |
  jq -e --arg user "$profile_owner" '.userId == $user and .bio == "smoke edited"' >/dev/null
profile_api reader GET me 200 |
  jq -e --arg user "$profile_owner" '.userId == $user and .bio == "smoke edited"' >/dev/null
rows=$(profile_rows)
profile_api reader PATCH me 403 "${merge_patch[@]}" '{"bio":"denied"}' |
  jq -e '.code == "AUTH_INSUFFICIENT_SCOPE"' >/dev/null
profile_api writer PATCH "$profile_other" 403 "${merge_patch[@]}" '{"bio":"denied"}' |
  jq -e '.code == "AUTH_FORBIDDEN"' >/dev/null
profile_api writer PATCH me 400 "${merge_patch[@]}" "{\"userId\":\"$profile_other\",\"bio\":\"denied\"}" |
  jq -e '.code == "VALIDATION_FAILED"' >/dev/null
[[ $(profile_rows) == "$rows" && $(tail -n 1 <<<"$rows") == "$other_before" ]]
echo 'Own profile edit passed; edits without user.profile:write or for another user were rejected.'

if [[ $e2e == true ]]; then
  e2e_run
  exit
fi

# Publication has no HTTP endpoint at the pinned Challenge revision. Seed one
# published catalog entry in the disposable database, then use only HTTP APIs.
challenge=01900000-0000-7000-8000-000000000010
join_key=01900000-0000-7000-8000-000000000011
complete_key=01900000-0000-7000-8000-000000000012
user=01900000-0000-7000-8000-000000000001
timeout 15 "${compose[@]}" exec -T --user postgres postgres \
  psql -Xq -v ON_ERROR_STOP=1 -v challenge="$challenge" -d challenge_db <<'SQL'
INSERT INTO challenge (id, version, definition, status, created_at, updated_at)
VALUES (:'challenge', 1, '{
  "title":"Integration smoke","description":"","type":"COMPLETION","participationMode":"MANUAL",
  "progressMode":"MANUAL","period":{"kind":"ALWAYS","startsAt":null,"endsAt":null},
  "target":null,"rewards":[{"kind":"EXPERIENCE","amount":7}]
}', 'PUBLISHED', now(), now());
SQL

# Read the bearer header from a private file so the token is absent from argv.
printf 'Authorization: Bearer %s\n' "$(cat "$RESOURCE_FIXTURES/smoke.token")" > "$RESOURCE_FIXTURES/bearer.header"
api() {
  local service=$1 method=$2 path=$3 expected=$4
  shift 4
  local code
  code=$(curl "${curl_args[@]}" -H "@$RESOURCE_FIXTURES/bearer.header" \
    -X "$method" -o "$RESOURCE_FIXTURES/body.json" -w '%{http_code}' \
    "http://${addresses[$service]}:8080/api/v1/$path" "$@") || return
  if [[ $code != "$expected" ]]; then
    printf '%s %s %s returned %s (expected %s)\n' "$service" "$method" "$path" "$code" "$expected" >&2
    return 1
  fi
  cat "$RESOURCE_FIXTURES/body.json"
}

participation=$(api challenge-service POST "challenges/$challenge/participations" 201 \
  -H "Idempotency-Key: $join_key" | jq -er --arg user "$user" --arg challenge "$challenge" '
    select(.userId == $user and .challengeId == $challenge and .status == "ACTIVE").participationId |
    strings | select(test("^[0-9a-f-]{36}$"))')
complete_path="participations/$participation/completions"
completion=$(api challenge-service POST "$complete_path" 201 -H "Idempotency-Key: $complete_key" |
  jq -er 'select(.completionSequence == 1).completionId | strings | select(length > 0)')
api challenge-service POST "$complete_path" 201 -H "Idempotency-Key: $complete_key" |
  jq -e --arg id "$completion" '.completionId == $id and .completionSequence == 1' >/dev/null
echo 'Challenge join, completion and idempotent replay passed.'

deadline=$((SECONDS + 60))
while :; do
  reward=$(api reward-service GET rewards/me 200)
  notifications=$(api notification-service GET notifications 200)
  if jq -e --arg user "$user" '.userId == $user and .totalExperience == 7' <<< "$reward" >/dev/null &&
    jq -e --arg challenge "$challenge" '
      [.items[] | select(.category == "CHALLENGE_COMPLETED" and .params.challengeId == $challenge)] |
      length == 1 and .[0].read == false' <<< "$notifications" >/dev/null; then
    break
  fi
  if (( SECONDS >= deadline )); then
    echo 'Completion did not produce the expected reward and notification within 60 seconds.' >&2
    exit 1
  fi
  sleep 2
done
echo 'Challenge → Kafka → Reward (+7 experience) and Notification (one unread item) passed.'

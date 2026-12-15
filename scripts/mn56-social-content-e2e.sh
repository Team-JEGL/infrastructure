#!/usr/bin/env bash
# shellcheck shell=bash
# Sourced by mn56-auth-e2e.sh under its Test Guard and locked Compose project.
# shellcheck disable=SC2154 # Uses the Auth runner's private fixtures and helpers.

mn56_sc_password_login() {
  local cookies=$1 username=$2 password_file=$3
  auth_call -b "$cookies" -c "$cookies" --fail "$issuer/login" >"$sc_work/login.html"
  sed -n 's/.*name="_csrf"[^>]*value="\([^"]*\)".*/\1/p' "$sc_work/login.html" | tr -d '\n' >"$sc_work/csrf"
  [[ -s $sc_work/csrf ]]
  [[ $(auth_call -b "$cookies" -c "$cookies" -o /dev/null -w '%{http_code}' "$issuer/login" \
    --data-urlencode "username=$username" --data-urlencode "password@$password_file" \
    --data-urlencode "_csrf@$sc_work/csrf") == 302 ]]
}

mn56_sc_bff_login() {
  local status
  status=$("${sc_bff_curl[@]}" -c "$sc_work/bff.cookies" -D "$sc_work/headers" -o /dev/null \
    -w '%{http_code}' "$sc_bff/api/v1/auth/login?returnTo=%2F")
  [[ $status == 302 ]]
  mn56_redirect_config "$sc_work/headers" "$issuer/oauth2/authorize" >"$sc_work/authorize.curl"
  [[ $(auth_call --config "$sc_work/authorize.curl" -c "$sc_work/bff-op.cookies" -o /dev/null -w '%{http_code}') == 302 ]]
  mn56_sc_password_login "$sc_work/bff-op.cookies" "$sc_email" "$sc_work/target.password"
  [[ $(auth_call --config "$sc_work/authorize.curl" -b "$sc_work/bff-op.cookies" -D "$sc_work/headers" \
    -o /dev/null -w '%{http_code}') == 302 ]]
  mn56_redirect_config "$sc_work/headers" "$redirect" "$sc_bff" >"$sc_work/callback.curl"
  [[ $("${sc_bff_curl[@]}" --config "$sc_work/callback.curl" -b "$sc_work/bff.cookies" \
    -c "$sc_work/bff.cookies" -D "$sc_work/headers" -o /dev/null -w '%{http_code}') == 302 ]]
  grep -Eiq '^location: /[[:space:]]*$' "$sc_work/headers"
  "${sc_bff_curl[@]}" -b "$sc_work/bff.cookies" --fail "$sc_bff/api/v1/session" |
    jq -er 'select(.authenticated) | .csrfToken | select(length > 0) | "X-CSRF-Token: " + .' >"$sc_work/bff-csrf.header"
}

mn56_sc_bff_api() {
  local method=$1 path=$2 expected=$3 status
  shift 3
  status=$("${sc_bff_curl[@]}" -b "$sc_work/bff.cookies" -H 'Origin: https://browser.example.test' \
    -H "@$sc_work/bff-csrf.header" -X "$method" -o "$sc_work/bff-body.json" \
    -w '%{http_code}' "$sc_bff/api/v1/$path" "$@") || return
  if [[ $status != "$expected" ]]; then
    printf 'BFF %s %s: HTTP %s, expected %s\n' "$method" "$path" "$status" "$expected" >&2
    return 1
  fi
  cat "$sc_work/bff-body.json"
}

mn56_sc_projection() {
  e2e_sql social_db -c "SELECT xmin::text FROM known_users WHERE user_id='$1'"
}

mn56_sc_profile_caught_up() {
  e2e_kafka consumer-groups --describe --group social-service-profile |
    awk '$2 == "user.profile.events" && $5 ~ /^[0-9]+$/ && $5 > 0 {
      seen++; if ($4 != $5) behind++
    } END { exit !(seen && !behind) }'
}

mn56_sc_profile_duplicate() {
  local filter record before after
  filter=".type == \"user.profile.created.v1\" and .data.userId == \"$sc_target\""
  e2e_wait 'User profile event for Social target' e2e_dlt_count user.profile.events "$filter" 1
  record=$(e2e_kafka_records user.profile.events "$filter")
  [[ ${record%%$'\t'*} == "$sc_target" ]]
  e2e_wait 'Social projects both activated accounts' mn56_sc_profile_caught_up
  [[ -n $(mn56_sc_projection "$account") ]]
  before=$(mn56_sc_projection "$sc_target")
  [[ $before =~ ^[0-9]+$ ]]
  e2e_publish user.profile.events "$sc_target" "${record#*$'\t'}"
  e2e_dlt_count user.profile.events "$filter" 2
  e2e_wait 'Social commits through the replayed profile event' mn56_sc_profile_caught_up
  after=$(mn56_sc_projection "$sc_target")
  [[ $after == "$before" ]]
  echo 'PASS Social profile consumer: Kafka replay committed and known_users row version preserved'
}

mn56_sc_published() {
  [[ $(e2e_sql "$1" -c "SELECT count(*) FROM $2 WHERE $3 AND published_at IS NOT NULL") == 1 ]]
}

# Events of one entity key from e2e_kafka_scan lines (PARTITION<TAB>KEY<TAB>VALUE)
# of a whole topic on stdin. Prints a JSON array of distinct CloudEvents in
# offset order: [{partition, key, id, copies, event}]. First, over every record
# of the topic (before any entity filter), all records carrying one CloudEvent
# id must have the same Kafka key and the same payload bytes: the same id
# republished under another key (and its matching partitionkey) fails here even
# though it no longer belongs to KEY. Then records belong to the entity when
# their Kafka record key or payload partitionkey is KEY; both must then be KEY,
# and all of them must be in one partition (one (partition, key) group). A
# duplicate is a record with the same CloudEvent id whose Kafka key and payload
# bytes are identical; it only raises copies. Every check here uses this one rule.
mn56_sc_entity_events() {
  jq -Rn --arg key "$1" '
    [inputs | select(length > 0) | split("\t") as $f
      | {partition: $f[0], key: $f[1], raw: ($f[2:] | join("\t"))}
      | .event = (try (.raw | fromjson) catch null)]
    | (reduce (.[] | select(.event | type == "object" and has("id"))) as $r ({};
        ($r.event.id | tostring) as $id
        | if .[$id] == null then .[$id] = {key: $r.key, raw: $r.raw}
          elif .[$id].key == $r.key and .[$id].raw == $r.raw then .
          else error("CloudEvent \($id) published again with a different key or payload") end)) as $ids
    | map(select(.key == $key or (.event | type == "object" and .partitionkey == $key)))
    | if any(.[]; .key != $key or (.event | type != "object") or .event.partitionkey != $key) then
        error("Kafka record key and payload partitionkey differ for \($key)")
      elif ([.[].partition] | unique | length) > 1 then
        error("entity \($key) appears in partitions \([.[].partition] | unique | join(","))")
      else . end
    | reduce .[] as $r ({index: {}, out: []};
        ($r.event.id | tostring) as $id
        | if .index[$id] == null then
            .index[$id] = (.out | length)
            | .out += [{partition: $r.partition, key: $r.key, id: $r.event.id, copies: 1, event: $r.event, raw: $r.raw}]
          elif .out[.index[$id]].raw == $r.raw and .out[.index[$id]].key == $r.key then
            .out[.index[$id]].copies += 1
          else error("CloudEvent \($id) published again with a different key or payload") end)
    | .out | map(del(.raw))'
}

# mn56_sc_events TOPIC KEY: mn56_sc_entity_events for KEY over the whole topic.
# e2e_kafka_scan uses explicit-partition Kafka console consumers, independent of product groups.
mn56_sc_events() {
  local records
  records=$(e2e_kafka_scan "$1" true) || return
  mn56_sc_entity_events "$2" <<<"$records"
}

# mn56_sc_audit TOPIC KEY FILTER: exactly one distinct CloudEvent of entity KEY
# matches the jq FILTER and has the producer envelope; prints its id. Identical
# relay duplicates of it are accepted (mn56_sc_entity_events).
mn56_sc_audit() {
  local topic=$1 key=$2 filter=$3 events program
  events=$(mn56_sc_events "$topic" "$key") || return
  # shellcheck disable=SC2016 # jq variables, not shell expansions.
  program='map(select(.event | ('"$filter"')))
    | if length != 1 then error("\(length) distinct events match") else .[0].event end
    | select(.specversion == "1.0" and .source == $source and .datacontenttype == "application/json")
    | .id | select(test("^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"))'
  jq -er --arg source "/${topic%%.*}-service" "$program" <<<"$events"
}

# mn56_sc_copies TOPIC KEY ID: identical Kafka records of CloudEvent ID.
mn56_sc_copies() {
  local events
  events=$(mn56_sc_events "$1" "$2") || return
  jq -er --arg id "$3" 'map(select(.id == $id)) | if length == 1 then .[0].copies else error("no event \($id)") end' <<<"$events"
}

# Stage an interrupted relay completion on this scenario's own previously published row.
# Keep a valid lease while the audit counts the identical broker records of the
# event, then backdate its expiry and let the real relay reclaim and publish it:
# exactly one more identical record (same key, same payload bytes) must appear.
mn56_sc_lease_republish() {
  local database=$1 table=$2 topic=$3 key=$4 event=$5 marker filter copies
  marker=$(e2e_uuid)
  filter=".id == \"$event\""
  [[ $(e2e_sql "$database" -c "UPDATE $table SET published_at=NULL, claim_token='$marker',
    claim_expires_at=clock_timestamp() + interval '2 minutes'
    WHERE id='$event' AND published_at IS NOT NULL AND claim_token IS NULL RETURNING id") == "$event" ]]
  [[ $(mn56_sc_audit "$topic" "$key" "$filter") == "$event" ]]
  copies=$(mn56_sc_copies "$topic" "$key" "$event")
  [[ $(e2e_sql "$database" -c "UPDATE $table SET claim_expires_at=clock_timestamp() - interval '1 second'
    WHERE id='$event' AND claim_token='$marker' AND published_at IS NULL
      AND claim_expires_at > clock_timestamp() RETURNING id") == "$event" ]]
  e2e_wait "$topic expired lease reclaimed" mn56_sc_published "$database" "$table" "id='$event' AND claim_token IS NULL"
  [[ $(mn56_sc_audit "$topic" "$key" "$filter") == "$event" ]]
  [[ $(mn56_sc_copies "$topic" "$key" "$event") == $((copies + 1)) ]]
  printf 'PASS %s: expired lease reclaimed; identical key and CloudEvent published twice\n' "$topic"
}

mn56_sc_all_published() {
  [[ $(e2e_sql "$1" -c "SELECT count(*) || ':' || count(published_at) FROM $2 WHERE partition_key='$3'") == "$4:$4" ]]
}

# Social and Content v2 events require data.version, one counter per
# relationshipId, blockId or contentId shared by every event type of that
# entity. The distinct CloudEvents of the entity, in its single partition and
# offset order (mn56_sc_entity_events), must carry exactly the versions
# VERSIONS, and each data[FIELD] must be the key.
mn56_sc_versions() {
  local topic=$1 key=$2 field=$3 expected=$4 events observed
  events=$(mn56_sc_events "$topic" "$key") || return
  observed=$(jq -r --arg key "$key" --arg field "$field" '
    if all(.[]; .event.data[$field] == $key and (.event.data.version | type) == "number") then
      [.[].event.data.version | tostring] | join(" ")
    else error("event without its key or a numeric data.version") end' <<<"$events") || return
  if [[ $observed != "$expected" ]]; then
    printf '%s %s versions: [%s], expected [%s]\n' "$topic" "$key" "$observed" "$expected" >&2
    return 1
  fi
}

# Validate every distinct event of entity KEY against the vendored ai-team v2
# JSON Schemas (config/contracts/social-service, ajv 2020-12 via
# scripts/mn56-event-schema.mjs): envelope fields such as subject and
# dataschema, data enums such as via, types such as mutual.
mn56_sc_schema() {
  local events
  events=$(mn56_sc_events "$1" "$2") || return
  jq -c '.[].event' <<<"$events" |
    node scripts/mn56-event-schema.mjs "$sc_schema_modules" config/contracts/social-service/schemas validate
}

# Pinned ajv for mn56_sc_schema, installed from the lock file into DIR.
mn56_sc_schema_install() {
  local dir=$1
  mkdir -p -- "$dir" &&
    cp scripts/mn56-event-schema/package.json scripts/mn56-event-schema/package-lock.json "$dir/" &&
    timeout 180 npm ci --prefix "$dir" --ignore-scripts --no-audit --no-fund --silent >&2
}

mn56_sc_relationships() {
  local follow block block_event follow_event filter prefix=social.relationship
  local created_keys='["activatedAt","followeeId","followerId","mutual","relationshipId","version","via"]'
  local deleted_keys='["deletedAt","followeeId","followerId","previousState","reason","relationshipId","version"]'
  local block_keys='["blockId","blockedId","blockerId","createdAt","version"]'
  follow=$(mn56_sc_bff_api PUT "me/following/$account" 200 |
    jq -er --arg owner "$sc_target" --arg target "$account" '
      select(.followerId == $owner and .followeeId == $target and .state == "ACTIVE").relationshipId')
  mn56_sc_bff_api PUT "me/following/$account" 200 |
    jq -e --arg id "$follow" '.relationshipId == $id and .state == "ACTIVE"' >/dev/null
  mn56_sc_bff_api GET "me/relationships/$account" 200 |
    jq -e --arg target "$account" '.userId == $target and .outgoing == "ACTIVE" and .blocking == false' >/dev/null
  echo 'PASS second follow PUT: HTTP 200, same relationship'
  # Unfollow, then follow again: the pair keeps its relationshipId, so the
  # entity version goes created 1 -> deleted 2 -> created 3 (block deletes it: 4).
  mn56_sc_bff_api DELETE "me/following/$account" 204 >/dev/null
  mn56_sc_bff_api GET "me/relationships/$account" 200 |
    jq -e --arg target "$account" '.userId == $target and .outgoing == "NONE" and .blocking == false' >/dev/null
  mn56_sc_bff_api PUT "me/following/$account" 200 |
    jq -e --arg id "$follow" '.relationshipId == $id and .state == "ACTIVE"' >/dev/null
  block=$(mn56_sc_bff_api PUT "me/blocks/$account" 200 |
    jq -er --arg owner "$sc_target" --arg target "$account" '
      select(.blockerId == $owner and .blockedId == $target).blockId')
  mn56_sc_bff_api PUT "me/blocks/$account" 200 |
    jq -e --arg id "$block" '.blockId == $id' >/dev/null
  mn56_sc_bff_api GET "me/relationships/$account" 200 |
    jq -e --arg target "$account" '.userId == $target and .outgoing == "NONE" and .blocking == true' >/dev/null
  mn56_sc_bff_api GET me/following 200 |
    jq -e --arg id "$follow" 'all(.items[]; .relationshipId != $id)' >/dev/null
  mn56_sc_bff_api GET me/blocks 200 |
    jq -e --arg id "$block" 'any(.items[]; .blockId == $id)' >/dev/null

  [[ $follow =~ $sc_uuid7 && $block =~ $sc_uuid7 ]]
  e2e_wait 'Social block published' mn56_sc_all_published social_db relationship_outbox "$block" 1
  e2e_wait 'Social follow, unfollow, refollow and block deletion published' \
    mn56_sc_all_published social_db relationship_outbox "$follow" 4
  filter=".type == \"$prefix.follow-created.v2\" and .data.relationshipId == \"$follow\" and .data.version == 1
    and (.data | keys) == $created_keys"
  follow_event=$(mn56_sc_audit "$prefix.events" "$follow" "$filter")
  filter=".type == \"$prefix.follow-deleted.v2\" and .data.relationshipId == \"$follow\" and .data.version == 2
    and .data.reason == \"UNFOLLOWED\" and (.data | keys) == $deleted_keys"
  mn56_sc_audit "$prefix.events" "$follow" "$filter" >/dev/null
  filter=".type == \"$prefix.follow-created.v2\" and .data.relationshipId == \"$follow\" and .data.version == 3
    and (.data | keys) == $created_keys"
  mn56_sc_audit "$prefix.events" "$follow" "$filter" >/dev/null
  filter=".type == \"$prefix.block-created.v2\" and .data.blockId == \"$block\" and .data.version == 1
    and (.data | keys) == $block_keys"
  block_event=$(mn56_sc_audit "$prefix.events" "$block" "$filter")
  filter=".type == \"$prefix.follow-deleted.v2\" and .data.relationshipId == \"$follow\" and .data.version == 4
    and .data.reason == \"BLOCKED\" and .causationid == \"$block_event\" and (.data | keys) == $deleted_keys"
  mn56_sc_audit "$prefix.events" "$follow" "$filter" >/dev/null
  # Identical duplicates (the lease republish below) are not new versions.
  mn56_sc_versions "$prefix.events" "$follow" relationshipId '1 2 3 4'
  mn56_sc_versions "$prefix.events" "$block" blockId '1'
  mn56_sc_schema "$prefix.events" "$follow"
  mn56_sc_schema "$prefix.events" "$block"
  # follow-requested.v2 (private accounts) and block-deleted.v2 (unblock) do not
  # occur in this flow: they are only registered in topic-contracts.json and
  # their schemas are checked offline; not observed on Kafka here.
  echo 'PASS BFF Social: follow, unfollow, refollow, block, queries, repeated writes and causally linked v2 Kafka events'
  echo 'PASS Social v2 data.version: relationshipId 1 -> 2 -> 3 -> 4 and blockId 1, one partition per key, offset order'
  echo 'PASS Social v2 events match the ai-team JSON Schemas (follow-created, follow-deleted, block-created)'
  echo 'INFO social.relationship follow-requested.v2 and block-deleted.v2: not observed in this Kafka audit (unblock occurs later in the review scenario)'
  mn56_sc_lease_republish social_db relationship_outbox "$prefix.events" "$follow" "$follow_event"
}

mn56_sc_totp() {
  node - "$sc_work/mfa.html" "$sc_work/otp" <<'JS'
const { readFileSync, writeFileSync } = require("node:fs");
const { createHmac } = require("node:crypto");
const seed = readFileSync(process.argv[2], "utf8").match(/<code>([A-Z2-7]+)<\/code>/)?.[1];
if (!seed) process.exit(1);
const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
const bits = [...seed].map(char => alphabet.indexOf(char).toString(2).padStart(5, "0")).join("");
const key = Buffer.from((bits.match(/.{8}/g) ?? []).map(byte => parseInt(byte, 2)));
const counter = Buffer.alloc(8);
const step = Math.floor(Date.now() / 30000);
counter.writeBigUInt64BE(BigInt(step));
const digest = createHmac("sha1", key).update(counter).digest();
const offset = digest[digest.length - 1] & 15;
const code = String((digest.readUInt32BE(offset) & 0x7fffffff) % 1000000).padStart(6, "0");
writeFileSync(process.argv[3], code, { mode: 0o600 });
process.stdout.write(String(step));
JS
}

# One verify, plus at most one retry with a fresh code from the next 30 s step.
# Premise: Auth checks administrator TOTP with pastSteps=1 (AdministratorMfa),
# so a code whose step ended during the request is still accepted and a 401 is
# normally a real failure. The retry runs only when the code was rejected and
# the host clock has just moved to the next step (e.g. Auth's clock a step
# ahead of the host's at a boundary), so it is expected to run rarely.
# Offline mock checks: scripts/mn56-totp-retry-check.sh.
mn56_sc_verify_admin_totp() {
  local attempt step retry_step='' now status
  for attempt in 1 2; do
    step=$(mn56_sc_totp) || return
    [[ $attempt == 1 || $step == "$retry_step" ]] || return 1
    status=$(auth_call -b "$sc_work/admin.cookies" -c "$sc_work/admin.cookies" -o /dev/null -w '%{http_code}' \
      "$issuer/login/mfa" --data action=verify --data-urlencode "code@$sc_work/otp" \
      --data-urlencode "_csrf@$sc_work/csrf") || return
    [[ $status != 200 ]] || return 0
    # Auth returns 401 for a rejected code and 429 when attempts are locked.
    [[ $attempt == 1 && $status == 401 ]] || return 1
    now=$(date +%s) || return
    retry_step=$((step + 1))
    [[ $((now / 30)) == "$retry_step" ]] || return 1
  done
}

mn56_sc_admin_token() {
  local verifier challenge status
  local -a authorize
  # The disposable account created in this scenario is the test ADMIN fixture.
  [[ $(e2e_sql auth_db -c "UPDATE account SET administrator=true
    WHERE id='$sc_target' AND email='$sc_email' AND activated_at IS NOT NULL AND NOT administrator RETURNING id") == "$sc_target" ]]
  verifier=$(openssl rand -hex 32)
  challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '/+' '_-' | tr -d '=')
  authorize=(-G "$issuer/oauth2/authorize" --data response_type=code --data client_id=web-bff
    --data-urlencode "redirect_uri=$redirect" --data-urlencode 'scope=openid content.review:manage content.category:manage content.catalog:read content.catalog:write social.relationship:read social.relationship:write'
    --data "code_challenge=$challenge" --data code_challenge_method=S256 --data state=mn56-content-review)
  [[ $(auth_call -c "$sc_work/admin.cookies" -o /dev/null -w '%{http_code}' "${authorize[@]}") == 302 ]]
  mn56_sc_password_login "$sc_work/admin.cookies" "$sc_email" "$sc_work/target.password"
  auth_call -b "$sc_work/admin.cookies" -c "$sc_work/admin.cookies" --fail "$issuer/login/mfa" >"$sc_work/mfa.html"
  sed -n 's/.*name="_csrf"[^>]*value="\([^"]*\)".*/\1/p' "$sc_work/mfa.html" | tr -d '\n' >"$sc_work/csrf"
  [[ -s $sc_work/csrf ]]
  mn56_sc_verify_admin_totp || return
  [[ $(auth_call -b "$sc_work/admin.cookies" -D "$sc_work/admin.headers" -o /dev/null -w '%{http_code}' \
    "${authorize[@]}") == 302 ]]
  node - "$sc_work/admin.headers" "$redirect" >"$sc_work/code" <<'JS'
const headers = require("node:fs").readFileSync(process.argv[2], "utf8");
const location = headers.match(/^location:[ \t]*([^\r\n]+)/im);
if (!location) process.exit(1);
const url = new URL(location[1]);
const code = url.searchParams.get("code");
if (url.origin + url.pathname !== process.argv[3] || url.searchParams.get("state") !== "mn56-content-review" || !code) {
  process.exit(1);
}
process.stdout.write(code);
JS
  status=$(token_request authorization_code "$sc_work/admin.json" --data-urlencode "code@$sc_work/code" \
    --data-urlencode "redirect_uri=$redirect" --data "code_verifier=$verifier")
  if [[ $status != 200 ]]; then
    printf 'Content administrator token exchange: HTTP %s\n' "$status" >&2
    return 1
  fi
  node - "$sc_work/admin.json" "$sc_target" <<'JS'
const tokens = JSON.parse(require("node:fs").readFileSync(process.argv[2], "utf8"));
const claims = JSON.parse(Buffer.from(tokens.access_token.split(".")[1], "base64url"));
const scopes = claims.scope?.split(" ") ?? [];
const audiences = Array.isArray(claims.aud) ? claims.aud : [claims.aud];
if (claims.sub !== process.argv[3] || !claims.roles?.includes("ADMIN") ||
    !claims.amr?.includes("mfa") || !audiences.includes("content-service") ||
    !["content.review:manage", "content.category:manage"].every(scope => scopes.includes(scope))) {
  process.exit(1);
}
JS
  jq -er '"Authorization: Bearer " + .access_token' "$sc_work/admin.json" >"$sc_work/admin.header"
}

mn56_sc_content_api() {
  local header=$1 method=$2 path=$3 expected=$4 status
  shift 4
  status=$(curl "${curl_args[@]}" --resolve "localhost:$MN56_PORT_18088:127.0.0.1" -H "@$header" \
    -X "$method" -o "$sc_work/content-body.json" -w '%{http_code}' \
    "http://localhost:$MN56_PORT_18088/api/v1/$path" "$@") || return
  if [[ $status != "$expected" ]]; then
    printf 'Content %s %s: HTTP %s, expected %s\n' "$method" "$path" "$status" "$expected" >&2
    return 1
  fi
  cat "$sc_work/content-body.json"
}

mn56_sc_social_api() {
  local header=$1 method=$2 path=$3 expected=$4 status
  status=$(curl "${curl_args[@]}" -H "@$header" -X "$method" -o /dev/null -w '%{http_code}' \
    "http://127.0.0.1:${MN56_PORT_18087:?missing guarded Social port}/api/v1/me/$path") || return
  if [[ $status != "$expected" ]]; then
    printf 'Social %s %s: HTTP %s, expected %s\n' "$method" "$path" "$status" "$expected" >&2
    return 1
  fi
}

mn56_sc_review_visible() {
  local header=$1 id=$2 expected=$3 detail
  detail=$(mn56_sc_content_api "$header" GET "$reviews/$id" "$expected") || return
  if [[ $expected == 200 ]]; then
    jq -e --arg id "$id" '.reviewId == $id' <<<"$detail" >/dev/null || return
  fi
  mn56_sc_content_api "$header" GET "$reviews" 200 |
    jq -e --arg id "$id" --arg status "$expected" '
      (.items | type == "array") and (any(.items[]; .reviewId == $id) == ($status == "200"))' >/dev/null
}

mn56_sc_reviews() {
  local reviews="contents/$1/reviews" alice="$sc_work/reader.header" bob="$sc_work/admin.header"
  local restricted public blocker target
  local -a json=(-H 'Content-Type: application/json')
  # Bob blocked Alice in the earlier BFF flow. Unblocking does not restore a follow.
  mn56_sc_social_api "$bob" DELETE "blocks/$account" 204
  restricted=$(mn56_sc_content_api "$alice" POST "$reviews" 201 "${json[@]}" \
    --data '{"body":"MN56 followers","visibility":"FOLLOWERS"}' |
    jq -er --arg id "$account" 'select(.author.id == $id and .visibility == "FOLLOWERS").reviewId')
  public=$(mn56_sc_content_api "$bob" POST "$reviews" 201 "${json[@]}" \
    --data '{"body":"MN56 public","visibility":"PUBLIC"}' |
    jq -er --arg id "$sc_target" 'select(.author.id == $id and .visibility == "PUBLIC").reviewId')
  [[ $restricted =~ $sc_uuid7 && $public =~ $sc_uuid7 ]]
  mn56_sc_review_visible "$alice" "$public" 200
  mn56_sc_review_visible "$bob" "$restricted" 404
  mn56_sc_content_api /dev/null GET "$reviews/$restricted" 401 >/dev/null
  mn56_sc_content_api /dev/null GET "$reviews" 401 >/dev/null
  mn56_sc_social_api "$bob" PUT "following/$account" 200
  mn56_sc_review_visible "$bob" "$restricted" 200
  mn56_sc_social_api "$bob" DELETE "following/$account" 204
  mn56_sc_review_visible "$bob" "$restricted" 404
  echo 'PASS FOLLOWERS detail and list: anonymous, non-follower, follower, unfollow'

  for blocker in "$alice" "$bob"; do
    target=$sc_target
    if [[ $blocker == "$bob" ]]; then target=$account; fi
    mn56_sc_social_api "$bob" PUT "following/$account" 200
    mn56_sc_review_visible "$bob" "$restricted" 200
    mn56_sc_social_api "$blocker" PUT "blocks/$target" 200
    mn56_sc_review_visible "$bob" "$restricted" 404
    mn56_sc_review_visible "$alice" "$public" 404
    mn56_sc_social_api "$blocker" DELETE "blocks/$target" 204
    mn56_sc_review_visible "$alice" "$public" 200
    mn56_sc_review_visible "$bob" "$restricted" 404
  done
  echo 'PASS both block directions and unblock without restoring follow'

  mn56_sc_social_api "$bob" PUT "following/$account" 200
  mn56_sc_review_visible "$bob" "$restricted" 200
  timeout 45 "${compose[@]}" stop social-service
  mn56_sc_review_visible "$bob" "$restricted" 404
  mn56_sc_review_visible "$alice" "$public" 404
  mn56_sc_review_visible "$alice" "$restricted" 200
  timeout 45 "${compose[@]}" start social-service
  e2e_wait 'Social recovery' mn56_sc_social_api "$bob" GET following 200
  mn56_sc_review_visible "$bob" "$restricted" 200
  mn56_sc_review_visible "$alice" "$public" 200
  echo 'PASS Social outage: fail closed for others, author retained, recovery'
}

mn56_sc_content() {
  local content response event key title body filter
  local -a json=(-H 'Content-Type: application/json') search
  title="MN56 E2E $(e2e_uuid)"
  body=$(jq -cn --arg title "$title" '{categoryKey:"movie",title:$title,visibility:"PUBLIC"}')
  key=$(e2e_uuid)
  response=$(mn56_sc_bff_api POST contents 201 "${json[@]}" -H "Idempotency-Key: $key" --data-binary "$body")
  content=$(jq -er --arg title "$title" --arg owner "$sc_target" '
    select(.title == $title and .categoryKey == "movie" and .visibility == "PUBLIC" and .version == 1 and
      .reviewStatus == "PENDING" and .registeredBy == {type:"USER",id:$owner}).contentId' <<<"$response")
  [[ $content =~ $sc_uuid7 ]]
  [[ $(mn56_sc_bff_api POST contents 201 "${json[@]}" -H "Idempotency-Key: $key" --data-binary "$body" | jq -cS .) == \
    "$(jq -cS . <<<"$response")" ]]
  mn56_sc_bff_api GET "contents/$content" 200 |
    jq -e --arg id "$content" '.contentId == $id and .reviewStatus == "PENDING"' >/dev/null

  mn56_sc_bff_api POST auth/logout 200 >/dev/null
  jq -er '"Authorization: Bearer " + .access_token' "$work/rotated.json" >"$sc_work/reader.header"
  mn56_sc_content_api "$sc_work/reader.header" GET "contents/$content" 404 >/dev/null
  # BFF #7 relays catalog writes and detail reads. Search uses the user's
  # delegated catalog scope against the Content collection endpoint.
  search=(-G --data-urlencode "query=$title" --data-urlencode 'categoryKey=movie')
  mn56_sc_content_api "$sc_work/reader.header" GET contents 200 "${search[@]}" |
    jq -e --arg id "$content" 'all(.items[]; .contentId != $id)' >/dev/null
  e2e_wait 'Content registration published' mn56_sc_published content_db outbox_event \
    "partition_key='$content' AND payload::jsonb->>'type'='content.catalog.item-registered.v2'
      AND payload::jsonb->'data'->'version'='1'::jsonb"
  filter=".type == \"content.catalog.item-registered.v2\" and .data.version == 1 and .data.contentId == \"$content\""
  event=$(mn56_sc_audit content.catalog.events "$content" "$filter")
  mn56_sc_versions content.catalog.events "$content" contentId '1'
  echo 'PASS BFF Content: submission, idempotent API retry, pending owner read, unrelated reader 404 and Kafka registration event'
  mn56_sc_lease_republish content_db outbox_event content.catalog.events "$content" "$event"

  if [[ $sc_mode != admin ]]; then
    echo 'SKIP Content ADMIN+MFA approval (initialize the guarded stack with --admin-delegation)'
    return 0
  fi

  mn56_sc_content_api "$sc_work/reader.header" POST "contents/$content/review-decisions" 403 \
    "${json[@]}" -H "Idempotency-Key: $(e2e_uuid)" --data-binary '{"decision":"APPROVE"}' >/dev/null
  mn56_sc_admin_token
  mn56_sc_content_api "$sc_work/admin.header" GET 'content-reviews?status=PENDING&size=100' 200 |
    jq -e --arg id "$content" 'any(.items[]; .contentId == $id and .reviewStatus == "PENDING")' >/dev/null
  key=$(e2e_uuid)
  response=$(mn56_sc_content_api "$sc_work/admin.header" POST "contents/$content/review-decisions" 200 \
    "${json[@]}" -H "Idempotency-Key: $key" --data-binary '{"decision":"APPROVE"}')
  jq -e --arg id "$content" '.contentId == $id and .reviewStatus == "APPROVED" and .version == 2' <<<"$response" >/dev/null
  [[ $(mn56_sc_content_api "$sc_work/admin.header" POST "contents/$content/review-decisions" 200 \
    "${json[@]}" -H "Idempotency-Key: $key" --data-binary '{"decision":"APPROVE"}' | jq -cS .) == \
    "$(jq -cS . <<<"$response")" ]]
  e2e_wait 'Content approval published' mn56_sc_published content_db outbox_event \
    "partition_key='$content' AND payload::jsonb->>'type'='content.catalog.item-approved.v2'
      AND payload::jsonb->'data'->'version'='2'::jsonb"
  filter=".type == \"content.catalog.item-approved.v2\" and .data.version == 2 and .data.contentId == \"$content\" and .data.reviewedBy.id == \"$sc_target\""
  mn56_sc_audit content.catalog.events "$content" "$filter" >/dev/null
  mn56_sc_versions content.catalog.events "$content" contentId '1 2'
  mn56_sc_content_api "$sc_work/reader.header" GET "contents/$content" 200 |
    jq -e --arg id "$content" --arg title "$title" '
      .contentId == $id and .title == $title and .reviewStatus == "APPROVED" and .version == 2' >/dev/null
  mn56_sc_content_api "$sc_work/reader.header" GET contents 200 "${search[@]}" |
    jq -e --arg id "$content" --arg title "$title" '
      any(.items[]; .contentId == $id and .title == $title and .reviewStatus == "APPROVED")' >/dev/null
  echo 'PASS Content: real Auth ADMIN+MFA approval, idempotent API retry, Kafka approval event, public search and detail read'
  mn56_sc_reviews "$content"
}

mn56_social_content_e2e() {
  local sc_work="$work/social-content" sc_mode sc_email sc_target sc_schema_modules
  local sc_uuid7='^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
  local sc_bff="http://localhost:${MN56_PORT_18085:?missing guarded BFF port}"
  local -a sc_bff_curl=(curl "${curl_args[@]}" --resolve "localhost:$MN56_PORT_18085:127.0.0.1")
  [[ $account =~ $sc_uuid7 && -r $state/social-content-mode && -n ${MN56_PORT_18088:-} ]]
  sc_mode=$(<"$state/social-content-mode")
  [[ $sc_mode == user || $sc_mode == admin ]]
  mkdir -m 700 -- "$sc_work"
  mn56_sc_schema_install "$sc_work/schema"
  sc_schema_modules=$sc_work/schema/node_modules

  sc_email="mn56-social-e2e-$(openssl rand -hex 8)@example.test"
  openssl rand -hex 24 | tr -d '\n' >"$sc_work/target.password"
  e2e_auth_post accounts 202 < <(jq -cn --arg email "$sc_email" --rawfile password "$sc_work/target.password" \
    '{email:$email,password:$password}')
  sc_target=$(e2e_sql auth_db -c "SELECT id FROM account WHERE email='$sc_email' AND activated_at IS NULL")
  [[ $sc_target =~ $sc_uuid7 ]]
  e2e_wait 'Mailpit verification for the second Social/Content account' e2e_mail_token "$sc_email" >"$sc_work/mail-token"
  e2e_auth_post email-verifications 204 < <(jq -Rn 'input | {token:.}' <"$sc_work/mail-token")
  mn56_sc_profile_duplicate
  mn56_sc_bff_login
  mn56_sc_relationships
  mn56_sc_content

  # Source contracts expose producers only for these output topics. The audit
  # above is independent of the Social profile group, which is a real subscriber.
  echo 'INFO social.relationship.events and content.catalog.events: Kafka audit consumption (no downstream product subscriber)'
}

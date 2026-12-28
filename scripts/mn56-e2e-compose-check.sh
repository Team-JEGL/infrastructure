#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets run in child shells on purpose.
# Offline regression checks for the MN56 E2E runner's Compose model. Needs the
# docker compose CLI for "compose config" only: no daemon, no containers.
#
# The Kafka recovery case (backend-smoke-e2e.sh) restarts Kafka with
# resource-stack.sh start, i.e. "compose up -d --no-deps kafka" on the
# runner's compose array. Whatever that array renders is what Kafka is
# recreated with, so the rendered model must keep the Test Guard owner labels
# and memswap_limit that mn56-stack.sh start gave it.
set -euo pipefail
# Fixtures must not inherit the caller's direct assignments or offset.
for inherited in "${!MN56_PORT_@}"; do unset "$inherited"; done
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MN56_TEST_OFFLINE=1 MN56_TEST_LOCK="$work/test.lock" MN56_TEST_CONFIG="$work/none.env" XDG_CONFIG_HOME="$work"
unset DOCKER_CONTEXT COMPOSE_ENV_FILES COMPOSE_PROFILES
# shellcheck source=scripts/resource-stack.sh
source scripts/resource-stack.sh
# shellcheck source=scripts/mn56-e2e-compose.sh
source scripts/mn56-e2e-compose.sh
failures=0
check() {
  local name=$1
  shift
  if "$@"; then printf 'PASS %s\n' "$name"; else printf 'FAIL %s\n' "$name"; failures=$((failures + 1)); fi
}
jqe() { jq -e "$@" >/dev/null; }

reject_reserved() (
  local rc=0
  if [[ -n ${2:-} ]]; then export "${2?}"; fi
  mn56_ports "$1" 2>/dev/null || rc=$?
  [[ $rc == 2 ]]
)
check 'direct tunnel port rejected' reject_reserved 0 MN56_PORT_18080=8080
check 'direct BFF port rejected' reject_reserved 0 MN56_PORT_18087=29081
for base in 18025 18080 18081 18082 18083 18084 18085 18086 18087 18088 18333 18443; do
  check "offset collision rejected for $base" reject_reserved "$((29081 - base))"
done
check 'highest valid offset' bash -c 'source scripts/resource-stack.sh && mn56_ports 47092 && [[ $MN56_PORT_18443 == 65535 ]]'

# Labels and limits every recreated Kafka must carry (guard_override_json).
guard_labels='["jegl.boot","jegl.created","jegl.mode","jegl.owner.pid","jegl.owner.pidstart","jegl.owner.run","jegl.state","jegl.test","jegl.ttl"]'
kafka_guarded() { # CONFIG_JSON STATE
  jq -e --argjson want "$guard_labels" --arg state "$2" '.services.kafka as $k
    | ($k.labels | keys | map(select(startswith("jegl."))) | sort) == $want
    and $k.labels["jegl.test"] == "true" and $k.labels["jegl.state"] == $state
    and $k.labels["jegl.owner.run"] == "check-run"
    and ($k.mem_limit | tonumber) > 0
    and ($k.memswap_limit | tonumber) == ($k.mem_limit | tonumber) + 64 * 1048576' <<<"$1" >/dev/null
}

# variant NAME [social-content-mode] [interface]
variant() {
  local name=$1 mode=${2:-} interface=${3:-} state rc config
  state=$work/$name
  mkdir -m 700 "$state" "$state/data"
  echo abcdefghijklmnopqrstuv >"$state/kafka-id"
  [[ -z $mode ]] || echo "$mode" >"$state/social-content-mode"
  [[ -z $interface ]] || mkdir "$state/interface"
  local project=mn56-test-11111111-2222-3333-4444-55555555555${#name}
  mn56_ports 0

  # Before start: no Guard override. The runner refuses instead of
  # rendering (and later recreating Kafka from) an unlabelled model.
  rc=0
  mn56_e2e_compose "$state" "$project" 0 2>/dev/null || rc=$?
  check "[$name] runner refuses a state without jegl-guard.yaml (rc $rc)" test "$rc" = 2
  # The array built so far is the model mn56-stack.sh start hands to
  # guard_begin, and the one the runner used before this fix (#18-#21):
  # Kafka rendered from it has no owner labels and no memswap_limit.
  config=$("${compose[@]}" config --format json kafka)
  check "[$name] the unguarded model is detected (Kafka without jegl.* or memswap_limit)" \
    jqe '.services.kafka | (.labels // {} | has("jegl.test") | not) and .memswap_limit == null' <<<"$config"
  # Write the override the same way guard_begin does.
  "${compose[@]}" config --format json |
    MN56_TEST_SWAP_MIB=64 guard_override_json check-run 4242 77 2026-12-12T00:00:00Z 7200 long "$state" boot-1 \
    >"$state/jegl-guard.yaml"

  mn56_e2e_compose "$state" "$project" 0
  check "[$name] Guard override is the last compose file" test "${compose[-1]}" = "$state/jegl-guard.yaml"
  config=$("${compose[@]}" config --format json)
  check "[$name] no host networking or reserved ports" jqe '
    all(.services[]; .network_mode != "host" and
      all(.ports[]?; .host_ip == "127.0.0.1" and
        (.published | tonumber | . > 0 and . != 8080 and . != 29081)))' <<<"$config"
  check "[$name] Kafka keeps the jegl.* owner labels after start kafka" kafka_guarded "$config" "$state"
  check "[$name] every service is labelled and swap-limited" jqe '
    all(.services[]; .labels["jegl.test"] == "true" and (.memswap_limit | tonumber) == (.mem_limit | tonumber) + 64 * 1048576)' \
    <<<"$config"
  if [[ -n $mode ]]; then
    check "[$name] Social and Content are in the guarded model" jqe \
      '.services["social-service"].labels["jegl.test"] == "true" and .services["content-service"].labels["jegl.test"] == "true"' <<<"$config"
  fi
  if [[ -n $interface ]]; then
    check "[$name] integration-interface is in the guarded model" jqe \
      '.services["integration-interface"].labels["jegl.test"] == "true"' <<<"$config"
  fi
  # The model "start kafka" renders for the single service it recreates.
  config=$("${compose[@]}" config --format json kafka)
  check "[$name] compose config kafka (the restart's model) is guarded" kafka_guarded "$config" "$state"
}

if ! docker compose version >/dev/null 2>&1; then
  echo 'docker compose CLI is required for these checks.' >&2
  exit 2
fi
variant core
variant social user
variant iface '' interface
variant social-iface admin interface

# The runner and the recovery step use this model, not a private array.
check 'mn56-auth-e2e.sh builds compose only through mn56_e2e_compose' bash -c \
  'grep -q "^mn56_e2e_compose " scripts/mn56-auth-e2e.sh && ! grep -qE "^ *compose(\\+)?=\\(" scripts/mn56-auth-e2e.sh'
# The literal line of resource-stack.sh start.
restart_line='timeout 45 "${compose[@]}" up -d --no-deps "$service"'
check 'Kafka recovery restarts through the shared start helper' bash -c \
  'grep -qx "  start kafka" scripts/backend-smoke-e2e.sh && grep -qF -- "$1" scripts/resource-stack.sh' _ "$restart_line"

# Profile edits need user.profile:write both in Auth's web-bff user scopes and in
# the scopes the BFF requests. No service client or other fixture mode gets it.
mkdir "$work/jars"
for service in "${apps[@]}" social-service content-service; do : >"$work/jars/$service.jar"; done
fixtures() { # NAME MODE [SOCIAL_CONTENT_MODE]
  local dir=$work/fixtures-$1 log=$work/fixtures-$1.log
  mkdir -m 700 "$dir"
  if timeout 90 bash scripts/resource-fixtures.sh "$work/jars" "$dir" "$2" >"$log" 2>&1 &&
    { [[ -z ${3:-} ]] || timeout 30 bash scripts/mn56-social-content-fixtures.sh "$work/jars" "$dir" "$3" >>"$log" 2>&1; }; then
    return
  fi
  tail -n 20 "$log" >&2
  return 1
}
scopes() { # NAME SERVICE KEY
  local line
  line=$(grep -F -- "$3=" "$work/fixtures-$1/$2/application.properties") || return
  tr ',' '\n' <<<"${line#*=}" | sort
}
# Viewing records exist only in the Social/Content overlay.
activity_scopes() { [[ $(grep '^activity\.' <<<"$1") == $'activity.record:read\nactivity.record:write' ]]; }
activity_lines() { # NAME: every setting that mentions activity, without the file name
  grep -rhE '(^|[^a-z])activity|svc-activity' "$work/fixtures-$1" --include=application.properties
}
service_client() { # NAME: the svc-activity client holds one service scope, no user scope and no redirect
  local client
  client=$(grep -F 'auth.oauth.clients[3].' "$work/fixtures-$1/auth-service/application.properties" | sort)
  [[ $client == 'auth.oauth.clients[3].id=svc-activity
auth.oauth.clients[3].jwks-uri=http://oauth-client-jwks/activity.json
auth.oauth.clients[3].service-scopes=social.relationship.internal:read' ]]
}
profile_scopes() { [[ $(grep '^user\.' <<<"$1") == $'user.profile:read\nuser.profile:write' ]]; }
declare -A fixture_pids=()
for name in core user admin; do
  fixtures "$name" mn56 "${name/core/}" &
  fixture_pids[$name]=$!
done
for name in smoke measurement; do
  fixtures "$name" "$name" &
  fixture_pids[$name]=$!
done
for name in core user admin; do
  check "[$name] MN56 fixtures generated" wait "${fixture_pids[$name]}"
  auth_scopes=$(scopes "$name" auth-service 'auth.oauth.clients[0].user-scopes') || auth_scopes=
  bff_scopes=$(scopes "$name" web-bff bff.scopes) || bff_scopes=
  check "[$name] Auth grants web-bff profile read and write only" profile_scopes "$auth_scopes"
  check "[$name] BFF requests profile read and write only" profile_scopes "$bff_scopes"
  check "[$name] every BFF scope is registered in Auth" test -z "$(comm -23 <(echo "$bff_scopes") <(echo "$auth_scopes"))"
  check "[$name] no other setting carries a profile scope" bash -c \
    '[[ $(grep -rhF user.profile: "$1" --include=application.properties | wc -l) == 2 ]]' _ "$work/fixtures-$name"
done
for name in smoke measurement; do
  check "[$name] fixtures generated" wait "${fixture_pids[$name]}"
  check "[$name] fixtures carry no profile scope" bash -c \
    '! grep -rqF user.profile: "$1" --include=application.properties' _ "$work/fixtures-$name"
done
for name in user admin; do
  check "[$name] Auth grants web-bff viewing record read and write only" activity_scopes \
    "$(scopes "$name" auth-service 'auth.oauth.clients[0].user-scopes')"
  check "[$name] BFF requests viewing record read and write only" activity_scopes "$(scopes "$name" web-bff bff.scopes)"
  check "[$name] svc-activity has only the internal relationship scope" service_client "$name"
  # Auth user scopes, BFF scopes, and the id and JWKS lines of svc-activity.
  check "[$name] no other setting mentions activity" test "$(activity_lines "$name" | grep -cv '^#')" == 4
done
for name in core smoke measurement; do
  check "[$name] fixtures carry no activity permission" test -z "$(activity_lines "$name")"
done

if (( failures > 0 )); then printf '%s check(s) failed.\n' "$failures"; exit 1; fi
echo 'All MN56 E2E compose checks passed.'

#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
shellcheck scripts/launch-{data-check,redis-acl}.sh config/launch/init.sh
dir=$(mktemp -d)
export LAUNCH_SECRET_DIR="$dir"
compose=(docker compose -p "launch-$(cat /proc/sys/kernel/random/uuid)" -f compose.launch-data.yaml)
cleanup() {
  timeout 60 "${compose[@]}" down -v
  rm -rf -- "$dir"
}
trap cleanup EXIT
trap 'echo "Launch data check failed at line $LINENO" >&2' ERR
for service in postgres auth user notification web-bff; do
  openssl rand -hex 32 >"$dir/$service.password"
done
acl="$dir/redis.acl"
bash scripts/launch-redis-acl.sh "$acl" <"$dir/web-bff.password"
cp "$acl" "$dir/previous"
if bash scripts/launch-redis-acl.sh "$acl" </dev/null 2>"$dir/error"; then exit 1; fi
grep -q 'Empty web-bff password' "$dir/error"
cmp "$dir/previous" "$acl"
: >"$acl"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=test-ca \
  -keyout "$dir/ca.key" -out "$dir/ca.crt" 2>/dev/null
for host in postgres redis; do
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$host" \
    -keyout "$dir/$host.key" -out "$dir/$host.csr" 2>/dev/null
  openssl x509 -req -in "$dir/$host.csr" -CA "$dir/ca.crt" -CAkey "$dir/ca.key" \
    -days 1 -extfile <(echo "subjectAltName=DNS:$host") -out "$dir/$host.crt"
done
chmod 444 "$dir"/*.{password,crt,acl} "$dir/redis.key"
timeout 20 "${compose[@]}" config --format json | jq -e '
  .networks["launch-data"].internal and all(.services[]; (.ports // []) == [])'
up() {
  timeout 150 "${compose[@]}" up -d --wait --wait-timeout 100
}
pg() {
  local login="${1}_service"
  if [[ $1 == postgres ]]; then login=postgres; fi
  # shellcheck disable=SC2016
  timeout 15 "${compose[@]}" exec -T postgres bash -ec '
    read -r PGPASSWORD
    export PGPASSWORD PGSSLROOTCERT=/run/secrets/ca.crt PGSSLMODE=$4
    exec psql -XAtq -v ON_ERROR_STOP=1 -h "$5" -U "$1" -d "$2" -c "$3"
  ' _ "$login" "$2" "$3" "${4:-verify-full}" "${5:-postgres}" <"$dir/${6:-$1}.password"
}
redis() {
  # shellcheck disable=SC2016
  timeout 15 "${compose[@]}" exec -T redis sh -ec '
    read -r REDISCLI_AUTH
    export REDISCLI_AUTH
    exec redis-cli -h redis --tls --cacert /run/secrets/ca.crt --user web-bff --raw "$@"
  ' _ "$@" <"$dir/web-bff.password"
}
if error=$(timeout 90 "${compose[@]}" run --rm --no-deps redis 2>&1); then exit 1; fi
[[ $error == *'Missing default user denial'* ]]
mv "$dir/previous" "$acl"
chmod 444 "$acl"
up
if error=$(pg postgres postgres 'SELECT 1' 2>&1); then exit 1; fi
[[ $error == *'pg_hba.conf rejects connection'* && $error == *'user "postgres"'* ]]
if error=$(pg auth auth_db 'SELECT 1' verify-full postgres user 2>&1); then exit 1; fi
[[ $error == *'password authentication failed for user "auth_service"'* ]]

# Re-run the real initializer against the existing role. Never print captured logs.
if timeout 20 "${compose[@]}" exec -T -u postgres postgres \
  bash /docker-entrypoint-initdb.d/10-launch.sh >"$dir/client.log" 2>&1; then exit 1; fi
grep -Fq 'role "auth_service" already exists' "$dir/client.log"
timeout 20 "${compose[@]}" logs --no-color postgres >"$dir/server.log" 2>&1
grep -Fq 'role "auth_service" already exists' "$dir/server.log"
if grep -Fq -f "$dir/auth.password" "$dir/client.log" "$dir/server.log"; then
  echo 'Role creation exposed a password' >&2
  exit 1
else
  [[ $? == 1 ]]
fi
echo 'PostgreSQL authentication and duplicate role log checks passed'
for role in auth user notification; do
  pg "$role" "${role}_db" 'CREATE TABLE probe(id int); INSERT INTO probe VALUES (42)'
  for db in auth user notification; do
    [[ $role != "$db" ]] || continue
    if error=$(pg "$role" "${db}_db" 'SELECT 1' 2>&1); then exit 1; fi
    [[ $error == *'permission denied for database'* ]]
  done
done
if error=$(pg auth auth_db 'SELECT 1' disable 2>&1); then exit 1; fi
[[ $error == *'pg_hba.conf rejects connection'* ]]
if error=$(pg auth auth_db 'SELECT 1' verify-full 127.0.0.1 2>&1); then exit 1; fi
[[ $error == *'does not match host name'* ]]
if error=$(timeout 10 "${compose[@]}" exec -T redis redis-cli -h redis ping 2>&1); then exit 1; fi
[[ $error == *'reset by peer'* || $error == *'closed the connection'* ]]
[[ $(redis EVAL "
  local expiry = redis.call('TIME')[1] * 1000 + 60000
  redis.call('PEXPIREAT', KEYS[1], expiry)
  redis.call('HSET', KEYS[1], 'v', '1')
  redis.call('PEXPIREAT', KEYS[1], expiry)
  redis.call('RENAME', KEYS[1], KEYS[2])
  assert(redis.call('EXISTS', KEYS[2]) == 1 and redis.call('PTTL', KEYS[2]) > 0)
  assert(redis.call('HEXISTS', KEYS[2], 'v') == 1 and redis.call('HGET', KEYS[2], 'v') == '1')
  assert(#redis.call('HGETALL', KEYS[2]) == 2)
  return redis.call('HDEL', KEYS[2], 'v')
" 2 spring:session:sessions:a spring:session:sessions:b) == 1 ]]
[[ $(redis EVAL "
  redis.call('SET', KEYS[1], 'owner', 'NX', 'PX', 60000)
  assert(redis.call('GET', KEYS[1]) == 'owner')
  redis.call('PEXPIRE', KEYS[1], 30000)
  return redis.call('DEL', KEYS[1])
" 1 web-bff:profile-lock:probe) == 1 ]]
[[ $(redis EVAL "
  redis.call('SET', KEYS[1], 'revoked', 'PX', 60000)
  return redis.call('MGET', KEYS[1])[1]
" 1 'web-bff:logout:{test}:probe') == revoked ]]
[[ $(redis EVAL "
  redis.call('SET', KEYS[1], 'ok')
  return redis.call('GET', KEYS[1])
" 1 bff:registration:probe) == ok ]]
[[ $(redis EVAL "
  assert(redis.call('TYPE', KEYS[1]).ok == 'none')
  redis.call('INCR', KEYS[1])
  return redis.call('PEXPIRE', KEYS[1], 60000)
" 1 'bff:{registration-limit}:probe') == 1 ]]
[[ $(redis KEYS '*' 2>&1) == *NOPERM* ]]
[[ $(redis CONFIG GET appendonly 2>&1) == *NOPERM* ]]
[[ $(redis FLUSHALL 2>&1) == *NOPERM* ]]
echo 'Redis Lua and administrative command checks passed'
[[ $(redis GET auth:probe 2>&1) == *NOPERM* ]]
[[ $(redis SET auth:probe bad 2>&1) == *NOPERM* ]]
timeout 60 "${compose[@]}" down
up
for role in auth user notification; do
  [[ $(pg "$role" "${role}_db" 'SELECT id FROM probe') == 42 ]]
done
[[ $(redis GET bff:registration:probe) == ok ]]
echo 'Launch data TLS, isolation and persistence passed'

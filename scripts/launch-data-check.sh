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
for service in postgres auth user notification web-bff; do
  openssl rand -hex 32 >"$dir/$service.password"
done
bash scripts/launch-redis-acl.sh <"$dir/web-bff.password" >"$dir/redis.acl"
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
  # shellcheck disable=SC2016
  timeout 15 "${compose[@]}" exec -T postgres bash -ec '
    read -r PGPASSWORD
    export PGPASSWORD PGSSLROOTCERT=/run/secrets/ca.crt PGSSLMODE=$4
    exec psql -XAtq -v ON_ERROR_STOP=1 -h "$5" -U "${1}_service" -d "$2" -c "$3"
  ' _ "$1" "$2" "$3" "${4:-verify-full}" "${5:-postgres}" <"$dir/$1.password"
}
redis() {
  # shellcheck disable=SC2016
  timeout 15 "${compose[@]}" exec -T redis sh -ec '
    read -r REDISCLI_AUTH
    export REDISCLI_AUTH
    exec redis-cli -h redis --tls --cacert /run/secrets/ca.crt --user web-bff --raw "$@"
  ' _ "$@" <"$dir/web-bff.password"
}
up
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
[[ $(redis SET bff:registration:probe ok) == OK ]]
[[ $(redis GET auth:probe 2>&1) == *NOPERM* ]]
[[ $(redis SET auth:probe bad 2>&1) == *NOPERM* ]]
timeout 60 "${compose[@]}" down
up
for role in auth user notification; do
  [[ $(pg "$role" "${role}_db" 'SELECT id FROM probe') == 42 ]]
done
[[ $(redis GET bff:registration:probe) == ok ]]
echo 'Launch data TLS, isolation and persistence passed'

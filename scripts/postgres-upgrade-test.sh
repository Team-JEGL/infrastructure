#!/usr/bin/env bash
set -euo pipefail
umask 077

source_image=postgres:18.7@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328
target_image=postgres:19.0@sha256:4ea94de574c17f0372722806c949757050fbb1cd7648410fe45d6bba275cc00e
work=$(mktemp -d)
cd "$work"
export DOCKER_CONFIG="$work"
containers=()
cleanup() {
  local status=$? id
  for id in "${containers[@]}"; do
    timeout 30 docker rm -fv "$id" >/dev/null || status=1
  done
  rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

start() {
  local id
  id=$(timeout 180 docker create --network none --name "pg-${work##*/}-${#containers[@]}" \
    -e POSTGRES_HOST_AUTH_METHOD=trust "$1")
  containers+=("$id")
  docker start "$id" >/dev/null
}

run() { docker exec -i -u postgres "$@"; }
sql() { run "$1" psql -XqAt -v ON_ERROR_STOP=1 -U "$2" -d "$3" "${@:4}"; }
ready() {
  local version i
  for ((i=0; i<60; i++)); do
    # The entrypoint's temporary init server also accepts socket connections.
    if run "$1" grep -qx postgres /proc/1/comm 2>/dev/null &&
       version=$(sql "$1" postgres postgres -c 'SHOW server_version_num'); then
      [[ $version == "$2" ]] || { echo "Unexpected version $version" >&2; exit 1; }
      return
    fi
    sleep 1
  done
  echo "Startup failed for $2" >&2
  exit 1
}

verify() {
  local id=$1
  sql "$id" postgres fixture <<'SQL' >actual
SELECT rolname, rolcanlogin, rolsuper FROM pg_roles
 WHERE rolname IN ('app_owner','app_reader','app_login') ORDER BY 1;
SELECT pg_get_userbyid(datdba), has_database_privilege('app_login',oid,'CONNECT'),
       has_database_privilege('app_login',oid,'CREATE')
 FROM pg_database WHERE datname='fixture';
SELECT nspowner::regrole, has_schema_privilege('app_login',oid,'USAGE'),
       has_schema_privilege('app_login',oid,'CREATE')
 FROM pg_namespace WHERE nspname='app';
SELECT relowner::regrole, has_table_privilege('app_login',oid,'SELECT'),
       has_table_privilege('app_login',oid,'INSERT,UPDATE,DELETE,TRUNCATE')
 FROM pg_class WHERE oid='app.items'::regclass;
SELECT pg_has_role('app_login','app_reader','MEMBER');
SQL
  sql "$id" app_login fixture -c 'SELECT * FROM app.items ORDER BY id' >>actual
  diff -u expected actual
  echo "Verified fixture on ${id:0:12}"
}

cat >expected <<'DATA'
app_login|t|f
app_owner|f|f
app_reader|f|f
app_owner|t|f
app_owner|t|f
app_owner|t|f
t
1|한글
2|sample
DATA

start "$source_image"
old=${containers[0]}
ready "$old" 180007
sql "$old" postgres postgres <<'SQL'
CREATE ROLE app_owner;
CREATE ROLE app_reader;
CREATE ROLE app_login LOGIN;
GRANT app_reader TO app_login;
CREATE DATABASE fixture OWNER app_owner;
REVOKE ALL ON DATABASE fixture FROM PUBLIC;
GRANT CONNECT ON DATABASE fixture TO app_reader;
\connect fixture
SET ROLE app_owner;
CREATE SCHEMA app;
CREATE TABLE app.items (id integer PRIMARY KEY, label text NOT NULL);
INSERT INTO app.items VALUES (2,'sample'), (1,'한글');
GRANT USAGE ON SCHEMA app TO app_reader;
GRANT SELECT ON app.items TO app_reader;
SQL
verify "$old"
run "$old" pg_dumpall -U postgres --roles-only --no-role-passwords >roles.sql
run "$old" pg_dump -U postgres -Fc fixture >fixture.dump
sha256sum roles.sql fixture.dump >SHA256SUMS
docker stop "$old" >/dev/null

# Keep the original bootstrap grantor for role membership restoration.
start "$target_image"
new=${containers[1]}
ready "$new" 190000
sha256sum -c SHA256SUMS
grep -Fxq "CREATE ROLE postgres;" roles.sql
sed '/^CREATE ROLE postgres;$/d' roles.sql | sql "$new" postgres postgres
run "$new" pg_restore -U postgres --exit-on-error --create -d postgres <fixture.dump
verify "$new"

docker stop "$new" >/dev/null
docker start "$old" >/dev/null
ready "$old" 180007
verify "$old"
sql "$old" postgres fixture -c "SET ROLE app_owner; INSERT INTO app.items VALUES (3,'resumed')"
echo 'PostgreSQL 18.7 -> 19.0 restore and 18.7 rollback passed.'

#!/usr/bin/env bash
set -euo pipefail

for service in auth user reward challenge badge notification; do
  password=$(cat "/run/secrets/$service.password")
  if [[ -z $password || $password == *$'\n'* || $password == *$'\r'* ]]; then
    echo "Expected a non-empty single-line password for $service" >&2
    exit 1
  fi
  unset password
done

psql -X -v ON_ERROR_STOP=1 --username postgres --dbname postgres <<'SQL'
REVOKE CONNECT ON DATABASE postgres, template0, template1 FROM PUBLIC;
SQL

for service in auth user reward challenge badge notification; do
  PLATFORM_SERVICE_PASSWORD=$(cat "/run/secrets/$service.password") \
    psql -X -v ON_ERROR_STOP=1 --username postgres --dbname postgres \
      -v role="${service}_service" -v db="${service}_db" <<'SQL'
\getenv password PLATFORM_SERVICE_PASSWORD
CREATE ROLE :"role" LOGIN PASSWORD :'password';
CREATE DATABASE :"db";
REVOKE CONNECT ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT ON DATABASE :"db" TO :"role";
\connect :db
GRANT USAGE, CREATE ON SCHEMA public TO :"role";
SQL
done

touch "$PGDATA/.platform-initialized"

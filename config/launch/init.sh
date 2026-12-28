#!/usr/bin/env bash
set -euo pipefail

for service in auth user notification; do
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

for service in auth user notification; do
  psql -X -v ON_ERROR_STOP=1 -v VERBOSITY=terse --username postgres --dbname postgres \
    -v secret="/run/secrets/$service.password" -v role="${service}_service" -v db="${service}_db" <<'SQL'
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET log_min_duration_statement = -1;
SELECT rtrim(pg_read_file(:'secret'), E'\n') AS password \gset
CREATE ROLE :"role" LOGIN PASSWORD :'password';
\unset password
CREATE DATABASE :"db";
REVOKE CONNECT ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT ON DATABASE :"db" TO :"role";
\connect :db
GRANT USAGE, CREATE ON SCHEMA public TO :"role";
SQL
done

touch "$PGDATA/.launch-initialized"

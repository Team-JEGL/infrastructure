#!/usr/bin/env bash
set -euo pipefail

if (( $# == 0 )); then
  echo "Usage: $0 PROVISION_SECRET_DIRECTORY [docker compose options...]" >&2
  exit 2
fi

secret_dir=$1
shift
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
mapfile -t services <"$script_dir/../config/postgres/provision-databases.txt"
(("${#services[@]}" > 0)) || { echo "Empty provisioning declaration" >&2; exit 1; }
declare -A encoded_passwords=()

# Finish loading every password before opening an administrative connection.
for service in "${services[@]}"; do
  if [[ ! $service =~ ^[a-z][a-z0-9_]{0,54}$ ]]; then
    echo "Invalid service name in provisioning declaration" >&2
    exit 1
  fi
  case $service in
    auth|user|reward|challenge|badge|notification)
      echo "Legacy service is outside the provisioning declaration: $service" >&2
      exit 1
      ;;
  esac
  if [[ -v encoded_passwords[$service] ]]; then
    echo "Duplicate service in provisioning declaration: $service" >&2
    exit 1
  fi
  file="$secret_dir/$service.password"
  if [[ ! -f $file || ! -r $file ]]; then
    echo "Missing or unreadable password file: $file" >&2
    exit 1
  fi
  # A successful read here means that a NUL delimiter was found.
  if IFS= read -r -d '' password <"$file"; then
    echo "Unexpected NUL byte in password file: $file" >&2
    exit 1
  fi
  password=${password%$'\n'}
  if [[ -z $password || $password == *$'\r'* || $password == *$'\n'* ]] ||
     ! printf '%s' "$password" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
    echo "Expected a non-empty single-line UTF-8 password: $file" >&2
    exit 1
  fi
  encoded_passwords[$service]=$(printf '%s' "$password" | od -An -v -tx1 | tr -d ' \n')
  unset password
done

provision_sql() {
  cat <<'SQL'
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET log_min_duration_statement = -1;
SET log_min_duration_sample = -1;
SET log_transaction_sample_rate = 0;
SELECT pg_advisory_lock(732782, 1);
SQL
  local service
  for service in "${services[@]}"; do
    cat <<SQL
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', '${service}_service',
              convert_from(decode('${encoded_passwords[$service]}', 'hex'), 'UTF8'))
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${service}_service')
\gexec
SELECT 'CREATE DATABASE "${service}_db" TEMPLATE template0 ALLOW_CONNECTIONS false'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${service}_db')
\gexec
BEGIN;
REVOKE CONNECT ON DATABASE "${service}_db" FROM PUBLIC;
GRANT CONNECT ON DATABASE "${service}_db" TO "${service}_service";
ALTER DATABASE "${service}_db" ALLOW_CONNECTIONS true;
COMMIT;
SQL
  done
  for service in "${services[@]}"; do
    cat <<SQL
\connect ${service}_db
BEGIN;
SELECT pg_advisory_xact_lock(732782, 1);
GRANT USAGE, CREATE ON SCHEMA public TO "${service}_service";
COMMIT;
SQL
  done
}

# Secrets travel via stdin. Existing role passwords are never rotated by a rerun.
provision_sql | timeout 180 docker compose "$@" exec -T --user postgres postgres \
  psql -X -q -v ON_ERROR_STOP=1 -v VERBOSITY=terse --username postgres --dbname postgres >/dev/null
echo 'PostgreSQL provisioning complete.'

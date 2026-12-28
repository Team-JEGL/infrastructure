#!/usr/bin/env bash
# shellcheck shell=bash
# Shared PostgreSQL database inventory loaded from legacy init services and
# config/postgres/provision-databases.txt.

POSTGRES_LEGACY_SERVICES=(auth user reward challenge badge notification)
# shellcheck disable=SC2034
POSTGRES_LEGACY_DATABASES=("${POSTGRES_LEGACY_SERVICES[@]/%/_db}")
# shellcheck disable=SC2034
POSTGRES_PROVISION_SERVICES=()
# shellcheck disable=SC2034
POSTGRES_PROVISION_DATABASES=()
# shellcheck disable=SC2034
POSTGRES_DATABASES=()

postgres_load_provision_services_from() {
  local declaration=$1 service

  if [[ ! -f $declaration || ! -r $declaration ]]; then
    echo "Missing or unreadable provisioning declaration: $declaration" >&2
    return 1
  fi

  local -a services=()
  mapfile -t services <"$declaration"
  if (( ${#services[@]} == 0 )); then
    echo "Empty provisioning declaration" >&2
    return 1
  fi

  local -A legacy_service_set=()
  for service in "${POSTGRES_LEGACY_SERVICES[@]}"; do
    legacy_service_set[$service]=1
  done

  local -A seen_services=()
  for service in "${services[@]}"; do
    if [[ ! $service =~ ^[a-z][a-z0-9_]{0,54}$ ]]; then
      echo "Invalid service name in provisioning declaration" >&2
      return 1
    fi
    if [[ -v legacy_service_set[$service] ]]; then
      echo "Legacy service is outside the provisioning declaration: $service" >&2
      return 1
    fi
    if [[ -v seen_services[$service] ]]; then
      echo "Duplicate service in provisioning declaration: $service" >&2
      return 1
    fi
    seen_services[$service]=1
  done

  # shellcheck disable=SC2034
  POSTGRES_PROVISION_SERVICES=("${services[@]}")
  # shellcheck disable=SC2034
  POSTGRES_PROVISION_DATABASES=("${services[@]/%/_db}")
}

postgres_load_provision_services() {
  local script_dir
  script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  postgres_load_provision_services_from "$script_dir/../config/postgres/provision-databases.txt"
}

postgres_load_databases_from() {
  postgres_load_provision_services_from "$1" || return 1
  # shellcheck disable=SC2034
  POSTGRES_DATABASES=("${POSTGRES_LEGACY_DATABASES[@]}" "${POSTGRES_PROVISION_DATABASES[@]}")
}

postgres_load_databases() {
  postgres_load_provision_services || return 1
  # shellcheck disable=SC2034
  POSTGRES_DATABASES=("${POSTGRES_LEGACY_DATABASES[@]}" "${POSTGRES_PROVISION_DATABASES[@]}")
}

# Launch backups use a closed inventory, independent of later provisioning.
postgres_load_backup_inventory() {
  if [[ $1 == launch ]]; then
    # shellcheck disable=SC2034
    POSTGRES_DATABASES=(auth_db user_db notification_db)
  else
    postgres_load_databases
  fi
}

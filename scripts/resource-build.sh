#!/usr/bin/env bash
set -euo pipefail

revisions=${2:-"$(dirname "${BASH_SOURCE[0]}")/resource-revisions.tsv"}
out=$(realpath -m "${1:?Supply output directory}")
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

build_boot_jar() {
  local service=$1
  local max_attempts=3
  local attempt=1
  local status=0
  local backoff

  while (( attempt <= max_attempts )); do
    local gradle_args=(--no-daemon --max-workers=2)
    if (( attempt > 1 )); then
      gradle_args+=(--refresh-dependencies)
    fi
    gradle_args+=(bootJar)

    if timeout 300 ./gradlew "${gradle_args[@]}" </dev/null; then
      return 0
    else
      status=$?
    fi

    if (( attempt == max_attempts )); then
      printf 'resource-build: %s bootJar failed after %d/%d attempts (exit %d)\n' \
        "$service" "$attempt" "$max_attempts" "$status" >&2
      return "$status"
    fi

    backoff=$((attempt * 30))
    printf 'resource-build: %s bootJar failed on attempt %d/%d (exit %d); retrying in %ds\n' \
      "$service" "$attempt" "$max_attempts" "$status" "$backoff" >&2
    sleep "$backoff"
    attempt=$((attempt + 1))
  done
}

# Further columns, such as the release pins in launch-revisions.tsv, do not concern a source build.
while read -r service revision _; do
  [[ "$service" =~ ^[a-z-]+$ && "$revision" =~ ^[a-f0-9]{40}$ ]]
  source_dir="$work/$service"
  git init -q "$source_dir"
  timeout 90 git -C "$source_dir" fetch --depth=1 "https://github.com/Team-JEGL/$service.git" "$revision"
  git -C "$source_dir" checkout --detach FETCH_HEAD
  (
    cd "$source_dir"
    build_boot_jar "$service"
    jars=(build/libs/*.jar)
    [[ ${#jars[@]} -eq 1 && -f "${jars[0]}" ]]
    cp "${jars[0]}" "$out/$service.jar"
  )
done < "$revisions"

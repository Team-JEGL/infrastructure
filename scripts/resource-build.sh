#!/usr/bin/env bash
set -euo pipefail

revisions=${2:-"$(dirname "${BASH_SOURCE[0]}")/resource-revisions.tsv"}
out=$(realpath -m "${1:?Supply output directory}")
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

while read -r service revision; do
  [[ "$service" =~ ^[a-z-]+$ && "$revision" =~ ^[a-f0-9]{40}$ ]]
  source_dir="$work/$service"
  git init -q "$source_dir"
  timeout 90 git -C "$source_dir" fetch --depth=1 "https://github.com/Team-JEGL/$service.git" "$revision"
  git -C "$source_dir" checkout --detach FETCH_HEAD
  (
    cd "$source_dir"
    timeout 300 ./gradlew --no-daemon --max-workers=2 bootJar
    jars=(build/libs/*.jar)
    [[ ${#jars[@]} -eq 1 && -f "${jars[0]}" ]]
    cp "${jars[0]}" "$out/$service.jar"
  )
done < "$revisions"

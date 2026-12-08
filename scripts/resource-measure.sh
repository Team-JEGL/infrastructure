#!/usr/bin/env bash
set -euo pipefail

jars=$(realpath "${1:?Supply bootJar directory}")
out=$(realpath -m "${2:?Supply report directory}")
[[ $(uname -sm) == 'Linux x86_64' && -f /sys/fs/cgroup/cgroup.controllers ]]
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/resource-stack.sh
source scripts/resource-stack.sh
stack_init ops01a

mkdir -p "$out"
report="$out/results.md"
cat >"$report" <<'REPORT'
# D1 resource measurements

GitHub-hosted Ubuntu 24.04 x86-64 in CI. ARM (OCI) measurement was not run.

Images and jars are loaded before timing. Startup is container StartedAt to
the first successful readiness check. Containers start sequentially.
RSS is cgroup v2 anonymous resident memory (`memory.stat` anon), excluding
file-backed pages such as page cache. Idle follows a 20-second quiet period
with all services running. Post-smoke RSS is sampled after each service's
five sequential requests. This is a single smoke run.

| Service | Budget (MiB) | Startup (s) | Idle RSS (MiB) | Post-smoke RSS (MiB) |
| --- | ---: | ---: | ---: | ---: |
REPORT
cp scripts/resource-revisions.tsv "$out/source-revisions.tsv"

services=("${infra[@]}" "${apps[@]}")
declare -A startup idle
timeout 60 bash scripts/resource-fixtures.sh "$jars" "$RESOURCE_FIXTURES"
config=$(timeout 15 "${compose[@]}" config --format json)
timeout 180 "${compose[@]}" pull

rss() {
  local id=$1 pid cgroup
  pid=$(docker inspect -f '{{.State.Pid}}' "$id")
  (( pid > 0 ))
  cgroup=$(awk -F: '$1 == 0 {print $3}' "/proc/$pid/cgroup")
  [[ $cgroup == /* && $cgroup != / ]]
  awk '$1 == "anon" {printf "%.2f", $2 / 1048576; found=1} END {exit !found}' \
    "/sys/fs/cgroup$cgroup/memory.stat"
}

start_infra
for service in "${apps[@]}"; do start "$service"; done
for service in "${services[@]}"; do
  started=$(date -d "$(timeout 10 docker inspect -f '{{.State.StartedAt}}' "${ids[$service]}")" +%s%3N)
  startup[$service]=$(awk -v ms="${ready_ms[$service]}" -v started="$started" 'BEGIN {printf "%.2f", (ms-started)/1000}')
done

sleep 20
for service in "${services[@]}"; do
  idle[$service]=$(rss "${ids[$service]}")
done
for service in "${services[@]}"; do
  for (( request=0; request<5; request++ )); do smoke "$service" >/dev/null; done
  post=$(rss "${ids[$service]}")
  limit=$(docker inspect -f '{{.HostConfig.Memory}}' "${ids[$service]}")
  expected=$(jq -er --arg service "$service" '.services[$service].mem_limit | tonumber' <<< "$config")
  [[ $limit == "$expected" && $limit -gt 0 ]]
  [[ $(docker inspect -f '{{.State.OOMKilled}}:{{.RestartCount}}' "${ids[$service]}") == false:0 ]]
  printf '| %s | %d | %s | %s | %s |\n' "$service" "$((limit / 1048576))" \
    "${startup[$service]}" "${idle[$service]}" "$post" >>"$report"
done
cat "$report"

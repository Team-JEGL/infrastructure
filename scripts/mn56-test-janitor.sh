#!/usr/bin/env bash
# Finds abandoned integration test environments and, with --apply, removes them.
# Only Compose projects whose every container carries jegl.test=true are
# candidates. A project is abandoned when its owner process is gone, its cezar
# run has finished, failed or stopped, or its TTL has passed. The environment
# whose start or test currently holds the global lock is never touched.
set -euo pipefail

usage() {
  echo 'Usage: bash scripts/mn56-test-janitor.sh [--apply [--volumes] [--repair-core]]'
  echo 'Default is a dry-run report. --apply runs "docker compose -p <project> down" for abandoned'
  echo 'projects, --volumes also removes their volumes, --repair-core restarts a stopped Kafka and'
  echo 'reopens reward_db in live projects that an interrupted E2E run left behind.'
}
apply=false volumes=false repair=false
for option in "$@"; do
  case $option in
    --apply) apply=true ;;
    --volumes) volumes=true ;;
    --repair-core) repair=true ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
if [[ $apply == false && ($volumes == true || $repair == true) ]]; then
  echo '--volumes and --repair-core need --apply.' >&2
  exit 2
fi
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/mn56-test-guard.sh
source scripts/mn56-test-guard.sh
guard_load_config
now=${MN56_TEST_NOW:-$(date +%s)}

# Holding the lock while applying also blocks new starts during cleanup.
lock=$(guard_lock_path)
protected=
exec {lock_fd}>>"$lock"
if flock -n "$lock_fd"; then
  lock_state=free
else
  lock_state=held
  protected=$(sed -n 's/^project=//p' "$lock.owner" 2>/dev/null || true)
  printf 'Lock %s is held by a running test (%s); it is protected.\n' "$lock" "${protected:-owner unknown}"
fi

label() { jq -r --arg key "$1" '.[0].Config.Labels[$key] // empty' <<<"$2"; }

timeout 15 docker ps -a --format '{{.Label "com.docker.compose.project"}}{{"\t"}}{{.Label "jegl.test"}}' |
  sort -u >"${TMPDIR:-/tmp}/mn56-janitor.$$"
trap 'rm -f -- "${TMPDIR:-/tmp}/mn56-janitor.$$"' EXIT
declare -A labelled=() unlabelled=()
while IFS=$'\t' read -r project test; do
  [[ -n $project ]] || continue
  if [[ $test == true ]]; then labelled[$project]=1; else unlabelled[$project]=1; fi
done <"${TMPDIR:-/tmp}/mn56-janitor.$$"

stale=() live=()
printf '%-56s %-8s %-10s %-8s %s\n' PROJECT RUNNING OWNER VERDICT REASONS
for project in "${!labelled[@]}"; do
  if [[ -n ${unlabelled[$project]:-} ]]; then
    printf '%-56s %-8s %-10s %-8s %s\n' "$project" - - skip 'some containers lack jegl.test; not touched'
    continue
  fi
  ids=$(timeout 10 docker ps -aq --filter "label=com.docker.compose.project=$project")
  running=$(timeout 10 docker ps -q --filter "label=com.docker.compose.project=$project" | wc -l)
  # shellcheck disable=SC2086 # one argument per container id
  inspect=$(timeout 20 docker inspect $ids)
  run=$(label jegl.owner.run "$inspect") pid=$(label jegl.owner.pid "$inspect")
  pidstart=$(label jegl.owner.pidstart "$inspect") created=$(label jegl.created "$inspect")
  ttl=$(label jegl.ttl "$inspect")
  reasons=()
  guard_pid_alive "$pid" "$pidstart" || reasons+=("owner pid ${pid:-?} gone")
  [[ $(guard_run_state "$run") == ended ]] && reasons+=("run $run ended")
  created_s=$(date -d "$created" +%s 2>/dev/null || echo 0)
  if [[ $ttl =~ ^[0-9]+$ ]] && (( now > created_s + ttl )); then
    reasons+=("TTL ${ttl}s passed (created $created)")
  fi
  verdict=live
  if [[ $lock_state == held && ( -z $protected || $protected == "$project" ) ]]; then
    verdict=protected
  elif (( ${#reasons[@]} > 0 )); then
    verdict=stale
    stale+=("$project")
  else
    live+=("$project")
  fi
  printf '%-56s %-8s %-10s %-8s %s\n' "$project" "$running/$(wc -w <<<"$ids")" "${run:0:10}" "$verdict" \
    "$(IFS=';'; echo "${reasons[*]:-owner alive, within TTL}")"
done
for project in "${!unlabelled[@]}"; do
  [[ -z ${labelled[$project]:-} ]] || continue
  guard_is_test_project "$project" false || continue
  printf '%-56s %-8s %-10s %-8s %s\n' "$project" - - unmanaged 'no jegl.test label; never touched by the janitor'
done

for project in "${live[@]}"; do
  if [[ $apply == true && $repair == true && $lock_state == free ]]; then
    guard_repair_project "$project"
  else
    guard_repair_project "$project" --dry-run
  fi
done

if [[ $apply == false ]]; then
  printf 'Dry run: %s abandoned project(s). Re-run with --apply to remove them.\n' "${#stale[@]}"
  exit 0
fi
for project in "${stale[@]}"; do
  args=(down --remove-orphans)
  [[ $volumes == true ]] && args+=(--volumes)
  printf 'Removing %s (%s)\n' "$project" "${args[*]}"
  # Run outside the repository so Compose uses only the project's labels.
  (cd / && timeout 180 docker compose -p "$project" "${args[@]}")
done
printf 'Removed %s abandoned project(s).\n' "${#stale[@]}"

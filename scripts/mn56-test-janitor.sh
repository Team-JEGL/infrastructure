#!/usr/bin/env bash
# Finds abandoned integration test environments and old agent scratch
# directories; with --apply, removes them. Only Compose projects whose every
# container carries jegl.test=true are candidates. A project is abandoned when
# its owner process is gone, its cezar run has ended or its TTL has passed.
# Without the global test lock nothing is changed: the run is a report only.
set -euo pipefail
umask 077

usage() {
  echo 'Usage: bash scripts/mn56-test-janitor.sh [--record] [--no-tmp] [--apply [--volumes] [--repair-core]]'
  echo 'Default is a dry-run report. --apply runs "docker compose -p <project> down" for abandoned'
  echo 'projects and deletes old agent scratch directories, --volumes also removes the projects'"'"
  echo 'volumes, --repair-core restarts a stopped Kafka and reopens reward_db in live projects whose'
  echo 'state lock is free. --no-tmp skips scratch directories. --record keeps the report in'
  echo "$HOME/.local/state/mn56-test/janitor-last.log and a summary line in janitor-history.log."
}
apply=false volumes=false repair=false record=false tmp=true
for option in "$@"; do
  case $option in
    --apply) apply=true ;;
    --volumes) volumes=true ;;
    --repair-core) repair=true ;;
    --record) record=true ;;
    --no-tmp) tmp=false ;;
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

# evaluate PROJECT -> "verdict<TAB>running/total<TAB>owner<TAB>state<TAB>reasons".
# verdict: stale (provably abandoned), live, hold (cannot be judged; never removed)
# or skip (not fully and consistently labelled; never touched).
evaluate() {
  local project=$1 ids inspect running total run pid pidstart boot created ttl state owner runstate expired=false
  local -a reasons=() notes=()
  ids=$(timeout 10 docker ps -aq --filter "label=com.docker.compose.project=$project") || return 1
  [[ -n $ids ]] || { printf 'gone\t0/0\t-\t-\tno containers left\n'; return 0; }
  # shellcheck disable=SC2086 # one argument per container id
  inspect=$(timeout 20 docker inspect $ids) || return 1
  total=$(jq length <<<"$inspect")
  running=$(jq '[.[] | select(.State.Running)] | length' <<<"$inspect")
  if ! jq -e 'all(.[]; .Config.Labels["jegl.test"] == "true") and
      ([.[] | .Config.Labels | [."jegl.owner.run", ."jegl.owner.pid", ."jegl.owner.pidstart", ."jegl.boot",
        ."jegl.created", ."jegl.ttl", ."jegl.state"]] | unique | length == 1)' <<<"$inspect" >/dev/null; then
    printf 'skip\t%s/%s\t-\t-\tsome containers lack jegl.test or disagree on owner labels; never touched\n' "$running" "$total"
    return 0
  fi
  run=$(jq -r '.[0].Config.Labels["jegl.owner.run"] // empty' <<<"$inspect")
  pid=$(jq -r '.[0].Config.Labels["jegl.owner.pid"] // empty' <<<"$inspect")
  pidstart=$(jq -r '.[0].Config.Labels["jegl.owner.pidstart"] // empty' <<<"$inspect")
  boot=$(jq -r '.[0].Config.Labels["jegl.boot"] // empty' <<<"$inspect")
  created=$(jq -r '.[0].Config.Labels["jegl.created"] // empty' <<<"$inspect")
  ttl=$(jq -r '.[0].Config.Labels["jegl.ttl"] // empty' <<<"$inspect")
  state=$(jq -r '.[0].Config.Labels["jegl.state"] // empty' <<<"$inspect")
  owner=$(guard_owner_state "$pid" "$pidstart" "$boot")
  runstate=$(guard_run_state "$run")
  [[ $owner == dead ]] && reasons+=("owner pid $pid gone")
  [[ $owner == unknown ]] && notes+=("owner pid ${pid:-?} unverifiable (no start time or other boot)")
  [[ $runstate == ended ]] && reasons+=("run $run ended")
  [[ $runstate == unknown && $run != manual ]] && notes+=("run $run has no usable record")
  if [[ $ttl =~ ^[0-9]+$ ]] && created=$(date -d "$created" +%s 2>/dev/null) && (( now > created + ttl )); then
    expired=true
  fi
  # A passed TTL removes only when the owner is known; an unverifiable owner holds.
  if [[ $expired == true ]]; then
    if [[ $owner == unknown ]]; then notes+=("TTL ${ttl}s passed but owner unverifiable"); else reasons+=("TTL ${ttl}s passed"); fi
  fi
  local verdict=live text
  if (( ${#reasons[@]} > 0 )); then
    verdict=stale
  elif [[ $owner == unknown || ($runstate == unknown && $run != manual) ]]; then
    verdict=hold
  fi
  text=$(IFS=';'; echo "${reasons[*]}${reasons[*]:+${notes[*]:+;}}${notes[*]}")
  printf '%s\t%s/%s\t%s\t%s\t%s\n' "$verdict" "$running" "$total" "${run:--}" "${state:--}" "${text:-owner alive, within TTL}"
}

# Lock guarding one project's containers: its state's .lock (the lifecycle and
# E2E lock of mn56-stack.sh), or a janitor lock per project when there is none.
project_lock_path() {
  local project=$1 state=$2 dir
  if [[ $state == /* && -f $state/.lock ]]; then
    printf '%s\n' "$state/.lock"
  else
    dir=$(guard_state_dir)/projects
    (umask 077; mkdir -p -- "$dir"; : >>"$dir/$project.lock")
    printf '%s\n' "$dir/$project.lock"
  fi
}

# with_project_lock PROJECT STATE OWNER EXPECTED ACTION: take the lock of the target
# first judged (PROJECT with STATE), re-evaluate, and run ACTION PROJECT only when
# the verdict, owner run and state are unchanged and the lock still belongs to
# that state. Anything else holds: reported, nothing changed.
with_project_lock() {
  local project=$1 state=$2 owner=$3 expected=$4 action=$5 lockfile fd rc=0
  local verdict counts now_owner now_state reasons
  lockfile=$(project_lock_path "$project" "$state")
  exec {fd}<>"$lockfile"
  if ! flock -n "$fd"; then
    exec {fd}>&-
    printf 'Skipping %s: %s is held (lifecycle, E2E or another janitor)\n' "$project" "$lockfile"
    return 0
  fi
  IFS=$'\t' read -r verdict counts now_owner now_state reasons < <(evaluate "$project" || echo error)
  if [[ $verdict != "$expected" ]]; then
    printf 'Holding %s: now %s (%s)\n' "$project" "$verdict" "${reasons:-evaluation failed}"
  elif [[ $now_state != "$state" || $now_owner != "$owner" ]]; then
    printf 'Holding %s: target changed while locking (state %s -> %s, run %s -> %s)\n' \
      "$project" "$state" "$now_state" "$owner" "$now_owner"
  elif [[ $(project_lock_path "$project" "$now_state") != "$lockfile" ]]; then
    printf 'Holding %s: its lock is now %s, not the %s taken\n' \
      "$project" "$(project_lock_path "$project" "$now_state")" "$lockfile"
  else
    "$action" "$project" "$reasons" || rc=$?
  fi
  exec {fd}>&-
  return "$rc"
}

# Actions run only through with_project_lock (invoked indirectly).
# shellcheck disable=SC2317,SC2329 # invoked indirectly via with_project_lock
act_down() {
  local args=(down --remove-orphans)
  [[ $volumes == true ]] && args+=(--volumes)
  printf 'Removing %s (%s): %s\n' "$1" "${args[*]}" "$2"
  (cd / && timeout 180 docker compose -p "$1" "${args[@]}") && removed=$((removed + 1))
}
# shellcheck disable=SC2317,SC2329 # invoked indirectly via with_project_lock
act_repair() { guard_repair_project "$1" || echo "$1: repair incomplete"; }

report() {
  local lock lock_fd project line verdict counts owner state reasons
  local -a stale=() live=()
  removed=0
  lock=$(guard_lock_path)
  (umask 077; : >>"$lock")
  exec {lock_fd}>>"$lock"
  if ! flock -n "$lock_fd"; then
    printf 'Test lock %s is held (owner record follows); report only, nothing is changed.\n' "$lock"
    sed 's/^/  /' "$lock.owner" 2>/dev/null || true
    apply=false repair=false
  fi
  if [[ $apply == true ]]; then echo "Mode: apply$([[ $volumes == true ]] && echo ' --volumes')"; else echo 'Mode: dry run'; fi

  declare -A labelled=() unlabelled=()
  local listing
  listing=$(timeout 15 docker ps -a --format '{{.Label "com.docker.compose.project"}}{{"\t"}}{{.Label "jegl.test"}}') || {
    echo 'Docker could not be listed; containers skipped (agent shells may need: sg docker -c "...").'
    listing=
  }
  while IFS=$'\t' read -r project line; do
    [[ -n $project ]] || continue
    if [[ $line == true ]]; then labelled[$project]=1; else unlabelled[$project]=1; fi
  done <<<"$listing"

  printf '%-48s %-9s %-7s %-10s %s\n' PROJECT VERDICT RUNNING OWNER REASONS
  for project in "${!labelled[@]}"; do
    IFS=$'\t' read -r verdict counts owner state reasons < <(evaluate "$project")
    printf '%-48s %-9s %-7s %-10s %s\n' "$project" "$verdict" "$counts" "${owner:0:10}" "$reasons"
    case $verdict in
      stale) stale+=("$project"$'\t'"$state"$'\t'"$owner") ;;
      live) live+=("$project"$'\t'"$state"$'\t'"$owner") ;;
    esac
  done
  for project in "${!unlabelled[@]}"; do
    if [[ -n ${labelled[$project]:-} ]] || ! guard_is_test_project "$project" false; then continue; fi
    printf '%-48s %-9s %-7s %-10s %s\n' "$project" unmanaged - - 'no jegl.test label; never touched'
  done

  for line in "${live[@]}"; do
    IFS=$'\t' read -r project state owner <<<"$line"
    if [[ $repair == true ]]; then
      with_project_lock "$project" "$state" "$owner" live act_repair
    else
      guard_repair_project "$project" --dry-run || echo "$project: core state could not be read"
    fi
  done

  for line in "${stale[@]}"; do
    [[ $apply == true ]] || continue
    IFS=$'\t' read -r project state owner <<<"$line"
    with_project_lock "$project" "$state" "$owner" stale act_down
  done

  local tmp_count=0 tmp_kib=0 tmp_removed=0 kib path
  if [[ $tmp == true ]]; then
    echo "Agent scratch directories older than $MN56_TEST_AGENT_TMP_AGE (/tmp, $MN56_TEST_AGENT_TMP), not in use:"
    while IFS=$'\t' read -r kib path; do
      [[ -n $path ]] || continue
      printf '  %8s KiB  %s\n' "$kib" "$path"
      tmp_count=$((tmp_count + 1)) tmp_kib=$((tmp_kib + kib))
    done < <(guard_agent_tmp_candidates)
    if [[ $apply == true && $tmp_count -gt 0 ]]; then
      # Recompute right before deleting; only still-qualifying entries go.
      while IFS=$'\t' read -r kib path; do
        [[ -n $path && -O $path ]] || continue
        rm -rf -- "$path" && tmp_removed=$((tmp_removed + 1))
      done < <(guard_agent_tmp_candidates)
    fi
  fi

  local summary
  summary="stale=${#stale[@]} removed=$removed scratch=$tmp_count (${tmp_kib} KiB) scratch_removed=$tmp_removed apply=$apply"
  echo "Summary: $summary"
  [[ $apply == true ]] || echo 'Dry run: nothing changed. Re-run with --apply to remove abandoned items.'
  printf '%s %s\n' "$(date -Is)" "$summary" >"${record_line:-/dev/null}"
}

if [[ $record == false ]]; then
  report
  exit
fi
dir=$(guard_state_dir)
record_line=$(mktemp "$dir/janitor-summary.XXXXXX")
last=$(mktemp "$dir/janitor-last.XXXXXX")
trap 'rm -f -- "$record_line" "$last"' EXIT
rc=0
report 2>&1 | tee "$last" || rc=$?
mv -- "$last" "$dir/janitor-last.log"
if [[ -s $record_line ]]; then
  # Concurrent --record runs append one at a time.
  exec {history_fd}>>"$dir/janitor-history.lock"
  flock -w 30 "$history_fd"
  cat -- "$record_line" >>"$dir/janitor-history.log"
  tail -n 2000 -- "$dir/janitor-history.log" >"$dir/janitor-history.tmp"
  mv -- "$dir/janitor-history.tmp" "$dir/janitor-history.log"
fi
exit "$rc"

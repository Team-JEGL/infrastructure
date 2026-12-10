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
# verdict: stale, live, hold (owner cannot be judged) or skip (not fully labelled).
evaluate() {
  local project=$1 ids inspect running total run pid pidstart boot created ttl state owner
  local -a reasons=() notes=()
  ids=$(timeout 10 docker ps -aq --filter "label=com.docker.compose.project=$project") || return 1
  [[ -n $ids ]] || { printf 'gone\t0/0\t-\t-\tno containers left\n'; return 0; }
  # shellcheck disable=SC2086 # one argument per container id
  inspect=$(timeout 20 docker inspect $ids) || return 1
  total=$(jq length <<<"$inspect")
  running=$(jq '[.[] | select(.State.Running)] | length' <<<"$inspect")
  if ! jq -e 'all(.[]; .Config.Labels["jegl.test"] == "true") and
      ([.[] | .Config.Labels | [."jegl.owner.run", ."jegl.owner.pid", ."jegl.created"]] | unique | length == 1)' \
      <<<"$inspect" >/dev/null; then
    printf 'skip\t%s/%s\t-\t-\tsome containers lack jegl.test or disagree on the owner; never touched\n' "$running" "$total"
    return 0
  fi
  label() { jq -r --arg key "$1" '.[0].Config.Labels[$key] // empty' <<<"$inspect"; }
  run=$(label jegl.owner.run) pid=$(label jegl.owner.pid) pidstart=$(label jegl.owner.pidstart)
  boot=$(label jegl.boot) created=$(label jegl.created) ttl=$(label jegl.ttl) state=$(label jegl.state)
  owner=$(guard_owner_state "$pid" "$pidstart" "$boot")
  case $owner in
    dead) reasons+=("owner pid $pid gone") ;;
    unknown) notes+=("owner pid ${pid:-?} unverifiable (no start time or other boot)") ;;
  esac
  case $(guard_run_state "$run") in
    ended) reasons+=("run $run ended") ;;
    unknown) [[ $run == manual ]] || notes+=("run $run state unknown") ;;
  esac
  if [[ $ttl =~ ^[0-9]+$ ]] && created=$(date -d "$created" +%s 2>/dev/null) && (( now > created + ttl )); then
    reasons+=("TTL ${ttl}s passed")
  fi
  local verdict=live
  if (( ${#reasons[@]} > 0 )); then verdict=stale; elif [[ $owner == unknown ]]; then verdict=hold; fi
  local text
  text=$(IFS=';'; echo "${reasons[*]}${reasons[*]:+${notes[*]:+;}}${notes[*]}")
  printf '%s\t%s/%s\t%s\t%s\t%s\n' "$verdict" "$running" "$total" "${run:--}" "${state:--}" "${text:-owner alive, within TTL}"
}

# Runs FUNCTION while holding STATE/.lock (the lifecycle and E2E lock of #16).
with_state_lock() {
  local state=$1 fd rc=0
  shift
  [[ -d $state && -f $state/.lock ]] || { "$@"; return; }
  exec {fd}<>"$state/.lock"
  if ! flock -n "$fd"; then
    exec {fd}>&-
    printf 'state %s is busy (lifecycle or E2E running); skipped\n' "$state"
    return 0
  fi
  "$@" || rc=$?
  exec {fd}>&-
  return "$rc"
}

report() {
  local lock lock_fd project line verdict counts owner state reasons
  local -a stale=() live=()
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
      stale) stale+=("$project") ;;
      live) live+=("$project"$'\t'"$state") ;;
    esac
  done
  for project in "${!unlabelled[@]}"; do
    if [[ -n ${labelled[$project]:-} ]] || ! guard_is_test_project "$project" false; then continue; fi
    printf '%-48s %-9s %-7s %-10s %s\n' "$project" unmanaged - - 'no jegl.test label; never touched'
  done

  for line in "${live[@]}"; do
    project=${line%%$'\t'*} state=${line#*$'\t'}
    if [[ $repair == true ]]; then
      with_state_lock "$state" guard_repair_project "$project" || echo "$project: repair incomplete"
    else
      guard_repair_project "$project" --dry-run || echo "$project: core state could not be read"
    fi
  done

  local removed=0
  for project in "${stale[@]}"; do
    [[ $apply == true ]] || continue
    # Re-check right before removal: still fully labelled, still abandoned.
    IFS=$'\t' read -r verdict counts owner state reasons < <(evaluate "$project")
    if [[ $verdict != stale ]]; then
      printf 'Skipping %s: now %s (%s)\n' "$project" "$verdict" "$reasons"
      continue
    fi
    local args=(down --remove-orphans)
    [[ $volumes == true ]] && args+=(--volumes)
    printf 'Removing %s (%s): %s\n' "$project" "${args[*]}" "$reasons"
    # shellcheck disable=SC2329 # invoked through with_state_lock
    remove() { (cd / && timeout 180 docker compose -p "$project" "${args[@]}"); }
    if with_state_lock "$state" remove; then removed=$((removed + 1)); fi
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
record_line=$dir/janitor-summary.tmp
rc=0
report 2>&1 | tee "$dir/janitor-last.log.tmp" || rc=$?
mv -- "$dir/janitor-last.log.tmp" "$dir/janitor-last.log"
if [[ -s $record_line ]]; then
  cat -- "$record_line" >>"$dir/janitor-history.log"
  tail -n 2000 -- "$dir/janitor-history.log" >"$dir/janitor-history.tmp"
  mv -- "$dir/janitor-history.tmp" "$dir/janitor-history.log"
fi
rm -f -- "$record_line"
exit "$rc"

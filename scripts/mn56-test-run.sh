#!/usr/bin/env bash
# One-shot mode: hold the global test lock, start the MN56 stack of STATE, run
# COMMAND, then restore a stopped Kafka / closed reward_db and remove the
# project's containers, also after failure, Ctrl-C, TERM or HUP. Cleanup runs
# only once the start has begun changing containers (a refused start, e.g. by
# the lock, the state lock or the Docker socket check, touches nothing).
# A SIGKILL skips cleanup; the owner labels let mn56-test-janitor.sh find it.
set -euo pipefail
umask 077

usage() {
  echo 'Usage: bash scripts/mn56-test-run.sh [--keep|--reset] STATE -- COMMAND [ARGUMENT...]'
  echo '  --keep   start as a long-lived stack (long TTL, agent owner) and leave it running'
  echo '  --reset  also remove the volumes (default keeps them for the next run)'
  echo 'Waits MN56_TEST_LOCK_WAIT seconds for the lock (default 0: fail at once).'
}
teardown=down
while [[ ${1:-} == --* ]]; do
  case $1 in
    --keep) teardown=keep ;;
    --reset) teardown=reset ;;
    --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
[[ $# -ge 3 && $2 == -- ]] || { usage >&2; exit 2; }
state=$(realpath -- "$1")
shift 2
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/mn56-test-guard.sh
source scripts/mn56-test-guard.sh
guard_load_config
uuid=$(cat "$state/project-id")
[[ $uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || { echo 'Invalid state.' >&2; exit 2; }
project="mn56-test-$uuid"

# Pin the same engine mn56-stack.sh pins, so cleanup talks to the same socket.
endpoint=$(cat "$state/docker-endpoint")
[[ $endpoint == unix:///* && "${DOCKER_HOST:-$endpoint}" == "$endpoint" ]] || {
  echo 'Docker socket differs from the one recorded in the state.' >&2
  exit 2
}
unset DOCKER_CONTEXT COMPOSE_ENV_FILES COMPOSE_PROFILES
export DOCKER_HOST=$endpoint

guard_action=run
guard_lock_acquire "$project" oneshot
if [[ $teardown == keep ]]; then
  # The stack outlives this wrapper: label it like a plain long-lived start.
  export JEGL_MODE=long
  unset JEGL_OWNER_PID JEGL_OWNER_PIDSTART
else
  export JEGL_MODE=oneshot JEGL_OWNER_PID=$$ JEGL_OWNER_PIDSTART
  JEGL_OWNER_PIDSTART=$(guard_pid_start $$)
fi

marker=$state/jegl-started
rm -f -- "$marker"
child='' unit=''
declare -A tracked=()

# Records every process below COMMAND as "pid -> kernel start time", so a pid
# reused later is never signalled and a process that moved to another process
# group or was re-parented is still known.
snapshot_tree() {
  local -a roots=() pid
  [[ -n $child ]] && roots+=("$child")
  for pid in "${!tracked[@]}"; do roots+=("$pid"); done
  (( ${#roots[@]} > 0 )) || return 0
  while read -r pid; do
    [[ -n ${tracked[$pid]:-} ]] && continue
    tracked[$pid]=$(guard_pid_start "$pid") || unset "tracked[$pid]"
  done < <(ps -eo pid=,ppid= | awk -v roots="${roots[*]}" '
    BEGIN { n = split(roots, r, " "); for (i = 1; i <= n; i++) want[r[i]] = 1 }
    { parent[$1] = $2; order[++m] = $1 }
    END {
      do { added = 0
        for (i = 1; i <= m; i++) { p = order[i]; if (!(p in want) && (parent[p] in want)) { want[p] = 1; added = 1 } }
      } while (added)
      for (p in want) print p
    }')
}

alive_tracked() {
  local pid
  for pid in "${!tracked[@]}"; do
    if guard_pid_alive "$pid" "${tracked[$pid]}"; then echo "$pid"; else unset "tracked[$pid]"; fi
  done
}

signal_tree() {
  local sig=$1 pid
  if [[ -n $unit ]]; then systemctl --user kill --signal="$sig" "$unit.scope" 2>/dev/null || true; fi
  snapshot_tree
  for pid in $(alive_tracked); do kill "-$sig" "$pid" 2>/dev/null || true; done
}

tree_gone() {
  snapshot_tree
  [[ -z $(alive_tracked) ]] || return 1
  [[ -z $unit ]] || ! systemctl --user is-active --quiet "$unit.scope" 2>/dev/null
}

# TERM the whole COMMAND tree (scope cgroup and every tracked process), wait up
# to 30 s, then KILL and wait 10 s more. Fails if anything is still alive.
stop_tree() {
  local _
  tree_gone && return 0
  signal_tree TERM
  for _ in $(seq 30); do tree_gone && return 0; sleep 1; done
  signal_tree KILL
  for _ in $(seq 10); do tree_gone && return 0; sleep 1; done
  echo "Processes of COMMAND are still alive: $(alive_tracked | tr '\n' ' ')" >&2
  return 1
}

cleanup() {
  local rc=$?
  trap - EXIT HUP INT TERM
  if [[ -n $child ]] && ! stop_tree; then
    echo 'Not removing the stack while COMMAND processes survive; stop them, then run the janitor.' >&2
    exit $(( rc == 0 ? 1 : rc ))
  fi
  if [[ ! -e $marker ]]; then
    exit "$rc"
  fi
  rm -f -- "$marker"
  if ! guard_repair_project "$project"; then
    echo 'Restoring Kafka or reward_db failed; see above.' >&2
    if (( rc == 0 )); then rc=1; fi
  fi
  case $teardown in
    keep) printf 'Keeping %s running (--keep).\n' "$project" ;;
    down) (cd / && timeout 180 docker compose -p "$project" down --remove-orphans) || rc=1 ;;
    reset) (cd / && timeout 180 docker compose -p "$project" down --remove-orphans --volumes) || rc=1 ;;
  esac
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# MN56_TEST_STACK_SCRIPT exists only for the offline checks.
bash "${MN56_TEST_STACK_SCRIPT:-scripts/mn56-stack.sh}" start "$state"

# COMMAND runs without the global lock descriptor, in a transient systemd user
# scope when available (its cgroup holds every descendant, whatever process
# group or parent they end up with), and is polled so signals act at once.
launcher=()
if [[ ${MN56_TEST_SCOPE:-1} != 0 ]] && timeout 10 systemd-run --user --scope --quiet --collect -- true 2>/dev/null; then
  unit=mn56-test-run-$$-$(guard_pid_start $$)
  launcher=(systemd-run --user --scope --quiet --collect --unit "$unit" --)
fi
MN56_TEST_LOCK_FD='' "${launcher[@]}" "$@" {guard_lock_fd}>&- &
child=$!
while kill -0 "$child" 2>/dev/null; do
  snapshot_tree
  sleep 1
done
wait "$child"

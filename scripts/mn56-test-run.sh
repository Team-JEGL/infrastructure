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
child='' unit='' cgroup=''
# Every COMMAND process inherits this token in its environment. Only processes
# carrying it (or living in the COMMAND scope cgroup) are ever signalled, so a
# reused pid or an unrelated process is never touched, whatever its parent or
# process group, and a detached (setsid) child is still found.
token=$(cat /proc/sys/kernel/random/uuid)

# COMMAND processes: members of the scope cgroup plus every process whose
# environment carries the token (the wrapper itself excluded).
command_pids() {
  {
    if [[ -n $cgroup && -r $cgroup/cgroup.procs ]]; then cat -- "$cgroup/cgroup.procs"; fi
    grep -lzx -- "JEGL_RUN_TOKEN=$token" /proc/[0-9]*/environ 2>/dev/null | cut -d/ -f3
  } | grep -vx -- "$$" | sort -un || true
}

tree_gone() {
  local procs
  [[ -z $(command_pids) ]] || return 1
  [[ -n $unit ]] || return 0
  systemctl --user is-active --quiet "$unit.scope" 2>/dev/null || return 0
  # An active scope counts as gone only when its process list was read and is
  # empty; a missing path or an unreadable cgroup.procs is a failed listing.
  [[ -n $cgroup && -r $cgroup/cgroup.procs ]] || return 1
  procs=$(cat -- "$cgroup/cgroup.procs" 2>/dev/null) || return 1
  [[ -z $procs ]]
}

signal_tree() {
  local sig=$1 pid
  if [[ -n $unit ]]; then systemctl --user kill --signal="$sig" "$unit.scope" 2>/dev/null || true; fi
  for pid in $(command_pids); do kill "-$sig" "$pid" 2>/dev/null || true; done
}

# TERM every COMMAND process, wait up to 30 s, then KILL and wait 10 s more.
# Fails (and the stack is kept) if anything is still alive.
stop_tree() {
  local _ term_s=30 kill_s=10
  if [[ ${MN56_TEST_OFFLINE:-} == 1 ]]; then  # shorter waits for the offline checks only
    term_s=${MN56_TEST_STOP_TERM_S:-30} kill_s=${MN56_TEST_STOP_KILL_S:-10}
  fi
  tree_gone && return 0
  signal_tree TERM
  for _ in $(seq "$term_s"); do tree_gone && return 0; sleep 1; done
  signal_tree KILL
  for _ in $(seq "$kill_s"); do tree_gone && return 0; sleep 1; done
  echo "Processes of COMMAND are still alive: $(command_pids | tr '\n' ' ')" >&2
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

launcher=()
if [[ ${MN56_TEST_SCOPE:-1} != 0 ]]; then
  timeout 10 systemd-run --user --scope --quiet --collect -- true 2>/dev/null || {
    echo 'systemd user scopes are unavailable; set MN56_TEST_SCOPE=0 to track COMMAND by environment only.' >&2
    exit 2
  }
  unit=mn56-test-run-$$-$(guard_pid_start $$)
  launcher=(systemd-run --user --scope --quiet --collect --unit "$unit" --)
fi

# MN56_TEST_STACK_SCRIPT exists only for the offline checks.
bash "${MN56_TEST_STACK_SCRIPT:-scripts/mn56-stack.sh}" start "$state"

# COMMAND runs without the global lock descriptor, in a transient systemd user
# scope: its cgroup holds every descendant, whatever process group or parent
# they end up with. Without a user systemd the token alone tracks COMMAND, which
# misses processes that clear their environment, so that needs MN56_TEST_SCOPE=0.
JEGL_RUN_TOKEN=$token MN56_TEST_LOCK_FD='' "${launcher[@]}" "$@" {guard_lock_fd}>&- &
child=$!
if [[ -n $unit ]]; then
  for _ in $(seq 50); do
    cgroup=$(systemctl --user show -p ControlGroup --value "$unit.scope" 2>/dev/null) && [[ -n $cgroup ]] && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  if [[ -n $cgroup ]]; then cgroup=/sys/fs/cgroup$cgroup; fi
fi
# wait returns at once when a trapped signal arrives.
wait "$child"

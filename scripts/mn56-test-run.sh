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
child=
cleanup() {
  local rc=$?
  trap - EXIT HUP INT TERM
  # COMMAND runs in its own process group: stop the whole group, so no
  # grandchild survives the wrapper (and keeps the stack busy).
  if [[ -n $child ]] && kill -0 -- "-$child" 2>/dev/null; then
    kill -TERM -- "-$child" 2>/dev/null || true
    for _ in $(seq 30); do kill -0 -- "-$child" 2>/dev/null || break; sleep 1; done
    kill -KILL -- "-$child" 2>/dev/null || true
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
# Run in the background so a trapped signal interrupts wait immediately, in a
# process group of its own (job control), without the global lock descriptor.
set -m
MN56_TEST_LOCK_FD='' "$@" {guard_lock_fd}>&- &
child=$!
set +m
wait "$child"

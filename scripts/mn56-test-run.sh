#!/usr/bin/env bash
# One-shot mode: hold the global test lock, start the MN56 stack of STATE, run
# COMMAND, then always restore a stopped Kafka / closed reward_db and remove the
# project's containers, also after failure, Ctrl-C, TERM or HUP. A SIGKILL skips
# this; the owner pid label then lets scripts/mn56-test-janitor.sh find it.
set -euo pipefail

usage() {
  echo 'Usage: bash scripts/mn56-test-run.sh [--keep|--reset] STATE -- COMMAND [ARGUMENT...]'
  echo '  --keep   leave the stack running afterwards (becomes a long-lived stack)'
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

guard_action=run
guard_lock_acquire "$project" oneshot
export JEGL_MODE=oneshot JEGL_OWNER_PID=$$ JEGL_OWNER_PIDSTART
JEGL_OWNER_PIDSTART=$(guard_pid_start $$)

child=
started=false
cleanup() {
  local rc=$?
  trap - EXIT HUP INT TERM
  if [[ -n $child ]] && kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    for _ in $(seq 30); do kill -0 "$child" 2>/dev/null || break; sleep 1; done
  fi
  if [[ $started == true ]]; then
    guard_repair_project "$project" || rc=1
    case $teardown in
      keep) printf 'Keeping %s running (--keep).\n' "$project" ;;
      down) (cd / && timeout 180 docker compose -p "$project" down --remove-orphans) || rc=1 ;;
      reset) (cd / && timeout 180 docker compose -p "$project" down --remove-orphans --volumes) || rc=1 ;;
    esac
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

started=true
bash scripts/mn56-stack.sh start "$state"
# Run in the background so a trapped signal interrupts wait immediately.
"$@" &
child=$!
wait "$child"

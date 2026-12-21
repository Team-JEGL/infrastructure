#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets run in child shells on purpose.
# Offline checks for scripts/mn56-test-guard.sh. No Docker and no containers.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MN56_TEST_OFFLINE=1 MN56_TEST_LOCK="$work/test.lock" MN56_TEST_CONFIG="$work/none.env" XDG_CONFIG_HOME="$work"
# shellcheck source=scripts/mn56-test-guard.sh
source scripts/mn56-test-guard.sh
failures=0
jqe() { jq -e "$@" >/dev/null; }
check() {
  local name=$1
  shift
  if "$@"; then printf 'PASS %s\n' "$name"; else printf 'FAIL %s\n' "$name"; failures=$((failures + 1)); fi
}

check 'TTL 12h' test "$(guard_seconds 12h)" = 43200
check 'TTL 90m' test "$(guard_seconds 90m)" = 5400
check 'TTL seconds' test "$(guard_seconds 30)" = 30
check 'TTL rejects garbage' test -z "$(guard_seconds 1d || true)"

check 'own pid is alive with its start time' guard_pid_alive $$ "$(guard_pid_start $$)"
check 'a reused pid (other start time) is dead' bash -c "! { source scripts/mn56-test-guard.sh; guard_pid_alive $$ 1; }"
check 'missing pid is dead' bash -c '! { source scripts/mn56-test-guard.sh; guard_pid_alive 999999999; }'

check 'owner run from CEZ_RUN_ID' test "$(CEZ_RUN_ID='eb70a17a-c704' guard_owner_run)" = eb70a17a-c704
check 'owner run sanitised' test "$(JEGL_OWNER_RUN='a b;c' guard_owner_run)" = a_b_c
check 'owner run defaults to manual' test "$(env -u CEZ_RUN_ID -u CEZ_TASK_ID -u JEGL_OWNER_RUN bash -c \
  'source scripts/mn56-test-guard.sh; guard_owner_run')" = manual
check 'oneshot owner pid is the script' test "$(guard_owner_pid oneshot)" = $$

check 'test project names' guard_is_test_project mn56-test-c51907bf-5a2f-42d9-823c-86f21bdf828f ''
check 'labelled project counts' guard_is_test_project anything true
check 'other projects do not count' bash -c '! { source scripts/mn56-test-guard.sh; guard_is_test_project nginx-test ""; }'

printf 'MN56_TEST_MAX_SWAP_PCT=33\nMN56_TEST_MIN_AVAILABLE_MIB="1234"\nPATH=/nowhere\n$(touch %s/pwned)\n' "$work" \
  >"$work/cfg.env"
check 'config file parsed, not executed' bash -c "
  export MN56_TEST_CONFIG=$work/cfg.env; unset MN56_TEST_MAX_SWAP_PCT MN56_TEST_MIN_AVAILABLE_MIB
  source scripts/mn56-test-guard.sh; guard_load_config
  [[ \$MN56_TEST_MAX_SWAP_PCT == 33 && \$MN56_TEST_MIN_AVAILABLE_MIB == 1234 && \$PATH != /nowhere && ! -e $work/pwned ]]"
check 'environment wins over the config file' bash -c "
  export MN56_TEST_CONFIG=$work/cfg.env MN56_TEST_MAX_SWAP_PCT=70
  source scripts/mn56-test-guard.sh; guard_load_config; [[ \$MN56_TEST_MAX_SWAP_PCT == 70 ]]"

# Memory floor: 4,096 MiB for the 14-service set, 6,144 MiB for Social/Content
# (mn56-stack.sh sets guard_min_available_default); environment and file win.
floor() { env -u MN56_TEST_MIN_AVAILABLE_MIB "$@" bash -c 'source scripts/mn56-test-guard.sh
  guard_min_available_default=${SET_DEFAULT:-}; [[ -n $guard_min_available_default ]] || unset guard_min_available_default
  guard_load_config; echo "$MN56_TEST_MIN_AVAILABLE_MIB"'; }
check 'memory floor default 4096 (14-service set)' test "$(floor)" = 4096
check 'memory floor default 6144 (Social/Content set)' test "$(floor SET_DEFAULT=6144)" = 6144
check 'environment memory floor wins over the set default' test "$(floor SET_DEFAULT=6144 MN56_TEST_MIN_AVAILABLE_MIB=5000)" = 5000
check 'config file memory floor wins over the set default' test "$(floor SET_DEFAULT=6144 MN56_TEST_CONFIG="$work/cfg.env")" = 1234
check 'mn56-stack.sh selects 6144 for the Social/Content set only' bash -c \
  'grep -B8 -x "  guard_min_available_default=6144" scripts/mn56-stack.sh | grep -q "if \[\[ -n \$mn56_social_content_mode \]\]" &&
   [[ $(grep -c guard_min_available_default= scripts/mn56-stack.sh) == 1 ]]'
# The preflight child (mn56-test-usage.sh) reloads its config: it must get the set's floor.
mkdir -p "$work/bin-usage"
printf '%s\n' '#!/bin/sh' '[ "$1" = scripts/mn56-test-usage.sh ] && { echo "floor=$MN56_TEST_MIN_AVAILABLE_MIB"; exit 0; }' \
  'exec /bin/bash "$@"' >"$work/bin-usage/bash"
chmod +x "$work/bin-usage/bash"
check 'preflight passes the Social/Content floor to mn56-test-usage.sh' test "$(env -u MN56_TEST_MIN_AVAILABLE_MIB \
  MN56_TEST_PREFLIGHT=1 bash -c 'source scripts/mn56-test-guard.sh; guard_min_available_default=6144; guard_load_config
  PATH="$1:$PATH" guard_preflight' _ "$work/bin-usage")" = floor=6144

runs=$work/runs; mkdir -p "$runs"
id=11111111-2222-3333-4444-555555555555
lc() { printf '{"type":"lifecycle","message":"run %s"}\n' "$@"; }
{ lc 'started — x'; echo '{"type":"tool-call"}'; lc finished; } >"$runs/$id.ndjson"
check 'finished run is ended' test "$(MN56_TEST_CEZAR_RUNS=$runs guard_run_state $id)" = ended
echo '{"type":"tool-call"}' >>"$runs/$id.ndjson"
check 'activity after a terminal message is active' test "$(MN56_TEST_CEZAR_RUNS=$runs guard_run_state $id)" = active
{ lc 'stopped — closed'; echo '{"type":"session.ended"}'; } >>"$runs/$id.ndjson"
check 'stopped run is ended' test "$(MN56_TEST_CEZAR_RUNS=$runs guard_run_state $id)" = ended
check 'unknown run' test "$(MN56_TEST_CEZAR_RUNS=$runs guard_run_state 99999999-2222-3333-4444-555555555555)" = unknown
check 'manual owner is unknown' test "$(guard_run_state manual)" = unknown

config='{"services":{"kafka":{"mem_limit":"1610612736"},"redis":{"mem_limit":"268435456"}}}'
override=$(MN56_TEST_SWAP_MIB=0 guard_override_json run-1 42 7 2026-12-10T00:00:00Z 7200 oneshot /s <<<"$config")
check 'override labels every service' jqe '[.services[].labels["jegl.test"]] == ["true", "true"]' <<<"$override"
check 'override owner labels' jqe '.services.kafka.labels | ."jegl.owner.run" == "run-1" and ."jegl.owner.pid" == "42"
  and ."jegl.ttl" == "7200" and ."jegl.mode" == "oneshot"' <<<"$override"
check 'memswap equals mem_limit (no swap)' jqe '.services.kafka.memswap_limit == 1610612736' <<<"$override"
check 'MN56_TEST_SWAP_MIB adds swap' jqe '.services.redis.memswap_limit == 268435456 + 64 * 1048576' \
  <<<"$(MN56_TEST_SWAP_MIB=64 guard_override_json r 1 1 c 1 long /s <<<"$config")"
check 'a service without mem_limit is rejected' bash -c \
  "! { source scripts/mn56-test-guard.sh; echo '{\"services\":{\"x\":{}}}' | guard_override_json r 1 1 c 1 long /s 2>/dev/null; }"

# Lock: a second holder fails at once and prints the owner; an inherited fd is accepted.
guard_lock_acquire mn56-test-first oneshot
check 'owner record written' grep -qx 'project=mn56-test-first' "$MN56_TEST_LOCK.owner"
second=$(env -u MN56_TEST_LOCK_FD bash -c 'source scripts/mn56-test-guard.sh
  MN56_TEST_LOCK_WAIT=0 guard_lock_acquire mn56-test-second oneshot' 2>&1 || echo "rc=$?")
check 'second environment refused' grep -q 'rc=3' <<<"$second"
check 'refusal names the owner' grep -q 'project=mn56-test-first' <<<"$second"
check 'inherited lock accepted' bash -c 'source scripts/mn56-test-guard.sh; guard_lock_acquire mn56-test-first oneshot'
check 'owner record kept by the child' grep -qx "pid=$$" "$MN56_TEST_LOCK.owner"
waited=$(env -u MN56_TEST_LOCK_FD bash -c 'source scripts/mn56-test-guard.sh; s=$SECONDS
  MN56_TEST_LOCK_WAIT=2 guard_lock_acquire x oneshot 2>/dev/null; echo $((SECONDS - s))' || true)
check 'MN56_TEST_LOCK_WAIT waits before failing' test "${waited:-0}" -ge 1
exec {guard_lock_fd}>&-
check 'lock free after release' bash -c 'env -u MN56_TEST_LOCK_FD flock -n "$MN56_TEST_LOCK" true'

check 'usage --check passes with generous limits' env MN56_TEST_MIN_AVAILABLE_MIB=1 MN56_TEST_MAX_SWAP_PCT=100 \
  MN56_TEST_MAX_TEMP_C=200 bash scripts/mn56-test-usage.sh --check --quiet
check 'usage --check fails on an impossible memory floor' bash -c \
  '! MN56_TEST_MIN_AVAILABLE_MIB=99999999 bash scripts/mn56-test-usage.sh --check --quiet 2>/dev/null'
check 'janitor rejects --volumes without --apply' bash -c '! bash scripts/mn56-test-janitor.sh --volumes 2>/dev/null'
check 'run wrapper needs STATE -- COMMAND' bash -c '! bash scripts/mn56-test-run.sh /nonexistent 2>/dev/null'

# --- Fixed lock path, permissions, fail-closed Docker listing --------------------
check 'default lock is a fixed per-user path' test "$(env -u MN56_TEST_LOCK HOME="$work/home" bash -c \
  'source scripts/mn56-test-guard.sh; guard_lock_path')" = "$work/home/.local/state/mn56-test/lock"
check 'MN56_TEST_LOCK is ignored outside offline checks' test "$(env -u MN56_TEST_OFFLINE HOME="$work/home" bash -c \
  'source scripts/mn56-test-guard.sh; guard_lock_path')" = "$work/home/.local/state/mn56-test/lock"
check 'state directory is private' test "$(stat -c %a "$work/home/.local/state/mn56-test")" = 700
check 'lock file is 0600' test "$(stat -c %a "$MN56_TEST_LOCK")" = 600

# A fake docker on PATH: FAKE_PS is what "docker ps" prints, FAKE_FAIL makes it fail,
# FAKE_ALLOW is the reward_db answer, every call is logged to $work/docker.log.
mkdir -p "$work/bin"
# An orphan may remain in /proc after exit until its new parent reaps it.
# Treat only a confirmed zombie or a vanished PID as stopped.
tree_pid_alive() {
  local stat
  [[ $1 =~ ^[0-9]+$ ]] || return 0
  if read -r stat 2>/dev/null <"/proc/$1/stat"; then
    [[ ${stat##*) } != Z\ * ]]
  else
    [[ -d /proc/$1 ]]
  fi
}
export -f tree_pid_alive
cat >"$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
[[ -n ${FAKE_FAIL:-} ]] && exit 1
case "$1 $*" in
  compose\ *\ down*)
    # Record whether any tracked COMMAND process was still alive at "down".
    if [[ -s ${FAKE_TREE_PIDS:-/nonexistent} ]]; then
      while read -r pid; do tree_pid_alive "$pid" && echo "TREE-ALIVE-AT-DOWN $pid" >>"$FAKE_LOG"; done <"$FAKE_TREE_PIDS"
    fi
    true ;;
  ps\ *service=postgres*) [[ -z ${FAKE_NO_PG:-} ]] && echo pg1; true ;;
  ps\ *service=integration-interface*) [[ -n ${FAKE_IFACE:-} ]] && echo if1; true ;;
  ps\ *service=kafka-ui*) [[ -n ${FAKE_KUI:-} ]] && echo kui1; true ;;
  ps\ *service=kafka*) [[ -n ${FAKE_KAFKA_STOPPED:-} ]] && echo k1; true ;;
  ps\ *--format*) printf '%b' "${FAKE_PS:-}" ;;
  ps\ *project=*) [[ -n ${FAKE_INSPECT:-} ]] && echo c1; true ;;
  version\ *) echo 29.0.0 ;;
  compose\ *\ config\ *) [[ -n ${REAL_DOCKER:-} ]] && exec "$REAL_DOCKER" "$@"; true ;;
  inspect\ *-f*) [[ -n ${FAKE_KUI_INSPECT_FAIL:-} ]] && exit 1; printf '%b' "${FAKE_KUI_ENV:-}" ;;
  inspect\ *)
    # FAKE_INSPECT2, when set, answers every inspect after the first (a target that changes).
    n=$(( $(cat "$FAKE_LOG.inspects" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$FAKE_LOG.inspects"
    if (( n > 1 )) && [[ -n ${FAKE_INSPECT2:-} ]]; then printf '%s' "$FAKE_INSPECT2"; else printf '%s' "${FAKE_INSPECT:-[]}"; fi ;;
  exec\ *ALTER*) [[ -n ${FAKE_ALTER_OK:-} ]] && echo t >"$FAKE_STATE"; true ;;
  exec\ *SELECT*) if [[ -n ${FAKE_PSQL_ERROR:-} ]]; then echo 'psql: connection refused' >&2; exit 2; fi
                  cat "$FAKE_STATE" 2>/dev/null || echo "${FAKE_ALLOW:-t}" ;;
  *) true ;;
esac
FAKE
chmod +x "$work/bin/docker"
export FAKE_LOG=$work/docker.log FAKE_STATE=$work/allow
fake() { env PATH="$work/bin:$PATH" "$@"; }
check 'Docker listing failure refuses the start' fake env FAKE_FAIL=1 bash -c \
  'source scripts/mn56-test-guard.sh; guard_refuse_other_sets mn56-test-own 2>/dev/null; [[ $? == 3 ]]'
check 'another running test project refuses the start' fake env FAKE_PS='mn56-test-other\ttrue\trun\t/dir\n' bash -c \
  'source scripts/mn56-test-guard.sh; guard_refuse_other_sets mn56-test-own 2>/dev/null; [[ $? == 3 ]]'
check 'own project and unrelated containers pass' fake env FAKE_PS='mn56-test-own\ttrue\trun\t/d\nnginx\t\t\t/x\n' bash -c \
  'source scripts/mn56-test-guard.sh; guard_refuse_other_sets mn56-test-own'

# --- Owner state: unknown is never "dead" ------------------------------------------
boot=$(guard_boot_id)
check 'owner alive' test "$(guard_owner_state $$ "$(guard_pid_start $$)" "$boot")" = alive
check 'owner dead' test "$(guard_owner_state 999999999 1 "$boot")" = dead
check 'empty pidstart is unknown' test "$(guard_owner_state 999999999 '' "$boot")" = unknown
check 'other boot is unknown' test "$(guard_owner_state 999999999 1 other-boot)" = unknown
printf '' >"$runs/22222222-2222-3333-4444-555555555555.ndjson"
check 'empty run log is unknown' test "$(MN56_TEST_CEZAR_RUNS=$runs guard_run_state 22222222-2222-3333-4444-555555555555)" = unknown

# --- Core repair reports errors -----------------------------------------------------
rm -f "$FAKE_STATE"
check 'PostgreSQL query error is reported, not hidden' fake env FAKE_PSQL_ERROR=1 bash -c \
  'source scripts/mn56-test-guard.sh; ! guard_repair_project p 2>"$1" && grep -q "could not read reward_db" "$1"' _ "$work/err"
check 'closed reward_db is reopened and verified' fake env FAKE_ALLOW=f FAKE_ALTER_OK=1 bash -c \
  'source scripts/mn56-test-guard.sh; guard_repair_project p | grep -q "reward_db reopened"'
rm -f "$FAKE_STATE"
check 'a reopen that does not stick fails' fake env FAKE_ALLOW=f bash -c \
  'source scripts/mn56-test-guard.sh; ! guard_repair_project p >/dev/null 2>&1'
rm -f "$FAKE_STATE"
check 'dry run changes nothing' fake env FAKE_ALLOW=f FAKE_KAFKA_STOPPED=1 bash -c \
  ': >"$FAKE_LOG"; source scripts/mn56-test-guard.sh; guard_repair_project p --dry-run >/dev/null
   ! grep -qE "^(start|exec .*ALTER)" "$FAKE_LOG"'

# --- One-shot wrapper: a refused start never cleans up --------------------------------
state=$work/state
mkdir -m 700 "$state"
echo 11111111-2222-3333-4444-555555555555 >"$state/project-id"
echo unix:///var/run/docker.sock >"$state/docker-endpoint"
: >"$FAKE_LOG"
held=$(env -u MN56_TEST_LOCK_FD bash -c 'exec 7>>"$MN56_TEST_LOCK"; flock 7
  fake() { env PATH="$1/bin:$PATH" "${@:2}"; }
  fake "$1" env -u MN56_TEST_LOCK_FD bash scripts/mn56-test-run.sh "$2" -- true >/dev/null 2>&1; echo $?' _ "$work" "$state")
check 'wrapper refused by the lock exits 3' test "$held" = 3
check 'refused wrapper ran no docker command' test ! -s "$FAKE_LOG"
rc=0; fake env -u MN56_TEST_LOCK_FD bash scripts/mn56-test-run.sh "$state" -- true >/dev/null 2>&1 || rc=$?
check 'wrapper whose start is refused fails' test "$rc" -ne 0
check 'refused start: no repair or down' bash -c '! grep -qE "compose .*down|^exec|^start" "$1"' _ "$FAKE_LOG"
rc=0; fake env -u MN56_TEST_LOCK_FD DOCKER_HOST=unix:///other.sock bash scripts/mn56-test-run.sh "$state" -- true \
  >/dev/null 2>&1 || rc=$?
check 'wrapper rejects a different Docker socket' test "$rc" = 2

# --- One-shot wrapper on HUP: the whole COMMAND tree stops before "down" --------------
# COMMAND starts a nested GNU timeout, which puts itself in a new process group
# (like backend-smoke-e2e.sh does), so signalling one process group is not enough.
cat >"$work/fake-stack.sh" <<'STACK'
echo mn56-test-11111111-2222-3333-4444-555555555555 >"$2/jegl-started"
STACK
cat >"$work/tree.sh" <<'TREE'
# Like the #18 runners (mn56-auth-e2e.sh): take the state lock without waiting.
exec 9<>"$2/.lock"
if flock -n 9; then echo locked >"$2/tree.lock-ok"; fi
timeout 600 sleep 600 &
echo $! >>"$1"
sleep 0.3
ps -o pid= --ppid $! >>"$1"
echo $$ >>"$1"
wait
TREE
hup_case() {
  local mode=$1 rc=0 wrapper
  : >"$FAKE_LOG"; : >"$work/tree.pids"; : >>"$state/.lock"; rm -f "$state/tree.lock-ok"
  env -u MN56_TEST_LOCK_FD PATH="$work/bin:$PATH" MN56_TEST_SCOPE="$mode" MN56_TEST_STACK_SCRIPT="$work/fake-stack.sh" \
    FAKE_TREE_PIDS="$work/tree.pids" FAKE_NO_PG=1 \
    bash scripts/mn56-test-run.sh "$state" -- bash "$work/tree.sh" "$work/tree.pids" "$state" >"$work/hup.log" 2>&1 &
  wrapper=$!
  for _ in $(seq 100); do [[ $(wc -l <"$work/tree.pids") -ge 3 ]] && break; sleep 0.1; done
  local timeout_pid
  timeout_pid=$(head -n 1 "$work/tree.pids")
  check "[$mode] nested timeout has its own process group" test "$(ps -o pgid= -p "$timeout_pid" | tr -d ' ')" = "$timeout_pid"
  check "[$mode] COMMAND does not hold the test lock" bash -c \
    '! find /proc/$1/fd -lname "$2" 2>/dev/null | grep -q .' _ "$(tail -n 1 "$work/tree.pids")" "$MN56_TEST_LOCK"
  check "[$mode] COMMAND can take the state lock (flock -n), as the #18 runners do" test -e "$state/tree.lock-ok"
  kill -HUP "$wrapper"
  wait "$wrapper" || rc=$?
  check "[$mode] wrapper exits 129 on HUP (got $rc)" test "$rc" = 129
  check "[$mode] no COMMAND process survives" bash -c 'while read -r p; do tree_pid_alive "$p" && exit 1; done <"$1"; true' _ "$work/tree.pids"
  check "[$mode] down ran only after the tree was gone" bash -c \
    'grep -q "compose -p mn56-test-11111111-2222-3333-4444-555555555555 down" "$1" && ! grep -q TREE-ALIVE "$1"' _ "$FAKE_LOG"
  check "[$mode] lock free after the wrapper" bash -c 'env -u MN56_TEST_LOCK_FD flock -n "$MN56_TEST_LOCK" true'
  check "[$mode] started marker removed" test ! -e "$state/jegl-started"
}
hup_case 0
if timeout 10 systemd-run --user --scope --quiet --collect -- true 2>/dev/null; then
  hup_case 1
else
  echo 'SKIP systemd user scope unavailable here; token tracking covered above'
fi

# --- Wrapper: detached children, unrelated processes, unreadable scope -----------------
# COMMAND starts a setsid child and exits at once, so no ppid scan between polls
# could see the child; the run token in its environment (or the scope) still does.
cat >"$work/detach.sh" <<'DETACH'
sleep 1.5  # past the first scans; the detached child appears and the parent exits between two
if [[ ${1:-} == ignore-term ]]; then setsid bash -c 'trap "" TERM; while :; do sleep 0.2; done' & else setsid sleep 600 & fi
echo $! >"$2"
DETACH
detach_case() { # MODE [ignore-term]
  local mode=$1 kind=${2:-plain} rc=0 victim other
  : >"$FAKE_LOG"; : >"$work/detach.pids"
  # Unrelated processes (stand-ins for a reused pid): one without any token, one
  # carrying another run's token. Neither may receive a signal.
  sleep 600 & victim=$!
  env JEGL_RUN_TOKEN=other-run sleep 600 & other=$!
  env -u MN56_TEST_LOCK_FD PATH="$work/bin:$PATH" MN56_TEST_SCOPE="$mode" MN56_TEST_STACK_SCRIPT="$work/fake-stack.sh" \
    MN56_TEST_STOP_TERM_S=2 MN56_TEST_STOP_KILL_S=5 FAKE_TREE_PIDS="$work/detach.pids" FAKE_NO_PG=1 \
    bash scripts/mn56-test-run.sh "$state" -- bash "$work/detach.sh" "$kind" "$work/detach.pids" >"$work/detach.log" 2>&1 || rc=$?
  check "[$mode/$kind] detached child stopped, wrapper rc 0 (got $rc)" bash -c \
    '[[ $2 == 0 ]] && p=$(cat "$1") && [[ -n $p ]] && ! tree_pid_alive "$p"' _ "$work/detach.pids" "$rc"
  check "[$mode/$kind] down only after the detached child was gone" bash -c \
    'grep -q "compose -p mn56-test-11111111-2222-3333-4444-555555555555 down" "$1" && ! grep -q TREE-ALIVE "$1"' _ "$FAKE_LOG"
  check "[$mode/$kind] unrelated processes (no token, other token) untouched" bash -c \
    'tree_pid_alive "$1" && tree_pid_alive "$2"' _ "$victim" "$other"
  kill "$victim" "$other" 2>/dev/null; wait "$victim" "$other" 2>/dev/null || true
}
detach_case 0
detach_case 0 ignore-term
if timeout 10 systemd-run --user --scope --quiet --collect -- true 2>/dev/null; then
  detach_case 1
else
  echo 'SKIP systemd user scope unavailable here; detached child in a scope'
fi

# A scope that is still active but whose processes cannot be listed counts as alive:
# no down, failure. Fake systemd-run runs COMMAND directly; fake systemctl reports
# the scope active without a ControlGroup.
mkdir -p "$work/bin-scope"
printf '%s\n' '#!/usr/bin/env bash' 'while [[ $# -gt 0 && $1 != -- ]]; do shift; done; shift; exec "$@"' >"$work/bin-scope/systemd-run"
printf '%s\n' '#!/usr/bin/env bash' 'case $2 in show) echo ;; is-active) exit 0 ;; *) true ;; esac' >"$work/bin-scope/systemctl"
chmod +x "$work/bin-scope/systemd-run" "$work/bin-scope/systemctl"
: >"$FAKE_LOG"; rc=0
env -u MN56_TEST_LOCK_FD PATH="$work/bin-scope:$work/bin:$PATH" MN56_TEST_SCOPE=1 MN56_TEST_STACK_SCRIPT="$work/fake-stack.sh" \
  MN56_TEST_STOP_TERM_S=1 MN56_TEST_STOP_KILL_S=1 FAKE_NO_PG=1 \
  bash scripts/mn56-test-run.sh "$state" -- true >"$work/scope.log" 2>&1 || rc=$?
check "unreadable active scope: wrapper fails (got $rc)" test "$rc" != 0
check 'unreadable active scope: no down' bash -c '! grep -q "compose .* down" "$1"' _ "$FAKE_LOG"
check 'unreadable active scope: stack kept and reported' grep -q 'Not removing the stack' "$work/scope.log"
rm -f "$state/jegl-started"
# The scope reports a ControlGroup path, but its cgroup.procs is missing or unreadable:
# a failed listing, so no down either. "/../../.." leads from /sys/fs/cgroup to $work.
mkdir -p "$work/cg"; : >"$work/cg/cgroup.procs"; chmod 000 "$work/cg/cgroup.procs"
for cg in /mn56-test-missing.scope "/../../..$work/cg"; do
  printf '%s\n' '#!/usr/bin/env bash' "case \$2 in show) echo '$cg' ;; is-active) exit 0 ;; *) true ;; esac" >"$work/bin-scope/systemctl"
  : >"$FAKE_LOG"; rc=0
  env -u MN56_TEST_LOCK_FD PATH="$work/bin-scope:$work/bin:$PATH" MN56_TEST_SCOPE=1 MN56_TEST_STACK_SCRIPT="$work/fake-stack.sh" \
    MN56_TEST_STOP_TERM_S=1 MN56_TEST_STOP_KILL_S=1 FAKE_NO_PG=1 \
    bash scripts/mn56-test-run.sh "$state" -- true >"$work/scope.log" 2>&1 || rc=$?
  check "scope path $cg without a readable cgroup.procs: fails, no down (rc $rc)" bash -c \
    '[[ $2 != 0 ]] && ! grep -q "compose .* down" "$1" && grep -q "Not removing the stack" "$3"' _ "$FAKE_LOG" "$rc" "$work/scope.log"
  rm -f "$state/jegl-started"
done
chmod 600 "$work/cg/cgroup.procs"
# Without user systemd the wrapper refuses unless MN56_TEST_SCOPE=0 accepts token-only tracking.
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"$work/bin-scope/systemd-run"
: >"$FAKE_LOG"; rc=0
env -u MN56_TEST_LOCK_FD PATH="$work/bin-scope:$work/bin:$PATH" MN56_TEST_STACK_SCRIPT="$work/fake-stack.sh" \
  bash scripts/mn56-test-run.sh "$state" -- true >"$work/scope.log" 2>&1 || rc=$?
check 'no user systemd: refused before the stack starts' bash -c \
  '[[ $2 == 2 ]] && grep -q "MN56_TEST_SCOPE=0" "$3" && [[ ! -e $4/jegl-started ]] && ! grep -q compose "$1"' \
  _ "$FAKE_LOG" "$rc" "$work/scope.log" "$state"

# --- Janitor without the lock only reports ----------------------------------------------
out=$(env -u MN56_TEST_LOCK_FD bash -c 'exec 7>>"$MN56_TEST_LOCK"; flock 7
  env PATH="$1/bin:$PATH" bash scripts/mn56-test-janitor.sh --no-tmp --apply --volumes' _ "$work" 2>&1 || true)
check 'janitor without the lock is report only' grep -q 'report only, nothing is changed' <<<"$out"
check 'janitor without the lock reports dry run' grep -q 'Mode: dry run' <<<"$out"

# --- Janitor: project lock before re-evaluation and removal; hold cases ----------------
jan() { env -u MN56_TEST_LOCK_FD HOME="$work/home" PATH="$work/bin:$PATH" MN56_TEST_CEZAR_RUNS="$runs" \
  FAKE_PS='mn56-test-aaaaaaaa-2222-3333-4444-555555555555\ttrue\n' "$@" bash scripts/mn56-test-janitor.sh --no-tmp --apply; }
labels() { # pid pidstart boot created ttl state run
  printf '[{"State":{"Running":true},"Config":{"Labels":{"jegl.test":"true","jegl.owner.pid":"%s","jegl.owner.pidstart":"%s","jegl.boot":"%s","jegl.created":"%s","jegl.ttl":"%s","jegl.state":"%s","jegl.owner.run":"%s"}}}]' "$@"; }
recent=$(date -u +%Y-%m-%dT%H:%M:%SZ); old=$(date -u -d '-5 hours' +%Y-%m-%dT%H:%M:%SZ)
jp=mn56-test-aaaaaaaa-2222-3333-4444-555555555555
projlock=$work/home/.local/state/mn56-test/projects/$jp.lock
dead_nostate=$(labels 999999999 1 "$boot" "$recent" 7200 - manual)
: >"$FAKE_LOG"; mkdir -p "$(dirname "$projlock")"
out=$(exec 8>>"$projlock"; flock 8; jan env FAKE_INSPECT="$dead_nostate" 2>&1)
check 'stateless stale set: busy project lock skips' grep -q "Skipping $jp: .* is held" <<<"$out"
check 'stateless stale set: no down while the lock is busy' bash -c '! grep -q "compose .* down" "$1"' _ "$FAKE_LOG"
: >"$FAKE_LOG"
out=$(jan env FAKE_INSPECT="$dead_nostate" 2>&1)
check 'stateless stale set: removed under its project lock' grep -q "compose -p $jp down" "$FAKE_LOG"
jstate=$work/jstate; mkdir -m 700 "$jstate"; : >"$jstate/.lock"
: >"$FAKE_LOG"
out=$(exec 8<>"$jstate/.lock"; flock 8; jan env FAKE_INSPECT="$(labels 999999999 1 "$boot" "$recent" 7200 "$jstate" manual)" 2>&1)
check 'busy state lock (#16 E2E) skips removal' grep -q "Skipping $jp: $jstate/.lock is held" <<<"$out"
check 'busy state lock: no down' bash -c '! grep -q "compose .* down" "$1"' _ "$FAKE_LOG"
: >"$FAKE_LOG"
out=$(jan env FAKE_INSPECT="$(labels 999999999 '' "$boot" "$old" 3600 - manual)" 2>&1)
check 'TTL passed but no pidstart: hold, not removed' grep -qE "^$jp +hold" <<<"$out"
out=$(jan env FAKE_INSPECT="$(labels 999999999 1 other-boot "$old" 3600 - manual)" 2>&1)
check 'TTL passed after a reboot: hold' grep -qE "^$jp +hold" <<<"$out"
out=$(jan env FAKE_INSPECT="$(labels $$ "$(guard_pid_start $$)" "$boot" "$recent" 7200 - 22222222-2222-3333-4444-555555555555)" 2>&1)
check 'owner alive but empty run record: hold' grep -qE "^$jp +hold" <<<"$out"
check 'hold cases never removed' bash -c '! grep -q "compose .* down" "$1"' _ "$FAKE_LOG"
# The state label changes between the report and the locked re-evaluation (A -> B):
# the lock taken is A's, so nothing is removed, even while B's lock is busy or free.
jstateB=$work/jstateB; mkdir -m 700 "$jstateB"; : >"$jstateB/.lock"
for busy in yes no; do
  : >"$FAKE_LOG"; rm -f "$FAKE_LOG.inspects"
  out=$(if [[ $busy == yes ]]; then exec 8<>"$jstateB/.lock"; flock 8; fi
    jan env FAKE_INSPECT="$(labels 999999999 1 "$boot" "$recent" 7200 "$jstate" manual)" \
      FAKE_INSPECT2="$(labels 999999999 1 "$boot" "$recent" 7200 "$jstateB" manual)" 2>&1)
  check "state A -> B while locking (B lock busy: $busy): hold" grep -q "Holding $jp: target changed while locking (state $jstate -> $jstateB" <<<"$out"
  check "state A -> B while locking (B lock busy: $busy): no down" bash -c '! grep -q "compose .* down" "$1"' _ "$FAKE_LOG"
done
: >"$FAKE_LOG"; rm -f "$FAKE_LOG.inspects"
out=$(jan env FAKE_INSPECT="$(labels 999999999 1 "$boot" "$recent" 7200 - manual)" \
  FAKE_INSPECT2="$(labels 999999999 1 "$boot" "$recent" 7200 - 33333333-2222-3333-4444-555555555555)" 2>&1)
check 'owner run changes while locking: hold, no down' bash -c \
  'grep -q "target changed while locking" <<<"$2" && ! grep -q "compose .* down" "$1"' _ "$FAKE_LOG" "$out"
rm -f "$FAKE_LOG.inspects"
mixed='[{"State":{"Running":true},"Config":{"Labels":{"jegl.test":"true","jegl.owner.pid":"1","jegl.state":"/a"}}},{"State":{"Running":true},"Config":{"Labels":{"jegl.test":"true","jegl.owner.pid":"1","jegl.state":"/b"}}}]'
out=$(jan env FAKE_INSPECT="$mixed" 2>&1)
check 'containers disagreeing on owner labels: skip' grep -qE "^$jp +skip" <<<"$out"

# --- interface failure on a running stack restores Kafka UI ---------------------------
printf '%s' '{"services":{"kafka-ui":{"labels":{"jegl.test":"true"}},"integration-interface":{"labels":{"jegl.test":"true"}}}}' >"$work/jegl-guard.yaml"
undo() { # BEFORE KUI_ENV [INTERFACE_BEFORE] [env...]
  local before=$1 kui=$2 had=${3:-0}; shift 2; shift $(( $# > 0 ? 1 : 0 ))
  fake env FAKE_KUI=1 FAKE_KUI_ENV="$kui" RESOURCE_FIXTURES="$work" "$@" bash -c 'source scripts/mn56-test-guard.sh
  compose=(docker compose -p P -f compose.yaml -f compose.mn56-interface.yaml -f "$1/jegl-guard.yaml")
  guard_project=P guard_kafka_ui_before=$2 guard_interface_before=$3; guard_undo_interface' _ "$work" "$before" "$had" 2>&1; }
: >"$FAKE_LOG"; undo plain '' >/dev/null || true
check 'interface undo removes integration-interface' grep -q 'compose -p P .* rm -sf integration-interface' "$FAKE_LOG"
check 'interface undo recreates Kafka UI without the interface overlay' bash -c \
  'grep "up -d --no-deps --force-recreate kafka-ui" "$1" | grep -qv mn56-interface' _ "$FAKE_LOG"
check 'interface undo drops integration-interface from the guard override (compose rejects it)' bash -c \
  'grep "up -d --no-deps --force-recreate kafka-ui" "$1" | grep -q "jegl-guard.yaml.base" &&
   jq -e ".services | has(\"kafka-ui\") and (has(\"integration-interface\") | not)" "$2/jegl-guard.yaml.base" >/dev/null' _ "$FAKE_LOG" "$work"
: >"$FAKE_LOG"; undo absent '' >/dev/null || true
check 'interface undo removes a Kafka UI it started' grep -q 'rm -sf kafka-ui' "$FAKE_LOG"
out=$(undo plain 'SERVER_SERVLET_CONTEXT_PATH=/integration/kafka-ui\n') || true
check 'interface undo reports a Kafka UI still on the interface path' grep -q 'before: plain, after undo: /integration/kafka-ui' <<<"$out"
# A failed inspect is unknown, never plain.
check 'Kafka UI inspect failure reads as unknown' test "$(fake env FAKE_KUI=1 FAKE_KUI_INSPECT_FAIL=1 bash -c \
  'source scripts/mn56-test-guard.sh; guard_kafka_ui_path P')" = unknown
check 'Kafka UI with no readable environment reads as unknown' test "$(fake env FAKE_KUI=1 FAKE_KUI_ENV='' bash -c \
  'source scripts/mn56-test-guard.sh; guard_kafka_ui_path P')" = unknown
check 'Kafka UI without the context path reads as plain' test "$(fake env FAKE_KUI=1 FAKE_KUI_ENV='A=1\n' bash -c \
  'source scripts/mn56-test-guard.sh; guard_kafka_ui_path P')" = plain
: >"$FAKE_LOG"; rc=0; out=$(undo unknown 'A=1\n' 0) || rc=$?
check 'undo with an unknown earlier Kafka UI fails and touches nothing' bash -c \
  '[[ $2 != 0 ]] && ! grep -qE "rm -sf|up -d" "$1"' _ "$FAKE_LOG" "$rc"
: >"$FAKE_LOG"; rc=0; out=$(undo plain 'A=1\n' 0 FAKE_KUI_INSPECT_FAIL=1) || rc=$?
check 'undo whose result cannot be inspected fails (not plain -> plain)' bash -c \
  '[[ $2 != 0 ]] && grep -q "after undo: unknown" <<<"$3"' _ "$FAKE_LOG" "$rc" "$out"
: >"$FAKE_LOG"; rc=0; out=$(undo /integration/kafka-ui 'SERVER_SERVLET_CONTEXT_PATH=/integration/kafka-ui\n' 1) || rc=$?
check 'failed interface retry keeps the earlier integration-interface and Kafka UI' bash -c \
  '[[ $2 == 0 ]] && ! grep -qE "rm -sf|up -d" "$1"' _ "$FAKE_LOG" "$rc"
: >"$FAKE_LOG"; rc=0; out=$(undo plain 'A=1\n' unknown) || rc=$?
check 'undo with an unknown earlier interface state fails and touches nothing' bash -c \
  '[[ $2 != 0 ]] && ! grep -qE "rm -sf|up -d" "$1"' _ "$FAKE_LOG" "$rc"
check 'guard_begin records whether the interface already ran' fake env FAKE_IFACE=1 bash -c \
  'source scripts/mn56-test-guard.sh; [[ $(guard_interface_count P) == 1 ]]'

# Real entry point: "mn56-stack.sh interface" on a running stack whose Kafka UI
# cannot be inspected. Nothing about Kafka UI may change (no pull, no up), and
# the action fails. Needs the docker CLI for "compose config" (no daemon).
if REAL_DOCKER=$(PATH=${PATH//$work\/bin:/} command -v docker) && "$REAL_DOCKER" compose version >/dev/null 2>&1; then
  ist=$work/istate; mkdir -m 700 "$ist" "$ist/interface"; : >"$ist/.lock"
  echo 44444444-2222-3333-4444-555555555555 >"$ist/project-id"
  echo abcdefghijklmnopqrstuv >"$ist/kafka-id"
  echo unix:///var/run/docker.sock >"$ist/docker-endpoint"
  git rev-parse HEAD >"$ist/interface/revision"
  : >"$FAKE_LOG"; rc=0
  env -u MN56_TEST_LOCK_FD PATH="$work/bin:$PATH" REAL_DOCKER="$REAL_DOCKER" DOCKER_HOST=unix:///var/run/docker.sock \
    MN56_TEST_PREFLIGHT=0 FAKE_KUI=1 FAKE_KUI_INSPECT_FAIL=1 \
    timeout 60 bash scripts/mn56-stack.sh interface "$ist" HEAD >"$work/iface.log" 2>&1 || rc=$?
  check "interface with an uninspectable Kafka UI fails (rc $rc)" bash -c \
    '[[ $1 != 0 && $1 != 124 ]] && grep -q "could not be read; not changing Kafka UI" "$2"' _ "$rc" "$work/iface.log"
  check 'interface with an uninspectable Kafka UI changes nothing (no pull, up, rm, down)' bash -c \
    '! grep -qE "^compose .* (pull|up|rm|down|stop|start)( |$)" "$1"' _ "$FAKE_LOG"
else
  echo 'SKIP docker compose CLI unavailable; interface entry point not exercised'
fi

# --- Agent scratch detection -----------------------------------------------------------
scratch=$work/agent-tmp
mkdir -p "$scratch/old/sub" "$scratch/fresh" "$scratch/busy"
touch -d '-3 days' "$scratch/old/sub" "$scratch/old" "$scratch/busy"
(cd "$scratch/busy" && exec sleep 30) &
busy=$!
sleep 0.2
found=$(fake env MN56_TEST_AGENT_TMP="$scratch" bash -c \
  'source scripts/mn56-test-guard.sh; guard_load_config; guard_agent_tmp_candidates' | cut -f2 | grep "^$scratch/" || true)
kill "$busy" 2>/dev/null || true
check 'old scratch directory detected' grep -qx "$scratch/old" <<<"$found"
check 'fresh scratch directory ignored' bash -c '! grep -q "/fresh$" <<<"$1"' _ "$found"
check 'scratch directory used as cwd ignored' bash -c '! grep -q "/busy$" <<<"$1"' _ "$found"

if (( failures > 0 )); then printf '%s check(s) failed.\n' "$failures"; exit 1; fi
echo 'All guard checks passed.'

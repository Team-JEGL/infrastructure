#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets run in child shells on purpose.
# Offline checks for scripts/mn56-test-guard.sh. No Docker and no containers.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MN56_TEST_LOCK="$work/test.lock" MN56_TEST_CONFIG="$work/none.env" XDG_CONFIG_HOME="$work"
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
check 'state directory is private' test "$(stat -c %a "$work/home/.local/state/mn56-test")" = 700
check 'lock file is 0600' test "$(stat -c %a "$MN56_TEST_LOCK")" = 600

# A fake docker on PATH: FAKE_PS is what "docker ps" prints, FAKE_FAIL makes it fail,
# FAKE_ALLOW is the reward_db answer, every call is logged to $work/docker.log.
mkdir -p "$work/bin"
cat >"$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
[[ -n ${FAKE_FAIL:-} ]] && exit 1
case "$1 $*" in
  ps\ *service=postgres*) echo pg1 ;;
  ps\ *service=kafka*) [[ -n ${FAKE_KAFKA_STOPPED:-} ]] && echo k1; true ;;
  ps\ *) printf '%b' "${FAKE_PS:-}" ;;
  exec\ *ALTER*) [[ -n ${FAKE_ALTER_OK:-} ]] && echo t >"$FAKE_STATE"; true ;;
  exec\ *SELECT*) if [[ -n ${FAKE_PSQL_ERROR:-} ]]; then echo 'psql: connection refused' >&2; exit 2; fi
                  cat "$FAKE_STATE" 2>/dev/null || echo "${FAKE_ALLOW:-t}" ;;
  start\ *) true ;;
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

# --- One-shot wrapper on HUP: whole COMMAND group stopped, lock released, cleanup ---
cat >"$work/fake-stack.sh" <<'STACK'
echo mn56-test-11111111-2222-3333-4444-555555555555 >"$2/jegl-started"
STACK
: >"$FAKE_LOG"
env -u MN56_TEST_LOCK_FD PATH="$work/bin:$PATH" MN56_TEST_STACK_SCRIPT="$work/fake-stack.sh" \
  bash scripts/mn56-test-run.sh "$state" -- bash -c 'echo $$ >"$1"; sleep 600; echo never' _ "$work/cmd.pid" \
  >"$work/hup.log" 2>&1 &
wrapper=$!
for _ in $(seq 50); do [[ -s $work/cmd.pid ]] && break; sleep 0.1; done
cmd=$(cat "$work/cmd.pid")
check 'COMMAND runs in its own process group' test "$(ps -o pgid= -p "$cmd" | tr -d ' ')" = "$cmd"
check 'COMMAND does not hold the test lock' bash -c '! find /proc/$1/fd -lname "$2" 2>/dev/null | grep -q .' _ "$cmd" "$MN56_TEST_LOCK"
kill -HUP "$wrapper"
rc=0; wait "$wrapper" || rc=$?
check 'wrapper exits 129 on HUP' test "$rc" = 129
check 'no COMMAND process survives the wrapper' test -z "$(ps -o pid= -g "$cmd")"
check 'lock free after the wrapper' bash -c 'env -u MN56_TEST_LOCK_FD flock -n "$MN56_TEST_LOCK" true'
check 'started run is torn down after HUP' grep -q 'compose -p mn56-test-11111111-2222-3333-4444-555555555555 down' "$FAKE_LOG"
check 'started marker removed' test ! -e "$state/jegl-started"

# --- Janitor without the lock only reports ----------------------------------------------
out=$(env -u MN56_TEST_LOCK_FD bash -c 'exec 7>>"$MN56_TEST_LOCK"; flock 7
  env PATH="$1/bin:$PATH" bash scripts/mn56-test-janitor.sh --no-tmp --apply --volumes' _ "$work" 2>&1 || true)
check 'janitor without the lock is report only' grep -q 'report only, nothing is changed' <<<"$out"
check 'janitor without the lock reports dry run' grep -q 'Mode: dry run' <<<"$out"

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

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

if (( failures > 0 )); then printf '%s check(s) failed.\n' "$failures"; exit 1; fi
echo 'All guard checks passed.'

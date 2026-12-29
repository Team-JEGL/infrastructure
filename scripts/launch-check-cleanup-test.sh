#!/usr/bin/env bash
# Exercises scripts/launch-check.sh cleanup and privacy-failure paths without containers.
# Verifies that signup failures and leak-detection failures never dump raw app, nginx, or Kafka
# logs to stdout/stderr, keep non-zero exit status and stack/worktree cleanup, and emit only
# allowed fixed diagnostics.
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

root_work=$(mktemp -d)
trap 'rm -rf -- "$root_work"' EXIT
trap 'echo "Cleanup regression test failed at line $LINENO: $BASH_COMMAND" >&2' ERR

SYNTH_EMAIL='synth-cleanup-7a4f@example.test'
SYNTH_TOKEN='synth_verify_tok_9c2e6b1d4f80'
SYNTH_PASSWORD='SynthCleanPass!3d8a5f2b'
SYNTH_COOKIE='synth_session_cookie_6e1c9a4d'
SYNTH_CSRF='synth_csrf_val_2b7f4e91'
SYNTH_IDEMP='01900000-0000-7000-8000-deadbeefcafe'
SYNTH_SECRET='synth_app_secret_5a9d3c7e'
SYNTH_APP_RAW_LOG='SYNTH_RAW_APP_LOG_LINE_8f2c'
SYNTH_NGINX_RAW_LOG='SYNTH_RAW_NGINX_LOG_LINE_4b7e'
SYNTH_KAFKA_RAW_LOG='SYNTH_RAW_KAFKA_LOG_LINE_1d9a'
SYNTH_PS_LEAK='SYNTH_RAW_PS_COMMAND_LEAK_3e6b'

forbidden=(
  "$SYNTH_EMAIL"
  "$SYNTH_TOKEN"
  "$SYNTH_PASSWORD"
  "$SYNTH_COOKIE"
  "$SYNTH_CSRF"
  "$SYNTH_IDEMP"
  "$SYNTH_SECRET"
  "$SYNTH_APP_RAW_LOG"
  "$SYNTH_NGINX_RAW_LOG"
  "$SYNTH_KAFKA_RAW_LOG"
  "$SYNTH_PS_LEAK"
  'rogue-svc'
)

# Confirm scripts/launch-check.sh registers cleanup on EXIT.
grep -Fxq 'trap cleanup EXIT' scripts/launch-check.sh

extract_fn() { # NAME
  awk -v name="$1" '
    $0 ~ "^" name "\\(\\) \\{" { in_fn = 1 }
    in_fn { print }
    in_fn && $0 == "}" { in_fn = 0 }
  ' scripts/launch-check.sh
}

funcs=$root_work/extracted-funcs.sh
{
  extract_fn cleanup
  extract_fn logged
  extract_fn check_no_leaks
  extract_fn check_signup_privacy
  extract_fn check_auth_privacy
} >"$funcs"
grep -q '^cleanup() {' "$funcs"
grep -q '^check_no_leaks() {' "$funcs"
grep -q '^check_signup_privacy() {' "$funcs"

bin=$root_work/bin
mkdir "$bin"

cat >"$bin/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DOCKER_CALLS"
if [[ $1 == inspect ]]; then
  echo '{}'
  exit 0
fi
if [[ $1 != compose ]]; then
  exit 1
fi

is_kafka=false
for arg in "$@"; do
  if [[ $arg == *-kafka ]]; then
    is_kafka=true
    break
  fi
done

subcmd=
prev=
for arg in "$@"; do
  if [[ $prev == -p || $prev == -f || $prev == --env-file ]]; then
    prev=
    continue
  fi
  case $arg in
    compose) ;;
    -p|-f|--env-file) prev=$arg ;;
    *) subcmd=$arg; break ;;
  esac
done

case $subcmd in
  ps)
    if [[ " $* " == *" -aq "* || ${!#} == -aq ]]; then
      printf 'cid-nginx\ncid-auth\n'
      exit 0
    fi
    if [[ " $* " == *" --format "* ]]; then
      printf 'auth-service running healthy\n'
      printf 'nginx running healthy\n'
      printf 'cloudflared running \n'
      printf 'nginx running healthy %s %s\n' "$SYNTH_PS_LEAK" "$SYNTH_TOKEN"
      printf 'rogue-svc running healthy\n'
      printf 'docker ps stderr leak %s\n' "$SYNTH_EMAIL" >&2
      exit 0
    fi
    printf 'NAME COMMAND STATUS\n'
    printf 'launch-nginx "%s %s" Up\n' "$SYNTH_PS_LEAK" "$SYNTH_TOKEN"
    exit 0
    ;;
  logs)
    if [[ $is_kafka == true ]]; then
      printf 'kafka-1 | %s email=%s token=%s\n' "$SYNTH_KAFKA_RAW_LOG" "$SYNTH_EMAIL" "$SYNTH_TOKEN"
      exit 0
    fi
    # Check if this is nginx-only log fetch inside check_signup_privacy.
    if [[ ${!#} == nginx && " $* " != *" --tail "* ]]; then
      printf 'nginx-1 | 204 204 0.01 0.01 POST email-verification ok\n'
      printf 'nginx-1 | 202 202 0.01 0.01 POST registration ok\n'
      printf 'nginx-1 | 404 - - 0.01 POST registration ok\n'
      printf 'nginx-1 | 400 - - 0.01 POST registration ok\n'
      printf 'nginx-1 | 200 - - 0.01 GET verification ok\n'
      if [[ ${MOCK_NGINX_LEAK:-false} == true ]]; then
        printf 'nginx-1 | %s email=%s token=%s cookie=%s csrf=%s key=%s password=%s\n' \
          "$SYNTH_NGINX_RAW_LOG" "$SYNTH_EMAIL" "$SYNTH_TOKEN" "$SYNTH_COOKIE" "$SYNTH_CSRF" "$SYNTH_IDEMP" "$SYNTH_PASSWORD"
      fi
      exit 0
    fi
    if [[ ${MOCK_APP_LEAK:-true} == true ]]; then
      printf 'auth-service-1 | %s email=%s token=%s password=%s secret=%s\n' \
        "$SYNTH_APP_RAW_LOG" "$SYNTH_EMAIL" "$SYNTH_TOKEN" "$SYNTH_PASSWORD" "$SYNTH_SECRET"
      printf 'nginx-1 | %s email=%s token=%s cookie=%s csrf=%s key=%s\n' \
        "$SYNTH_NGINX_RAW_LOG" "$SYNTH_EMAIL" "$SYNTH_TOKEN" "$SYNTH_COOKIE" "$SYNTH_CSRF" "$SYNTH_IDEMP"
    else
      printf 'auth-service-1 | healthy request completed\n'
      printf 'nginx-1 | 200 - - 0.01 GET verification ok\n'
    fi
    exit 0
    ;;
  down)
    if [[ ${MOCK_DOWN_FAIL:-false} == true && $is_kafka == false ]]; then
      exit 1
    fi
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
MOCK

cat >"$bin/sudo" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_SUDO_CALLS"
# Only allow rm -rf -- <path inside root_work>.
if [[ ${1:-} == rm && ${2:-} == -rf && ${3:-} == -- && ${4:-} == "$MOCK_ROOT_WORK"/* ]]; then
  rm -rf -- "$4"
  exit 0
fi
echo "Unexpected sudo call: $*" >&2
exit 99
MOCK
chmod +x "$bin/docker" "$bin/sudo"

cat >"$root_work/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -Eeuo pipefail
mode=$1
work=$2
funcs_file=$3
body=$4
src=$work/src
project=launch-test-project
compose=(docker compose --env-file /dev/null -p "$project" -f compose.launch-check.yaml)
kafka=(docker compose --env-file /dev/null -p "$project-kafka" -f compose.launch-kafka.yaml)
apps=(auth-service user-service notification-service web-bff)
leak_detected=false
e2e_wait() { shift; "$@"; }
# shellcheck disable=SC1090
source "$funcs_file"
trap cleanup EXIT
trap 'echo "Launch check $mode failed at line $LINENO: $BASH_COMMAND" >&2' ERR
eval "$body"
HARNESS

case_seq=0
run_case() { # NAME MODE BODY [ENV...]
  local name=$1 mode_val=$2 body=$3
  shift 3
  case_seq=$((case_seq + 1))
  local cdir=$root_work/case-$case_seq
  local workdir=$cdir/work
  mkdir -p "$workdir/src"
  printf '%s\n' "$SYNTH_SECRET" >"$workdir/src/app.secret"
  printf '%s\n' "$SYNTH_PASSWORD" >"$workdir/src/db.password"
  printf '%s\n' "tunnel_tok_$SYNTH_TOKEN" >"$workdir/src/tunnel.token"
  printf '%s\n' "$SYNTH_TOKEN" >"$workdir/token"
  printf '%s' "$SYNTH_PASSWORD" >"$workdir/password"
  printf '%s\n' "$SYNTH_TOKEN" "$SYNTH_PASSWORD" "$SYNTH_EMAIL" "$SYNTH_IDEMP" "$SYNTH_COOKIE" "$SYNTH_CSRF" >"$workdir/private"

  : >"$cdir/docker.calls"
  : >"$cdir/sudo.calls"

  local rc=0
  env "$@" \
    PATH="$bin:$PATH" \
    MOCK_ROOT_WORK="$root_work" \
    MOCK_DOCKER_CALLS="$cdir/docker.calls" \
    MOCK_SUDO_CALLS="$cdir/sudo.calls" \
    SYNTH_EMAIL="$SYNTH_EMAIL" \
    SYNTH_TOKEN="$SYNTH_TOKEN" \
    SYNTH_PASSWORD="$SYNTH_PASSWORD" \
    SYNTH_COOKIE="$SYNTH_COOKIE" \
    SYNTH_CSRF="$SYNTH_CSRF" \
    SYNTH_IDEMP="$SYNTH_IDEMP" \
    SYNTH_SECRET="$SYNTH_SECRET" \
    SYNTH_APP_RAW_LOG="$SYNTH_APP_RAW_LOG" \
    SYNTH_NGINX_RAW_LOG="$SYNTH_NGINX_RAW_LOG" \
    SYNTH_KAFKA_RAW_LOG="$SYNTH_KAFKA_RAW_LOG" \
    SYNTH_PS_LEAK="$SYNTH_PS_LEAK" \
    bash "$root_work/harness.sh" "$mode_val" "$workdir" "$funcs" "$body" >"$cdir/stdout" 2>"$cdir/stderr" || rc=$?

  LAST_CASE=$name
  LAST_RC=$rc
  LAST_CDIR=$cdir
  LAST_WORKDIR=$workdir
}

assert_no_leaks() {
  local combined marker
  combined=$(cat "$LAST_CDIR/stdout" "$LAST_CDIR/stderr")
  for marker in "${forbidden[@]}"; do
    if [[ $combined == *"$marker"* ]]; then
      echo "[$LAST_CASE] leaked forbidden marker: $marker" >&2
      echo "--- STDOUT ---" >&2
      cat "$LAST_CDIR/stdout" >&2
      echo "--- STDERR ---" >&2
      cat "$LAST_CDIR/stderr" >&2
      return 1
    fi
  done
}

assert_cleanup_ran() {
  grep -Fq "compose --env-file /dev/null -p launch-test-project -f compose.launch-check.yaml down -v --remove-orphans" "$LAST_CDIR/docker.calls" ||
    { echo "[$LAST_CASE] compose down was not called" >&2; cat "$LAST_CDIR/docker.calls" >&2; return 1; }
  grep -Fq "compose --env-file /dev/null -p launch-test-project-kafka -f compose.launch-kafka.yaml down -v" "$LAST_CDIR/docker.calls" ||
    { echo "[$LAST_CASE] kafka down was not called" >&2; cat "$LAST_CDIR/docker.calls" >&2; return 1; }
  grep -Fq "rm -rf -- $LAST_WORKDIR" "$LAST_CDIR/sudo.calls" ||
    { echo "[$LAST_CASE] sudo rm -rf work was not called" >&2; cat "$LAST_CDIR/sudo.calls" >&2; return 1; }
  [[ ! -e $LAST_WORKDIR ]] || { echo "[$LAST_CASE] work directory still exists: $LAST_WORKDIR" >&2; return 1; }
}

assert_no_cleanup_log_dump() {
  if grep -Eq ' logs .*--tail' "$LAST_CDIR/docker.calls"; then
    echo "[$LAST_CASE] cleanup invoked docker compose logs" >&2
    cat "$LAST_CDIR/docker.calls" >&2
    return 1
  fi
}

assert_allowed_stderr_only() { # EXPECTED_REASON EXPECTED_STATUS [EXTRA_ALLOWED_REGEX]
  local reason=$1 expected_status=$2 extra_re=${3:-}
  local expected_summary="Launch check ${LAST_MODE} cleanup: container logs suppressed (reason=${reason} status=${expected_status})"
  grep -Fxq "$expected_summary" "$LAST_CDIR/stderr" || {
    echo "[$LAST_CASE] missing fixed cleanup diagnostic: $expected_summary" >&2
    cat "$LAST_CDIR/stderr" >&2
    return 1
  }
  local line
  local -a lines
  mapfile -t lines <"$LAST_CDIR/stderr"
  for line in "${lines[@]}"; do
    if [[ $line == "$expected_summary" ]]; then
      continue
    fi
    if [[ $line =~ ^Launch\ check\ container\ state:\ (auth-service|user-service|notification-service|web-bff|nginx|client-jwks|redis|postgres|mail-relay|mail-receiver|cloudflared)\ (created|restarting|running|removing|paused|exited|dead)(\ (starting|healthy|unhealthy))?$ ]]; then
      continue
    fi
    if [[ $line =~ ^Launch\ check\ (signup|flow)\ failed\ at\ line\ [0-9]+:\  ]]; then
      continue
    fi
    if [[ -n $extra_re && $line =~ $extra_re ]]; then
      continue
    fi
    echo "[$LAST_CASE] unexpected stderr line: $line" >&2
    cat "$LAST_CDIR/stderr" >&2
    return 1
  done
}

# Case 1: signup general failure (exit 1)
LAST_MODE=signup
run_case 'signup general failure (exit 1)' signup 'false' MOCK_APP_LEAK=true MOCK_NGINX_LEAK=true
[[ $LAST_RC == 1 ]] || { echo "[$LAST_CASE] expected rc 1, got $LAST_RC" >&2; exit 1; }
[[ ! -s $LAST_CDIR/stdout ]] || { echo "[$LAST_CASE] expected empty stdout" >&2; cat "$LAST_CDIR/stdout" >&2; exit 1; }
assert_no_leaks
assert_no_cleanup_log_dump
assert_cleanup_ran
assert_allowed_stderr_only signup-check-failed 1
grep -Fxq 'Launch check container state: auth-service running healthy' "$LAST_CDIR/stderr"
grep -Fxq 'Launch check container state: nginx running healthy' "$LAST_CDIR/stderr"
grep -Fxq 'Launch check container state: cloudflared running' "$LAST_CDIR/stderr"

# Case 2: signup general failure preserving custom exit status (exit 7)
LAST_MODE=signup
run_case 'signup general failure (exit 7)' signup 'exit 7' MOCK_APP_LEAK=true MOCK_NGINX_LEAK=true
[[ $LAST_RC == 7 ]] || { echo "[$LAST_CASE] expected rc 7, got $LAST_RC" >&2; exit 1; }
[[ ! -s $LAST_CDIR/stdout ]] || { echo "[$LAST_CASE] expected empty stdout" >&2; exit 1; }
assert_no_leaks
assert_no_cleanup_log_dump
assert_cleanup_ran
assert_allowed_stderr_only signup-check-failed 7

# Case 3: signup sensitive-data detection failure in nginx logs (check_signup_privacy)
LAST_MODE=signup
run_case 'signup nginx privacy leak failure' signup 'check_signup_privacy' MOCK_APP_LEAK=true MOCK_NGINX_LEAK=true
[[ $LAST_RC == 1 ]] || { echo "[$LAST_CASE] expected rc 1, got $LAST_RC" >&2; exit 1; }
[[ ! -s $LAST_CDIR/stdout ]] || { echo "[$LAST_CASE] expected empty stdout" >&2; exit 1; }
assert_no_leaks
assert_no_cleanup_log_dump
assert_cleanup_ran
grep -Fxq 'A token, address, key, cookie or password appears in the log of nginx' "$LAST_CDIR/stderr"
assert_allowed_stderr_only sensitive-data-detected 1 '^A token, address, key, cookie or password appears in the log of nginx$'

# Case 4: signup sensitive-data detection failure in app logs (check_signup_privacy -> check_no_leaks)
LAST_MODE=signup
run_case 'signup app log leak failure' signup 'check_signup_privacy' MOCK_APP_LEAK=true MOCK_NGINX_LEAK=false
[[ $LAST_RC == 1 ]] || { echo "[$LAST_CASE] expected rc 1, got $LAST_RC" >&2; exit 1; }
[[ ! -s $LAST_CDIR/stdout ]] || { echo "[$LAST_CASE] expected empty stdout" >&2; exit 1; }
assert_no_leaks
assert_no_cleanup_log_dump
assert_cleanup_ran
grep -Fxq 'A secret value appears in container metadata or logs' "$LAST_CDIR/stderr"
assert_allowed_stderr_only sensitive-data-detected 1 '^A secret value appears in container metadata or logs$'

# Case 5: non-signup mode (flow) sensitive-data detection failure (check_no_leaks)
LAST_MODE=flow
run_case 'flow secret leak failure' flow 'check_no_leaks' MOCK_APP_LEAK=true MOCK_NGINX_LEAK=false
[[ $LAST_RC == 1 ]] || { echo "[$LAST_CASE] expected rc 1, got $LAST_RC" >&2; exit 1; }
[[ ! -s $LAST_CDIR/stdout ]] || { echo "[$LAST_CASE] expected empty stdout" >&2; exit 1; }
assert_no_leaks
assert_no_cleanup_log_dump
assert_cleanup_ran
grep -Fxq 'A secret value appears in container metadata or logs' "$LAST_CDIR/stderr"
assert_allowed_stderr_only sensitive-data-detected 1 '^A secret value appears in container metadata or logs$'

# Case 6: signup success path (exit 0, no failure output, cleanup still runs)
LAST_MODE=signup
run_case 'signup success cleanup' signup 'true' MOCK_APP_LEAK=true MOCK_NGINX_LEAK=true
[[ $LAST_RC == 0 ]] || { echo "[$LAST_CASE] expected rc 0, got $LAST_RC" >&2; exit 1; }
[[ ! -s $LAST_CDIR/stdout && ! -s $LAST_CDIR/stderr ]] || { echo "[$LAST_CASE] expected silent success" >&2; exit 1; }
assert_no_cleanup_log_dump
assert_cleanup_ran

# Case 7: signup success path where compose down fails (turns into exit 1, still removes work)
LAST_MODE=signup
run_case 'signup down failure' signup 'true' MOCK_DOWN_FAIL=true
[[ $LAST_RC == 1 ]] || { echo "[$LAST_CASE] expected rc 1, got $LAST_RC" >&2; exit 1; }
assert_no_leaks
assert_no_cleanup_log_dump
assert_cleanup_ran

# Case 8: non-signup general failure (no leak) keeps container log diagnostics
LAST_MODE=flow
run_case 'flow general failure keeps diagnostics' flow 'false' MOCK_APP_LEAK=false MOCK_NGINX_LEAK=false
[[ $LAST_RC == 1 ]] || { echo "[$LAST_CASE] expected rc 1, got $LAST_RC" >&2; exit 1; }
grep -Fq ' logs --no-color --tail 40 ' "$LAST_CDIR/docker.calls" || { echo "[$LAST_CASE] expected flow cleanup logs" >&2; exit 1; }
assert_cleanup_ran

echo 'Launch check cleanup privacy regression checks passed (8 cases)'

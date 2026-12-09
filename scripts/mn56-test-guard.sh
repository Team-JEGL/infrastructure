# shellcheck shell=bash
# Shared guard for disposable integration test environments on MN56:
# one environment at a time (global flock), owner labels on every container,
# a host memory/swap preflight, memswap limits and recovery of a partially
# stopped core (Kafka stopped, reward_db closed). Source it; do not execute it.
#
# Settings come from the environment, then from the optional KEY=VALUE file
# ${MN56_TEST_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/jegl/mn56-test.env}.
# The file is parsed, never sourced; only MN56_TEST_* keys are accepted.

guard_config_keys=(MN56_TEST_LOCK MN56_TEST_LOCK_WAIT MN56_TEST_TTL MN56_TEST_ONESHOT_TTL
  MN56_TEST_MIN_AVAILABLE_MIB MN56_TEST_MAX_SWAP_PCT MN56_TEST_MAX_TEMP_C MN56_TEST_SWAP_MIB
  MN56_TEST_PREFLIGHT MN56_TEST_CEZAR_RUNS)

guard_load_config() {
  local file=${MN56_TEST_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/jegl/mn56-test.env}
  local line key value allowed
  if [[ -r $file ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
      [[ $line =~ ^[[:space:]]*([A-Z0-9_]+)=(.*)$ ]] || continue
      key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
      value=${value%\"}; value=${value#\"}
      for allowed in "${guard_config_keys[@]}"; do
        if [[ $key == "$allowed" && -z ${!key:-} ]]; then
          printf -v "$key" '%s' "$value"
          export "${key?}"
        fi
      done
    done <"$file"
  fi
  : "${MN56_TEST_LOCK_WAIT:=0}" "${MN56_TEST_TTL:=12h}" "${MN56_TEST_ONESHOT_TTL:=2h}"
  : "${MN56_TEST_MIN_AVAILABLE_MIB:=4096}" "${MN56_TEST_MAX_SWAP_PCT:=50}" "${MN56_TEST_MAX_TEMP_C:=90}"
  : "${MN56_TEST_SWAP_MIB:=0}"
  : "${MN56_TEST_CEZAR_RUNS:=$HOME/AI/projects/*/.ai/cezar/runs:$HOME/AI/ai-team/.ai/cezar/runs}"
}

guard_lock_path() {
  local dir=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
  [[ -d $dir && -w $dir ]] || dir=${TMPDIR:-/tmp}
  printf '%s\n' "${MN56_TEST_LOCK:-$dir/mn56-test.lock}"
}

# 12h, 90m, 30s or plain seconds.
guard_seconds() {
  local value=$1
  case $value in
    *h) value=${value%h}; [[ $value =~ ^[0-9]+$ ]] && echo $((value * 3600)) ;;
    *m) value=${value%m}; [[ $value =~ ^[0-9]+$ ]] && echo $((value * 60)) ;;
    *s) value=${value%s}; [[ $value =~ ^[0-9]+$ ]] && echo "$value" ;;
    *) [[ $value =~ ^[0-9]+$ ]] && echo "$value" ;;
  esac
}

# Kernel start time of a process in clock ticks; distinguishes a reused pid.
guard_pid_start() {
  local stat
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  stat=${stat##*) }
  awk '{print $20}' <<<"$stat"
}

guard_pid_alive() {
  local pid=$1 start=${2:-}
  [[ $pid =~ ^[0-9]+$ && -d /proc/$pid ]] || return 1
  [[ -z $start || $(guard_pid_start "$pid") == "$start" ]]
}

guard_owner_run() {
  local run=${JEGL_OWNER_RUN:-${CEZ_RUN_ID:-${CEZ_TASK_ID:-manual}}}
  run=${run//[^A-Za-z0-9._-]/_}
  printf '%s\n' "${run:0:63}"
}

# A long-lived stack outlives the script that started it. Its owner is the
# nearest agent process (Claude, Codex, ...) or else the session leader.
guard_owner_pid() {
  local mode=$1 pid comm sid
  if [[ -n ${JEGL_OWNER_PID:-} ]]; then echo "$JEGL_OWNER_PID"; return; fi
  if [[ $mode == oneshot ]]; then echo "$$"; return; fi
  pid=$PPID
  while [[ $pid =~ ^[0-9]+$ ]] && (( pid > 1 )); do
    comm=$(cat "/proc/$pid/comm" 2>/dev/null) || break
    case $comm in
      claude|codex|opencode|gemini|cursor-agent|junie|copilot|kimi|antigravity|omp)
        echo "$pid"; return ;;
    esac
    pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
  done
  sid=$(ps -o sid= -p "$$" | tr -d ' ')
  if [[ $sid =~ ^[0-9]+$ ]] && (( sid > 1 )); then echo "$sid"; else echo "$PPID"; fi
}

# Holds the global lock on a file descriptor for the life of the calling shell.
# A child of mn56-test-run.sh inherits that descriptor through MN56_TEST_LOCK_FD.
guard_lock_acquire() {
  local project=$1 mode=$2 lock fd
  lock=$(guard_lock_path)
  fd=${MN56_TEST_LOCK_FD:-}
  if [[ $fd =~ ^[0-9]+$ && $(readlink "/proc/$$/fd/$fd" 2>/dev/null) == "$(realpath -m -- "$lock")" ]] &&
    flock -n "$fd"; then
    guard_lock_fd=$fd
    return 0
  fi
  exec {guard_lock_fd}>>"$lock"
  if ! flock -w "${MN56_TEST_LOCK_WAIT:-0}" "$guard_lock_fd"; then
    printf 'Another MN56 test environment holds %s.\n' "$lock" >&2
    if [[ -r $lock.owner ]]; then sed 's/^/  /' "$lock.owner" >&2; fi
    echo 'Wait for it (MN56_TEST_LOCK_WAIT=<seconds>) or stop it; see docs/mn56-test-guard.md.' >&2
    exec {guard_lock_fd}>&-
    return 3
  fi
  export MN56_TEST_LOCK_FD=$guard_lock_fd
  (
    umask 077
    printf 'project=%s\nmode=%s\nrun=%s\npid=%s\npidstart=%s\nstarted=%s\ncommand=%s\n' \
      "$project" "$mode" "$(guard_owner_run)" "$$" "$(guard_pid_start "$$")" "$(date -Is)" \
      "${0##*/} ${guard_action:-}" >"$lock.owner"
  )
}

guard_is_test_project() {
  [[ $2 == true || $1 =~ ^(mn56-test|backend-smoke|ops01a)-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]
}

# Refuses to start while any other test environment has running containers.
guard_refuse_other_sets() {
  local project=$1 other test run dir found=false
  while IFS=$'\t' read -r other test run dir; do
    [[ -n $other && $other != "$project" ]] || continue
    guard_is_test_project "$other" "$test" || continue
    if [[ $found == false ]]; then
      echo 'Refusing to start: another integration test environment is running.' >&2
      found=true
    fi
    printf '  %s owner=%s dir=%s\n' "$other" "${run:-unlabeled}" "$dir" >&2
  done < <(timeout 15 docker ps --format \
    '{{.Label "com.docker.compose.project"}}{{"\t"}}{{.Label "jegl.test"}}{{"\t"}}{{.Label "jegl.owner.run"}}{{"\t"}}{{.Label "com.docker.compose.project.working_dir"}}' | sort -u)
  if [[ $found == true ]]; then
    echo 'Stop it first, or list stale ones with: bash scripts/mn56-test-janitor.sh' >&2
    return 3
  fi
}

guard_preflight() {
  case ${MN56_TEST_PREFLIGHT:-} in
    0) return 0 ;;
    1) ;;
    *) [[ ${GITHUB_ACTIONS:-} == true ]] && return 0 ;;
  esac
  bash scripts/mn56-test-usage.sh --check --quiet
}

# Compose config JSON on stdin -> override JSON (valid YAML) with owner labels
# and memswap_limit = mem_limit + MN56_TEST_SWAP_MIB for every service.
guard_override_json() {
  jq --arg run "$1" --arg pid "$2" --arg pidstart "$3" --arg created "$4" --arg ttl "$5" \
    --arg mode "$6" --arg state "$7" --argjson swap "$(( ${MN56_TEST_SWAP_MIB:-0} * 1048576 ))" '
    (.services | to_entries | map(select(.value.mem_limit == null) | .key)) as $missing |
    if ($missing | length) > 0 then
      error("mem_limit missing for: " + ($missing | join(", ")))
    else
      {services: (.services | with_entries(.value = {
        labels: {"jegl.test": "true", "jegl.owner.run": $run, "jegl.owner.pid": $pid,
          "jegl.owner.pidstart": $pidstart, "jegl.created": $created, "jegl.ttl": $ttl,
          "jegl.mode": $mode, "jegl.state": $state},
        memswap_limit: ((.value.mem_limit | tonumber) + $swap)
      }))}
    end'
}

# guard_begin MODE PROJECT: lock, refuse others, preflight, then append the
# generated override to the caller's compose array. Idempotent per project.
guard_begin() {
  local mode=${JEGL_MODE:-$1} project=$2 out pid created ttl
  [[ ${guard_project:-} == "$project" ]] && return 0
  guard_load_config
  guard_lock_acquire "$project" "$mode" || return
  guard_refuse_other_sets "$project" || return
  guard_preflight || { echo 'Host preflight failed; see the measurements above.' >&2; return 3; }
  if [[ $mode == oneshot ]]; then ttl=$(guard_seconds "$MN56_TEST_ONESHOT_TTL"); else ttl=$(guard_seconds "$MN56_TEST_TTL"); fi
  [[ -n $ttl ]] || { echo 'MN56_TEST_TTL must look like 12h, 90m or seconds.' >&2; return 2; }
  pid=$(guard_owner_pid "$mode")
  created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  out=${RESOURCE_FIXTURES:?}/jegl-guard.yaml
  timeout 20 "${compose[@]}" config --format json |
    guard_override_json "$(guard_owner_run)" "$pid" "${JEGL_OWNER_PIDSTART:-$(guard_pid_start "$pid")}" \
      "$created" "$ttl" "$mode" "$RESOURCE_FIXTURES" >"$out.tmp"
  mv -- "$out.tmp" "$out"
  compose+=(-f "$out")
  guard_project=$project
  printf 'Test guard: %s mode=%s owner=%s pid=%s ttl=%ss\n' "$project" "$mode" "$(guard_owner_run)" "$pid" "$ttl"
}

# Re-applies an earlier override so later lifecycle commands see the same model.
guard_reuse() {
  local out=${RESOURCE_FIXTURES:?}/jegl-guard.yaml
  if [[ -r $out ]]; then compose+=(-f "$out"); fi
}

# State of a cezar run from its event log: active, ended or unknown. A run
# answered after "run stopped" may continue without a "run resumed" line, so
# any agent activity after the last terminal message counts as active.
guard_run_state() {
  local run=$1 dir file IFS=:
  [[ $run =~ ^[0-9a-f]{8}-[0-9a-f-]{27}$ ]] || { echo unknown; return; }
  for dir in $MN56_TEST_CEZAR_RUNS; do
    for file in $dir/"$run".ndjson; do
      [[ -r $file ]] || continue
      awk '
        /"type":"lifecycle","message":"run (finished|failed|stopped|closed)/ { s = "ended"; next }
        /"type":"lifecycle","message":"run (started|resumed)/ { s = "active"; next }
        /"type":"(lifecycle|session\.ended|step-end)"/ { next }
        NF && s == "ended" { s = "active" }
        END { print (s ? s : "unknown") }' "$file"
      return
    done
  done
  echo unknown
}

# Restarts a stopped Kafka while the rest of the project runs and reopens a
# closed reward_db. Interrupted E2E runs (--core) can leave both behind.
# guard_repair_project PROJECT [--dry-run]; prints what it found.
guard_repair_project() {
  local project=$1 dry=${2:-} kafka postgres allow
  postgres=$(timeout 10 docker ps -q --filter "label=com.docker.compose.project=$project" \
    --filter label=com.docker.compose.service=postgres)
  [[ -n $postgres ]] || return 0
  kafka=$(timeout 10 docker ps -aq --filter "label=com.docker.compose.project=$project" \
    --filter label=com.docker.compose.service=kafka --filter status=exited)
  if [[ -n $kafka ]]; then
    printf '%s: Kafka is stopped while PostgreSQL runs\n' "$project"
    [[ $dry == --dry-run ]] || timeout 60 docker start "$kafka" >/dev/null
  fi
  allow=$(timeout 15 docker exec -u postgres "$postgres" psql -XAt -d postgres \
    -c "SELECT datallowconn FROM pg_database WHERE datname = 'reward_db'" 2>/dev/null || true)
  if [[ $allow == f ]]; then
    printf '%s: reward_db refuses connections\n' "$project"
    [[ $dry == --dry-run ]] ||
      timeout 15 docker exec -u postgres "$postgres" psql -XAtq -d postgres \
        -c 'ALTER DATABASE reward_db ALLOW_CONNECTIONS true'
  fi
}

# EXIT handler for a long-lived start: tear the half-started project down
# (volumes kept) on failure, or repair an inherited partial core on success.
guard_on_exit() {
  local rc=$?
  trap - EXIT
  if [[ -n ${guard_project:-} && ${stack_started:-false} == true ]]; then
    if (( rc != 0 )); then
      printf 'Start failed (%s); removing containers of %s, keeping volumes.\n' "$rc" "$guard_project" >&2
      timeout 120 "${compose[@]}" down --remove-orphans >&2 || true
    else
      guard_repair_project "$guard_project" || rc=1
    fi
  fi
  exit "$rc"
}

guard_traps() {
  trap guard_on_exit EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

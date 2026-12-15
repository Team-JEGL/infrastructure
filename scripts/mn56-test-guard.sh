# shellcheck shell=bash
# Shared guard for disposable integration test environments on MN56:
# one environment at a time (global flock), owner labels on every container,
# a host memory/swap preflight, memswap limits and recovery of a partially
# stopped core (Kafka stopped, reward_db closed). Source it; do not execute it.
#
# Settings come from the environment, then from the optional KEY=VALUE file
# ${MN56_TEST_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/jegl/mn56-test.env}.
# The file is parsed, never sourced; only MN56_TEST_* keys are accepted.
# A caller may set guard_min_available_default before guard_begin to change
# the MN56_TEST_MIN_AVAILABLE_MIB default for its set (environment and file win).

guard_config_keys=(MN56_TEST_LOCK_WAIT MN56_TEST_TTL MN56_TEST_ONESHOT_TTL
  MN56_TEST_MIN_AVAILABLE_MIB MN56_TEST_MAX_SWAP_PCT MN56_TEST_MAX_TEMP_C MN56_TEST_SWAP_MIB
  MN56_TEST_PREFLIGHT MN56_TEST_CEZAR_RUNS MN56_TEST_AGENT_TMP MN56_TEST_AGENT_TMP_AGE)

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
  : "${MN56_TEST_MIN_AVAILABLE_MIB:=${guard_min_available_default:-4096}}" "${MN56_TEST_MAX_SWAP_PCT:=50}" "${MN56_TEST_MAX_TEMP_C:=90}"
  : "${MN56_TEST_SWAP_MIB:=0}"
  : "${MN56_TEST_CEZAR_RUNS:=$HOME/AI/projects/*/.ai/cezar/runs:$HOME/AI/ai-team/.ai/cezar/runs}"
  : "${MN56_TEST_AGENT_TMP:=$HOME/.cache/agent-tmp}" "${MN56_TEST_AGENT_TMP_AGE:=24h}"
}

# Fixed per-user state directory: the same for every login session, cezar
# agent and systemd user unit. Not under /run/user (gone after logout) or TMPDIR.
guard_state_dir() {
  local dir=$HOME/.local/state/mn56-test
  (umask 077; mkdir -p -- "$dir")
  printf '%s\n' "$dir"
}

# MN56_TEST_LOCK is honoured only in offline-check mode (MN56_TEST_OFFLINE=1);
# real runs always share the one fixed lock.
guard_lock_path() {
  if [[ -n ${MN56_TEST_LOCK:-} && ${MN56_TEST_OFFLINE:-} == 1 ]]; then
    printf '%s\n' "$MN56_TEST_LOCK"
  else
    printf '%s\n' "$(guard_state_dir)/lock"
  fi
}

guard_boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null; }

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

# Owner process of a labelled project: alive, dead or unknown. Without a start
# time, or after a reboot (other boot id), a pid cannot be judged: unknown.
guard_owner_state() {
  local pid=$1 start=$2 boot=$3
  if [[ ! $pid =~ ^[0-9]+$ || -z $start || -z $boot || $boot != "$(guard_boot_id)" ]]; then
    echo unknown
  elif guard_pid_alive "$pid" "$start"; then
    echo alive
  else
    echo dead
  fi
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
  (umask 077; : >>"$lock")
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
# Fails closed: if Docker cannot be listed, nothing starts.
guard_refuse_other_sets() {
  local project=$1 other test run dir found=false listing
  if ! listing=$(timeout 15 docker ps --format \
    '{{.Label "com.docker.compose.project"}}{{"\t"}}{{.Label "jegl.test"}}{{"\t"}}{{.Label "jegl.owner.run"}}{{"\t"}}{{.Label "com.docker.compose.project.working_dir"}}'); then
    echo 'Refusing to start: running containers could not be listed (Docker error or timeout).' >&2
    return 3
  fi
  while IFS=$'\t' read -r other test run dir; do
    [[ -n $other && $other != "$project" ]] || continue
    guard_is_test_project "$other" "$test" || continue
    if [[ $found == false ]]; then
      echo 'Refusing to start: another integration test environment is running.' >&2
      found=true
    fi
    printf '  %s owner=%s dir=%s\n' "$other" "${run:-unlabeled}" "$dir" >&2
  done < <(sort -u <<<"$listing")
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
  # Pass the floor chosen for this set; the child reloads the rest itself.
  MN56_TEST_MIN_AVAILABLE_MIB=$MN56_TEST_MIN_AVAILABLE_MIB bash scripts/mn56-test-usage.sh --check --quiet
}

# Compose config JSON on stdin -> override JSON (valid YAML) with owner labels
# and memswap_limit = mem_limit + MN56_TEST_SWAP_MIB for every service.
guard_override_json() {
  jq --arg run "$1" --arg pid "$2" --arg pidstart "$3" --arg created "$4" --arg ttl "$5" \
    --arg mode "$6" --arg state "$7" --arg boot "${8:-}" --argjson swap "$(( ${MN56_TEST_SWAP_MIB:-0} * 1048576 ))" '
    (.services | to_entries | map(select(.value.mem_limit == null) | .key)) as $missing |
    if ($missing | length) > 0 then
      error("mem_limit missing for: " + ($missing | join(", ")))
    else
      {services: (.services | with_entries(.value = {
        labels: {"jegl.test": "true", "jegl.owner.run": $run, "jegl.owner.pid": $pid,
          "jegl.owner.pidstart": $pidstart, "jegl.created": $created, "jegl.ttl": $ttl,
          "jegl.mode": $mode, "jegl.state": $state, "jegl.boot": $boot},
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
  umask 077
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
      "$created" "$ttl" "$mode" "$RESOURCE_FIXTURES" "$(guard_boot_id)" >"$out.tmp"
  mv -- "$out.tmp" "$out"
  compose+=(-f "$out")
  guard_project=$project
  guard_preexisting=$(timeout 15 docker ps -q --filter "label=com.docker.compose.project=$project" | wc -l)
  # interface recreates Kafka UI under a context path; remember how it ran.
  guard_kafka_ui_before=$(guard_kafka_ui_path "$project")
  guard_interface_before=$(guard_interface_count "$project")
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
# guard_repair_project PROJECT [--dry-run]: reports findings; returns 1 when a
# check or a repair fails, so callers never mistake an error for "healthy".
guard_repair_project() {
  local project=$1 dry=${2:-} kafka postgres allow rc=0
  postgres=$(timeout 10 docker ps -q --filter "label=com.docker.compose.project=$project" \
    --filter label=com.docker.compose.service=postgres) || {
    printf '%s: cannot list PostgreSQL containers\n' "$project" >&2; return 1; }
  [[ -n $postgres ]] || return 0
  kafka=$(timeout 10 docker ps -aq --filter "label=com.docker.compose.project=$project" \
    --filter label=com.docker.compose.service=kafka --filter status=exited) || {
    printf '%s: cannot list Kafka containers\n' "$project" >&2; return 1; }
  if [[ -n $kafka ]]; then
    printf '%s: Kafka is stopped while PostgreSQL runs\n' "$project"
    if [[ $dry != --dry-run ]] && ! timeout 60 docker start "$kafka" >/dev/null; then
      printf '%s: restarting Kafka failed\n' "$project" >&2
      rc=1
    fi
  fi
  if ! allow=$(guard_reward_allow "$postgres"); then
    printf '%s: could not read reward_db state: %s\n' "$project" "$allow" >&2
    return 1
  fi
  if [[ $allow == f ]]; then
    printf '%s: reward_db refuses connections\n' "$project"
    if [[ $dry != --dry-run ]]; then
      timeout 15 docker exec -u postgres "$postgres" psql -XAtq -v ON_ERROR_STOP=1 -d postgres \
        -c 'ALTER DATABASE reward_db ALLOW_CONNECTIONS true' || true
      allow=$(guard_reward_allow "$postgres") || true
      if [[ $allow != t ]]; then
        printf '%s: reopening reward_db failed (state: %s)\n' "$project" "$allow" >&2
        rc=1
      else
        printf '%s: reward_db reopened\n' "$project"
      fi
    fi
  fi
  return "$rc"
}

# Prints t or f (reward_db absent counts as t); on error prints the message and fails.
guard_reward_allow() {
  local out
  if ! out=$(timeout 15 docker exec -u postgres "$1" psql -XAt -v ON_ERROR_STOP=1 -d postgres \
    -c "SELECT coalesce((SELECT datallowconn FROM pg_database WHERE datname = 'reward_db'), true)" 2>&1); then
    printf '%s\n' "${out//$'\n'/ }"
    return 1
  fi
  [[ $out == t || $out == f ]] || { printf 'unexpected answer %s\n' "$out"; return 1; }
  printf '%s\n' "$out"
}

# Marks that containers are about to change; the one-shot wrapper only cleans
# up after this point, so a refused start never tears down anything.
guard_mark_started() {
  stack_started=true
  if [[ -n ${guard_project:-} ]]; then
    (umask 077; printf '%s\n' "$guard_project" >"${RESOURCE_FIXTURES:?}/jegl-started")
  fi
}

# Kafka UI of PROJECT: "absent" (not running), "plain" or its context path.
guard_kafka_ui_path() {
  local id env
  id=$(timeout 10 docker ps -q --filter "label=com.docker.compose.project=$1" \
    --filter label=com.docker.compose.service=kafka-ui) || { echo unknown; return; }
  [[ -n $id ]] || { echo absent; return; }
  # A failed inspect is "unknown", never "plain": restoring from a guess is worse than not.
  env=$(timeout 10 docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id") || { echo unknown; return; }
  [[ -n $env ]] || { echo unknown; return; }
  env=$(sed -n 's/^SERVER_SERVLET_CONTEXT_PATH=//p' <<<"$env")
  echo "${env:-plain}"
}

# Running integration-interface containers of PROJECT, or "unknown".
guard_interface_count() {
  local ids
  ids=$(timeout 10 docker ps -q --filter "label=com.docker.compose.project=$1" \
    --filter label=com.docker.compose.service=integration-interface) || { echo unknown; return; }
  grep -c . <<<"$ids" || true
}

# interface may recreate Kafka UI only when its current state is known; with an
# unknown state (inspect failed) nothing is changed and the action fails.
guard_interface_precheck() {
  if [[ ${guard_kafka_ui_before:-unknown} == unknown || ${guard_interface_before:-unknown} == unknown ]]; then
    printf 'Kafka UI or interface state of %s could not be read; not changing Kafka UI.\n' "${guard_project:-?}" >&2
    return 3
  fi
}

# Undo a failed interface on a stack that already ran. Fail-closed: when the
# earlier Kafka UI state could not be read, or the interface already ran before
# this attempt (a retry), nothing is removed or recreated; the result is checked.
guard_undo_interface() {
  local -a base=()
  local arg previous=${guard_kafka_ui_before:-unknown} had=${guard_interface_before:-unknown} now
  local guard_file=${RESOURCE_FIXTURES:?}/jegl-guard.yaml
  if [[ $previous == unknown || $had == unknown ]]; then
    echo 'The Kafka UI or interface state before this attempt is unknown; leaving the stack as it is.' >&2
    return 1
  fi
  if (( had > 0 )); then
    echo 'The integration interface already ran before this attempt; keeping it and Kafka UI.' >&2
  else
    # The model without "-f compose.mn56-interface.yaml". The guard override lists
    # integration-interface too (labels only), which compose rejects without the
    # overlay, so the base model uses a copy without that service.
    for arg in "${compose[@]}"; do
      if [[ $arg == compose.mn56-interface.yaml ]]; then unset 'base[-1]'; continue; fi
      if [[ $arg == "$guard_file" ]]; then
        jq 'del(.services["integration-interface"])' "$guard_file" >"$guard_file.base" || return
        arg=$guard_file.base
      fi
      base+=("$arg")
    done
    timeout 60 "${compose[@]}" rm -sf integration-interface >&2 || true
    case $previous in
      absent) timeout 60 "${compose[@]}" rm -sf kafka-ui >&2 || true ;;
      plain) timeout 90 "${base[@]}" up -d --no-deps --force-recreate kafka-ui >&2 || true ;;
      *) ;;  # Kafka UI already ran under the interface path: same model, nothing to undo.
    esac
  fi
  now=$(guard_kafka_ui_path "$guard_project")
  printf 'Kafka UI before: %s, after undo: %s\n' "$previous" "$now" >&2
  [[ $now != unknown && $now == "$previous" ]]
}

# EXIT handler for a long-lived start: tear the half-started project down
# (volumes kept) on failure, or repair an inherited partial core on success.
guard_on_exit() {
  local rc=$?
  trap - EXIT
  if [[ -n ${guard_project:-} && ${stack_started:-false} == true ]]; then
    if (( rc != 0 )) && [[ ${guard_action:-start} == interface && ${guard_preexisting:-0} -gt 0 ]]; then
      # The stack was already running: undo only what interface changed.
      printf 'Interface failed (%s); restoring Kafka UI and removing integration-interface in %s.\n' \
        "$rc" "$guard_project" >&2
      guard_undo_interface || echo 'Kafka UI could not be restored; see above.' >&2
    elif (( rc != 0 )); then
      printf '%s failed (%s); removing containers of %s, keeping volumes.\n' "${guard_action:-start}" "$rc" "$guard_project" >&2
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

# Agent scratch directories older than MN56_TEST_AGENT_TMP_AGE in /tmp and in
# MN56_TEST_AGENT_TMP: owned by the current user, no file inside modified
# since, and not a cwd, root, open file, mapping or container mount of any
# process. Prints "KiB<TAB>path" per candidate. Never deletes.
guard_agent_tmp_candidates() {
  local age now root entry newest name used
  age=$(guard_seconds "$MN56_TEST_AGENT_TMP_AGE") || return 1
  now=$(date +%s)
  used=$({
    for entry in /proc/[0-9]*; do
      readlink "$entry/cwd" "$entry/root"
      find "$entry/fd" -mindepth 1 -maxdepth 1 -printf '%l\n'
      awk '$6 ~ /^\// {print $6}' "$entry/maps"
    done 2>/dev/null
    timeout 15 docker ps -q 2>/dev/null | xargs -r timeout 15 docker inspect \
      -f '{{range .Mounts}}{{println .Source}}{{end}}' 2>/dev/null
  } | sort -u)
  for root in /tmp "$MN56_TEST_AGENT_TMP"; do
    [[ -d $root ]] || continue
    for entry in "$root"/* "$root"/.[!.]*; do
      [[ -e $entry && ! -L $entry && ! -S $entry && -O $entry ]] || continue
      name=${entry##*/}
      case $name in
        agent|claude-*|tmux-*|.X*|.ICE-unix|.font-unix|systemd-*|snap-private-tmp|node-compile-cache) continue ;;
      esac
      newest=$(find "$entry" -xdev -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1)
      newest=${newest%.*}
      if [[ -z $newest ]] || (( now - newest <= age )); then continue; fi
      if awk -v e="$entry" '$0 == e || index($0, e "/") == 1 {found = 1; exit} END {exit !found}' <<<"$used"; then
        continue
      fi
      printf '%s\t%s\n' "$(du -xsk -- "$entry" 2>/dev/null | cut -f1)" "$entry"
    done
  done
}

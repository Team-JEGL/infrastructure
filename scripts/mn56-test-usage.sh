#!/usr/bin/env bash
# One-shot measurement of integration test environments and host pressure.
# --check exits 1 when available memory, swap use or temperature cross the
# configured limits (MN56_TEST_MIN_AVAILABLE_MIB, MN56_TEST_MAX_SWAP_PCT,
# MN56_TEST_MAX_TEMP_C). No resident process; nothing is changed.
set -euo pipefail
umask 077

usage() { echo 'Usage: bash scripts/mn56-test-usage.sh [--check] [--quiet]'; }
check=false quiet=false
for option in "$@"; do
  case $option in
    --check) check=true ;;
    --quiet) quiet=true ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/mn56-test-guard.sh
source scripts/mn56-test-guard.sh
guard_load_config

# shellcheck disable=SC2059 # say takes a printf format like printf.
say() { if [[ $quiet == false ]]; then printf "$@"; fi; }
meminfo() { awk -v key="$1:" '$1 == key {print int($2 / 1024)}' /proc/meminfo; }

# Highest temperature in degrees Celsius with its sensor name, if any.
max_temp() {
  local file name value best=-1 best_name=
  for file in /sys/class/hwmon/hwmon*/temp*_input /sys/class/thermal/thermal_zone*/temp; do
    [[ -r $file ]] || continue
    value=$(cat "$file" 2>/dev/null) || continue
    [[ $value =~ ^[0-9]+$ ]] || continue
    if [[ $file == */hwmon/* ]]; then name=$(cat "${file%/*}/name"); else name=$(cat "${file%/*}/type"); fi
    if (( value > best )); then best=$value best_name=$name; fi
  done
  if (( best >= 0 )); then printf '%d %s\n' $((best / 1000)) "$best_name"; fi
}

available=$(meminfo MemAvailable) total=$(meminfo MemTotal) shmem=$(meminfo Shmem)
swap_total=$(meminfo SwapTotal) swap_free=$(meminfo SwapFree)
swap_used=$((swap_total - swap_free))
swap_pct=0
if (( swap_total > 0 )); then swap_pct=$((100 * swap_used / swap_total)); fi
read -r temp temp_name < <(max_temp || true) || true

say 'Host %s\n' "$(date -Is)"
say '  Memory: %s MiB available of %s MiB (shmem/tmpfs resident %s MiB)\n' "$available" "$total" "$shmem"
say '  Swap: %s MiB used of %s MiB (%s%%)\n' "$swap_used" "$swap_total" "$swap_pct"
if [[ $(stat -f -c %T /tmp 2>/dev/null) == tmpfs ]]; then
  say '  /tmp (tmpfs, swappable): %s used\n' "$(df -h --output=used /tmp | tail -1 | tr -d ' ')"
fi
if [[ -d $MN56_TEST_AGENT_TMP ]]; then
  say '  Agent scratch %s (disk): %s\n' "$MN56_TEST_AGENT_TMP" "$(du -sh -- "$MN56_TEST_AGENT_TMP" 2>/dev/null | cut -f1)"
else
  say '  Agent scratch %s: not created (TMPDIR still on /tmp?)\n' "$MN56_TEST_AGENT_TMP"
fi
if [[ -n ${temp:-} ]]; then
  say '  Temperature: %s °C (%s)\n' "$temp" "$temp_name"
elif [[ $check == true ]]; then
  echo 'Temperature sensor unavailable; the temperature limit is not checked.' >&2
else
  say '  Temperature: unavailable\n'
fi
say '  Load: %s\n' "$(cut -d ' ' -f 1-3 /proc/loadavg)"

if docker_ps=$(timeout 15 docker ps --no-trunc --format \
  '{{.ID}}{{"\t"}}{{.Label "com.docker.compose.project"}}{{"\t"}}{{.Label "jegl.test"}}{{"\t"}}{{.Label "jegl.owner.run"}}' 2>/dev/null); then
  declare -A mem=() swp=() count=() owner=()
  while IFS=$'\t' read -r id project test run; do
    [[ -n $id ]] || continue
    guard_is_test_project "$project" "$test" || continue
    cg=/sys/fs/cgroup/system.slice/docker-$id.scope
    if [[ -r $cg/memory.current ]]; then
      mem[$project]=$(( ${mem[$project]:-0} + $(cat "$cg/memory.current") / 1048576 ))
      swp[$project]=$(( ${swp[$project]:-0} + $(cat "$cg/memory.swap.current" 2>/dev/null || echo 0) / 1048576 ))
    fi
    count[$project]=$(( ${count[$project]:-0} + 1 ))
    owner[$project]=${run:-unlabeled}
  done <<<"$docker_ps"
  say 'Test environments (running containers): %s\n' "${#count[@]}"
  for project in "${!count[@]}"; do
    say '  %s containers=%s RAM=%s MiB swap=%s MiB owner=%s\n' "$project" "${count[$project]}" \
      "${mem[$project]:-?}" "${swp[$project]:-?}" "${owner[$project]}"
  done
else
  say 'Test environments: Docker is not reachable (agent shells may need: sg docker -c "...").\n'
fi

[[ $check == true ]] || exit 0
failed=0
if (( available < MN56_TEST_MIN_AVAILABLE_MIB )); then
  printf 'Preflight: %s MiB available is below MN56_TEST_MIN_AVAILABLE_MIB=%s.\n' "$available" "$MN56_TEST_MIN_AVAILABLE_MIB" >&2
  failed=1
fi
if (( swap_pct > MN56_TEST_MAX_SWAP_PCT )); then
  printf 'Preflight: swap use %s%% exceeds MN56_TEST_MAX_SWAP_PCT=%s (%s MiB used).\n' "$swap_pct" "$MN56_TEST_MAX_SWAP_PCT" "$swap_used" >&2
  failed=1
fi
if [[ -n ${temp:-} ]] && (( temp > MN56_TEST_MAX_TEMP_C )); then
  printf 'Preflight: %s °C (%s) exceeds MN56_TEST_MAX_TEMP_C=%s.\n' "$temp" "$temp_name" "$MN56_TEST_MAX_TEMP_C" >&2
  failed=1
fi
exit "$failed"

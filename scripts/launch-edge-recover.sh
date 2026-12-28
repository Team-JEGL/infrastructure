#!/usr/bin/env bash
set -euo pipefail
umask 077
state=${STATE_DIRECTORY:?}
approval=${EDGE_APPROVAL:-/etc/launch/edge-recovery.enabled}
[[ -f $approval ]] || exit 0
if (( $# )); then
  # CI passes the complete Compose command including the stand-in override.
  app=("$@")
else
  app=(docker compose --env-file "${RELEASE:?}/release.env" --env-file OPS.env -p ggyaal-launch
       -f compose.launch-data.yaml -f compose.launch.yaml --profile tunnel)
fi
admin=()
if (( EUID != 0 )); then admin=(sudo -n); fi
bounded() { timeout -k 3 10 "$@" </dev/null; }

# Exit the entire check on absent/stopped containers or inspection errors.
inactive=0
snapshot() {
  local service id info
  ids=()
  nets=()
  for service in nginx cloudflared; do
    id=$(bounded "${app[@]}" ps -aq "$service")
    [[ -n $id ]] || exit "$inactive"
    [[ $id =~ ^[a-f0-9]+$ ]] || exit 1
    info=$(bounded docker inspect -f '{{.State.Status}} {{.State.Pid}}' "$id")
    case $info in
      running\ *) ;;
      exited\ *|paused\ *|created\ *|restarting\ *|dead\ *|removing\ *) exit "$inactive" ;;
      *) exit 1 ;;
    esac
    pid=${info#* }
    [[ $pid =~ ^[1-9][0-9]*$ ]] || exit 1
    ids+=("$id")
    nets+=("$(bounded "${admin[@]}" readlink "/proc/$pid/ns/net")")
    [[ -n ${nets[-1]} ]] || exit 1
  done
}
probe() {
  snapshot
  healthy=no
  if [[ ${nets[0]} != "${nets[1]}" ]]; then return 0; fi
  local status rc
  if status=$(bounded "${admin[@]}" nsenter -t "$pid" -n curl -s --noproxy '*' --max-time 5     -H 'Host: ggyaal.com' -H 'X-Forwarded-Proto: https' -H 'CF-Ray: probe'     -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/); then
    case $status in
      200|503) healthy=yes ;;
      [1-5][0-9][0-9]) ;;
      *) exit 1 ;;
    esac
  else
    rc=$?
    case $rc in 7|28|52|56) ;; *) exit "$rc" ;; esac
  fi
}
probe
[[ $healthy == no ]] || exit 0
first="${ids[*]}"
sleep 3
probe
[[ $healthy == no && ${ids[*]} == "$first" ]] || exit 0
exec 9>"$state/lock"
flock -n -E 75 9 || { rc=$?; if (( rc == 75 )); then exit 0; fi; exit "$rc"; }
probe
[[ $healthy == no && ${ids[*]} == "$first" && -f $approval ]] || exit 0
now=$(date +%s)
recent=()
if [[ -f $state/attempts ]]; then
  while read -r stamp; do
    [[ $stamp =~ ^[0-9]+$ ]] || exit 1
    if (( stamp > now - 3600 )); then recent+=("$stamp"); fi
  done <"$state/attempts"
fi
if (( ${#recent[@]} >= 3 )); then
  echo EDGE_RECOVERY_RATE_LIMIT >&2
  exit 1
fi
printf '%s\n' "${recent[@]}" "$now" >"$state/attempts.new"
mv "$state/attempts.new" "$state/attempts"
[[ -f $approval ]] || exit 0
timeout -k 5 120 "${app[@]}" up -d --no-deps --wait --wait-timeout 100 --force-recreate nginx cloudflared </dev/null
inactive=1
probe
[[ $healthy == yes ]]

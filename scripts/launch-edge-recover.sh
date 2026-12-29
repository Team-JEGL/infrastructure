#!/usr/bin/env bash
set -euo pipefail
umask 077
state=${STATE_DIRECTORY:?}
approval=${EDGE_APPROVAL:-/etc/launch/edge-recovery.enabled}
check_approval() {
  local metadata
  if [[ ! -e $approval && ! -L $approval ]]; then exit 0; fi
  [[ -f $approval && ! -L $approval ]] || exit 1
  metadata=$(stat -c '%u %a' -- "$approval")
  [[ $metadata =~ ^0\ [0-7]{1,2}[0145][0145]$ ]] || exit 1
}
check_approval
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

# Never contact docker.socket while the daemon is down.
docker_active() { bounded systemctl is-active --quiet docker.service; }
docker_active || exit 0
query() {
  docker_active || return 1
  bounded "$@"
}
result=0
probe() {
  local service id info pid inactive=no
  local -a nets=()
  healthy=no
  ids=()
  for service in nginx cloudflared; do
    id=$(query "${app[@]}" ps -aq "$service")
    ids+=("${id:-missing}")
    if [[ -z $id ]]; then inactive=yes; continue; fi
    [[ $id =~ ^[a-f0-9]+$ ]] || exit 1
    info=$(query docker inspect -f '{{.State.Status}} {{.State.Pid}}' "$id")
    case $info in
      running\ *) ;;
      exited\ *|paused\ *|created\ *|restarting\ *|dead\ *|removing\ *) inactive=yes; continue ;;
      *) exit 1 ;;
    esac
    pid=${info#* }
    [[ $pid =~ ^[1-9][0-9]*$ ]] || exit 1
    nets+=("$(bounded "${admin[@]}" readlink "/proc/$pid/ns/net")")
    [[ -n ${nets[-1]} ]] || exit 1
  done
  if [[ $inactive == yes ]]; then
    if (( result == 0 )); then echo EDGE_INACTIVE >&2; fi
    result=1
    return 0
  fi
  if [[ ${nets[0]} != "${nets[1]}" ]]; then return 0; fi
  local status rc
  if status=$(bounded "${admin[@]}" nsenter -t "$pid" -n curl -s --noproxy '*' --max-time 5 \
    -H 'Host: ggyaal.com' -H 'X-Forwarded-Proto: https' -H 'CF-Ray: probe' \
    -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/); then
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
[[ $healthy == no && ${ids[*]} == "$first" ]] || exit "$result"
exec 9>"$state/lock"
flock -n -E 75 9 || { rc=$?; if (( rc == 75 )); then exit "$result"; fi; exit "$rc"; }
probe
[[ $healthy == no && ${ids[*]} == "$first" ]] || exit "$result"
check_approval
now=$(date +%s)
recent=()
if [[ -e $state/attempts || -L $state/attempts ]]; then
  [[ -f $state/attempts && ! -L $state/attempts && -s $state/attempts ]] || exit 1
  while IFS= read -r stamp || [[ -n $stamp ]]; do
    [[ $stamp =~ ^[1-9][0-9]{0,10}$ ]] || exit 1
    if (( stamp > now - 3600 )); then recent+=("$stamp"); fi
  done <"$state/attempts"
fi
if (( ${#recent[@]} >= 3 )); then
  echo EDGE_RECOVERY_RATE_LIMIT >&2
  exit 1
fi
printf '%s\n' "${recent[@]}" "$now" >"$state/attempts.new"
mv "$state/attempts.new" "$state/attempts"
docker_active
check_approval
timeout -k 5 120 "${app[@]}" up -d --no-deps --wait --wait-timeout 100 --force-recreate nginx cloudflared </dev/null
probe
[[ $healthy == yes ]]
exit "$result"

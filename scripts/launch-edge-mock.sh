#!/usr/bin/env bash
set -euo pipefail
export STATE_DIRECTORY EDGE_APPROVAL
STATE_DIRECTORY=$(mktemp -d)
trap 'rm -rf "$STATE_DIRECTORY"' EXIT
script=$PWD/scripts/launch-edge-recover.sh
cd "$STATE_DIRECTORY"
EDGE_APPROVAL=$PWD/enabled
export PATH="$PWD:$PATH"
cat > docker <<'MOCK'
#!/usr/bin/env bash
set -eu
echo "$*" >>calls
case $1 in
  compose)
    case $2 in
      ps)
        case $mode in
          error) exit 42 ;;
          hang) /bin/sleep 30 ;;
        esac
        if [[ $4 == nginx ]]; then
          echo a
        elif [[ $mode == missing && ! -e fixed ]]; then
          exit 0
        elif [[ $mode == changed && -e locked ]]; then
          echo c
        else echo b; fi ;;
      up)
        [[ $* == 'compose up -d --no-deps --wait --wait-timeout 100 --force-recreate nginx cloudflared' ]]
        echo up >>ups
        if [[ $mode == fail ]]; then touch created; exit 43; fi
        /bin/sleep 0.2
        if [[ $mode != broken ]]; then touch fixed; fi ;;
      *) exit 2 ;;
    esac ;;
  inspect)
    if [[ $4 == a ]]; then
      if [[ $mode == restarting && ! -e fixed ]]; then echo 'restarting 0'; else echo 'running 1'; fi
    elif [[ -e created && ! -e fixed ]]; then echo 'created 0'
    elif [[ $mode == exited && ! -e fixed ]]; then echo 'exited 0'
    else echo 'running 2'; fi ;;
  *) exit 2 ;;
esac
MOCK
cat > readlink <<'MOCK'
#!/bin/bash
if [[ $mode == split && $1 == /proc/2/ns/net && ! -f fixed ]]; then echo other; else echo shared; fi
MOCK
cat > nsenter <<'MOCK'
#!/bin/bash
echo probe >>probes
if [[ -f fixed ]]; then echo 200; exit; fi
case $mode in
  healthy) echo 200 ;;
  closed) echo 503 ;;
  transient) touch fixed; exit 7 ;;
  recovered) if [[ -e locked ]]; then echo 200; else exit 28; fi ;;
  *) exit 28 ;;
esac
MOCK
cat > flock <<'MOCK'
#!/bin/bash
/usr/bin/flock "$@" || exit $?
touch locked
if [[ $mode == revoke ]]; then rm enabled; fi
MOCK
cat > ./mv <<'MOCK'
#!/bin/bash
/usr/bin/mv "$@" || exit $?
if [[ $mode == late ]]; then rm enabled; fi
MOCK
cat > stat <<'MOCK'
#!/bin/bash
# Model root ownership without requiring privileged local tests.
if [[ $mode == foreign ]]; then echo '123 600'; else echo "0 $(/usr/bin/stat -c %a enabled)"; fi
MOCK
# shellcheck disable=SC2016
printf '#!/bin/bash\n[[ $mode != offline ]]\n' >systemctl
printf '#!/bin/bash\nshift\nexec "$@"\n' >sudo
printf '#!/bin/bash\nexit 0\n' >./sleep
chmod +x docker readlink nsenter sudo sleep flock mv stat systemctl
run() { mode=$1 bash "$script" docker compose; }
expect_failure() {
  local rc=0
  run "$1" 2>err || rc=$?
  [[ $rc == "$2" ]]
}
reset_case() {
  rm -f fixed locked created attempts enabled calls probes
  : >ups
  touch enabled
  chmod 600 enabled
}
reset_case
rm enabled
run split
ln -s ups enabled
expect_failure split 1
rm enabled
touch enabled
chmod 666 enabled
expect_failure split 1
chmod 600 enabled
expect_failure foreign 1
run offline
[[ ! -e calls ]]
for scenario in healthy transient closed recovered changed revoke late; do
  reset_case
  run "$scenario"
  [[ ! -s ups ]]
  case $scenario in
    transient) [[ $(wc -l <probes) == 2 && ! -e locked ]] ;;
    recovered) [[ $(wc -l <probes) == 3 && -e locked ]] ;;
    revoke) [[ ! -e attempts && ! -e enabled ]] ;;
    late) [[ -s attempts && ! -e enabled ]] ;;
  esac
done
for scenario in exited missing restarting; do
  reset_case
  expect_failure "$scenario" 1
  grep -qx EDGE_INACTIVE err
  [[ -e fixed && $(wc -l <ups) == 1 ]]
done
reset_case
expect_failure fail 43
[[ -e created ]]
expect_failure retry 1
grep -qx EDGE_INACTIVE err
[[ -e fixed && $(wc -l <attempts) == 2 ]]
run retry
[[ $(wc -l <ups) == 2 ]]
reset_case
expect_failure broken 1
[[ $(wc -l <probes) == 4 ]]
reset_case
: >attempts
expect_failure down 1
echo invalid >attempts
expect_failure down 1
[[ ! -s ups ]]
reset_case
expect_failure error 42
expect_failure hang 124
[[ ! -s ups ]]
run split
[[ $(wc -l <ups) == 1 ]]
rm fixed
run down & worker=$!
run down
wait "$worker"
[[ $(wc -l <ups) == 2 ]]
rm fixed
expect_failure fail 43
expect_failure down 1
grep -Fx EDGE_RECOVERY_RATE_LIMIT err
[[ $(wc -l <ups) == 3 ]]
echo 1 >attempts
expect_failure down 1
grep -qx EDGE_INACTIVE err
[[ $(wc -l <ups) == 4 ]]
echo 'PASS edge recovery mocks'

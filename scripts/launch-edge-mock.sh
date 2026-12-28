#!/usr/bin/env bash
set -euo pipefail
export STATE_DIRECTORY EDGE_APPROVAL
STATE_DIRECTORY=$(mktemp -d)
trap 'rm -rf "$STATE_DIRECTORY"' EXIT
cd_script=$PWD/scripts/launch-edge-recover.sh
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
          missing) exit 0 ;;
        esac
        if [[ $4 == nginx ]]; then echo a; else echo b; fi ;;
      up)
        [[ $* == 'compose up -d --no-deps --wait --wait-timeout 100 --force-recreate nginx cloudflared' ]]
        echo up >>ups
        if [[ $mode == fail ]]; then exit 43; fi
        /bin/sleep 0.2
        touch fixed ;;
      *) exit 2 ;;
    esac ;;
  inspect)
    if [[ $4 == a ]]; then echo 'running 1'
    elif [[ $mode == stopped ]]; then echo 'exited 0'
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
if [[ -f fixed ]]; then echo 200; exit; fi
case $mode in
  closed) echo 503 ;;
  down|fail) exit 28 ;;
  transient) touch fixed; exit 7 ;;
  *) echo 200 ;;
esac
MOCK
printf '#!/bin/bash\nshift\nexec "$@"\n' >sudo
printf '#!/bin/bash\nexit 0\n' >./sleep
chmod +x docker readlink nsenter sudo sleep
run() { mode=$1 bash "$cd_script" docker compose; }
expect_failure() {
  local rc=0
  run "$1" 2>err || rc=$?
  [[ $rc == "$2" ]]
}
: >ups
run split
[[ ! -e calls ]]
touch enabled
for scenario in healthy transient closed stopped missing; do
  rm -f fixed
  run "$scenario"
  [[ ! -s ups ]]
done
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
run down
[[ $(wc -l <ups) == 4 ]]
echo 'PASS edge recovery mocks'

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source ./cutover.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
s=$tmp/state
expect() { [[ $(checkpoint "$s") == "$1" ]] || exit 1; }
expect initial
mkdir "$s"
expect inspect
touch "$s/awaiting-login"
expect login
touch "$s/activation-attempted"
expect inspect
touch "$s/complete"
expect verify
touch "$s/rolled-back"
expect inspect
rm "$s/complete"
expect reset
ln -s "$s" "$tmp/link"
[[ $(checkpoint "$tmp/link") == inspect ]]
result=$({ seq 40; echo 'password=secret'; echo 'Authentication failed: gh API (secret)'; echo '2026-12-20T18:41:00+09:00 Bot inactive'; } | sanitize)
[[ $result != *secret* && $result == *'Bot inactive'* && $result == *'failed: gh'* ]]
[[ $(wc -l <<< "$result") == 30 ]]
echo 'checkpoint and redaction OK'

# Replace every external stage. A dry-run error must propagate through set -e.
state=$tmp/fake
dir=$tmp/bin
mkdir "$state"
begin() { :; }
record() { :; }
login() { echo "login-$mode" >> "$tmp/events"; }
step() {
    echo "$1" >> "$tmp/events"
    case $1 in
        preflight) return "${dry_rc:-0}" ;;
        migrate) touch "$state/awaiting-login" ;;
        activate) touch "$state/complete" ;;
    esac
}
simulate() {
    action=$1
    : > "$tmp/events"
    resume_cutover >/dev/null
    [[ $(paste -sd, "$tmp/events") == "$2" ]]
}
simulate reset reset,preflight,migrate,login-auto,activate,verify
simulate verify verify
rm "$state/complete"
simulate login login-repair,activate,verify
set +e
(set -e; dry_rc=3; simulate initial preflight)
rc=$?
set -e
[[ $rc == 3 && $(cat "$tmp/events") == preflight ]]
echo 'resume and dry-run stop OK'

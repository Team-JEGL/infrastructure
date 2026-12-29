#!/usr/bin/env bash
# Called only after launch-check has proved the stand-in lost connectivity.
set -euo pipefail
export STATE_DIRECTORY EDGE_APPROVAL
STATE_DIRECTORY=$(mktemp -d)
trap 'rm -rf "$STATE_DIRECTORY"' EXIT
EDGE_APPROVAL=$STATE_DIRECTORY/enabled
before=$(timeout 10 "$@" ps -q cloudflared)
[[ -n $before ]]
bash scripts/launch-edge-recover.sh "$@"
same=$(timeout 10 "$@" ps -q cloudflared)
[[ $same == "$before" ]]
sudo -n install -m 0600 /dev/null "$EDGE_APPROVAL"
bash scripts/launch-edge-recover.sh "$@"
after=$(timeout 10 "$@" ps -q cloudflared)
[[ -n $after && $after != "$before" ]]
bash scripts/launch-edge-recover.sh "$@"
same=$(timeout 10 "$@" ps -q cloudflared)
[[ $same == "$after" ]]

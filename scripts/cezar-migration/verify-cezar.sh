#!/bin/bash
set -Eeuo pipefail
source "$(dirname "$0")/common.sh"
log 'Check account, policy, units, API, history, agents, GitHub, bot and tunnel'
if $dry; then exit 0; fi
[[ -f $state/before && ! -e $state/rolled-back ]]
start_log
read -r node_dir < "$state/node"
cd /
# shellcheck disable=SC2119
check_policy
scan_rules inspect
[[ $(stat -c '%u:%g:%a' "$rule") == 0:0:440 ]]
cmp -s "$state/policy" "$rule"
old_policy
[[ $(as_user cezar sudo -n whoami) == root ]]
[[ $(loginctl show-user cezar -p Linger --value) == yes ]]
[[ $(ctl "$old" show -p ActiveState --value "$unit") == inactive ]]
[[ $(ctl "$old" is-enabled "$unit") == disabled ]]
ctl cezar is-enabled --quiet "$unit"
active cezar
pid=$(ctl cezar show "$unit" -p MainPID --value)
[[ $(stat -c %U "/proc/$pid") == cezar ]]
curl -qfsS --max-time 3 --retry 10 --retry-connrefused --retry-delay 2 --retry-max-time 40 \
    --noproxy '*' http://127.0.0.1:4321/api/v1/health >/dev/null
# shellcheck disable=SC2094
as_user cezar python3 -I - snapshot "$dest" < "$here/state.py" |
    python3 -I "$here/state.py" history "$state/before"
log 'History and service checks passed'
for repo in "$dest"/AI/{ai-team,projects/*,tools/*}; do
    if [[ -d $repo/.git ]]; then
        as_user cezar git -C "$repo" worktree list --porcelain |
            awk -v prefix="$dest/" '/^worktree / {n++; if(index($0,"worktree " prefix)!=1) bad=1} END{exit (!n || bad)}'
    fi
done
check_auth
ctl "$old" is-active --quiet ai-team-discord-bot.service
ctl "$old" is-enabled --quiet ai-team-discord-bot.service
systemctl is-active --quiet cloudflared.service
systemctl is-enabled --quiet cloudflared.service
if $post; then
    ! cmp -s "$state/boot" /proc/sys/kernel/random/boot_id || fail 'Boot unchanged'
    log 'Boot changed and services active'
fi
log 'Manual checks outstanding: external login, Discord PR card and decision, agent inference, schedules and rollback drill'

#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
log 'Check account, policy, units, API, history, agents, GitHub, bot and tunnel'
if $dry; then exit 0; fi
[[ -f $state/before && ! -e $state/rolled-back ]]
read -r node_dir < "$state/node"
cd /
# shellcheck disable=SC2119
check_policy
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
mode=strict
if [[ -f $state/complete ]]; then mode=history; fi
# shellcheck disable=SC2094
as_user cezar python3 -I - snapshot "$dest" < "$here/state.py" 2>/dev/null |
    python3 -I "$here/state.py" "$mode" "$state/before" 2>/dev/null
log 'History and service checks passed'
for repo in "$dest"/AI/{ai-team,projects/*,tools/*}; do
    if [[ -d $repo/.git ]]; then
        as_user cezar git -C "$repo" worktree list --porcelain 2>/dev/null |
            awk -v prefix="$dest/" '/^worktree / {n++; if(index($0,"worktree " prefix)!=1) bad=1} END{exit (!n || bad)}'
    fi
done
cd "$dest/AI/projects/infrastructure"
for agent in claude codex agy github; do
    log "Checking $agent"
    case $agent in
        claude) as_user cezar claude auth status >/dev/null 2>&1 ;;
        codex) as_user cezar codex login status >/dev/null 2>&1 ;;
        agy) as_user cezar agy models 2>/dev/null | grep -E '.+' >/dev/null ;;
        github) as_user cezar env AI_TEAM_ROOT="$dest/AI" node "$dest/AI/ai-team/scripts/invoke-github.mjs" \
            repo view --json visibility >/dev/null 2>&1 ;;
    esac
done
ctl "$old" is-active --quiet ai-team-discord-bot.service
ctl "$old" is-enabled --quiet ai-team-discord-bot.service
systemctl is-active --quiet cloudflared.service
systemctl is-enabled --quiet cloudflared.service
if $post; then
    ! cmp -s "$state/boot" /proc/sys/kernel/random/boot_id || fail 'Boot unchanged'
    log 'Boot changed and services active'
fi
log 'Manual checks outstanding: external login, Discord PR card and decision, agent inference, schedules and rollback drill'

#!/bin/bash
set -Eeuo pipefail
source "$(dirname "$0")/common.sh"
if $reset; then
    [[ $# == 1 && -f $state/rolled-back ]] || fail 'Run --reset alone after successful rollback'
    archive=$(mktemp -d "$state.archive.XXXXXXXX")
    mv -T "$state" "$archive/state"
    log "Recovery state and backups retained in $archive/state"
    exit 0
fi
log 'Stop target, restore original policy and service, retain both data sets'
if $dry; then scan_rules preview; exit 0; fi
[[ -f $state/source ]] || fail 'No managed installation'
cd /
start_log
bad=0
warn() { log "$*"; bad=1; }
rm -f "$state/rolled-back"
if [[ -f $state/linger ]]; then
    uid=$(id -u cezar) || fail 'Cannot identify target manager'
    if systemctl is-active --quiet "user@$uid.service"; then
        ctl cezar disable --now "$unit" || log 'Stopping dedicated manager'
    fi
    timeout 30 loginctl disable-linger cezar || warn 'Linger cleanup failed'
    timeout 90 systemctl stop "user@$uid.service" || warn 'Manager stop failed'
    if [[ -L $dest/.config/systemd/user/default.target.wants/$unit ]]; then
        as_user cezar unlink "$dest/.config/systemd/user/default.target.wants/$unit" || warn 'Disable failed'
    fi
    [[ $(systemctl show "user@$uid.service" -p ActiveState --value) == inactive ]] ||
        fail 'Cannot prove target stopped'
fi
if [[ -f $state/policy-owned ]]; then
    if [[ -f $state/adopted ]]; then
        [[ -f $state/original-policy ]] || fail 'Original policy missing'
        tmp=$(mktemp /etc/sudoers.d/.cutover.XXXXXXXX)
        cp -p -- "$state/original-policy" "$tmp"
        mv -T "$tmp" "$rule"
        scan_rules inspect || warn 'Unexpected additional grants'
    else
        scan_rules revoke || warn 'Policy cleanup incomplete'
    fi
    check_policy || warn 'System policy failed validation'
fi
if $lock_user && [[ -f $state/account ]]; then usermod -L cezar || warn 'Lock failed'; fi
if [[ -f $state/adopted && -f $state/original-location ]]; then
    read -r stage < "$state/original-location"
    if [[ -d $stage/original ]]; then
        if pgrep -u "$(id -u cezar)" >/dev/null; then
            warn 'Target busy, original home retained in staging'
        elif [[ ! -e $dest ]] || mv -T "$dest" "$stage/migrated"; then
            mv -T "$stage/original" "$dest" || warn 'Original home restore failed'
        else
            warn 'Target home archive failed'
        fi
    fi
fi
if [[ -f $state/switch ]]; then
    if ! active "$old"; then
        listeners=$(ss -H -ltn 'sport = :4321') || fail 'Cannot check port'
        [[ -z $listeners ]] || fail 'Port 4321 busy'
    fi
    if [[ -f $state/source-blocked ]]; then
        as_user "$old" rm -f "$src/.config/systemd/user/$unit.d/99-cutover-block.conf"
        ctl "$old" daemon-reload
    fi
    ctl "$old" enable --now "$unit"
    active "$old"
fi
rm -f "$state/complete"
(( ! bad )) || fail 'Recovery incomplete. Inspect log'
touch "$state/rolled-back"
log 'Original service retained. Preserve new writes for manual reconciliation'

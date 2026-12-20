#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
log 'Stop target, revoke managed rule, restore original service and retain both data sets'
if $dry; then exit 0; fi
[[ -f $state/source ]] || fail 'No managed installation'
cd /
if [[ -f $state/policy-owned ]]; then
    rm -f "$rule"
    # shellcheck disable=SC2119
    check_policy || log 'WARNING: system policy failed validation'
fi
if [[ -f $state/linger ]]; then
    log 'Disable target service and linger'
    uid=$(id -u cezar)
    if systemctl is-active --quiet "user@$uid.service"; then
        ctl cezar disable --now "$unit" >/dev/null 2>&1 || log 'Stopping dedicated manager'
    fi
    timeout 30 loginctl disable-linger cezar
    timeout 90 systemctl stop "user@$uid.service"
    if [[ -L $dest/.config/systemd/user/default.target.wants/$unit ]]; then
        as_user cezar unlink "$dest/.config/systemd/user/default.target.wants/$unit"
    fi
    [[ $(systemctl show "user@$uid.service" -p ActiveState --value) == inactive ]]
fi
if $lock_user && [[ -f $state/account ]]; then usermod -L cezar; fi
if [[ -f $state/switch ]]; then
    log 'Re-enable unchanged source'
    ctl "$old" enable --now "$unit" >/dev/null 2>&1
    active "$old"
fi
rm -f "$state/complete"
touch "$state/rolled-back"
log 'Original service retained. Preserve new writes for manual reconciliation'

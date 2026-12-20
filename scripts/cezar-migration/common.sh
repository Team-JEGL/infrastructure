#!/bin/bash
# shellcheck disable=SC2034,SC2119
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
here=$(dirname "$(realpath "$0")")
state=/var/lib/cezar-cutover
rule=/etc/sudoers.d/90-cezar
unit=cezar.service
dest=/home/cezar
old=${SOURCE_USER:-${SUDO_USER:-}}
dry=false
lock_user=false
post=false
for flag in "$@"; do
    case $flag in
        --dry-run) dry=true ;;
        --lock) lock_user=true ;;
        --post-reboot) post=true ;;
        *) echo "Unknown flag" >&2; exit 2 ;;
    esac
done
log() { printf '%s %s\n' "$(date -Is)" "$*" >&2; }
fail() { log "$*"; exit 1; }
if [[ $EUID == 0 && -f $state/source ]]; then read -r old < "$state/source"; fi
[[ $old =~ ^[a-z][a-z0-9_-]*$ && $old != cezar && $old != root ]] || fail 'Set SOURCE_USER'
src=$(getent passwd "$old" | cut -d: -f6)
[[ $src == "/home/$old" ]] || fail 'Unexpected source home'
if ! $dry; then
    [[ $EUID == 0 ]] || fail 'Administrator shell required'
    if [[ ${INTERNAL:-} != child ]]; then
        exec 9>/run/cezar-cutover.lock
        flock -n 9 || fail 'Another operation holds the lock'
    fi
fi
as_user() {
    local u=$1 uid home
    shift
    uid=$(id -u "$u")
    home=/home/$u
    timeout 100 runuser -u "$u" -- env -i HOME="$home" USER="$u" LOGNAME="$u" \
        XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
        PATH="$home/.local/bin:${node_dir:-/usr/bin}:/usr/bin:/bin" "$@"
}
ctl() { local user=$1; shift; as_user "$user" systemctl --user "$@"; }
active() { ctl "$1" is-active --quiet "$unit"; }
check_policy() {
    local checker
    for checker in visudo visudo.ws visudo-rs; do
        if command -v "$checker" >/dev/null && "$checker" --help 2>&1 | grep -q -- '--check'; then
            "$checker" -c "$@" >/dev/null 2>&1
            return $?
        fi
    done
    return 1
}
old_policy() {
    local msg
    if msg=$(as_user "$old" env LC_ALL=C sudo -n -k whoami 2>&1); then return 1; fi
    [[ $msg == *'authentication is required'* || $msg == *'password is required'* ]]
}

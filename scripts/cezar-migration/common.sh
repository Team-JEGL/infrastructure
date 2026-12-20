#!/bin/bash
# shellcheck disable=SC2034,SC2119
set -Eeuo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
here=$(dirname "$(realpath "$0")")
state=/var/lib/cezar-cutover
rule=/etc/sudoers.d/99-cezar
unit=cezar.service
dest=/home/cezar
old=${SOURCE_USER:-${SUDO_USER:-}}
dry=false
reset=false
logging=false
lock_user=false
post=false
activate=false
for flag in "$@"; do
    case $flag in
        --dry-run) dry=true ;;
        --reset) [[ ${0##*/} == rollback-to-ggyaal.sh ]] || exit 2; reset=true ;;
        --lock) lock_user=true ;;
        --activate-after-login) activate=true ;;
        --post-reboot) post=true ;;
        *) echo "Unknown flag" >&2; exit 2 ;;
    esac
done
log() { printf '%s %s\n' "$(date -Is)" "$*" >&2; }
fail() { log "$*"; if $logging; then log "$*" 2>&8; fi; exit 1; }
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
# shellcheck disable=SC2120
check_policy() {
    local checker
    for checker in visudo visudo.ws visudo-rs; do
        if command -v "$checker" >/dev/null && "$checker" --help 2>&1 | grep -q -- '--check'; then
            "$checker" -c "$@" >/dev/null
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

start_log() {
    install -d -m700 "$state/logs"
    file=$(mktemp "$state/logs/${0##*/}.XXXXXXXX")
    log "Diagnostics: $file"
    exec 8>&2 2>>"$file"
    logging=true
    trap 'rc=$?; printf "Failed at line %s (rc=%s), see %s\n" "$LINENO" "$rc" "$file" >&8' ERR
}

# Never print rule contents. Archive originals outside the include directory.
scan_rules() {
    local action=$1 path rc bad=0 archive
    [[ -r /etc/sudoers.d && -x /etc/sudoers.d ]] || { log 'Cannot inspect sudoers.d'; return 1; }
    local -a entries
    shopt -s nullglob dotglob
    entries=(/etc/sudoers.d/*)
    shopt -u nullglob dotglob
    for path in "${entries[@]}"; do
        if [[ ! -f $path || -L $path ]]; then
            log "Inspect nonregular entry: $path"
            bad=1
            continue
        fi
        if grep -iw cezar "$path" >/dev/null; then
            log "cezar reference: $path"
            if [[ $action == preview ]]; then continue; fi
            if [[ $action == inspect && $path == "$rule" ]]; then continue; fi
        else
            rc=$?
            if (( rc != 1 )); then bad=1; fi
            continue
        fi
        if [[ $action != revoke ]]; then bad=1; continue; fi
        archive=$(mktemp -d "$state/revoked.XXXXXXXX") || { bad=1; continue; }
        # Keep unrelated grants, reject ambiguous aliases and multiline rules.
        if ! awk '
            /\\[[:space:]]*$/ {bad=1}
            /^[[:space:]]*cezar[[:space:]]+[^,[:space:]]+[[:space:]]*=/ {found=1; next}
            {print}
            END {exit (!found || bad)}' "$path" > "$archive/remaining" ||
           grep -iw cezar "$archive/remaining" >/dev/null; then
            log "Manual policy review required: $path"
            bad=1
            continue
        fi
        if ! cp -p -- "$path" "$archive/original"; then bad=1; continue; fi
        if [[ -s $archive/remaining ]]; then
            local tmp
            tmp=$(mktemp /etc/sudoers.d/.cutover.XXXXXXXX) || { bad=1; continue; }
            if ! install -m440 "$archive/remaining" "$tmp" || ! check_policy -f "$tmp" ||
               ! mv -T "$tmp" "$path"; then
                rm -f "$tmp"
                bad=1
                continue
            fi
        else
            rm -- "$path" || { bad=1; continue; }
        fi
        if ! check_policy; then
            cp -p -- "$archive/original" "$path" || log 'Policy restore failed'
            bad=1
        fi
    done
    return "$bad"
}

manager_cmd() {
    as_user cezar systemd-run --user --quiet --wait --collect --pipe \
        --property=RuntimeMaxSec=85s --property="EnvironmentFile=$dest/.config/cezar-auth.env" \
        --working-directory="$PWD" /usr/bin/env "$@" </dev/null
}

auth_step() {
    local label=$1
    shift
    manager_cmd "$@" >/dev/null 2>&1 || fail "Authentication failed: $label"
}

check_auth() (
    cd "$dest/AI/projects/infrastructure"
    auth_step claude claude auth status
    auth_step codex codex login status
    auth_step agy agy login --status
    auth_step 'agy (missing token file)' test -s "$dest/.gemini/antigravity-cli/antigravity-oauth-token"
    local repo author url verified=0
    for repo in "$dest"/AI/{ai-team,projects/*,tools/*}; do
        [[ -d $repo/.git ]] || continue
        author=$(manager_cmd git -C "$repo" config user.name)
        case $author in 42jeelee|ggyaal) ;; *) fail 'Unknown repository identity' ;; esac
        verified=1
        log "Verify API and HTTPS read for ${repo##*/} ($author)"
        (
            cd "$repo"
            auth_step "gh API ($author)" env AI_TEAM_ROOT="$dest/AI" GH_PROMPT_DISABLED=1 node \
                "$dest/AI/ai-team/scripts/invoke-github.mjs" repo view --json visibility >/dev/null
            url=$(manager_cmd git remote get-url origin)
            [[ $url == https://github.com/* ]] || fail 'Expected GitHub HTTPS origin'
            auth_step "gh HTTPS ($author)" env GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false GH_PROMPT_DISABLED=1 \
                git -c protocol.allow=never -c protocol.https.allow=always ls-remote --exit-code origin HEAD >/dev/null
        )
    done
    (( verified )) || fail 'No Git repositories verified'
)

configure_git() (
    cd "$dest"
    auth_step "gh setup-git" gh auth setup-git --hostname github.com
    as_user cezar git config --global url."https://github.com/".insteadOf "git@github.com:"
    local repo author key=credential.https://github.com.helper
    for repo in "$dest"/AI/{ai-team,projects/*,tools/*}; do
        [[ -d $repo/.git ]] || continue
        author=$(as_user cezar git -C "$repo" config user.name)
        case $author in 42jeelee|ggyaal) ;; *) fail 'Unknown repository identity' ;; esac
        # Reset the global active-account helper for this clone. Never persist a token.
        as_user cezar git -C "$repo" config --local --replace-all "$key" ''
        as_user cezar git -C "$repo" config --local --add "$key" \
            "!f() { [ \"\$1\" = get ] || return 0; token=\$(gh auth token --hostname github.com --user $author) || exit 1; printf 'username=%s\\npassword=%s\\n' '$author' \"\$token\"; }; f"
    done
)

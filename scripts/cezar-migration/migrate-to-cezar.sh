#!/bin/bash
set -Eeuo pipefail
source "$(dirname "$0")/common.sh"
log '1. Check host, service, free space and idle state'
for c in rsync python3 loginctl systemd-run systemctl useradd runuser flock curl ss pgrep gh; do command -v "$c" >/dev/null; done
units=.config/systemd/user
files=(AI/ai-team AI/projects AI/tools .cezar .agents .nvm .claude .claude.json .codex
       .gemini .config/antigravity .local/bin .local/share/claude
       "$units/$unit" "$units/$unit.d")
for f in .bashrc .profile .local/share/mn56-test .local/state/mn56-test .docker .cache/ms-playwright .gitconfig .config/git .config/ai-team-usage .local/state/ai-team-usage; do
    if [[ -e $src/$f ]]; then files+=("$f"); fi
done
cd "$src"
if ! $dry && [[ -f $state/complete ]]; then
    exec env INTERNAL=child "$here/verify-cezar.sh" "$@"
fi
if ! $dry && { [[ -z ${INVOCATION_ID:-} ]] || ! grep -q '/cezar-cutover.service$' /proc/self/cgroup; }; then
    fail 'Use the documented systemd-run command'
fi
if $activate && ! $dry; then
    [[ -f $state/awaiting-login && ! -e $state/rolled-back && ! -e $state/activation-attempted ]] ||
        fail 'No prepared login checkpoint'
    start_log
    read -r node_dir < "$state/node"
    cd /
    check_policy
    [[ $(id -u cezar) == "$(cat "$state/uid")" && ! -L $dest && $(stat -c %u:%g:%a "$dest") == "$(id -u cezar):$(id -g cezar):700" ]] || fail "Target identity changed"
    scan_rules inspect
    cmp -s "$state/policy" "$rule"
    [[ $(stat -c '%u:%g:%a' "$rule") == 0:0:440 ]]
    configure_git
    check_auth
    [[ $(ctl "$old" show -p ActiveState --value "$unit") == inactive ]]
    as_user cezar python3 -I - idle "$dest" < "$here/state.py" | cmp -s "$state/before" -
    log '6. Enable new unit'
    touch "$state/activation-attempted"
    as_user cezar mv -T "$dest/$units/$unit.pending" "$dest/$units/$unit"
    ctl cezar daemon-reload
    # Never replay automatically after activation.
    ctl cezar enable --now "$unit" >/dev/null
    log '7. Verify before accepting traffic'
    INTERNAL=child "$here/verify-cezar.sh"
    touch "$state/complete"
    log 'Automatic checks passed. Complete the external acceptance checklist'
    exit 0
fi
for f in .local/state/*-e2e-*/pr*; do
    if [[ -f $f/.git && ! -L $f ]]; then files+=("$f"); fi
done
for f in "${files[@]}"; do [[ -e $f ]] || fail "Missing $f"; done
node_rel=$(sed -nE 's|^ExecStart=([^ ]+)/cezar( .*)?$|\1|p' "$units/$unit")
[[ $node_rel == "$src"/.nvm/versions/node/*/bin && -x $node_rel/node ]] || fail 'Unknown Node layout'
node_dir="$dest${node_rel#"$src"}"
need=$(du -sb "${files[@]}" | awk '{n+=$1}END{printf "%.0f",n}')
for volume in /var/lib /home; do
    (( $(df -B1 --output=avail "$volume" | tail -1) > need*2 + 1073741824 )) || fail 'Insufficient space'
done
check_target() {
    local blocked=0
    if getent passwd cezar >/dev/null; then
        local uid gid
        uid=$(id -u cezar)
        gid=$(id -g cezar)
        log "Existing account: cezar uid=$uid gid=$gid"
        if [[ $uid -lt 1000 || $uid -ge 65534 || $(getent passwd "$uid" | cut -d: -f1) != cezar ||
              $(getent passwd cezar | cut -d: -f6) != "$dest" || $(id -gn cezar) != cezar ||
              ! -d $dest || -L $dest || $(stat -c %u:%g "$dest") != "$uid:$gid" ||
              ! $(stat -c %a "$dest") =~ ^7[05]0$ ]]; then
            log 'Unsafe account or home'; blocked=1
        fi
        if pgrep -u "$uid" >/dev/null || [[ -e /var/lib/systemd/linger/cezar ]]; then
            log 'Target must be idle without linger'; blocked=1
        fi
        if [[ ! -f $rule || -L $rule ]]; then log 'Expected 99-cezar'; blocked=1; fi
    elif getent group cezar >/dev/null || [[ -e $dest || -L $dest || -e $rule ]]; then
        log 'Orphan account resources'; blocked=1
    fi
    if [[ -e $dest || -L $dest ]]; then log "Existing home: $dest"; fi
    if [[ -e $rule || -L $rule ]]; then
        log 'Existing 99-cezar: require exact grant, normalize mode to 0440'
        if [[ ! -f $rule || -L $rule || $(stat -c %u:%g:%h "$rule") != 0:0:1 ]] ||
           ! cmp -s "$rule" <(printf '%s\n' "$grant"); then
            log 'Unexpected or unreadable policy'; blocked=1
        fi
    fi
    if [[ -e $dest/$units/$unit || -L $dest/$units/$unit || -e $dest/$units/$unit.pending ||
          -L $dest/$units/$unit.pending || -L $dest/$units/default.target.wants/$unit ]]; then
        log 'Existing target service needs inspection'; blocked=1
    fi
    if [[ -e $src/$units/$unit.d/99-cutover-block.conf || -L $src/$units/$unit.d/99-cutover-block.conf ]]; then
        log 'Source guard already present'; blocked=1
    fi
    if [[ -e $state || -L $state ]]; then log 'Existing recovery state'; blocked=1; fi
    scan_rules inspect || blocked=1
    return "$blocked"
}
grant="cezar ALL=(ALL:ALL) NOPASSWD: ALL"
blocked=0
check_target || blocked=1
if grep -Eq 'ssh-agent|SSH_AUTH_SOCK' "$units/$unit"; then log 'SSH agent dependency will be removed'; fi
if (( EUID == 0 )); then
    if [[ -f $rule ]]; then check_policy -f "$rule" || blocked=1; fi
    check_policy || { log 'Policy check failed'; blocked=1; }
    if ! active "$old" || ! ctl "$old" is-enabled --quiet "$unit"; then
        log 'Source service unavailable'; blocked=1
    fi
    ctl "$old" is-active --quiet ai-team-discord-bot.service || { log 'Bot inactive'; blocked=1; }
    if getent passwd cezar >/dev/null && ! id -nG cezar | tr ' ' '\n' | grep -qx docker; then log 'Docker group unavailable; MN56 E2E requires separate review'; fi
    if ctl "$old" is-active --quiet mn56-test-janitor.timer; then log 'Review shared Docker janitor'; fi
else
    log 'Run as administrator for policy and unit checks'
    blocked=1
fi
if $dry; then
    log "Plan: copy ${#files[@]} paths ($need bytes), retain originals, switch user units"
    python3 -I "$here/state.py" idle "$src" >/dev/null || { log 'Drain runs or check inventory'; blocked=1; }
    if (( blocked )); then exit 3; fi
    exit 0
fi
(( ! blocked )) || fail 'Preflight blocked'
old_policy
active "$old"
ctl "$old" is-enabled --quiet "$unit"
as_user "$old" python3 -I - idle "$src" < "$here/state.py" >/dev/null || fail 'Drain runs first'
install -d -m700 "$state"
start_log
echo "$old" > "$state/source"
echo "$node_dir" > "$state/node"
cat /proc/sys/kernel/random/boot_id > "$state/boot"
backup="$state/$(date -u +%Y%m%dT%H%M%SZ)"
install -d -m700 "$backup"
recover() {
    local rc=$?
    trap - EXIT INT TERM
    if (( rc != 0 )); then
        log 'Failed. Starting recovery'
        INTERNAL=child "$here/rollback-to-ggyaal.sh" || log 'Recovery incomplete. Inspect both user managers immediately'
    fi
    exit "$rc"
}
trap recover EXIT
trap 'exit 1' INT TERM
sync_backup() {
    rsync -aHR "$@" --no-devices --no-specials --chown=root:root --delete --delete-delay \
        --exclude=.ssh --exclude=/.claude/.credentials.json --exclude=/.codex/auth.json \
        --exclude=/.config/antigravity/plugin-secrets.json \
        --exclude=/.gemini/oauth_creds.json '--exclude=/.gemini/antigravity-cli/*auth*' \
        --exclude=/.cezar/instances --exclude=/.cezar/runtime --exclude=/.cezar/tmp \
        "${files[@]}" "$backup/"
}
log '2. Private backup'
sync_backup
log '3. Validate or create account and policy'
if getent passwd cezar >/dev/null; then
    touch "$state/adopted"
else
    useradd -M -U -d "$dest" -s /bin/bash cezar
    touch "$state/account"
fi
id -u cezar > "$state/uid"
printf '%s\n' "$grant" > "$state/policy"
chmod 440 "$state/policy"
check_policy -f "$state/policy"
if [[ -f $state/adopted ]]; then
    cmp -s "$state/policy" "$rule"
    cp -p -- "$rule" "$state/original-policy"
    touch "$state/policy-owned"
    chmod 440 "$rule"
else
    touch "$state/policy-owned"
    install -o root -g root -m440 "$state/policy" "$rule"
fi
check_policy -f "$rule"
check_policy
log '4. Pre-copy into private staging'
stage=$(mktemp -d /home/.cezar-stage.XXXXXXXX)
install -d -m700 "$stage/home"
copy_home() {
    rsync -aH "$@" --delete --chown=cezar:cezar "$backup/" "$stage/home/" >/dev/null
}
copy_home
as_user "$old" python3 -I - idle "$src" < "$here/state.py" >/dev/null
log '5. Stop old unit, sync again and compare history'
touch "$state/switch"
ctl "$old" disable --now "$unit" >/dev/null
[[ $(ctl "$old" show -p ActiveState --value "$unit") == inactive ]]
as_user "$old" python3 -I - idle "$src" < "$here/state.py" > "$state/before"
sync_backup --checksum
sync_backup --checksum --dry-run --itemize-changes > "$state/differences"
[[ ! -s $state/differences ]] || fail 'Backup checksum mismatch'
copy_home --checksum
chown cezar:cezar "$stage/home"
chmod 700 "$stage/home"
if [[ -f $state/adopted ]]; then
    echo "$stage" > "$state/original-location"
    if pgrep -u "$(id -u cezar)" >/dev/null; then fail 'Target became active'; fi
    mv -T "$dest" "$stage/original"
    rsync -aH --ignore-existing --no-devices --no-specials "$stage/original/" "$stage/home/"
    chmod 700 "$stage/home"
fi
mv -T "$stage/home" "$dest"
if [[ ! -f $state/adopted ]]; then rmdir "$stage"; fi
cd /
as_user cezar python3 -I - convert "$src" < "$here/state.py"
as_user cezar python3 -I - idle "$dest" < "$here/state.py" | cmp -s "$state/before" -
as_user cezar mv -T "$dest/$units/$unit" "$dest/$units/$unit.pending"
# A regular user unit at this path cannot be masked in place by systemctl.
# A persistent negative condition prevents dependency starts, including after reboot.
# shellcheck disable=SC2016
as_user "$old" sh -ec 'set -C; printf "%s\n" "[Unit]" "ConditionPathExists=!%h/.config/systemd/user/cezar.service.d/99-cutover-block.conf" > "$1"' sh "$src/$units/$unit.d/99-cutover-block.conf"
touch "$state/source-blocked"
ctl "$old" daemon-reload
[[ $(ctl "$old" show -p ActiveState --value "$unit") == inactive ]]
# Keep the service pending while preparing the same environment for all three stages.
auth_env="$dest/.config/cezar-auth.env"
as_user cezar mkdir -p "$dest/$units/$unit.d"
# shellcheck disable=SC2016
as_user cezar sh -ec 'set -C; umask 077; cat > "$1"' sh "$auth_env" <<EOF
AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true
AI_TEAM_ROOT=$dest/AI
PATH=$node_dir:$dest/.local/bin:/usr/local/bin:/usr/bin:/bin:/snap/bin
EOF
# shellcheck disable=SC2016
as_user cezar sh -ec 'set -C; umask 077; cat > "$1"' sh "$dest/$units/$unit.d/99-cutover-auth.conf" <<EOF
[Service]
EnvironmentFile=$auth_env
EOF
touch "$state/linger"
timeout 30 loginctl enable-linger cezar
uid=$(id -u cezar)
timeout 60 systemctl start "user@$uid.service"
# shellcheck disable=SC2016
timeout 15 bash -c 'until [[ -S $1 ]]; do sleep 0.2; done' bash "/run/user/$uid/bus" ||
    fail 'cezar user bus unavailable'
manager_cmd true || fail 'cezar user manager unavailable'
touch "$state/awaiting-login"
printf 'Data prepared. Complete manual logins before --activate-after-login.\n' >&8

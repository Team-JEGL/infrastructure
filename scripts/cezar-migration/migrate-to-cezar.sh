#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
log '1. Check host, service, free space and idle state'
for c in rsync python3 loginctl systemctl useradd runuser flock curl; do command -v "$c" >/dev/null; done
units=.config/systemd/user
files=(AI/ai-team AI/projects AI/tools .cezar .agents .nvm .claude .claude.json .codex
       .gemini .config/antigravity .config/gh .local/bin .local/share/claude
       .ssh/config .ssh/known_hosts .ssh/github_backend .ssh/github_backend.pub
       .ssh/github_frontend .ssh/github_frontend.pub .ssh/id_ed25519_jeelee
       "$units/$unit" "$units/$unit.d")
for f in .gitconfig .config/git .config/ai-team-usage .local/state/ai-team-usage; do
    if [[ -e $src/$f ]]; then files+=("$f"); fi
done
cd "$src"
if [[ -f $state/complete ]]; then
    exec env INTERNAL=child "$here/verify-cezar.sh" "$@"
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
if $dry; then
    log "Plan: copy ${#files[@]} paths ($need bytes), retain originals, switch user units, verify or roll back"
    python3 -I "$here/state.py" snapshot "$src" >/dev/null
    if ! python3 -I "$here/state.py" idle "$src" >/dev/null 2>&1; then log 'BLOCKED: drain active runs first'; exit 3; fi
    exit 0
fi
if [[ -z ${INVOCATION_ID:-} ]] || ! grep -q '/cezar-cutover.service$' /proc/self/cgroup; then
    fail 'Use the documented systemd-run command'
fi
[[ ! -e $dest && ! -L $dest && ! -e $rule && ! -L $rule && ! -e $state ]] || fail 'Existing installation or recovery state: inspect first'
if getent passwd cezar >/dev/null || getent group cezar >/dev/null; then fail 'Account/group already exists'; fi
check_policy
old_policy
active "$old"
ctl "$old" is-enabled --quiet "$unit"
as_user "$old" python3 -I - idle "$src" < "$here/state.py" >/dev/null 2>&1 || fail 'Drain runs first'
install -d -m700 "$state"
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
    rsync -aR --no-devices --no-specials --chown=root:root --delete --delete-delay \
        --exclude=/.cezar/instances --exclude=/.cezar/runtime --exclude=/.cezar/tmp \
        "${files[@]}" "$backup/" >/dev/null 2>&1
}
log '2. Private backup'
sync_backup
log '3. Create locked account and validate sudoers'
useradd -M -U -d "$dest" -s /bin/bash cezar
touch "$state/account"
printf '%s\n' 'cezar ALL=(ALL:ALL) NOPASSWD: ALL' > "$state/policy"
chmod 440 "$state/policy"
check_policy -f "$state/policy"
touch "$state/policy-owned"
install -o root -g root -m440 "$state/policy" "$rule"
if ! check_policy; then rm -f "$rule"; fail 'Invalid sudoers'; fi
log '4. Pre-copy into private staging'
stage=$(mktemp -d /home/.cezar-stage.XXXXXXXX)
install -d -m700 "$stage/home"
copy_home() {
    rsync -a --delete --chown=cezar:cezar "$backup/" "$stage/home/" >/dev/null 2>&1
}
copy_home
as_user "$old" python3 -I - idle "$src" < "$here/state.py" >/dev/null 2>&1
log '5. Stop old unit, sync again and compare history'
touch "$state/switch"
ctl "$old" disable --now "$unit" >/dev/null 2>&1
[[ $(ctl "$old" show -p ActiveState --value "$unit") == inactive ]]
as_user "$old" python3 -I - idle "$src" < "$here/state.py" > "$state/before" 2>/dev/null
sync_backup
copy_home
chown cezar:cezar "$stage/home"
chmod 700 "$stage/home"
mv -T "$stage/home" "$dest"
rmdir "$stage"
cd /
as_user cezar python3 -I - convert "$src" < "$here/state.py" 2>/dev/null
as_user cezar python3 -I - idle "$dest" < "$here/state.py" 2>/dev/null | cmp -s "$state/before" -
log '6. Enable new user manager and unit'
touch "$state/linger"
timeout 30 loginctl enable-linger cezar
timeout 60 systemctl start "user@$(id -u cezar).service"
ctl cezar daemon-reload
ctl cezar enable --now "$unit" >/dev/null 2>&1
log '7. Verify before accepting traffic'
INTERNAL=child "$here/verify-cezar.sh"
touch "$state/complete"
log 'Automatic checks passed. Complete the external acceptance checklist'

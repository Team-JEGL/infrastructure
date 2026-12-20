#!/bin/bash
# Keep all reads off bash -s's script pipe. Only the login session uses the TTY.
checkpoint() {
    local s=$1
    if [[ -L $s ]]; then echo inspect
    elif [[ ! -e $s ]]; then echo initial
    elif [[ -f $s/rolled-back && ! -e $s/complete ]]; then echo reset
    elif [[ -f $s/complete && ! -e $s/rolled-back ]]; then echo verify
    elif [[ -f $s/awaiting-login && ! -e $s/activation-attempted && ! -e $s/rolled-back ]]; then echo login
    else echo inspect
    fi
}

# Only release known messages. Arbitrary CLI output, URLs and paths are private.
sanitize() {
    tail -n 30 | awk '
    { sub(/^[0-9T:+-]+ /,"") }
    /^(Backup checksum mismatch|Target became active|Unknown Node layout|Insufficient space|Target identity changed|cezar user bus unavailable|cezar user manager unavailable|Recovery incomplete. Inspect both user managers immediately|Unsafe account or home|Target must be idle without linger|Expected 99-cezar|Orphan account resources|Unexpected or unreadable policy|Existing target service needs inspection|Source guard already present|Existing recovery state|Policy check failed|Source service unavailable|Bot inactive|Drain runs or check inventory|Drain runs first|Preflight blocked|Failed. Starting recovery|Authentication failed: (claude|codex|agy|gh setup-git)|Another operation holds the lock)$/ {print; next}
    /^Missing / {print "Missing required source path"; next}
    /^Manual policy review required:/ {print "Manual policy review required"; next}
    /^Failed at line [0-9]+ \(rc=[0-9]+\), see / {print $1,$2,$3,$4,$5; next}
    /^Authentication failed: gh / {print "Authentication failed: gh"; next}
    /^Authentication failed: agy / {print "Authentication failed: agy"; next}
    {print "[masked]"}'
}

publish() {
    local tmp
    tmp=$(mktemp /var/tmp/.cezar-status.XXXXXXXX)
    cat "$history" > "$tmp"
    chmod 0644 "$tmp"
    mv -fT "$tmp" /var/tmp/cezar-cutover-status.txt
}

record() {
    printf '%s stage=%s result=%s rc=%s command=%s state=%s\n' \
        "$(date -Is)" "$stage" "$1" "$2" "$cmd" "$(checkpoint "$state")" | tee -a "$history"
    if [[ $1 != running ]]; then
        sanitize < "$output" | tee -a "$history"
        if [[ $stage == migrate || $stage == activate || $stage == verify ]]; then
            local file
            for file in "$state"/logs/*.sh.????????; do
                [[ -f $file && ! -L $file && $file -nt $work/start ]] || continue
                sanitize < "$file" | tee -a "$history"
            done
        fi
    fi
    publish
}

begin() {
    stage=$1 cmd=$2
    : > "$work/start"
    : > "$output"
    record running -
}

finish() {
    local rc=$? rollback=no
    trap - EXIT
    set +e
    if (( rc )); then
        if [[ $stage == migrate ]]; then
            rollback=unconfirmed
            if [[ -f $state/rolled-back ]]; then rollback=completed; fi
        fi
        echo "automatic-rollback=$rollback" | tee -a "$history"
        record failed "$rc"
        echo '중단됨. 원인 해결 후 같은 명령으로 재시도하세요. inspect 상태는 수동 복구 검토가 필요합니다.' >&2
    fi
    rm -rf -- "$work"
    exit "$rc"
}

blob() {
    runuser -u ggyaal -- env -i HOME=/home/ggyaal PATH=/usr/bin:/bin GIT_NO_REPLACE_OBJECTS=1 \
        git -C "$repo" show "$sha:scripts/cezar-migration/$1"
}

install_bundle() {
    local f expected actual
    install -d -m700 -o root -g root "$dir"
    for f in common.sh state.py migrate-to-cezar.sh rollback-to-ggyaal.sh verify-cezar.sh cutover.sh; do
        cmd="git show / install $f"
        blob "$f" > "$work/$f"
        chown root:root "$work/$f"
        chmod 700 "$work/$f"
        mv -fT "$work/$f" "$dir/$f"
        cmd="sha256sum $f"
        expected=$(blob "$f" | sha256sum)
        actual=$(sha256sum < "$dir/$f")
        [[ $actual == "$expected" ]] || { echo "$f checksum mismatch" >&2; return 1; }
        printf '%s  %s\n' "${actual%% *}" "$f"
    done
}

step() {
    begin "$1" "$2"
    shift 2
    local rc
    "$@" > "$output" 2>&1 || {
        rc=$?
        echo "$cmd 실패 (rc=$rc). 아래 진단 및 root 전용 logs 확인" >&2
        return "$rc"
    }
    record success 0
}

login() {
    local uid answer i missing login_rc
    local names=(gh claude codex agy)
    local files=(.config/gh/hosts.yml .claude/.credentials.json .codex/auth.json .gemini/antigravity-cli/antigravity-oauth-token)
    begin login 'systemd-run --user --pty'
    uid=$(id -u cezar)
    [[ $uid == "$(cat "$state/uid")" && -S /run/user/$uid/bus ]] || { echo 'cezar UID 또는 사용자 버스 확인 필요' >&2; return 1; }
    while :; do
        echo 'GitHub 42jeelee로 로그인하세요. 추가 계정이나 재인증이 필요하면 셸에서 명령을 반복하고 exit로 종료하세요.'
        cat <<'LOGIN'
gh auth login --hostname github.com --git-protocol https --web --insecure-storage
claude auth login
codex -c 'cli_auth_credentials_store="file"' login --device-auth
agy login --no-browser
gh auth status && claude auth status && codex login status && agy login --status
LOGIN
        # shellcheck disable=SC2016
        runuser -u cezar -- env -i HOME=/home/cezar XDG_RUNTIME_DIR="/run/user/$uid" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" PATH=/usr/bin:/bin \
            systemd-run --user --expand-environment=no --pty --wait --collect --working-directory=/home/cezar \
            -p EnvironmentFile=/home/cezar/.config/cezar-auth.env /bin/bash --noprofile --norc -ic '
                umask 077
                mode=$1
                run_login() {
                    if [[ $mode == auto || ! -s $1 ]]; then
                        shift
                        echo "로그인 시작 $1"
                        "$@" || exit 1
                    fi
                }
                run_login .config/gh/hosts.yml gh auth login --hostname github.com --git-protocol https --web --insecure-storage
                run_login .claude/.credentials.json claude auth login
                run_login .codex/auth.json codex -c "cli_auth_credentials_store=\"file\"" login --device-auth
                run_login .gemini/antigravity-cli/antigravity-oauth-token agy login --no-browser
                if [[ $mode == repair ]]; then exec /bin/bash --noprofile --norc -i; fi
            ' bash "$mode" </dev/tty >/dev/tty 2>&1 && answer=ok || answer=$?
        login_rc=$answer
        missing=()
        for i in "${!names[@]}"; do
            if ! runuser -u cezar -- test -s "/home/cezar/${files[i]}"; then missing+=("${names[i]}"); fi
        done
        if [[ $answer == ok && ${#missing[@]} == 0 ]]; then break; fi
        echo "로그인 결과=$answer 누락 CLI=${missing[*]:-없음}" | tee -a "$history"
        publish
        read -r -p '로그인 셸을 다시 열까요? [y/N] ' answer </dev/tty
        if [[ $answer != [Yy] ]]; then
            [[ $login_rc == ok ]] || return "$login_rc"
            return 1
        fi
        mode=repair
    done
    record success 0
}

resume_cutover() {
    local runner=(systemd-run --unit=cezar-cutover --collect --wait --pipe -p TimeoutStopSec=10min --setenv=SOURCE_USER=ggyaal "$dir/migrate-to-cezar.sh")
    if [[ $action == reset ]]; then
        step reset 'rollback-to-ggyaal.sh --reset' "$dir/rollback-to-ggyaal.sh" --reset
        action=initial
    fi
    mode=auto
    if [[ $action == initial ]]; then
        step preflight 'migrate-to-cezar.sh --dry-run' "$dir/migrate-to-cezar.sh" --dry-run
        step migrate 'systemd-run migrate-to-cezar.sh' "${runner[@]}"
        action=$(checkpoint "$state")
    elif [[ $action == login ]]; then
        mode=repair
    fi
    if [[ $action != verify ]]; then
        begin checkpoint 'test awaiting-login'
        [[ $action == login ]]
        record success 0
        login
        step activate 'systemd-run migrate-to-cezar.sh --activate-after-login' "${runner[@]}" --activate-after-login
        begin checkpoint 'test complete'
        [[ $(checkpoint "$state") == verify ]]
        record success 0
    fi
    step verify verify-cezar.sh "$dir/verify-cezar.sh"
    echo '자동 검증 완료. README 외부 접속·봇·예약 수동 점검이 남았습니다.'
}

main() {
    set -euo pipefail
    umask 077
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin SOURCE_USER=ggyaal
    unset INTERNAL
    sha=${1:-}
    [[ $EUID == 0 && ${SUDO_USER:-} == ggyaal && $sha =~ ^[0-9a-f]{40}$ ]] || { echo '관리자 ggyaal 및 전체 SHA 필요' >&2; exit 2; }
    repo=/home/ggyaal/AI/projects/infrastructure
    dir=/root/cezar-cutover
    state=/var/lib/cezar-cutover
    cd /
    exec 7>/run/cezar-driver.lock
    flock -n 7 || { echo '드라이버 실행 중' >&2; exit 1; }
    work=$(mktemp -d /root/.cezar-driver.XXXXXXXX)
    history=$work/history output=$work/output
    stage=init cmd=init
    trap finish EXIT
    echo "commit=$sha" > "$history"
    begin detect 'flock / checkpoint'
    exec 6>/run/cezar-cutover.lock
    flock -n 6
    action=$(checkpoint "$state")
    [[ $action != inspect ]] || { echo '이전 또는 기동이 불완전합니다. 로그와 양쪽 서비스를 대조하세요.' >&2; exit 1; }
    if [[ $action != verify ]]; then
        cmd="open /dev/tty"
        { test -t 0; } </dev/tty || { echo "대화형 SSH 터미널 필요" >&2; exit 1; }
    fi
    record success 0
    begin install 'git show'
    install_bundle
    record success 0
    exec 6>&-
    resume_cutover
}

if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@" </dev/null
fi

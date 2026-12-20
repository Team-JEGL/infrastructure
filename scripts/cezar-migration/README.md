# Cezar 사용자 서비스 이전 절차

독립 검토와 격리 리허설을 통과한 커밋만 사용한다. 실제 전환과 재부팅은 별도 승인 대상이다. cezar는 모든 명령을 비밀번호 없이 root로 실행할 수 있다. 원격 요청, 에이전트, 저장소 코드, 홈과 인증 자료를 root 신뢰 경계로 취급한다. 기존 관리자 SSH/콘솔 세션을 유지한다. Cezar 터미널과 봇에서 실행하지 않는다.

## 한 번에 실행

아래 수동 절차의 1단계처럼 요청을 동결하고 작업을 모두 종료한다. 관리자 ggyaal SSH에서 두 SHA 자리에 같은 승인된 전체 커밋을 넣는다. 실행 시 실제 전환이 시작된다.

```bash
cd ~/AI/projects/infrastructure && git fetch origin && git show <SHA>:scripts/cezar-migration/cutover.sh | sudo bash -s -- <SHA>
```

sudo 인증 후 새 이전에서는 gh(42jeelee), Claude, Codex, AGY 순서로 브라우저 승인과 코드 입력을 진행한다. 로그인 대기에서 재개하면 누락된 CLI를 실행한 뒤 대화형 셸을 연다. 실패한 인증이나 추가 GitHub 계정은 3단계를 따라 재로그인하고 exit를 입력한다. 파일 저장 위험과 Codex 설정도 3단계에서 먼저 확인한다.

드라이버는 여섯 파일을 커밋과 대조한다. 롤백 완료 시 기존 상태를 보관하고 초기화한다. 이전 실패 시 자동 복구 결과를 확인하고 로그인 이후에는 자동 롤백하지 않는다. 원인을 해결한 뒤 같은 명령으로 재개한다. complete는 검증만 반복한다. inspect는 중간 상태로 재실행을 차단하므로 아래 복구 절차를 검토한다. 공개 진단은 /var/tmp/cezar-cutover-status.txt(0644)에 이번 실행 단계와 로그별 마지막 30줄을 남긴다. 허용 목록 밖의 문구는 가리며 로그인 화면은 수집하지 않는다. 성공 후에도 4단계 외부 점검을 마친다.

## 수동 절차

### 1. 관리자 셸에서 준비

작업·자동화·봇 요청·CLI·Git 쓰기를 동결하고 실행 중인 작업을 종료한다. 예약과 대기 ID, 외부 접속, 봇 상태를 기록한다. cezar 세션과 linger가 없어야 한다. MN56 janitor가 공유 Docker 리소스를 정리할 수 있고 docker 그룹은 root에 준하므로 자동 변경하지 않는다. 공유 사용량 파일은 복사 시점의 사본이다. 봇은 기존 계정에 남으므로 이후 사용량 갱신을 별도로 대조한다.

아래 각 단계에서 실패하면 중단한다. 승인된 전체 SHA와 별도 경로로 받은 검토자 SHA-256 목록을 사용한다. 목록은 아래 다섯 파일의 basename 기준이다. 비밀번호는 sudo 프롬프트에만 입력한다.

```bash
cd ~/AI/projects/infrastructure
SHA='승인된_40자리_커밋_SHA'
git fetch origin
D=/root/cezar-cutover
sudo -v
(
  set -euo pipefail
  [[ $SHA =~ ^[0-9a-f]{40}$ ]]
  sudo install -d -m700 -o root -g root "$D"
  for f in common.sh state.py migrate-to-cezar.sh rollback-to-ggyaal.sh verify-cezar.sh; do
    tmp=$(sudo mktemp "$D/.install.XXXXXXXX")
    git show "$SHA:scripts/cezar-migration/$f" | sudo tee "$tmp" >/dev/null
    sudo chown root:root "$tmp"
    sudo chmod 700 "$tmp"
    sudo mv -fT "$tmp" "$D/$f"
  done
  sudo sh -c 'cd /root/cezar-cutover && sha256sum common.sh state.py migrate-to-cezar.sh rollback-to-ggyaal.sh verify-cezar.sh'
)
```

다섯 해시가 모두 일치할 때만 다음 블록을 실행한다.

```bash
sudo env SOURCE_USER=ggyaal "$D/migrate-to-cezar.sh" --dry-run
```

dry-run은 파일을 쓰지 않는다. 계정·홈·규칙·유닛·봇·공간·작업 상태를 확인한다. 0만 통과이며 3은 점검 차단이다. 비관리자는 정책을 확인할 수 없다. 기존 cezar는 일반 UID, 동일 이름 기본 그룹, 본인 소유 홈(0700 또는 0750), root 소유 단일 링크 99-cezar의 정확한 한 줄을 요구한다. 추가 규칙이 있으면 중단한다. 실전에서 0440으로 교정하고 visudo 계열로 파일과 전체 정책을 검사한다. 계정과 관련 자원이 모두 없으면 전용 계정을 만든다.

### 2. 데이터 이전

```bash
sudo systemd-run --unit=cezar-cutover --collect --wait --pipe -p TimeoutStopSec=10min --setenv=SOURCE_USER=ggyaal "$D/migrate-to-cezar.sh"
sudo journalctl -u cezar-cutover --no-pager -n 40
sudo ls /var/lib/cezar-cutover/logs/
sudo test -f /var/lib/cezar-cutover/awaiting-login && echo OK
```

OK를 확인한 뒤에만 로그인 단계로 넘어간다. 원본 중지 후 최종 백업을 체크섬으로 비교한다. 기존 홈 전체는 root 전용 staging의 original에 보존한다. 위치는 /var/lib/cezar-cutover/original-location에 기록한다. 새 홈에는 기존 파일도 합치되 같은 이름이면 이전 데이터가 우선한다. SSH 키, gh 설정, Antigravity plugin-secrets.json을 포함한 알려진 CLI 인증 파일과 Cezar 런타임은 원본에서 제외한다. 캐시와 다른 설정에 인증 정보가 남을 수 있다. 백업·로그·staging을 공개하지 않는다.

Claude 프로젝트 디렉터리와 설정, 매니저, Git 포인터, 절대 링크, runs.json과 dispatch/*.json을 포함한 JSON 상태, .gemini/antigravity-cli/bin/* 실행 스크립트를 변환한다. 명시된 설정 파일이나 실행 권한이 있는 텍스트 파일에 원본 경로가 남으면 중단한다. 대화·로그·산출물·runs/ 이력 등은 원문을 유지하고 잔여 경로가 있는 텍스트 파일 이름만 로그에 기록한다. 바이너리·SQLite 내부 경로는 별도 검토한다. 원본 서비스는 disable 후 조건 파일로 재기동을 막고 대상 유닛은 .pending 상태로 둔다. 이때부터 인증 완료까지 서비스 중단이 계속된다.

### 3. cezar 셸에서 직접 로그인

2단계에서 linger와 user@UID.service를 시작하고 버스 소켓과 사용자 매니저 실행을 확인한다. 로그인 셸, 검사 임시 유닛과 cezar.service는 같은 매니저 및 ~/.config/cezar-auth.env를 사용한다. 기존 환경 파일이나 99-cutover-auth.conf와 충돌하면 덮어쓰지 않는다. 서비스 고유의 다른 설정까지 복제하지는 않는다.

설치된 agy 도움말에는 저장 옵션이 없지만 바이너리에 AGY_CLI_FORCE_FILE_TOKEN_STORAGE가 있다. [비공식 동작 자료](https://www.turboai.dev/docs/antigravity/env-vars/AGY_CLI_FORCE_FILE_TOKEN_STORAGE)에 따라 true를 적용한다. 버전 변경 시 다시 검증한다. 상태 검사와 ~/.gemini/antigravity-cli/antigravity-oauth-token의 존재·크기를 함께 확인한다. 파일만으로 유효성을 판단할 수 없다. 미지원 버전에서 키링만 작동하면 전환을 중단하고 파일 저장 지원 버전이나 별도 승인된 무인 비밀 저장소를 검토한다.

Linux Claude는 ~/.claude/.credentials.json을 사용한다. Codex는 ~/.codex/config.toml 최상위 cli_auth_credentials_store가 없거나 "file"인지 확인하고 keyring/auto이면 "file"로 변경한 후 로그인한다. gh는 기본 키링 사용을 피하려고 --insecure-storage로 ~/.config/gh/hosts.yml에 평문 저장한다. 파일 저장은 홈·백업 유출 위험이 있으므로 소유자만 읽을 수 있게 유지한다.

팀 래퍼는 Git 작성자에 따라 42jeelee(인프라·백엔드)와 ggyaal(프론트엔드)을 구분한다. 조사한 저장소 16개는 모두 42jeelee였다. ggyaal 저장소도 운용하면 두 번째 로그인도 실행한다. 각 브라우저에서 해당 계정을 확인한다. gh가 Git 인증 설정을 물으면 건너뛰어도 된다. 전역 활성 계정을 수동 전환하지 않는다.

```bash
uid=$(id -u cezar)
sudo -u cezar env XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
  systemd-run --user --pty --wait --collect --working-directory=/home/cezar \
  -p EnvironmentFile=/home/cezar/.config/cezar-auth.env /bin/bash --noprofile --norc -i
```

SSH에서 cezar 셸로 전환된 뒤 아래 명령을 한 줄씩 실행한다. Claude는 터미널의 URL을 로컬 브라우저에서 열어 승인하고 표시된 코드를 SSH 터미널에 입력한다. Codex는 기기 인증 URL과 코드를 사용하고 AGY는 브라우저 없는 로그인 안내를 따른다. 플러그인도 필요시 다시 인증한다. 코드와 토큰은 공유하지 않는다.

```bash
umask 077
gh auth login --hostname github.com --git-protocol https --web --insecure-storage
# 프론트엔드도 운용할 때만 ggyaal로 한 번 더 실행
# gh auth login --hostname github.com --git-protocol https --web --insecure-storage
claude auth login
codex -c 'cli_auth_credentials_store="file"' login --device-auth
agy login --no-browser
test -s ~/.claude/.credentials.json && test -s ~/.codex/auth.json && test -s ~/.gemini/antigravity-cli/antigravity-oauth-token && test -s ~/.config/gh/hosts.yml && echo OK
exit
```

OK가 없으면 중단한다. gh와 세 CLI 모두 새 로그인이 필수다. 기존 봇과 토큰 갱신 상태를 공유하지 않는다. 다음 단계 실행은 사용자가 재로그인을 마쳤다는 확인이다. 상태 검사는 로그인 시각이나 토큰 독립성을 증명하지 않는다.

### 4. 관리자 셸에서 인증 검사 및 기동

```bash
D=/root/cezar-cutover
sudo systemd-run --unit=cezar-cutover --collect --wait --pipe -p TimeoutStopSec=10min --setenv=SOURCE_USER=ggyaal "$D/migrate-to-cezar.sh" --activate-after-login
sudo "$D/verify-cezar.sh"
```

별도 승인한 재부팅 뒤 실행한다.

```bash
sudo /root/cezar-cutover/verify-cezar.sh --post-reboot
```

기동 단계가 cezar로 gh auth setup-git과 Git 전역 HTTPS insteadOf를 설정한다. 원격 URL 원문을 유지하고 각 저장소의 작성자에 맞는 gh 자격 증명 도우미를 설정한다. 세 CLI 인증과 각 저장소의 팀 래퍼 API 및 비대화식 HTTPS ls-remote가 성공해야 기동한다. 키링이 로그인 셸에서만 열리면 이 단계에서 중단한다. 기동 직전에는 작업·이력·worktree를 엄격히 비교한다. 이후 대기 작업의 running/done 전환과 worktree 정리를 허용한다.

외부 Tunnel과 원격 cockpit 재연결, Discord 질문·보고·사용량·테스트 PR 카드, 예약과 대기 목록, 기존 세션의 claude --resume, cez-manager, 승인된 CLI 추론과 재부팅 후 무로그인 접근을 확인한다. 확인 전 요청 동결을 풀지 않는다.

## 복구

데이터 이전 중 실패하면 자동 복구를 시도한다. 로그인 대기 이후에는 자동으로 원본을 재기동하지 않는다. 인증 실패는 터미널의 Authentication failed 메시지에서 실패한 CLI를 확인하고 3단계 셸에서 해당 CLI 재로그인 후 기동 단계를 재시도한다. activation-attempted 이후에는 새 작업·푸시·댓글을 대조한 후 수동 복구 여부를 결정한다. cezar 셸을 먼저 종료한다.

```bash
sudo /root/cezar-cutover/rollback-to-ggyaal.sh --dry-run
sudo /root/cezar-cutover/rollback-to-ggyaal.sh --lock
systemctl --user is-active cezar.service ai-team-discord-bot.service
```

롤백은 cezar 서비스를 중지하고 ggyaal 서비스를 복구한다. 기존 계정의 홈과 사용자가 만든 99-cezar의 내용·소유권·권한을 복원하므로 기존 비밀번호 없는 sudo 권한도 남는다. 새로 만든 계정은 --lock으로 잠그고 이전 중 만든 규칙을 회수한다. 새 쓰기는 역복사하지 않는다. staging의 migrated와 백업을 대조한다.

롤백 성공 후 재시도할 때만 다음 명령을 별도로 실행한다. --reset은 백업·로그를 포함한 상태 전체를 /var/lib/cezar-cutover.archive.XXXXXXXX/state로 옮긴다. staging과 계정은 그대로 둔다. 자동 생성된 계정은 규칙이 사라져 기존 계정 사전 검사를 통과하지 못하므로 별도 승인 후 계정 상태를 정리한다. 기존 계정은 준비 단계부터 다시 진행한다.

```bash
sudo /root/cezar-cutover/rollback-to-ggyaal.sh --reset
```

기존 cezar 계정으로 --lock 롤백에 성공한 경우 위 --reset을 한 번 실행하고 1단계의 새 SHA 설치와 해시 비교부터 2 → 3 → 4단계까지 반복한다. 0640으로 복원된 99-cezar는 직접 수정하지 않는다. 이전 시도의 로그인 파일은 staging/migrated에 남을 수 있고 기존 홈으로 돌아온 키링도 재사용을 보장하지 않는다. 복사하거나 삭제하지 말고 필요한 GitHub 계정과 Claude·Codex·AGY를 모두 다시 인증한다. --reset은 원격 토큰을 폐기하지 않는다. 재부팅 후에는 cezar 로그인 전에 --post-reboot로 검증한다.

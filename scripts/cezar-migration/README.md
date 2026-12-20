# Cezar 사용자 서비스 이전 절차

독립 검토와 격리 리허설을 통과한 커밋만 사용한다. 실제 전환과 재부팅은 별도 승인 대상이다. cezar는 모든 명령을 비밀번호 없이 root로 실행할 수 있다. 원격 요청, 에이전트, 저장소 코드, 홈과 인증 자료를 root 신뢰 경계로 취급한다. 기존 관리자 SSH/콘솔 세션을 유지한다. Cezar 터미널과 봇에서 실행하지 않는다.

## 1. 관리자 셸에서 준비

작업·자동화·봇 요청·CLI·Git 쓰기를 동결하고 실행 중인 작업을 종료한다. 예약과 대기 ID, 외부 접속, 봇 상태를 기록한다. cezar 세션과 linger가 없어야 한다. MN56 janitor가 공유 Docker 리소스를 정리할 수 있고 docker 그룹은 root에 준하므로 자동 변경하지 않는다. 공유 사용량 파일은 복사 시점의 사본이다. 봇은 기존 계정에 남으므로 이후 사용량 갱신을 별도로 대조한다.

아래 각 단계에서 실패하면 중단한다. 승인된 전체 SHA와 별도 경로로 받은 검토자 SHA-256 목록을 사용한다. 목록은 아래 다섯 파일의 basename 기준이다. 비밀번호는 sudo 프롬프트에만 입력한다.

```bash
cd ~/AI/projects/infrastructure
read -rp 'Approved commit SHA: ' SHA
git fetch origin
D=/root/cezar-cutover
sudo -v
(
  set -euo pipefail
  [[ $SHA =~ ^[0-9a-f]{40}$ ]]
  sudo install -d -m700 -o root -g root "$D"
  for f in common.sh state.py migrate-to-cezar.sh rollback-to-ggyaal.sh verify-cezar.sh; do
    git show "$SHA:scripts/cezar-migration/$f" | sudo install -m700 -o root -g root /dev/stdin "$D/$f"
  done
  sudo sh -c 'cd /root/cezar-cutover && sha256sum common.sh state.py migrate-to-cezar.sh rollback-to-ggyaal.sh verify-cezar.sh'
)
# 다섯 해시가 모두 일치할 때만 계속한다.
sudo env SOURCE_USER=ggyaal "$D/migrate-to-cezar.sh" --dry-run
```

dry-run은 파일을 쓰지 않는다. 계정·홈·규칙·유닛·봇·공간·작업 상태를 확인한다. 0만 통과이며 3은 점검 차단이다. 비관리자는 정책을 확인할 수 없다. 기존 cezar는 일반 UID, 동일 이름 기본 그룹, 본인 소유 홈(0700 또는 0750), root 소유 단일 링크 99-cezar의 정확한 한 줄을 요구한다. 추가 규칙이 있으면 중단한다. 실전에서 0440으로 교정하고 visudo 계열로 파일과 전체 정책을 검사한다. 계정과 관련 자원이 모두 없으면 전용 계정을 만든다.

## 2. 데이터 이전

```bash
sudo systemd-run --unit=cezar-cutover --collect --wait -p TimeoutStopSec=10min --setenv=SOURCE_USER=ggyaal "$D/migrate-to-cezar.sh"
sudo journalctl -u cezar-cutover --no-pager -n 40
sudo ls /var/lib/cezar-cutover/logs/
sudo test -f /var/lib/cezar-cutover/awaiting-login
```

원본 중지 후 최종 백업을 체크섬으로 비교한다. 기존 홈 전체는 root 전용 staging의 original에 보존한다. 위치는 /var/lib/cezar-cutover/original-location에 기록한다. 새 홈에는 기존 파일도 합치되 같은 이름이면 이전 데이터가 우선한다. SSH 키, gh 설정, 알려진 CLI 인증 파일과 Cezar 런타임은 원본에서 제외한다. 캐시와 다른 설정에 인증 정보가 남을 수 있다. 백업·로그·staging을 공개하지 않는다.

Claude 프로젝트 디렉터리와 설정, 매니저, Git 포인터, 절대 링크, JSON 상태를 변환한다. 대화와 지정된 이력 외 텍스트에 원본 경로가 남으면 파일명만 기록하고 중단한다. 바이너리·SQLite 내부 경로는 별도 검토한다. 원본 서비스는 disable 후 조건 파일로 재기동을 막고 대상 유닛은 .pending 상태로 둔다. 이때부터 인증 완료까지 서비스 중단이 계속된다.

## 3. cezar 셸에서 직접 로그인

팀 래퍼는 Git 작성자에 따라 42jeelee(인프라·백엔드)와 ggyaal(프론트엔드)을 구분한다. 조사한 저장소 16개는 모두 42jeelee였다. ggyaal 저장소도 운용하면 두 번째 로그인도 실행한다. 각 브라우저에서 해당 계정을 확인한다. gh가 Git 인증 설정을 물으면 건너뛰어도 된다. 전역 활성 계정을 수동 전환하지 않는다.

```bash
sudo -iu cezar
export PATH="$HOME/.local/bin:$(sed -nE 's|^ExecStart=([^ ]+)/cezar( .*)?$|\1|p' ~/.config/systemd/user/cezar.service.pending):$PATH"
gh auth login --hostname github.com --git-protocol https --web
# 프론트엔드도 운용할 때만 ggyaal로 한 번 더 실행
# gh auth login --hostname github.com --git-protocol https --web
claude auth login
codex login
agy login
exit
```

세 CLI 모두 새 로그인이 필수다. 기존 봇과 토큰 갱신 상태를 공유하지 않는다. 다음 단계 실행은 사용자가 재로그인을 마쳤다는 확인이다. 상태 검사는 로그인 시각이나 토큰 독립성을 증명하지 않는다.

## 4. 관리자 셸에서 인증 검사 및 기동

```bash
D=/root/cezar-cutover
sudo systemd-run --unit=cezar-cutover --collect --wait -p TimeoutStopSec=10min --setenv=SOURCE_USER=ggyaal "$D/migrate-to-cezar.sh" --activate-after-login
sudo "$D/verify-cezar.sh"
# 별도 승인한 재부팅 뒤
sudo /root/cezar-cutover/verify-cezar.sh --post-reboot
```

기동 단계가 cezar로 gh auth setup-git과 Git 전역 HTTPS insteadOf를 설정한다. 원격 URL 원문을 유지하고 각 저장소의 작성자에 맞는 gh 자격 증명 도우미를 설정한다. 세 CLI 인증과 각 저장소의 팀 래퍼 API 및 비대화식 HTTPS ls-remote가 성공해야 기동한다. 키링이 로그인 셸에서만 열리면 이 단계에서 중단한다. 기동 직전에는 작업·이력·worktree를 엄격히 비교한다. 이후 대기 작업의 running/done 전환과 worktree 정리를 허용한다.

외부 Tunnel과 원격 cockpit 재연결, Discord 질문·보고·사용량·테스트 PR 카드, 예약과 대기 목록, 기존 세션의 claude --resume, cez-manager, 승인된 CLI 추론과 재부팅 후 무로그인 접근을 확인한다. 확인 전 요청 동결을 풀지 않는다.

## 복구

데이터 이전 중 실패하면 자동 복구를 시도한다. 로그인 대기 이후에는 자동으로 원본을 재기동하지 않는다. 인증 실패는 재로그인 후 기동 단계를 재시도한다. activation-attempted 이후에는 새 작업·푸시·댓글을 대조한 후 수동 복구 여부를 결정한다. cezar 셸을 먼저 종료한다.

```bash
sudo /root/cezar-cutover/rollback-to-ggyaal.sh --dry-run
sudo /root/cezar-cutover/rollback-to-ggyaal.sh --lock
systemctl --user is-active cezar.service ai-team-discord-bot.service
```

롤백은 기존 99-cezar까지 포함해 sudoers.d의 모든 cezar 참조를 검사한다. 독립된 직접 규칙을 제거하고 다른 사용자의 규칙은 보존한다. 별칭·연속행 등 분리할 수 없는 파일은 오류로 보고하므로 관리자가 잔여 권한을 확인해야 한다. --lock은 새로 만든 계정에만 적용한다. 대상 관리자 정지와 4321 포트 해제를 확인하고 원본을 복구한다. 이전 이후 쓰기는 자동 역복사하지 않는다. 재시도 전 차이와 백업을 대조하고 별도 승인 후 staging·계정·복구 상태를 정리한다.

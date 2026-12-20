# Cezar 사용자 서비스 이전 초안

이 도구는 Ubuntu systemd, 기존 NVM 설치, 기본 로컬 API 포트 4321, Team-JEGL의 AI 디렉터리 구조를 전제로 한다. 기존 서비스 소유자가 관리자 셸에서 실행한다. 새 계정은 잠긴 비밀번호로 생성되지만 모든 명령을 비밀번호 없이 root로 실행할 수 있다. 원격 요청, 에이전트, 인증 자료와 복사한 실행 파일 모두 root 신뢰 경계에 들어간다. Discord 관리자 명령 실행기는 사용하지 않는다.

## 실행 전

격리된 복제 환경에서 성공 경로와 실패 복구를 검증한 후 유지보수 시간에 사용한다. 독립 관리자 세션을 유지하고 팀 작업, 자동 실행, 봇 요청, CLI와 Git 쓰기를 동결한다. 예약 목록과 대기 ID, 외부 접속, 봇 기능을 먼저 기록한다. 진행 중인 작업은 정상 종료를 기다린다. 서비스 중지와 복사 사이의 새 요청은 자동 차단되지 않는다. 인증 갱신, 키링 종속성, 저장소 밖 경로, 공유 사용량 파일, 사용자 타이머와 UID 기반 소켓을 별도로 검토한다. 원본과 복사본을 동시에 쓰지 않는다.

아래 명령은 이 디렉터리에서 실행한다. 검토한 파일만 root 전용 위치에 고정하고 systemd 시스템 관리자가 전환을 진행한다. 관리자 셸에서 먼저 sudo 인증을 완료한다. 비밀번호를 인자나 환경에 넣지 않는다.

```bash
export SOURCE_USER="$(id -un)"
./migrate-to-cezar.sh --dry-run
# 종료 코드 0일 때만 아래 단계로 진행
D=/root/cezar-cutover
sudo -n install -d -m700 "$D"
sudo -n install -m700 common.sh state.py migrate-to-cezar.sh rollback-to-ggyaal.sh verify-cezar.sh "$D/"
sudo -n systemd-run --unit=cezar-cutover --collect --wait --setenv="SOURCE_USER=$SOURCE_USER" "$D/migrate-to-cezar.sh"
sudo -n journalctl -u cezar-cutover --no-pager -n 40
sudo -n /root/cezar-cutover/verify-cezar.sh
# 별도 승인된 재부팅 이후
sudo -n /root/cezar-cutover/verify-cezar.sh --post-reboot
```

드라이런은 원본 목록·공간·작업 상태만 읽는다. 종료 코드 3은 작업 정리 또는 상태 점검이 필요하다는 뜻이다. 검증과 복구의 드라이런은 계획만 출력한다. 관리자 전용 검사와 실제 인증 성공은 보장하지 않는다.

## 변경과 복구

1. 원본 홈 전체 대신 AI 소스와 Git 메타데이터, 추가 E2E worktree, Cezar 상태, 설정, CLI, 해당 SSH 키만 선택한다. authorized_keys와 에이전트 소켓, Cezar 인스턴스와 임시 런타임은 제외한다. root 전용 /var/lib/cezar-cutover 아래 UTC 시각별 사본을 만든다. 여유 공간은 선택 크기의 두 배와 1GiB 이상 필요하다.
2. 기존 계정이나 정책 파일이 있으면 거부한다. 독립 규칙과 전체 정책을 검사한다. visudo가 검사 모드를 제공하지 않으면 visudo.ws 또는 visudo-rs를 찾는다. 문법 오류를 다른 검사기로 무시하지 않는다.
3. 사전 복사 후 원본 서비스를 비활성화하고 최종 동기화한다. 복사본의 서비스, 등록 루트, 작업 인덱스, Git 포인터와 절대 링크를 바꾼다. 대화 본문, 소스와 SQLite 내부 경로, Claude의 경로 인코딩 디렉터리는 일괄 편집하지 않는다. 이전 세션 재개와 하드코딩된 팀 지침은 직접 확인한다. SSH는 파일 키를 쓰며 별도 에이전트나 키링이 필요하면 재설정한다.
4. linger와 새 서비스를 켠다. 시작 직후 대화 행 수, 작업 ID, 대기 ID와 worktree를 비교한다. 이후 실행에서는 정상 완료된 대기 작업과 제거된 worktree를 허용한다. 과거 기록 정리 후에는 기준 재검토가 필요하다. 같은 설치의 성공 후 재실행은 검증만 수행한다.
5. 자동 검사 실패 시 관리 규칙 제거, 대상 서비스 및 linger 중단, 원본 재기동을 시도한다. 전원 장애나 강제 종료, 사용자 관리자 장애 시 아래 명령을 사용한다. 원본은 전환 시점 상태이며 이후 변경은 자동 역복사하지 않는다. 계정 잠금만으로 열린 세션이나 발급된 토큰은 폐기되지 않는다.

```bash
sudo -n /root/cezar-cutover/rollback-to-ggyaal.sh --dry-run
sudo -n /root/cezar-cutover/rollback-to-ggyaal.sh --lock
systemctl --user is-active cezar.service ai-team-discord-bot.service
```

복구 후 재실행은 기존 계정이나 백업을 덮어쓰지 않도록 차단한다. 남은 staging, 대상 홈과 root 백업은 비밀 자료다. 보존·폐기와 재시도는 차이를 확인한 후 별도로 승인한다. 원본 자체가 손상되면 두 서비스가 모두 중지된 상태에서 백업을 격리 복원하고 기존 소유권과 그룹을 재검토한다.

## 수동 인수 검사

- 외부 네트워크에서 Tunnel 인증 후 기존 대화와 예약·대기 목록을 대조한다. 새 작업 생성은 검증이 끝날 때까지 제한한다.
- Discord에서 질문, 보고, 오류, 사용량 갱신 및 테스트 PR 카드의 승인 전달을 확인한다. 실제 병합은 수행하지 않는다. 봇은 기존 계정에 남으며 로컬 HTTP/SSE와 CLI 상태를 확인한다.
- 각 CLI의 무해한 추론과 SSH 저장소 읽기를 계정별로 확인한다. 모델 목록 조회만으로 추론 가능 여부를 판정하지 않는다.
- 재부팅 후 로그인 전에 외부 접속을 확인하고 위 재검사를 실행한다. 실패 시 원본 서비스와 외부 경로를 다시 확인한다.

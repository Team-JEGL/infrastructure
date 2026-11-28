# Phase 01 Kafka Infrastructure 점검 및 구현

| 항목 | 결과 |
| --- | --- |
| Phase | 01 Kafka Infrastructure |
| Task | 조직·로컬 현황 점검, 새 저장소 이관용 Kafka 인프라 구현 |
| Status | 독립 검토 1/2회차 수정 및 정적 검증 완료. 실행 검증 미실행 |
| Assigned Agent | Codex |
| Repository | 조사 컨텍스트 Team-JEGL/ai-team. 대상 Team-JEGL/infrastructure는 현재 조회 계정으로 접근 미확인 |
| Branch | `cez/fe91ff31`, 깨끗한 worktree |
| Pull Request | 없음 |
| Implemented | `infrastructure/`에 Compose 3개, README, 환경 예시, Git 제외 및 셸 줄바꿈 설정, CI, Dependabot, 스모크 테스트 제공 |
| Tests | YAML 5개 및 구조 단언, `bash -n scripts/smoke.sh`, README PowerShell 예제 2개 파싱 통과. ShellCheck 미실행 |
| Verification | Docker Hub 레지스트리에서 Kafka 4.1.2·Kafbat UI v1.5.1의 고정 digest와 Linux AMD64·ARM64 매니페스트 확인. Docker CLI/엔진·WSL 배포판 부재로 Compose 렌더링, 기동 및 Health, UI HTTP, 내부·호스트 Produce/Consume, 컨테이너 재생성 후 영속성 미실행. 원격 CI 및 OCI 실기동 미실행 |
| Security Checks | 산출물 10개에 대한 제한적 비밀 파일명·본문 패턴 검사에서 후보 0개. Gitleaks CI 정의 작성 및 정적 확인, 실제 Gitleaks 미실행 |
| Known Issues | 현재 환경의 Docker 실행 경로 부재. 운영 SASL_SSL 자격 증명·ACL·UI 접근 방식 및 OCI 리소스 확인 필요 |
| Unresolved Decisions | 운영 UI 사용 시 인증과 접근 경로 |
| Next Task | 사용자가 Windows에 Docker를 설치하고 비공개 저장소를 생성한 뒤 Cezar에 등록하여 매니저를 연결합니다. 계정 매핑 PR은 별도 작업에서 진행합니다. 이관과 실행 검증은 후속 작업입니다. |

## 저장소와 명세 차이

- 필수 문서는 실제로 `C:\AI\ai-team\docs\common-platfom\`에서 발견해 읽었습니다. 폴더명에 오타가 있습니다.
- 래퍼로 인증 로그인 `42jeelee`를 확인했습니다. 조직 저장소 조회의 응답에는 private `ai-team` (`main`) 하나가 있었습니다. 원격 루트에는 README, docs, policies, scripts, skills, workflows 등이 있었습니다. `infrastructure`, `backend`, `frontend` 이름으로 수행한 콘텐츠 조회는 각 HTTP 404였습니다. 결과는 이 계정의 가시 범위입니다.
- `C:\AI\projects`에는 빈 `backend`와 `frontend` 디렉터리가 있습니다. 이 경로에서 이관하거나 재사용할 구현을 발견하지 못했습니다.
- 확정 로컬 경로는 `C:\AI\projects\infrastructure`이고 GitHub 계정은 `42jeelee`입니다. 이 경로는 현재 `Configure-Worktree.ps1`의 매핑 범위 밖이며 계정 매핑 PR은 별도 작업에서 진행합니다.

## 산출물

- `compose.yaml`, `compose.local.yaml`, `compose.production.yaml` — 개발 내부망, Windows 로컬 루프백, 운영 SASL_SSL 및 ACL 인계용 구성.
- `.env.example`, `.gitignore`, `.gitattributes` — 공개 샘플·환경 파일 제외·셸 줄바꿈.
- `README.md`, `scripts/smoke.sh`, `.github/workflows/phase01.yaml` — 연결·영속성 확인 방법, 자동 검증, CI Gitleaks.

## 확정된 사용자 결정

- **Docker** — 사용자가 이 Windows PC에 직접 설치합니다.
- **GitHub 저장소** — `Team-JEGL/infrastructure`의 비공개 신규 생성을 승인했습니다. 저장소 생성, Cezar 등록, 매니저 연결은 사용자가 직접 진행합니다.
- **계정과 경로** — GitHub 계정은 `42jeelee`, 로컬 경로는 `C:\AI\projects\infrastructure`입니다. 계정 매핑 PR은 별도 작업에서 진행합니다.
- **이번 작업 상태** — 보고서에 결정을 기록했습니다. 저장소 생성, 이관, push, Docker 설치, 실행 검증은 수행하지 않았습니다.

운영 UI의 접근 방식은 미결정입니다. 인증된 관리 경로가 검증될 때까지 운영 UI 생략을 추천합니다.


## 독립 검토 59f0ef1d 반영 (1/2회차)

- **B1** — Linux 스모크와 Windows 절차에서 Kafka 컨테이너를 `--force-recreate`로 교체합니다. 컨테이너 ID 변경을 단언하고 동일한 명명 볼륨으로 다시 연결해 메시지를 확인합니다.
- **B2** — Kafka UI의 `/api/clusters`에서 `phase01` 클러스터가 `ONLINE`이 될 때까지 제한된 횟수로 재시도합니다. 상태 값은 [Kafbat UI v1.5.1 API 계약](https://github.com/kafbat/kafka-ui/blob/v1.5.1/contract-typespec/api/clusters.tsp)에서 확인했습니다.
- **B3** — 브로커와 별개의 임시 클라이언트 컨테이너에서 Docker DNS와 내부 리스너 `kafka:29092`로 송수신합니다. Linux에서 호스트 리스너 검증은 호스트 네트워크로 실행하는 kcat을 사용하고, Windows 문서는 호스트에서 Kafka CLI를 실행합니다.
- **R1·R2·R3·R5** — 환경별 이름이 고정된 공유 네트워크와 외부 서비스 연결 예시를 제공했습니다. 상시 Local 프로젝트는 `phase01-local`로 고정하고 일회성 검증에서만 UUID 프로젝트와 전용 네트워크를 사용합니다. 기존 `.env`를 보존합니다. 서비스에 `unless-stopped`를, 운영에 Docker 로그 회전 10 MB × 5개를 적용했습니다. 힙 및 메모리 수치는 OCI 실측 후 결정합니다.
- **R7·R9** — CI push 이벤트를 main으로 제한하고 ShellCheck와 Dependabot을 추가했습니다. 단일 브로커의 share coordinator 상태 토픽 복제 계수와 최소 ISR은 모두 1입니다.
- **R8** — Docker Hub Registry API의 태그 매니페스트 응답 헤더에서 `edenhill/kcat:1.7.1`의 digest `sha256:8f16a5fed099931ce1122420b7473efe467ff9841d53680b99db25dd1723d711`과 `zricethezav/gitleaks:v8.24.3`의 digest `sha256:e1b35e12a8c6fa8901f060459cfb6b2fc4c484d3afbe3b029733a3bbfab07055`가 산출물과 일치함을 확인했습니다. GitHub API에서 [checkout v4.3.0 태그](https://github.com/actions/checkout/tree/v4.3.0)가 `08eba0b27e820071cde6df949e0beb9ba4906955` 커밋을 가리키는 것도 확인했습니다.

### 후속 항목

- **R4** — 운영과 개발 Compose의 Kafka 이미지 digest 및 공통 설정 간 불일치 방지 검토.
- **R6** — 이관 시 `infrastructure/`의 내용을 대상 저장소 루트에 배치해 워크플로 탐색과 상대 경로를 확인.
- **R10** — 자동 생성이 비활성화된 브로커에 서비스별 계약 토픽을 사전 프로비저닝하는 절차 정의.
- **R11** — IPv6 우선 환경에서 `localhost` 대신 `127.0.0.1` 사용 안내 보강.
- **R12** — 운영 CONTROLLER mTLS 클라이언트 설정, SCRAM 선택 시 초기 자격 증명 주입, 헬스체크 principal ACL 검증.

Docker 실행, ShellCheck, Gitleaks 및 원격 CI는 미실행입니다.

이미지 참고 [Apache Kafka 4.1 Docker](https://kafka.apache.org/41/getting-started/docker/) · [Kafbat UI v1.5.1](https://github.com/kafbat/kafka-ui/releases/tag/v1.5.1).

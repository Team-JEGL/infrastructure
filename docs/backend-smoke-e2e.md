# MN56 백엔드 E2E·이벤트 복구 검증

`scripts/backend-smoke.sh --e2e`는 매 실행마다 고유 Compose 프로젝트(내부 네트워크·전용 볼륨, 포트 미공개)를 만들고, 고정 리비전 6개 서비스로 아래 흐름을 자동 검증한 뒤 스택을 제거한다. 운영·공유 스택과 기존 데이터는 사용하지 않는다.

## 판정 기준과 종료 코드

| 종료 코드 | 의미 |
| --- | --- |
| 0 | 모든 흐름 통과(현 고정 리비전에서는 배지 지급 진입점이 없어 나오지 않는다) |
| 1 | 제품 결함 또는 실행기 오류. 핵심 흐름 중 하나라도 실패하면 그 지점에서 중단한다 |
| 3 | 핵심 흐름은 모두 통과했고, 외부 의존(가입 401)으로 차단됐거나 상위 저장소 미구현(배지 지급 진입점) 항목만 남음 |
| 4 | Kafka 레코드 조회 실패 |
| 2 | 사용법 오류 또는 Docker 사전 점검 실패 |

로그의 `PASS`, `BLOCKED [dependency: …]`, `FAIL`, `INCOMPLETE` 접두어와 마지막 `SUMMARY` 블록으로 원인을 구분한다.

## 자동화한 흐름

| 흐름 | 검증 내용 |
| --- | --- |
| 참여 → 완료 → 보상 | API로 참여·완료. Reward XP 7·포인트 3, 미열람 완료 알림 1건 |
| 레벨 상승 → User 동기화 → 알림 | Reward·User 레벨 2, User XP 7, 레벨 알림 1건 |
| HTTP 멱등성 | 같은 `Idempotency-Key` 재요청이 같은 완료 ID 반환 |
| 브로커 중복 재생 | 실제 Outbox 이벤트를 같은 키·ID·`content-type` 헤더로 재게시. 두 그룹이 끝까지 소비한 뒤 Reward inbox 1행, 알림 1건, 잔액 불변, **양쪽 DLT에 해당 이벤트 0건** |
| Kafka 장애·Outbox 복구 | Kafka 중단 중 완료 성공·`published_at` NULL·잔액 불변 → 재기동 뒤 발행, XP 14·포인트 6, 복구 알림 1건 |
| DLT: 재시도 불가 이벤트 | `userId`가 잘못된 완료 이벤트 게시. Reward는 원본 키·값을 `challenge.participation.events.reward-service.dlt`로, Notification은 `INVALID_EVENT` 포인터(토픽·오프셋·eventId)를 `ops01a.notification.dlt`로 보내고 두 그룹 모두 다음 오프셋으로 진행. inbox·알림 0건, 잔액 불변 |
| DLT: 재시도 소진 → 재처리 → 멱등성 | `reward_db` 접속 차단 중 세 번째 완료. Reward가 최초 처리와 재시도 2회, 총 3회 시도 후 DLT 기록(Notification은 정상 알림). 차단 해제 뒤 잔액 불변 확인, DLT 레코드 키·값이 Outbox 원본과 일치함을 확인한 뒤 원 토픽으로 2회 재게시. XP 21·포인트 9, inbox 1행, 알림 1건, DLT 레코드 1건 유지, User XP 21 |
| 배지 지급 → 알림, SSE | 계약 형식의 합성 `badge.award.granted.v1`로 알림 생성, SSE 실시간 `notification.created` ID 일치, `Last-Event-ID` 재접속 재생. 실제 지급 진입점은 `INCOMPLETE` |
| 서비스 재시작·데이터 보존 | 앱 6개·PostgreSQL 재시작 전후 보상 요약·원장·알림 스냅샷 동일, 완료 재요청 ID 유지, User 레벨 2·XP 21 |
| 회원가입 → 이메일 인증 → 프로필 | 아래 의존 관계 참조. 마지막에 실행하며 결과를 `PASS`/`BLOCKED`/`FAIL`로 분류 |

### 가입 경로 의존 관계

고정 Auth를 사용하는 기존 실행기는 직접 관측한 등록 응답과 메일 전달 결과를 사용한다.

| 관찰 | 분류 |
| --- | --- |
| `POST /api/v1/accounts`가 401 | `BLOCKED [dependency: isolated-environment sign-up 401 task]` |
| 202 이후 Mailpit 메일 없음 | `FAIL`. 해당 계정의 미발송 Outbox 행과 Auth 전달 경고를 기록. 실제 전달 응답 상태를 관측할 수 없으면 원인은 미확정 |
| 위 외의 가입 응답, 인증 204 실패, 프로필 미생성 | `FAIL` (제품 결함) |

고정 Auth(`543b4ac`, MN56의 `f341322`도 동일)는 메일 전송 실패의 HTTP 상태를 기록하지 않는다. 별도 무인증 요청에서 받은 401은 기존 정책을 확인한 관찰이며 실제 전달 응답의 상태를 입증하지 않는다.

`BLOCKED`는 종료 코드 3으로 끝나 제품 실패(1)와 구분된다. 의존 작업이 끝나면 같은 명령으로 재실행해 `PASS`를 확인한다.

## 검증 상태 (2026-12-08)

**확인됨 — 전체 `--e2e` 실측 (MN56, 2026-12-08T12:22:52Z–12:28:41Z)**

- 실행 커밋 `afbbfc84db67bbee9f0a6b8e13ffb493a71fcec3`(이후 커밋은 이 문서만 변경). MN56 로컬 Docker Engine(`unix:///var/run/docker.sock`)에서 `sg docker -c`로 실행. 고유 프로젝트 `backend-smoke-31627eff-…`, 포트 미공개라 실행 중인 MN56 스택(`mn56-test-793c7a58-…`, 127.0.0.1:18080–18086·18443)과 겹치지 않았고, 그 스택은 건드리지 않았다. 종료 후 `backend-smoke` 컨테이너·볼륨 0개.
- 고정 리비전 JAR를 JDK 25로 새로 빌드. Auth `451e0f5b…`(`543b4ac`). 나머지 5개(`challenge 990506d8…`, `notification 7fcf5d3b…`, `reward d5b24055…`, `user 3b80d187…`, `web-bff 345541ca…`)는 MN56 스택의 JAR와 SHA-256이 같다.
- 종료 코드 **3**: 핵심 흐름 전부 `PASS`, 가입 `BLOCKED`, 배지 `INCOMPLETE`.

| 사례 | 결과 |
| --- | --- |
| BFF 익명 세션, Auth OIDC/PKCE 리다이렉트 | PASS |
| 참여 → 완료 → 보상, 레벨 2 동기화·알림 | PASS (XP 7·포인트 3, User 2:7) |
| HTTP 멱등성, 헤더 포함 브로커 중복 재생 | PASS (inbox 1행, 알림 1건, 양쪽 DLT 0건) |
| Kafka 중단·Outbox 복구 | PASS (XP 14·포인트 6, 복구 알림 1건) |
| DLT 재시도 불가 이벤트 | PASS (Reward 원본 키·값, Notification `INVALID_EVENT` 포인터, inbox·알림 0건) |
| DLT 재시도 소진 → 2회 재처리 | PASS (XP 21·포인트 9, inbox 1행, 알림 1건, DLT 1건 유지, User XP 21) |
| SSE 실시간·`Last-Event-ID` 재접속 | PASS |
| 배지 | PARTIAL/INCOMPLETE (합성 이벤트로 알림만 확인, Reward `a96278f`에 지급 진입점 없음) |
| 앱 6개·PostgreSQL 재시작 후 보존 | PASS |
| 회원가입 | 가입 202 후 메일 없음. 미발송 Auth outbox 1행과 전달 경고 18건을 관측했다. 당시 기록은 BLOCKED였고 현재 판정은 FAIL이다. |

- 재시도 소진 사례에서 `reward_db` 접속을 다시 연 직후 `rewards/me`가 한 번 HTTP 500을 냈다. 커넥션 풀이 회복되는 동안의 응답이며 같은 대기 안의 재시도에서 통과했다(stderr 기록, 판정 영향 없음).
- 재시작 후 자원(참고): 앱 컨테이너 RAM 214–275 MiB, Kafka 437 MiB, PostgreSQL 120 MiB, DB 5개 각 약 8.2–8.4 MB, Kafka 데이터 1,352 KiB.
- 당시 별도 무인증 프로브의 401을 원인으로 분류했던 기록이다. 현재 실행기는 실제 등록 요청의 401만 BLOCKED로 분류한다.
- `shellcheck -x scripts/backend-smoke.sh scripts/backend-smoke-e2e.sh scripts/backend-smoke-e2e-postgres.sh` 통과(ShellCheck 0.11.0). `--check-config --e2e`에서 12개 서비스 Compose 격리 검사 통과.
- 고정 소스 확인: Reward `CompletionEventReader`는 `content-type: application/cloudevents+json`이 없으면 `InvalidCompletionEvent`(재시도 불가)로 DLT 처리한다. 이전 브랜치의 중복 재생은 헤더 없이 게시했으므로 "inbox 1행"이 중복 제거가 아니라 거부로도 성립했다. 지금은 헤더를 붙이고 DLT 0건도 함께 검사한다.

**미확인**

- 가입 이후 단계(이메일 인증, 계정 활성화, User 프로필 생성): Auth가 Notification 호출에 서비스 토큰을 붙이지 않는 auth-service 결함 때문에 실행되지 않았다. 수정 후 같은 명령을 다시 돌려 `PASS`가 되는지 확인해야 한다.
- 실제 배지 지급 경로: Reward에 진입점이 없다.
- 이전 브랜치(cez/4a014dfc)의 임시 루프백 실행기 관찰: 재현할 수 없어 참고로만 남긴다.
- PostgreSQL 단독 재현(`backend-smoke-e2e-postgres.sh`): 이 호스트에 PostgreSQL 서버 바이너리가 없어 다시 돌리지 않았다.

## 실행

Linux의 로컬 Docker 브리지에 접근 가능한 테스트 호스트, Bash, Docker Compose, JDK 25, Git, curl, jq, OpenSSL이 필요하다. 실행 결과를 보존하려면 Bash에서 `pipefail`을 켠다. 계정이 `docker` 그룹에 속해 있지만 현재 셸에 그룹이 적용되지 않았다면 마지막 두 명령을 `sg docker -c '…'`로 감싼다(권한 변경 아님).

```bash
set -o pipefail
jars=$(mktemp -d)
timeout 900 bash scripts/resource-build.sh "$jars" scripts/backend-smoke-revisions.tsv
timeout 90 bash scripts/backend-smoke.sh --check-config --e2e "$jars"
timeout -k 80 1800 bash scripts/backend-smoke.sh --e2e "$jars" 2>&1 | tee e2e-results.log
```

매 실행은 고유 Compose 프로젝트와 내부 네트워크·볼륨을 생성한다. 초기화는 실행 중 생성된 DB에 챌린지 3건과 User fixture 1건을 넣고, Reward 레벨 정책과 DB 연결 대기 2초(재시도 소진 사례의 시도당 상한)를 설정하며, 고정 User가 쓰는 `reward.level.events.user-service.dlt`·`reward.experience.events.user-service.dlt`를 만든다. Kafka 중단과 서비스·DB 재시작은 그 프로젝트에서만 실행한다. 종료 시 전용 컨테이너와 볼륨을 제거한다. `--e2e`의 종료 코드는 위 표를 따른다. 기존 `backend-smoke.sh "$jars"`는 기존 PR 검사를 실행한다.

테스트 사용자는 테스트 키의 `sub=01900000-0000-7000-8000-000000000001`과 연결한 임시 프로필이다. 가입 검사는 별도 `example.test` 주소와 무작위 암호로 `POST /api/v1/accounts`를 호출하고, Mailpit에서 토큰을 받아 `POST /api/v1/email-verifications`로 확인한다. 인증 후 새 계정의 User 프로필을 읽어 레벨 1·XP 0을 확인한다. 가입과 인증은 Auth에 직호출한다. 고정 Auth가 요구하는 `sub=web-bff`, `client_id=web-bff`, `aud=auth-service`, `scope=auth.account:register` 및 역할 클레임이 없는 별도 테스트 토큰을 사용한다. 이 토큰은 임시 Auth 키로 서명하므로 BFF의 실제 토큰 발급은 검증 범위 밖이다. 암호와 토큰은 결과 파일에 기록하지 않는다. [Mailpit v1.34.0 API 스키마](https://raw.githubusercontent.com/axllent/mailpit/v1.34.0/server/ui/api/v1/swagger.json)

실행 중 테스트 API는 프로젝트 내부 주소의 `/api/v1`을 사용한다. Auth는 `https://auth-service:8443`, 서비스 HTTP는 내부 8080, Mailpit은 내부 8025다. 접속 가능한 장기 테스트 URL과 통합 API 문서의 게시 주소는 환경·인터페이스 작업의 산출물이다. 재현용 루프백 주소는 종료와 함께 해제했다.

Docker 없이 PostgreSQL 제약과 영속성만 재현하려면 PostgreSQL 서버 바이너리와 `unzip`을 준비한다.

```bash
PG_BIN_DIR=/usr/lib/postgresql/18/bin timeout 100 bash scripts/backend-smoke-e2e-postgres.sh "$jars"
```

고정 JAR에 포함된 마이그레이션을 새 로컬 Unix 소켓 DB에 적용했다. 동일 이벤트 ID 삽입 결과는 첫 시도 inbox 1·알림 1, 두 번째 inbox 0·알림 0이었다. PostgreSQL 재시작 뒤 완료·미발행 Outbox·프로필·inbox·알림이 유지됐다. 이 결과는 이전 세션 기록이며 DB 수준 제약만 보여 준다.

## 담당 저장소와 수용 기준

| 담당 저장소와 확인 SHA | 확인 사항 | 수용 기준 |
| --- | --- | --- |
| Auth `543b4acdc6c7e4ce88e51ba365b6ad4f02766c2f`, Notification `afab561eb7c8bf81e2177c0888b2ca465e5f80f8` | Auth `AccountConfiguration.verificationEmail`은 bearer를 추가하지 않고, Notification `EmailSecurity`는 서비스 인증을 요구한다. | Auth 인증 태스크 결과로 올바른 권한의 서비스 토큰을 사용한다. Notification이 발송 요청을 수락하고 Mailpit에서 대상 수신자의 인증 메일 1건을 읽으며, 인증 204와 자동 생성된 프로필을 관찰한다. |
| Reward `a96278f2e875b9ea6d6e3ce54af871f215c52920`, Notification `afab561eb7c8bf81e2177c0888b2ca465e5f80f8` | `GrantBadge.grant`는 호환 Outbox를 만들지만 고정 Reward 소스에 해당 유스케이스를 호출하는 HTTP·이벤트 진입점이 없다. 완료 보상 소비자는 XP와 포인트를 지급한다. | 제품 경로로 배지 지급을 유발한다. 같은 지급 키 재요청 뒤 Reward 지급 기록·Outbox 이벤트·Notification의 배지 알림이 각각 한 건이다. |
| User `280f4a49aa0c2dc2d24223e61e5ca2b814ea2317`, infrastructure | User의 `user-service-growth` 그룹은 `reward.level.events`와 `reward.experience.events`를 소비하고 실패 시 `<topic>.user-service.dlt`로 보낸다. `config/kafka/topic-contracts.json`과 `start_infra`는 이 소비와 두 DLT를 선언하지 않고, 브로커는 자동 생성을 끈다. E2E 초기화가 임시로 생성한다. | 토픽 계약에 User 소비 그룹과 두 DLT를 선언하고 공용 기동에서 생성한다. Kafka UI에서 그룹의 두 토픽 처리 상태를 확인한다. |
| Challenge `d79abfb373bdc8372c959d191ce0f24e25b9a51b` | 초안 생성은 있으나 게시 HTTP 진입점이 없어 테스트 DB에 게시 상태를 넣었다. | 게시 API가 제공되면 게시 fixture를 API 생성·게시로 전환하고 참여·완료·보상을 같은 방식으로 검증한다. |

현 배치 후보에는 가입·이메일 인증·알림·SSE BFF 라우트가 없다. User growth DLT 실제 기록과 배지 지급 트리거는 담당 작업에서 별도로 확인한다. Web BFF 고정 SHA는 `5dd79623e232112d9c6ff55942617a733519b8af`다. 이전 세션의 루프백 실행에서는 BFF를 기동하지 않았다. 기존 PR #13 로그의 merge SHA `2c8dbf6`에서 12개 readiness, BFF 세션·OIDC/PKCE 리다이렉트, XP 7·완료 알림과 HTTP 재호출 검사가 통과했다.

## 자원과 GitHub Actions

이전 세션(재현 불가 실행기) 기록: 루프백 재시작 직후 Kafka·JVM 4개 합계 RSS는 1,442,616 KiB였다. 프로세스 수명 평균 CPU는 Kafka 15.5%, 앱은 130–160%였다. 이 값은 재기동 시점 측정이며 지속 부하나 컨테이너 한도 측정값과 비교할 수 없다. 파일시스템 사용량은 PostgreSQL 88,120 KiB, Kafka 860 KiB였다. 별도 DB 단독 재현의 PostgreSQL 주 프로세스 RSS는 32,652 KiB, 데이터 디렉터리는 87,760 KiB였다. 전체 Compose의 CPU·RAM·SSD 지표는 Docker 런타임에서 수집해야 한다. E2E 실행기는 재시작 후 컨테이너 CPU·메모리, DB 크기, Kafka 데이터 디렉터리 사용량을 로그에 남긴다.

현행 `.github/workflows/resources.yaml`의 `backend-smoke`는 PR에서 고정 JAR를 빌드하고 30분 제한의 Ubuntu 러너에서 기존 스모크를 실행한다. 동일 워크플로의 `measure` 잡은 서비스 시작·RSS 측정을 별도로 수행한다. 우선 수동 실행 잡에 같은 SHA 목록·로컬 Docker 요구사항을 재사용하고, `--e2e` 로그를 실패 시에도 아티팩트로 보관하는 구성을 제안한다. 종료 코드 3은 "의존·상위 미구현만 남음"이므로 의존 작업 완료 전에는 3을 허용하고 1만 실패로 처리하는 단계 조건을 둔다. 인증 메일과 상품 배지 경로의 수용 기준 충족 뒤 독립 리뷰와 CI 증거를 갖춰 신규 PR 필수 검사로 검토한다. 워크플로 변경, GitHub Actions 실행, PR 병합은 수행하지 않았다.

## 최신 Auth를 사용하는 MN56 실측 실행기

이 브랜치에는 MN56 환경과 인터페이스 변경이 포함되어 있습니다. [격리 스택 절차](mn56-stack.md)에서 고정 SHA의 JAR를 준비하고 새 state를 `init`, `start` 하세요. JDK 25, Node.js, jq가 필요합니다.

```bash
timeout 220 sg docker -c 'bash scripts/mn56-auth-e2e.sh /absolute/path/to/mn56-state'
timeout -k 30 650 sg docker -c 'bash scripts/mn56-auth-e2e.sh /absolute/path/to/mn56-state --core'
timeout -k 30 650 sg docker -c 'bash scripts/mn56-auth-e2e.sh /absolute/path/to/mn56-state --core --backchannel'  # 선택
```

- fixture가 `svc-auth-service`용 새 RS256 키를 0600 로컬 파일에 생성하고 공개 JWK만 내부 JWKS에 게시합니다. Auth의 trust store는 같은 스택의 TLS 인증서를 신뢰합니다.
- `--core`는 같은 실행에서 활성화한 사용자의 액세스 토큰으로 참여·완료, 보상·레벨, SSE, HTTP·Kafka 멱등성, Kafka 복구, DLT 재처리를 확인합니다. Kafka를 재기동하고 Reward DB 연결을 잠시 차단합니다. 중단 시 종료 처리에서 이 실행이 변경한 서비스를 복구합니다.
- Auth OP 로그아웃과 세션 폐기는 기본 실행에 포함됩니다. `--backchannel`을 추가하면 실패하는 격리 HTTPS 대상으로 보내는 Auth outbox 적재를 별도로 확인합니다. 고정 Web BFF에는 Back-Channel Logout 수신 경로가 없으므로 제품 전달은 미구현입니다.
- 종료 코드는 0 성공, 1 검증 실패, 2 잘못된 인자, 4 Kafka 레코드 조회 실패입니다. 기존 고정 스모크의 직접 가입 401은 3입니다.
- DLT 조회는 파티션 오프셋 차이와 실제 레코드 수를 비교합니다. 트랜잭션 제어 레코드나 오프셋 공백으로 일치하지 않으면 조회 실패로 처리합니다.

### 새 state 실측 기록

MN56에서 장기 스택과 다른 루프백 포트(`MN56_PORT_OFFSET=1000`)로 새 state를 초기화했다. 버전 관리된 fixture와 Compose 설정을 사용했고, 아래 SHA의 검증된 JAR를 재사용했다. 새 Auth DB의 Flyway V1–V8 성공을 확인했다.
문서의 기본 명령과 선택 옵션을 포함한 `--core --backchannel` 명령을 실행했으며 모두 종료 코드 0이었다. 최초 `--core` 실행은 작업 세션 중단으로 멈춰 같은 신규 state에서 다시 실행했다.

| 서비스 | 빌드 SHA |
| --- | --- |
| Auth | `59fb423230d0ad62de1cc7b0ee8d1c72b437a640` |
| User | `280f4a49aa0c2dc2d24223e61e5ca2b814ea2317` |
| Challenge | `d79abfb373bdc8372c959d191ce0f24e25b9a51b` |
| Reward | `a96278f2e875b9ea6d6e3ce54af871f215c52920` |
| Notification | `afab561eb7c8bf81e2177c0888b2ca465e5f80f8` |
| Web BFF | `5dd79623e232112d9c6ff55942617a733519b8af` |

| 필수 시나리오 | 결과 | 근거 |
| --- | --- | --- |
| 회원가입·인증 메일 | 통과 | Auth HTTP 202·미활성 계정 및 등록 이벤트, 해당 계정의 Notification `SENT`·전달 Kafka 레코드·Mailpit 수신 |
| 이메일 인증·활성화 | 통과 | HTTP 204, Auth 활성화 시각과 활성화 Kafka 레코드 |
| Kafka 프로필 자동 생성 | 통과 | 활성화 이벤트 소비 후 같은 계정 ID의 User DB 프로필, 레벨 1·XP 0 |
| 로그인·토큰 갱신 | 통과 | PKCE 코드 교환, refresh 회전, 같은 Auth DB 세션 ID |
| 챌린지 생성·참여·진행·완료 | 미구현 | 게시 fixture에서 참여·완료와 Kafka 발행 성공. Challenge 게시·별도 진행 갱신 API가 없다. 초안 생성은 앞선 MN56 검증에서 테스트 관리 토큰으로 확인했다. |
| 완료 보상 지급 | 통과 | 완료 이벤트 소비 후 보상 XP 7·포인트 3 |
| XP·레벨 동기화 | 통과 | Reward·User 레벨 2, User XP 7 및 레벨 알림. 복구까지 실행한 뒤 User XP 21. |
| 배지 획득·알림 | 미구현 | Reward 제품 지급 진입점이 없다. 합성 배지 이벤트에 대한 Notification 알림 생성은 확인했다. |
| SSE 실시간 알림 | 통과 | 합성 배지 이벤트의 알림 ID와 실시간 SSE ID 일치, `Last-Event-ID` 재접속 재생 |
| 로그아웃·세션 폐기·Back-Channel Logout | 미구현 | Auth 세션 폐기, refresh 거절, 선택 실행의 outbox 적재 확인. 고정 Web BFF에는 수신 API가 없다. 수신 구현은 Web BFF PR #3에서 별도 진행 중이다. |
| Kafka 장애 복구 | 통과 | 중단 중 완료 outbox 보존, 재기동 후 이벤트 발행·보상·알림, DLT 원본 재처리 후 XP 21·포인트 9 |
| 중복 이벤트·요청 | 통과 | 같은 완료 ID, 동일 Kafka 레코드 재게시 후 inbox와 알림 각 1건, DLT 0건 |

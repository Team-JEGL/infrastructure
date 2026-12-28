# 기존 백엔드 통합 스모크

Linux에서 로컬 Docker Engine의 브리지 IP에 접근할 수 있는 호스트를 사용합니다. Docker Compose는 `!reset`을 지원해야 합니다. JDK 25, Git, curl, jq, OpenSSL 및 GNU coreutils가 필요합니다. 태그·브랜치 대신 [서비스 커밋 목록](../scripts/backend-smoke-revisions.tsv)의 여섯 리비전을 빌드합니다. 목록을 갱신할 때 서비스별 CI와 매니페스트를 함께 확인하세요.

```bash
jars=$(mktemp -d)
bash scripts/resource-build.sh "$jars" scripts/backend-smoke-revisions.tsv
bash scripts/backend-smoke.sh --check-config "$jars"
bash scripts/backend-smoke.sh "$jars"
```

`--check-config`는 Docker 데몬 없이 테스트용 설정을 생성하고 Compose 구성에서 서비스 12개, 내부 네트워크, 호스트 포트 미게시 및 프로젝트 소유 볼륨을 확인합니다. 전체 실행은 기존 Kafka, 데이터, 메일·스토리지 및 리소스 측정 매니페스트를 사용합니다. 매 실행마다 UUID Compose 프로젝트, 브로커 토픽, 임시 키와 DB 암호를 만들며 종료 시 해당 프로젝트의 컨테이너·볼륨과 임시 설정을 정리합니다. 이미지를 가져오는 단계에는 레지스트리 접근이 필요합니다. 서비스는 내부 네트워크에서 Mailpit과 SeaweedFS를 사용합니다. 기존 `resources.yaml` 워크플로의 `backend-smoke` 잡에서도 같은 진입점을 실행합니다.

| 검증 | 성공 증거 |
| --- | --- |
| 인프라와 애플리케이션 | Kafka 토픽 목록, Kafka UI 헬스, PostgreSQL 쿼리, 인증된 Redis PING, Mailpit·SeaweedFS readiness, Auth OIDC discovery, Challenge 공개 목록, BFF 세션, User·Reward·Notification 보호 경로의 401 |
| BFF → Auth | 익명 세션의 세션 쿠키와 CSRF 토큰, 임시 TLS 인증서로 검증한 OIDC discovery, 같은 authorization endpoint로 향하는 302와 PKCE S256 |
| Challenge → Kafka → Reward 및 Notification | 참여·완료 API 성공, 같은 멱등 키 재호출 시 동일 완료 ID, 사용자 보상 요약의 경험치 7, 해당 챌린지의 읽지 않은 알림 1건 |
| 프로필 수정 권한 | 본인 수정과 재조회 200, `user.profile:write`가 없는 토큰 403 `AUTH_INSUFFICIENT_SCOPE`, 다른 사용자 경로 403·본문의 다른 `userId` 400, 두 프로필 행 불변 |

챌린지 게시 HTTP 경로가 고정된 소스에 없어 테스트 DB에 게시 상태의 샘플 한 건을 넣습니다. 사용자 토큰은 일회용 Auth 스모크 키로 서명하고, 소비 서비스는 Auth JWKS를 통해 서명을 검증합니다. 런타임 결과로 실행 명령, 이 저장소의 커밋, 서비스 커밋 목록, `Ready:`와 각 흐름의 성공 줄, 종료 코드를 보관하세요. 실패 시 프로젝트 상태와 실패 지점의 HTTP 상태 또는 시간 초과 메시지가 출력됩니다.

브라우저 로그인 완료, 토큰 교환·갱신·로그아웃, 가입 메일과 Auth 활성화 이벤트를 통한 User 프로필 생성, 프로필 이미지 업로드, 알림 SSE는 별도 검증이 필요합니다. 고정 리비전의 Auth 메일 요청은 Notification이 요구하는 서비스 bearer 토큰을 보내지 않습니다. 가입 경로에는 인증된 메일 요청, Mailpit 수신, 활성화 응답 및 User의 프로필 응답 증적이 필요합니다. 브라우저 로그인 경로에는 격리된 HTTPS BFF 콜백과 Auth에서 접근 가능한 BFF 공개 JWKS, 테스트 계정, 인증 후 세션 응답이 필요합니다. 이미지와 SSE에는 각각 객체 저장과 읽기 성공, 재접속 후 이벤트 수신 증적이 필요합니다.

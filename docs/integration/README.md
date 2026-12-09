# MN56 통합 테스트 인터페이스

## 환경 태스크 연결 조건

| 항목 | 내부 경로 또는 설정 |
| --- | --- |
| 통합 문서 | 같은 내부 오리진의 `/integration/api/`에서 `docs/integration/api/`를 읽기 전용 정적 디렉터리로 제공합니다. 후행 슬래시를 유지합니다. |
| 서비스별 Swagger UI | `/integration/api/?service=auth`, `user`, `challenge`, `reward`, `notification`, `web-bff`를 선택합니다. JSON은 `/integration/api/openapi/<service>.json`에 있습니다. |
| Swagger UI 배포 파일 | 배치 시 npm의 `swagger-ui-dist@5.36.0`에서 `swagger-ui-bundle.js`와 `swagger-ui.css`를 가져와 `/integration/api/swagger-ui/`에서 로컬 파일로 제공합니다. JS, CSS, JSON MIME 유형을 올바르게 설정합니다. 브라우저가 외부 CDN이나 명세 검증 서버에 접속할 필요가 없습니다. |
| Kafka UI | 같은 내부 오리진의 `/integration/kafka-ui/`를 테스트 스택 Kafbat UI에 연결합니다. 베이스 경로 방식이면 `SERVER_SERVLET_CONTEXT_PATH=/integration/kafka-ui`에 맞춰 프록시와 헬스체크 경로를 확인합니다. 토픽 읽기 전용 구성과 동적 설정 비활성화를 유지합니다. |
| Bruno | `docs/integration/bruno/`를 Git 체크아웃에서 열고 `MN56` 환경의 URL을 실제 내부 서비스 오리진으로 바꿉니다. 각 설정값에는 API 경로 없이 스킴, 호스트, 포트만 넣습니다. |
| Mailpit | 환경 태스크가 승인된 내부 Mailpit 접근 경로를 제공합니다. 테스트 이메일 조회에 필요합니다. |

문서, 정적 파일, Kafka UI 및 Mailpit은 승인된 운영자만 접근 가능한 내부 경로 또는 루프백과 승인된 터널을 사용합니다. 공개 인입과 브로커 직접 공개 없이 동작해야 합니다. 환경 태스크는 최종 오리진, 포트, 접속 방법 및 TLS 신뢰 체인을 전달합니다. Auth OIDC 주소에는 브라우저와 Bruno가 신뢰하는 인증서 및 등록된 issuer 호스트명이 필요합니다. Web BFF 브라우저 로그인에는 HTTPS, Auth에 등록된 BFF 콜백과 Auth에서 조회 가능한 BFF JWKS가 필요합니다. 테스트용 CA가 있다면 해당 CA를 신뢰하도록 설정합니다.

Swagger UI는 테스트에 사용하는 API 부분집합을 보여 줍니다. 호출은 Bruno를 사용합니다. 명세 출처는 [고정 서비스 리비전 목록](../../scripts/backend-smoke-revisions.tsv)과 해당 HTTP 구현입니다. User 명세는 계약 대조용 고정 커밋 `280f4a49aa0c2dc2d24223e61e5ca2b814ea2317`의 `ProfileController`, `Profiles`, `ProfileSecurity`와 대조했습니다(`info.x-source-revision`). `GET /api/v1/profiles/me`의 200 `Profile` 스키마와 강한 ETag `"<userId>-<revision>"`, 401 `AUTH_UNAUTHENTICATED`, 403 `AUTH_INSUFFICIENT_SCOPE`(`WWW-Authenticate`에 `scope="user.profile:read"`), 404 `USER_PROFILE_NOT_FOUND` 문제 응답을 포함합니다. 서비스 저장소의 원본 OpenAPI 파일은 서비스 계약 검토에 사용합니다.

- Kafka UI 베이스 경로 설정은 Kafbat 설정 문서를 참고합니다. [Kafbat 구성 속성](https://ui.docs.kafbat.io/configuration/misc-configuration-properties)

## Bruno 사용 순서

1. Bruno에서 컬렉션을 열고 `MN56` 환경을 선택합니다. 기본 URL은 의도적으로 연결되지 않는 루프백을 가리킵니다. 내부 URL은 로컬 사본에서 설정합니다. `testPassword`, `verificationToken`, `registrationAccessToken`, `accessToken`은 Bruno의 Secret 변수에 입력합니다. 등록은 합성 이메일과 일회용 테스트 비밀번호를 사용합니다.
2. 깨끗한 쿠키 세션에서 `Connectivity` 순서대로 실행합니다. OIDC discovery, 공개 챌린지 조회, 익명 BFF 세션, PKCE를 포함한 로그인 리다이렉트를 확인합니다. 로그인 완료는 승인된 HTTPS BFF 오리진에서 브라우저로 수행합니다.
3. MN56 OAuth 클라이언트 `web-bff`가 `private_key_jwt`로 받은 `auth.account:register` 서비스 토큰을 `registrationAccessToken`에 입력합니다. 등록 및 이메일 인증 요청에 이 변수를 사용합니다. `Registration`의 등록 요청을 실행하고 승인된 내부 Mailpit에서 합성 이메일을 찾습니다. 인증 링크의 `token` 값만 Secret 변수에 입력하고 인증 요청을 실행합니다. Auth의 메일 전송과 Notification의 서비스 인증 연동이 되어 있어야 인증 메일이 도착합니다. 기존 스모크 고정 리비전의 제약은 [백엔드 스모크 문서](../backend-smoke.md)를 참고하세요.
4. 가입한 계정의 테스트 사용자 액세스 토큰을 승인된 내부 OIDC 테스트 클라이언트 또는 환경 태스크가 제공하는 절차로 발급받습니다. BFF 세션 쿠키와 구분하여 `accessToken`에 넣습니다. `Read own profile`은 `user.profile:read` 권한이 필요합니다. 이메일 인증 요청이 204를 받은 시각부터 약 26초 동안 `404 USER_PROFILE_NOT_FOUND`이면 1초 간격으로 최대 9회 재조회합니다. 인증 직후 같은 Bruno 실행에서 조회해야 이 재시도 창이 적용되며, 창 밖의 404나 다른 오류는 즉시 실패합니다. 최종 200에서는 `userId`가 액세스 토큰의 JWT `sub`(UUIDv7)와 같고 ETag가 `"<userId>-<revision>"` 형식인지 확인합니다. 토큰과 클레임 원문은 출력하지 않습니다.
5. `Challenge completion`은 게시된 수동 완료형 테스트 챌린지와 `challenge.participation:write`, `reward:read`, `notification:read` 권한의 테스트 사용자가 필요합니다. 환경이 제공한 `challengeId` 및 서로 다른 UUIDv7 `joinKey`, `completionKey`를 입력합니다. 같은 Bruno 세션에서 참여, 완료, 재호출 순으로 실행하면 응답 ID가 런타임 변수로 전달됩니다. 완료 재호출에는 완료 키를 그대로 유지합니다. 새 흐름에는 새 픽스처와 키를 준비합니다.
6. 소비가 끝난 뒤 보상과 알림 조회를 반복합니다. 컬렉션은 HTTP 상태와 응답 형태를 확인합니다. 실제 검증에서는 실행 전후의 보상 차이가 픽스처 지급량과 일치하며, 해당 합성 챌린지의 `CHALLENGE_COMPLETED` 알림이 한 건인지 확인합니다. 브로커 확인은 [Kafka UI 검증 절차](verification/kafka-ui.md)를 따릅니다.

실데이터와 운영 토큰을 사용하지 마세요. 요청·응답 원문이나 비밀값을 포함한 환경 파일, 디버그 로그, HAR, 화면 캡처를 공유하거나 커밋하지 마세요. 증적에는 단계, 상태 코드, 집계, 시각과 결과 판정만 기록합니다. CLI를 이용한 재현 시 비밀 입력을 명령 인수나 보고서에 넣지 않습니다.

## 로컬 검증

Node.js 22 이상과 Bruno CLI 4.4.0을 사용합니다. 저장소 루트에서 아래 명령을 실행하면 명세 링크와 Swagger 초기화, 합성 HTTP 응답을 사용하는 Bruno 요청·인증 헤더·프로필 404 재조회와 JWT `sub`·ETag 대조·완료 재호출을 검사합니다. 테스트는 루프백에만 바인딩하고 MN56에 접속하지 않습니다.

```bash
timeout 60 node --test docs/integration/verification/interface.test.cjs
timeout 60 node docs/integration/verification/bruno-mock.cjs /absolute/path/to/bru
```

## MN56 확인 결과 (2026-12-08, 호스트 루프백)

환경 태스크가 띄운 격리 스택은 호스트 루프백에만 바인딩되어 있습니다. 원격 접속은 승인된 SSH 터널로 아래 포트를 전달합니다.

| 인터페이스 | 루프백 주소 | 확인 결과 |
| --- | --- | --- |
| 통합 API 문서 | `http://127.0.0.1:18086/integration/api/` | Chromium에서 서비스 6개 Swagger UI 렌더링, 오류·외부 요청 없음 |
| Kafka UI | `http://127.0.0.1:18086/integration/kafka-ui/` | 읽기 전용 클러스터의 토픽·Consumer Group·메시지 조회 API 응답. [결과](verification/kafka-ui.md#2026-12-08-mn56-읽기-전용-확인-결과) |
| Bruno `Connectivity` | Auth `https://127.0.0.1:18443`, Challenge `:18082`, BFF `http://127.0.0.1:18085` | 4개 요청 통과. Auth 테스트 인증서는 루프백 검증에만 `--insecure`를 사용했습니다. |
| User 401 | `http://127.0.0.1:18081/api/v1/profiles/me` | 토큰 없음·잘못된 토큰 모두 명세의 `AUTH_UNAUTHENTICATED` 문제 응답과 `WWW-Authenticate` 일치 |

확인 시점의 배치는 이 문서의 이전 리비전을 제공합니다. User 명세 변경은 환경 태스크가 `mn56-stack.sh interface`로 새 리비전을 배치해야 반영됩니다. 사용자 액세스 토큰이 필요한 `Registration` 03과 `Challenge completion`은 환경 태스크의 토큰 발급 절차가 전달된 뒤 실행합니다.

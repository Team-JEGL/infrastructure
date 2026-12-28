# MN56 격리 통합 테스트 스택

MN56 로컬 Docker Engine에서 백엔드 6개와 Kafka·Kafka UI·PostgreSQL·Redis·SeaweedFS·Mailpit을 UUID Compose 프로젝트로 실행합니다. 공개 포트는 모두 `127.0.0.1`에만 바인딩하고, PostgreSQL과 Redis는 내부 데이터 네트워크에만 연결합니다. 운영 환경이나 다른 Compose 프로젝트의 리소스는 사용하지 않습니다.

> **동시 실행 1세트·정리·방치 감지·모니터링.** 테스트 환경은 호스트당 한 세트만 기동할 수 있습니다. 모든 컨테이너에는 소유 label(`jegl.*`)과 swap 금지(`memswap_limit`)가 붙습니다. 일회성 실행은 `scripts/mn56-test-run.sh`, 방치 세트 점검은 `scripts/mn56-test-janitor.sh`, 메모리 측정은 `scripts/mn56-test-usage.sh`를 사용하세요. 자세한 내용은 [테스트 환경 가드](mn56-test-guard.md)를 참고하세요.

## 재현

JDK 25, Docker Engine 28 이상과 `!reset`을 지원하는 Compose, Git, OpenSSL, curl, jq가 필요합니다. [MN56 리비전 목록](../scripts/mn56-revisions.tsv)은 MN56에서 검증한 서비스 SHA를 고정합니다. Auth는 서비스 토큰 PR #14와 V7·V8이 포함된 main 리비전 `f982a45`를 사용합니다.

```bash
mkdir -p "$HOME/.cache/common-platform-mn56"
export TMPDIR="$HOME/.cache/common-platform-mn56"
jars=$(mktemp -d "$TMPDIR/jars.XXXXXX")
state="$HOME/.local/state/common-platform-mn56-<name>"   # 새 경로
bash scripts/resource-build.sh "$jars" scripts/mn56-revisions.tsv
bash scripts/mn56-stack.sh init "$state" "$jars"
bash scripts/mn56-stack.sh start "$state"
bash scripts/mn56-stack.sh interface "$state" <docs-commit>   # 선택: 18086 문서·Kafka UI 프록시
bash scripts/mn56-stack.sh signup "$state"                    # 가입→메일→인증→프로필 E2E
bash scripts/mn56-stack.sh stop "$state"                      # 데이터 보존
# 일회용 테스트가 끝났으면 stop 대신 reset을 실행하여 볼륨까지 정리합니다.
```

구형 state에 서비스 토큰 키, 공개 JWKS, Auth TLS trust store 또는 Back-Channel Logout용 HTTPS relay fixture가 없으면 `start`는 컨테이너를 기동하기 전에 종료합니다. 기존 state와 볼륨은 보존하고 위 절차의 `init`에 사용하지 않은 경로를 지정하세요. 같은 포트를 쓸 때는 기존 state를 `stop`하여 포트를 비웁니다. 장기 스택을 유지하며 추가 기동하려면 새 state를 만드는 `init` 명령 앞에 `MN56_PORT_OFFSET=1000`을 붙이세요. 이 값은 state에 저장되며 후속 기동에도 적용됩니다.

user-service `da37778`(#28) 이후 리비전에 필요한 커서 비밀값과 social 연동 값은 [user-service 비밀값·연동 설정](user-service-config.md)을 참고하세요. fixture는 state마다 커서 비밀값을 새로 만듭니다.

## 테스트 OAuth 클라이언트

Auth는 `auth.account:register` 서비스 scope를 코드상 `web-bff` 클라이언트의 client credentials grant에만 허용하며, 토큰 엔드포인트 인증은 `private_key_jwt`만 지원합니다. `mn56` fixture 모드는 이 등록 경로와 Auth에서 Notification으로 보내는 인증 메일 경로를 구성합니다.

- `web-bff/signing.jwk`(테스트 전용, 매 state마다 새로 생성)의 공개 키만 `oauth-client/jwks.json`으로 내보냅니다.
- 프로젝트 브리지 안의 `oauth-client-jwks` 컨테이너가 이 JWKS를 제공합니다. 호스트 포트는 게시하지 않습니다.
- Auth의 `web-bff` 클라이언트에 `jwks-uri=http://oauth-client-jwks/jwks.json`과 `service-scopes=auth.account:register`를 지정합니다. `measurement`와 `smoke` 모드의 설정은 바뀌지 않습니다.
- 본인 프로필 조회와 수정에 필요한 `user.profile:read`, `user.profile:write`는 Auth의 `web-bff` `user-scopes`와 BFF의 `bff.scopes`에만 넣습니다. 서비스 클라이언트에는 넣지 않습니다. 이 변경 전에 만든 state에는 `user.profile:write`가 없으므로 E2E를 실행하려면 새 state를 `init`합니다.
- fixture는 `svc-auth-service` 전용 개인 JWK를 0600으로 생성하고 공개키만 내부 JWKS에 게시합니다. Auth는 자체 TLS 인증서를 trust store로 신뢰하고 `notification.email:send` 서비스 토큰을 발급받습니다.
- `scripts/mn56-client-assertion.java`는 60초 유효한 client assertion을 만듭니다. 토큰 요청에는 `client_id=web-bff`가 필요합니다.

`signup`은 토큰, 비밀번호, 인증 링크를 출력하지 않고 state 안의 임시 디렉터리에만 두었다가 종료 시 삭제합니다.

## 가입 E2E 결과 (2026-12-08, Auth `f341322`)

| 단계 | 결과 |
| --- | --- |
| 무인증 `POST /api/v1/accounts` | 401 |
| `web-bff`의 허용되지 않은 scope(`notification.email:send`) 요청 | 400 `invalid_scope` |
| `auth.account:register` client credentials 토큰 | 200. `sub`·`client_id` `web-bff`, `aud` `auth-service`, `roles` 없음 |
| 서비스 토큰으로 가입 | 202 `VERIFICATION_PENDING`, Auth DB에 미활성 계정 생성 |
| 인증 메일 Mailpit 수신 | **실패.** 30초 동안 메일 없음. Auth 메일 outbox 1건이 남아 재시도하며 `Verification email delivery failed` 경고가 반복됨. Notification `email_request` 0건 |
| 이메일 인증, 계정 활성화, User 프로필 생성 | 미실행(메일 단계에서 중단) |

원인: Auth `f341322`의 `VerificationEmail` 클라이언트는 `Authorization` 헤더 없이 `POST /api/v1/emails`를 호출합니다. Notification `afab561`은 이 경로에 `svc-auth-service` 클라이언트(`notification.email:send` scope)의 bearer 토큰을 요구하므로 무인증 요청에 401을 반환합니다. PR #13은 요청 본문만 Notification 계약에 맞췄습니다. 현재 고정한 `f982a45`에는 Auth가 자기 토큰 엔드포인트에서 `svc-auth-service` 서비스 토큰을 발급받아 전달하는 변경이 포함됩니다. 최신 결과는 [MN56 E2E 실측](backend-smoke-e2e.md#최신-auth를-사용하는-mn56-실측-실행기)에 기록합니다.

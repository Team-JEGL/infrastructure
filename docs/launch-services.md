# 첫 공개 서비스 구성

[데이터 구성](launch-data.md) 위에서 auth-service, user-service, notification-service,
web-bff를 실행한다. 호스트 포트는 게시하지 않는다. nginx, 터널, 가입 경로 공개는 다음 단계다.

|파일|역할|
|---|---|
|`compose.launch.yaml`|네 서비스와 client-jwks. 항상 `compose.launch-data.yaml` 뒤에 붙인다.|
|`compose.launch-kafka.yaml`|`compose.production.yaml` 뒤에 붙여 Kafka 네트워크를 내부 전용으로 만든다.|
|`config/launch/apps/`, `kafka.env`|비밀이 아닌 앱 설정|
|`config/launch/secrets.tsv`|비밀 파일 목록|
|`scripts/launch-revisions.tsv`|배포할 서비스 커밋|

client-jwks는 두 클라이언트의 공개 키만 제공하는 nginx다. Auth는 클라이언트 공개 키를
HTTP(S) 주소로만 읽는데, 현재 이 키를 공개하는 서비스가 없다.

## 고정

이미지는 다이제스트로 고정한다. JAR은 커밋 SHA로 빌드하고 SHA-256을 기록한다.

```sh
bash scripts/resource-build.sh "$RELEASE" scripts/launch-revisions.tsv
bash scripts/launch-release.sh "$RELEASE"   # release.env 작성
```

컨테이너는 시작할 때마다 JAR의 SHA-256을 `release.env` 값과 비교하고 다르면 종료한다.
배포마다 새 디렉터리를 쓴다. 되돌릴 때는 이전 디렉터리와 그 `release.env`로 다시 올린다.
Flyway는 되돌리는 마이그레이션을 실행하지 않으므로, 스키마가 바뀐 배포는 이전 JAR이
새 스키마에서 동작하는지 먼저 확인한다.

## 비밀 파일

파일별 소유자, 권한, 읽는 서비스, 내용은 [`secrets.tsv`](../config/launch/secrets.tsv)에 있다.
`LAUNCH_SECRET_DIR`은 저장소 밖에 두고 root만 접근하게 한다. 준비한 뒤 확인한다.

```sh
sudo bash scripts/launch-secrets-check.sh "$LAUNCH_SECRET_DIR"
```

이 검사는 소유자, 권한, 인증서 이름, 키 쌍을 보고 내용은 출력하지 않는다. DB 암호 파일은
PostgreSQL 초기화도 읽으므로 그룹이 999다.

Kafka 브로커의 비밀은 `KAFKA_SECRET_DIR`에 따로 두고 uid 1000만 읽게 한다.
`KAFKA_CONFIG_DIR/server.properties`는 uid 1000 소유에 0600으로 둔다. Kafka 이미지가 이 파일을
권한까지 복사한 뒤 덧붙여 쓰므로, 쓰기 권한이 없으면(예: 0400) 브로커가 시작하지 않는다.
필요한 설정 항목은 `scripts/launch-fixtures.sh`의 `server.properties` 부분을 참고한다.

## 기동 순서

`OPS.env`에는 `LAUNCH_SECRET_DIR`, `LAUNCH_RELEASE_DIR`, `LAUNCH_MAIL_FROM`을 둔다.

```sh
app=(docker compose --env-file "$RELEASE/release.env" --env-file OPS.env -p ggyaal-launch
  -f compose.launch-data.yaml -f compose.launch.yaml)
kafka=(docker compose --env-file KAFKA.env -p ggyaal-launch-kafka
  -f compose.production.yaml -f compose.launch-kafka.yaml)

"${kafka[@]}" up -d --wait                                                    # 1. 브로커
"${app[@]}" up -d --wait postgres redis client-jwks                           # 2. 데이터
bash scripts/launch-kafka.sh "$("${kafka[@]}" ps -q kafka)" "$ADMIN_CONFIG"   # 3. 토픽과 ACL
"${app[@]}" up -d --wait auth-service notification-service user-service       # 4. 마이그레이션
"${app[@]}" up -d --wait web-bff                                              # 5. BFF
```

- Kafka 프로젝트를 먼저 올려야 앱이 연결할 네트워크가 생긴다.
- 세 서비스는 시작할 때 자기 DB에 Flyway 마이그레이션을 적용한다. 별도 작업은 없다.
- web-bff는 Auth, 알림, User가 정상이 된 뒤에 시작한다.
- PC 재부팅으로 순서 없이 시작해도 재시작 정책으로 복구된다.

## TLS

모든 연결은 `ca.crt`로 체인을, 아래 이름으로 서버를 확인한다.

|서버|이름|클라이언트|
|---|---|---|
|PostgreSQL|postgres|Auth, User, 알림|
|Redis|redis|web-bff|
|Kafka|kafka|Auth, User, 알림|
|Auth|auth.ggyaal.com|web-bff, User, 알림|
|User|user-service.internal|web-bff|
|알림|notification-service.internal|Auth|
|web-bff|web-bff.internal|Auth (백채널 로그아웃)|
|client-jwks|client-jwks.internal|Auth|

발급자 `https://auth.ggyaal.com`은 스택 안에서 네트워크 별칭으로 Auth 컨테이너에 연결된다.

앱이 시작할 때 Kafka 인증서나 계정이 잘못되어 있었다면, 고친 뒤 Auth, User, 알림을 재시작한다.
소비자는 10초마다 다시 연결하지만, 생산자는 첫 연결에서 인증 오류를 만나면 재시작하기 전까지
이벤트를 보내지 못한다(kafka-clients 4.4.0). 상태 검사는 이 상태를 알아채지 못한다.
보내지 못한 이벤트는 outbox에 남아 있다가 재시작 뒤 전송된다.

메일 제공자는 공인 인증서를 쓰므로 알림 서비스만 공인 CA도 신뢰한다. 외부로 나가는
네트워크도 알림 서비스에만 있다.

## Auth 클라이언트와 권한

|클라이언트|권한|필요한 이유|근거 코드|
|---|---|---|---|
|web-bff (사용자)|`openid`|로그인|web-bff `OidcClientConfiguration.kt`의 `BffPolicy`|
|web-bff (사용자)|`auth.session:manage`|로그아웃 때 Auth 세션 종료. 없으면 로그아웃이 503이 된다.|web-bff `IssuerLogout.kt`, Auth `OAuthConfiguration.kt`의 `canManageSessions`|
|web-bff (사용자)|`user.profile:read`|본인 프로필 조회|web-bff `ProfileHttp.kt`, User `ProfileSecurity.kt`의 `MY_PROFILE` GET|
|web-bff (사용자)|`user.profile:write`|본인 프로필 수정|web-bff `ProfileHttp.kt`, User `ProfileSecurity.kt`의 `MY_PROFILE` PATCH|
|web-bff (서비스)|`auth.account:register`|가입과 이메일 인증|web-bff `RegistrationClient.kt`, Auth `canRegister()`|
|svc-auth-service (서비스)|`notification.email:send`|인증 메일 요청|Auth `AccountConfiguration.kt`, 알림 `EmailSecurity.kt`|

다른 클라이언트와 권한은 선언하지 않는다. 감상 기록, 다른 사람 프로필, 공개 범위 설정,
소셜, 콘텐츠, 챌린지, 보상, 알림함, 관리자 권한이 모두 빠져 있다.

## 끈 것과 남은 것

- 배지 획득, 배지 회수, 칭호 획득 소비자는 설정으로 껐다.
- User의 성장 소비자(`user-service-growth`)와 알림의 웹 소비자(`notification-service.web`)는
  끄는 설정이 없어 빈 토픽을 구독한다. 토픽과 ACL은 준비되어 있다.
- User는 이미지 저장소 설정이 없으면 시작하지 않는다. 업로드를 제공하지 않으므로 연결할 수
  없는 자리표시 값을 넣었다.
- `bff.trusted-proxies`가 비어 있어 가입 횟수 제한이 모든 요청을 한 출처로 센다.
  nginx를 붙이는 단계에서 설정한다.

## 시험

`launch.yaml` 워크플로가 합성 비밀과 모의 메일 수신기로 운영 설정을 그대로 실행한다.
로컬에서는 `bash scripts/launch-check.sh static`만 실행할 수 있다.

|모드|확인하는 것|
|---|---|
|static|포트, 고정, 권한, 제한, 네트워크, 비밀 파일 배정, 권한 선언|
|flow|가입부터 로그아웃까지, Redis ACL, 권한 부족 403, 소비자 그룹, 비밀 노출|
|tls|서버마다 이름이 틀린 인증서를 거부하고 인증서만 바꾸면 동작|
|restart|컨테이너 재생성과 순서 없는 동시 시작 뒤의 동작|

실제 메일 발송, DNS, 운영 PC의 성능, 백업은 이 시험의 범위가 아니다.

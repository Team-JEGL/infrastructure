# 첫 공개 서비스 구성

[데이터 구성](launch-data.md) 위에서 auth-service, user-service, notification-service,
web-bff를 실행한다. 호스트 포트는 게시하지 않는다. nginx, 터널, 정적 파일은
[외부 접속 구성](launch-edge.md)에 있다. 가입과 이메일 인증 경로는 기본으로 닫혀 있다.

|파일|역할|
|---|---|
|`compose.launch.yaml`|네 서비스와 client-jwks, mail-relay, nginx, cloudflared. 항상 `compose.launch-data.yaml` 뒤에 붙인다.|
|`compose.launch-kafka.yaml`|`compose.production.yaml` 뒤에 붙여 Kafka 네트워크를 내부 전용으로 만든다.|
|`config/launch/apps/`, `kafka.env`|비밀이 아닌 앱 설정|
|`config/launch/secrets.tsv`|비밀 파일 목록|
|`scripts/launch-revisions.tsv`|배포할 서비스의 커밋, 릴리스 버전, JAR SHA-256|
|`scripts/launch-install.sh`|고정한 릴리스를 받아 검증하고 설치한다.|

client-jwks는 두 클라이언트의 공개 키만 제공하는 nginx다. Auth는 클라이언트 공개 키를
HTTP(S) 주소로만 읽는데, 현재 이 키를 공개하는 서비스가 없다.

## 고정

이미지는 다이제스트로 고정한다. JAR은 네 서비스 저장소의 GitHub Release에서 받고
`scripts/launch-revisions.tsv`에 고정한 값과 비교한다. 한 줄에 서비스 하나를 적는다.

```text
서비스 커밋(40자) 버전(1.2.3) JAR의 SHA-256
서비스 커밋(40자) unreleased unreleased
```

둘째 형식은 아직 릴리스가 없다는 뜻이다. 한 서비스라도 `unreleased`이면 설치가 실패한다.
소스 빌드로 대신하지 않는다.

```sh
bash scripts/launch-install.sh install "$STORE" "$RELEASE"
```

- `STORE`는 검증한 파일을 `서비스/v버전/`으로 보관하는 고정 디렉터리다. 이미 있는 버전은 다시 받지 않고 검증만 한다.
- `RELEASE`는 배포마다 새로 정하는 디렉터리다. 네 JAR, 점검 클래스, `release.env`가 모두 준비된 뒤에 한 번에 생긴다.
- 토큰 없이 정해진 태그의 세 파일만 받는다. 리다이렉트는 GitHub 파일 호스트로 한 번만 따라가며 크기와 시간을 제한한다.
- `.sha256`, `release.json`, 실제 JAR이 모두 고정한 버전, 커밋, 해시와 같아야 저장한다.
- 보관한 파일이 고정 값과 다르면 다시 받지 않고 실패한다. 디스크나 메모리 손상일 수 있으므로 원인을 확인한 뒤
  해당 `서비스/v버전` 디렉터리를 지우고 다시 실행한다.
- `STORE`와 `RELEASE`는 `.`, `..`, 끝의 `/`가 없는 절대 경로로, 같은 파일 시스템에 둔다. 다르면 마지막 이동에서 실패한다.
  `RELEASE`는 `STORE` 안에 둘 수 없다.
- `STORE`, `RELEASE`와 모든 상위 디렉터리는 root나 실행 계정의 소유여야 하고, 그룹과 다른 사용자가 쓸 수 없어야 한다.
  경로와 내용에 심볼릭 링크가 있으면 거부한다. `/tmp` 아래는 쓸 수 없다. 설치와 검증은 같은 계정으로 실행한다.
- 받는 중인 파일은 `STORE/.staging`에만 둔다. 강제 종료로 남으면 다음 `install`이 잠금을 얻은 뒤 이 디렉터리만 지운다.
  `verify`가 남긴 `/tmp/tmp.*`에는 링크와 작은 파일만 있으며 직접 지워도 된다.
- JDK 21 이상, curl 8.4 이상, git, jq, unzip, Python 3가 필요하다.

컨테이너는 시작할 때마다 JAR의 SHA-256을 `release.env` 값과 비교하고 다르면 종료한다.

CI의 종단 시험은 같은 파일의 커밋을 소스에서 빌드해 쓴다(`resource-build.sh`, `launch-release.sh`).
`launch-release.sh`는 GitHub Actions 밖에서 실행되지 않는다. 종단 시험은 게시된 JAR 자체를 실행하지 않는다.

### 첫 릴리스 순서

1. **태그.** 종단 시험을 통과한, 이 파일에 고정된 커밋에 `ggyaal`이 각 저장소에서 `v1.0.0` 형식의 태그를 만든다.
   태그는 고치거나 지울 수 없으므로 커밋을 먼저 확인한다.

   ```sh
   git tag v1.0.0 <고정한 커밋> && git push origin v1.0.0
   ```

2. **게시 확인.** 저장소의 Release 워크플로가 끝난 뒤 네 서비스 모두 확인한다.
   `draft`는 false, `immutable`은 true, 파일은 정확히 세 개여야 한다.

   ```sh
   curl -fsS "https://api.github.com/repos/Team-JEGL/$SERVICE/releases/tags/v1.0.0" |
     jq '{draft, immutable, files: [.assets[] | {name, digest}]}'
   curl -fsSL "https://github.com/Team-JEGL/$SERVICE/releases/download/v1.0.0/$SERVICE.release.json"
   curl -fsSL "https://github.com/Team-JEGL/$SERVICE/releases/download/v1.0.0/$SERVICE.jar" | sha256sum
   ```

   직접 계산한 해시, API의 `digest`, `release.json`의 `sha256`이 같고 `commit`이 태그한 커밋이어야 한다.
3. **고정 PR.** 네 줄의 `unreleased`를 버전과 해시로 바꾼다. 커밋이 바뀌면 Kafka 계약을 다시 검토하고
   `config/launch/kafka-acls.json`의 `sourceRevisions`도 바꾼다. 병합 전에 이 브랜치에서 홈 아래 시험용 디렉터리로
   `install`을 실행해 고정 값을 확인한다. CI는 게시된 파일을 받지 않는다.
4. **설치.** 병합된 main에서 `install`을 실행하고, `OPS.env`의 `LAUNCH_RELEASE_DIR`을 새 `RELEASE`로 바꾼 뒤
   아래 기동 순서를 따른다.

### 되돌리기

이전 `RELEASE` 디렉터리를 지우지 않았다면 그대로 쓴다. 네트워크는 필요 없다. 이 저장소의 최신 main에서
`PREVIOUS`에 그 디렉터리의 절대 경로를, `COMMIT`에 그 디렉터리를 설치할 때의 이 저장소 커밋(40자)을 넣는다.
커밋은 `git log -- scripts/launch-revisions.tsv config/launch/LaunchHealth.java config/launch/LaunchLag.java`에서 찾는다.

```sh
bash scripts/launch-install.sh verify "$PREVIOUS" "$COMMIT" &&
  sed -i "s|^LAUNCH_RELEASE_DIR=.*|LAUNCH_RELEASE_DIR=$PREVIOUS|" OPS.env &&
  grep -Fxq "LAUNCH_RELEASE_DIR=$PREVIOUS" OPS.env &&
  RELEASE=$PREVIOUS &&
  app=(docker compose --env-file "$RELEASE/release.env" --env-file OPS.env -p ggyaal-launch
    -f compose.launch-data.yaml -f compose.launch.yaml) &&
  "${app[@]}" up -d --wait auth-service notification-service user-service &&
  "${app[@]}" up -d --wait web-bff
```

- `verify`의 기준은 설치 디렉터리가 아니라 `COMMIT`에 있는 `launch-revisions.tsv`와 점검 코드다. 이 커밋은 마지막으로
  받은 `origin/main`의 이력에 있어야 한다. `COMMIT`을 빼면 현재 체크아웃의 파일이 기준이다. JAR 해시, `release.env`, 점검 클래스를 모두 대조한다.
- 점검 클래스는 다시 컴파일해 비교한다. 설치 뒤 JDK가 바뀌면 정상 디렉터리도 다르다고 나올 수 있다. 이때는 아래처럼 새로 설치한다.
- `app` 배열은 선언할 때의 `RELEASE` 경로를 담으므로 반드시 위처럼 다시 선언한다.
- `LAUNCH_RELEASE_DIR`을 셸에 export하지 않는다. 셸 값이 `OPS.env`보다 우선한다.

그다음 고정 값을 되돌리는 PR을 올려 저장소와 맞춘다.
이전 디렉터리가 없거나 검증에 실패하면 고정 값을 되돌린 커밋에서 새 `RELEASE`로 `install`을 실행하고 기동 순서를 따른다.
`STORE`에 있는 버전은 받지 않는다.
Flyway는 되돌리는 마이그레이션을 실행하지 않으므로, 스키마가 바뀐 배포는 이전 JAR이
새 스키마에서 동작하는지 먼저 확인한다.

## 비밀 파일

파일별 소유자, 권한, 읽는 서비스, 내용은 [`secrets.tsv`](../config/launch/secrets.tsv)에 있다.
`LAUNCH_SECRET_DIR`은 저장소 밖에 두고 root만 접근하게 한다. 개인 JWK는 RSA 비공개 필드와 kid, alg=RS256, use=sig를 포함한다.
배포 직전에 아래 명령을 순서대로 실행한다. 하나라도 실패하면 기동하지 않는다.
생성기는 중복 필드를 거부하며 두 공개 파일을 원자적으로 각각 교체한다. 교체 후 기존
client-jwks 컨테이너는 파일 마운트를 갱신하도록 재생성한다.

```sh
sudo python3 scripts/launch-jwks.py generate "$LAUNCH_SECRET_DIR" &&
sudo bash scripts/launch-secrets-check.sh "$LAUNCH_SECRET_DIR"
```

이 검사는 소유자, 권한, 인증서 이름, 키 쌍을 보고 내용은 출력하지 않는다. DB 암호 파일은
PostgreSQL 초기화도 읽으므로 그룹이 999다.

Kafka 브로커의 비밀은 `KAFKA_SECRET_DIR`에 따로 두고 uid 1000만 읽게 한다.
`KAFKA_CONFIG_DIR/server.properties`는 uid 1000 소유에 0600으로 둔다. Kafka 이미지가 이 파일을
권한까지 복사한 뒤 덧붙여 쓰므로, 쓰기 권한이 없으면(예: 0400) 브로커가 시작하지 않는다.
필요한 설정 항목은 `scripts/launch-fixtures.sh`의 `server.properties` 부분을 참고한다.

### 클라이언트 서명 키 교체

같은 클라이언트의 이전 키와 다른 새 `kid`를 쓴다. 한 번에 공개 키 하나만 제공하므로
교체 중 로그인이나 인증 메일 요청이 잠시 중단될 수 있다.

1. 새 개인 JWK를 해당 소유자와 권한으로 설치하고 위 생성과 검사를 차례로 실행한다.
2. 아래 기동 예시의 배열로 `"${app[@]}" up -d --no-deps --force-recreate --wait client-jwks`를 실행한다.
3. 공개 키 서버가 정상인 것을 확인한 뒤 서명 서비스를 강제 재생성해 새 파일로 재시작한다.
   `auth-notification.jwk`는 auth-service, `web-bff-signing.jwk`는 web-bff다.
   둘 다 교체하면 Auth가 정상화된 뒤 BFF를 올린다. 각 서비스에 위와 같은
   `up -d --no-deps --force-recreate --wait`를 사용한다.

## 기동 순서

`OPS.env`에는 `LAUNCH_SECRET_DIR`, `LAUNCH_RELEASE_DIR`, `LAUNCH_MAIL_FROM`, `LAUNCH_WEB_DIR`을 둔다.
가입 공개 직전에 발송 예산과 전체 가입 상한을 승인한 뒤 `OPS.env`에 `BFF_REGISTRATION_TOTAL_LIMIT=<승인된 정수(1~1000000)>`를 설정한다.
미지정하거나 비워 두면 web-bff의 기본값과 같은 시간당 300건이 적용된다. 셸에 같은 변수를 export하면 파일보다 우선한다.
변경한 값은 web-bff 컨테이너를 재생성할 때 적용되며, 이 설정만으로 가입 경로가 열리지는 않는다.
배포 때 반드시 `LAUNCH_MAIL_FROM=no-reply@mail.ggyaal.com`을 넣는다.
`KAFKA.env`의 `LAUNCH_MONITOR_DIR`은 배포별 디렉터리 밖에 있는 점검 전용 고정 절대 경로다.
같은 값을 셸에도 설정한다. 최초 기동 전과 점검 코드 변경 시에만 아래처럼 설치한다.
브로커는 이 디렉터리를 읽기 전용으로 마운트하므로 앱 릴리스 변경만으로 재생성되지 않는다.

```sh
install -d -m 0755 "$LAUNCH_MONITOR_DIR"
install -m 0444 "$RELEASE/LaunchLag.class" "$LAUNCH_MONITOR_DIR/LaunchLag.class.new" &&
  mv -fT "$LAUNCH_MONITOR_DIR/LaunchLag.class.new" "$LAUNCH_MONITOR_DIR/LaunchLag.class"

app=(docker compose --env-file "$RELEASE/release.env" --env-file OPS.env -p ggyaal-launch
  -f compose.launch-data.yaml -f compose.launch.yaml)
kafka=(docker compose --env-file OPS.env --env-file KAFKA.env -p ggyaal-launch-kafka
  -f compose.production.yaml -f compose.launch-kafka.yaml)

"${kafka[@]}" up -d --wait                                                    # 1. 브로커
"${app[@]}" up -d --wait postgres redis client-jwks                           # 2. 데이터
bash scripts/launch-kafka.sh "$("${kafka[@]}" ps -q kafka)" "$ADMIN_CONFIG"   # 3. 토픽과 ACL
"${app[@]}" up -d --wait auth-service notification-service user-service       # 4. 마이그레이션
"${app[@]}" up -d --wait web-bff                                              # 5. BFF
"${app[@]}" up -d --wait nginx                                                # 6. nginx. 터널은 launch-edge.md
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
|Auth|auth.ggyaal.com|nginx, web-bff, User, 알림, Auth 자신. 클라이언트 인증서 필요|
|User|user-service.internal|web-bff|
|알림|notification-service.internal|Auth|
|web-bff|web-bff.internal|nginx, Auth (백채널 로그아웃). 클라이언트 인증서 필요|
|client-jwks|client-jwks.internal|Auth|

발급자 `https://auth.ggyaal.com`은 스택 안에서 네트워크 별칭으로 Auth 컨테이너에 연결된다.

앱이 시작할 때 Kafka 인증서나 계정이 잘못되어 있었다면, 고친 뒤 Auth, User, 알림을 재시작한다.
소비자는 10초마다 다시 연결하지만, 생산자는 첫 연결에서 인증 오류를 만나면 재시작하기 전까지
이벤트를 보내지 못한다(kafka-clients 4.4.0). 상태 검사는 이 상태를 알아채지 못한다.
보내지 못한 이벤트는 outbox에 남아 있다가 재시작 뒤 전송된다.

메일 제공자는 공인 인증서를 쓰므로 알림 서비스만 공인 CA도 신뢰한다. 알림은 내부망만 사용한다.
알림의 /etc/hosts에서만 api.resend.com을 mail-relay로 지정한다. 중계기는 SNI가
api.resend.com일 때만 직접 DNS로 조회한 api.resend.com:443으로 TCP를 전달한다.
TLS 종료와 인증서 검증은 알림에서 수행한다. 외부망은 중계기만 사용한다.
중계기 상태 검사는 nginx 설정 검사만 수행한다. DNS 조회나 외부 연결 장애가 있어도
정상으로 표시될 수 있으므로 발송 실패와 적체도 함께 확인한다.
중계기 자체의 침해에 대한 호스트 방화벽 통제는 별도다.
중계기는 .2를 고정으로 쓰고 알림은 .4/30 범위에서 자동 할당받는다.
기본 중계망 172.29.254.0/29가 겹치면 OPS.env의 LAUNCH_RELAY_PREFIX에 빈 대역의 앞 세 옥텟을 둔다.

|내부망|구성원|
|---|---|
|launch-data, launch-kafka|각각 PostgreSQL 또는 Kafka와 Auth, User, 알림|
|launch-redis|Redis, BFF|
|launch-keys|client-jwks, Auth|
|auth-bff, auth-user, auth-mail|Auth와 각각 BFF, User, 알림|
|user-bff|User, BFF|
|relay-link|알림, mail-relay|
|edge-bff|BFF, nginx|
|edge-auth|Auth, nginx|

공유 데이터망의 앱끼리도 TCP 접근이 가능하다. DB 계정과 Kafka ACL로 권한을 구분한다.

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
- `GET /api/v1/profiles/{userId}/image`는 nginx가 404로 막는다.

## 시험

`launch.yaml` 워크플로가 합성 비밀과 모의 메일 수신기로 운영 설정을 그대로 실행한다.
로컬에서는 `bash scripts/launch-check.sh static`만 실행할 수 있다.

|모드|확인하는 것|
|---|---|
|static|릴리스 받기(모의 서버), 포트, 고정, 권한, 제한, 네트워크, 비밀 파일 배정, 권한 선언|
|flow|가입부터 로그아웃까지, Redis ACL, 권한 부족 403, 소비자 그룹, 비밀 노출|
|tls|서버마다 이름이 틀린 인증서를 거부하고 인증서만 바꾸면 동작|
|jwks|User와 알림의 공개 키 캐시를 비우고 같은 토큰으로 정상·이름 오류·복구 확인|
|restart|컨테이너 재생성과 순서 없는 동시 시작 뒤의 동작|
|edge|nginx 격리, mTLS, 접속자 주소, 로그인, 정적 릴리스. [외부 접속 구성](launch-edge.md) 참고|

실제 메일 발송, DNS, 운영 PC의 성능, 백업은 이 시험의 범위가 아니다.

## 확정 사항과 운영 점검

초기 정책값은 이 PR의 설정대로 확정했다. 발신 주소는 `LAUNCH_MAIL_FROM=no-reply@mail.ggyaal.com`이다.
Kafka 토픽과 그룹은 현재 kafka.env와 kafka-acls.json 기준이며 인증은 TLS 위의 PLAIN이다.
고정한 SHA-256은 검토한 게시 파일과 같은지만 확인한다. 독립 재빌드의 동일성은 증명하지 않는다.

위 기동 예시의 배열과 브로커 내부 관리자 설정 경로를 사용해 **1분마다** 실행한다.
한 번의 점검 누락을 견디도록 DLT_WINDOW_SECONDS는 점검 간격의 2배인 120초 이상으로 둔다.
기본값은 300초다. 빈 값, 잘못된 정수, 최소 창 미만은 종료값 2로 알린다.

```bash
bash scripts/launch-monitor.sh "$("${app[@]}" ps -q postgres)" "$("${kafka[@]}" ps -q kafka)" "$ADMIN_CONFIG"
```

종료값 0은 기준 이내, 1은 기준 초과, 2는 점검 실패다. 호출 측에서 0 이외를 경보에 연결한다.
기본 기준은 대기 100건 초과 또는 120초 초과이며 MAX_PENDING, MAX_AGE_SECONDS로 조정한다.
영구 실패 메일과 DLT는 전체 수와 경과 시간을 표시하되 최근 300초(DLT_WINDOW_SECONDS)
안에 한 건 이상 발생한 경우에만 경보한다. 영구 실패는 FAILED 행의 updated_at,
DLT는 레코드 타임스탬프 기준이다. 실패 사유가 있는 READY만 재시도로 집계해 건수와 생성 후 경과 시간을 검사한다.

SENDING은 마지막 updated_at 이후 MAX_AGE_SECONDS를 초과한 순간부터
DLT_WINDOW_SECONDS 동안만 경보한다(기본 120초 초과, 420초 이하).
정상 발송 중에는 기다리고, 수락 여부가 불명확해 SENDING에 남는 ACCEPTANCE_UNKNOWN도
같은 창에서 감지한다. sending_unknown은 SENDING 중 ACCEPTANCE_UNKNOWN이거나
마지막 갱신 후 MAX_AGE_SECONDS를 초과한 건을 센다. 실패 사유가 없는 정체 건도
포함한다. 이 집계는 경보 창이 끝난 뒤에도 중복 발송 위험을
조사할 수 있게 하되 같은 갱신에 대해 무기한 경보하지 않는다. 점검 중단이 창보다 길면
복구 시 누적 건수도 확인한다. delivery_inbox 조회에는 state, failure_reason,
created_at, updated_at만 사용한다.

Kafka 건수는 오프셋 차이며
경과 시간은 각 파티션의 첫 미처리 레코드 중 가장 오래된 시각을 사용한다.
이벤트 시각과 브로커 도착 시각이 다를 수 있다. User는 이벤트 time, Auth는 생성·발생 시각,
알림은 생성 시각을 사용한다. 실패한 발송과 재시도 중인 발송을 포함한다.
DB는 읽기 전용 트랜잭션이며 Kafka는 파티션 직접 할당으로 오프셋을 커밋하지 않는다.

인증 복구 후 소비자가 재할당돼도 미발행 건이 줄지 않으면 위 세 생산자를 재시작한다.
`MAX_PENDING=0`으로 재점검하고 activation_outbox, verification_email_outbox, email_request,
profile_outbox와 소비 지연이 해소되는지 확인한다. 발송 실패와 DLT는 별도로 조사한다.

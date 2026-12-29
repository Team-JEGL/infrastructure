# 첫 공개 외부 접속 구성

[서비스 구성](launch-services.md)의 `compose.launch.yaml`에 nginx와 cloudflared가 들어 있다.
주소 검사, 허용 경로, 로그 형식의 근거는 [web-edge.md](web-edge.md)에 있다.
이 저장소의 어떤 시험도 실제 터널에 연결하거나 DNS를 바꾸지 않는다.

```text
접속자 → Cloudflare → cloudflared ─(127.0.0.1:8080)→ nginx ─(mTLS)→ web-bff:29081 (ggyaal.com)
                      └── nginx의 네트워크 네임스페이스 ──┘    └─(mTLS)→ auth-service:443 (auth.ggyaal.com)
```

- nginx가 네임스페이스를 소유하고 cloudflared가 `network_mode: service:nginx`로 합류한다.
- nginx는 그 안의 127.0.0.1:8080만 수신한다. 게시한 포트가 없어 호스트나 다른 컨테이너는 접속할 수 없다.
- cloudflared는 `tunnel` 프로필에 있다. 프로필 없이 실행한 `up`은 터널을 연결하지 않는다.

|내부망|구성원|주소|
|---|---|---|
|edge-bff|nginx, web-bff|각각 .2와 .3 고정. 외부 접속 불가|
|edge-auth|nginx, auth-service|각각 .2와 .3 고정. 외부 접속 불가|
|edge-out|nginx(와 합류한 cloudflared)|터널이 Cloudflare에 연결할 때 사용|

기본 대역 172.29.253.0/29(edge-bff)나 172.29.252.0/29(edge-auth)가 겹치면 `OPS.env`의
`LAUNCH_EDGE_PREFIX`나 `LAUNCH_EDGE_AUTH_PREFIX`에 빈 대역의 앞 세 옥텟을 둔다.
nginx는 `web-bff.internal`과 `auth-service.internal`을 고정 주소로 찾으므로 두 서비스를 재생성해도
다시 읽을 필요가 없다.

## 인증서

web-bff와 Auth는 전용 CA(`bff-client-ca.crt`)가 서명한 클라이언트 인증서가 없는 연결을 거부한다.
cloudflared는 nginx와 네트워크를 공유하므로, Auth가 인증서를 요구하지 않으면 터널 설정만으로
nginx를 우회해 `/oauth2/token` 같은 닫힌 경로를 열 수 있다.
이 CA는 내부 서버 인증서를 서명한 `ca.crt`와 달라야 한다. CA의 개인키는 서버에 두지 않는다.

|파일|보유|용도|
|---|---|---|
|`edge-client.crt`, `edge-client.key`|nginx|브라우저 요청 전달|
|`auth-client.p12`|auth-service|백채널 로그아웃, 자기 토큰 요청과 상태 검사|
|`web-bff-probe.p12`|web-bff|Auth 연결, 자기 상태 검사|
|`user-client.p12`|user-service|Auth의 공개 키 조회|
|`notification-client.p12`|notification-service|Auth의 공개 키 조회|

다섯 인증서 모두 확장 키 용도를 clientAuth로 제한한다. PKCS12 암호는 `changeit`으로 고정이며
키는 파일 권한으로 보호한다. `launch-secrets-check.sh`가 CA 분리, 용도, 키 쌍, 키 중복을 확인한다.

**남은 한계** — 첫 공개 뒤에 처리하기로 했다. BFF와 Auth는 인증서가 유효한지만 보고 누구의 것인지 구분하지 않는다. 그래서 Auth나
User의 인증서로도 BFF의 브라우저 경로에 연결할 수 있다. 이들의 주소는 신뢰 프록시가 아니므로 접속자 주소를
위조할 수는 없다. 경로별로 막으려면 web-bff에서 인증서 주체를 읽어 nginx는
`backchannel-logout`을 뺀 경로만, Auth는 `backchannel-logout`만, 상태 검사는 `session`만
허용해야 한다.

### 만료 점검

클라이언트 인증서가 만료되면 웹 API와 로그인이 502가 되고 상태 검사, 토큰 검증, 백채널 로그아웃이 실패한다.
매일 아래를 root로 실행한다. 30일 안에 만료되거나 읽을 수 없는 파일이 있으면 0이 아닌 값으로 끝난다.

```bash
status=0
check() { openssl x509 -noout -enddate -checkend 2592000 || status=1; }
for file in bff-client-ca.crt edge-client.crt ca.crt web-bff.crt auth.crt; do
  echo "$file"; check <"$LAUNCH_SECRET_DIR/$file" || status=1
done
for file in auth-client.p12 web-bff-probe.p12 user-client.p12 notification-client.p12; do
  echo "$file"; check < <(openssl pkcs12 -in "$LAUNCH_SECRET_DIR/$file" -passin pass:changeit -clcerts -nokeys)
done
(exit "$status")
```

`bff-client-ca.crt`에 CA가 둘 들어 있는 교체 중에는 첫 번째만 확인한다.

### 교체

같은 CA로 인증서만 바꿀 때는 3번만 한다. 파일을 바꿀 때마다 `launch-secrets-check.sh`를 먼저 통과시킨다.
서비스를 재생성하는 동안 API가 잠시 끊긴다. `app` 배열은 서비스 문서의 것을 쓴다.

1. 새 CA와 새 클라이언트 인증서 다섯 개를 만들고, 현재 파일 일곱 개(CA, nginx의 인증서와 키, PKCS12 네 개)를
   안전한 곳에 보관한다.
2. **병행 신뢰** — `bff-client-ca.crt`에 구 CA와 새 CA를 이어 붙이고 Auth와 BFF를 차례로 재생성한다.
   `"${app[@]}" up -d --no-deps --wait --force-recreate auth-service`, 그다음 `web-bff`
3. **인증서 교체** — `edge-client.*`와 PKCS12 네 개를 새것으로 바꾸고 차례로 재생성한다.
   `auth-service`, `user-service`, `notification-service`, `web-bff`는 2번 명령에서 이름만 바꿔 하나씩, nginx와 터널은
   [기동과 재생성](#기동과-재생성)의 명령으로 함께 한다. 로그인, 세션, 로그아웃을 확인한다.
4. **구 CA 제거** — `bff-client-ca.crt`에 새 CA만 남기고 Auth와 BFF를 재생성한다. 3번을 확인하기 전에는 하지 않는다.

**되돌리기** — 4번 전에는 보관한 인증서와 키를 되돌리고 3번처럼 재생성한다. 4번 뒤에는 두 CA를
이어 붙인 파일로 Auth와 BFF부터 재생성한 다음 같은 순서로 되돌린다. 구 CA의 키가 유출돼 교체하는
경우에는 되돌리지 않고, 병행 신뢰 없이 한 번에 바꾼다.

## 접속자 주소

`BFF_TRUSTED_PROXIES`는 Compose가 nginx의 고정 주소 하나로 설정한다. cloudflared도 같은 주소를
쓰지만 클라이언트 키가 없어 BFF에 연결할 수 없다. 대역으로 넓히지 않는다.

## 로그인 (`auth.ggyaal.com`)

`config/web/auth.conf`가 아래 요청만 Auth로 보낸다. 메서드와 원본 경로가 대소문자까지 정확히
일치해야 한다. 직접 로그인 후 돌아오는 `GET /`은 nginx가 쿼리를 버리고
`https://ggyaal.com/`으로 302 응답한다. 나머지는 404다. 형식이 잘못된 요청은 nginx가 400으로 끝낸다.

|요청|용도|
|---|---|
|`GET /oauth2/authorize`|BFF가 보낸 브라우저의 로그인 시작과 코드 발급|
|`GET /login`, `POST /login`|로그인 화면과 제출|
|`GET /default-ui.css`|로그인 화면이 불러오는 유일한 파일|

토큰, 폐기, 조회, discovery, JWKS, 로그아웃, `/error`, 내부 API는 서비스끼리 내부망으로만 쓴다.
`ggyaal.com`처럼 `.edge-ready`가 없으면 503이므로 `launch-web.sh close`는 로그인도 닫는다.

**관리자 로그인은 첫 공개에서 열지 않는다.** `/login/mfa`는 GET과 POST 모두 404다. 관리자가
비밀번호를 맞혀도 Auth는 로그인 기록을 만들지 않고 빈 인증 상태에 2단계 대기 표시만 저장한다.
따라서 `/oauth2/authorize`는 코드를 주지 않고 다시 로그인으로 보낸다. 다만 응답이
`/login/mfa`로 향하므로 관리자 계정의 비밀번호가 맞았다는 사실은 드러난다.

### Auth 연결

- nginx는 `ca.crt`와 `auth.ggyaal.com` 이름으로 Auth를 확인하고 클라이언트 인증서를 제시한다.
- Auth는 어떤 프록시도 신뢰하지 않는다(`server.forward-headers-strategy=none`). nginx는 Host를
  `auth.ggyaal.com`으로 고정하고 `Forwarded`와 `X-Forwarded-*`를 지운다. Auth가 443에서 직접 TLS를
  종료하므로 이것만으로 리다이렉트가 `https://auth.ggyaal.com`이 된다. Auth는 접속자 주소를 쓰지 않는다.
- 세션 쿠키는 Auth의 설정대로 Secure, HttpOnly, SameSite=Lax이고 Domain이 없다.
- 본문은 8 KB까지다. 버퍼도 같은 크기라 비밀번호가 임시 파일에 남지 않는다.
- CSP의 `form-action`에 `https://ggyaal.com`이 있는 이유는 로그인 뒤의 리다이렉트에도 적용하는
  브라우저가 있기 때문이다.

### 요청 제한

접속자 주소는 `ggyaal.com`과 같은 검증을 거친 값이며 BFF의 가입 제한처럼 IPv4는 주소, IPv6는 /64
단위로 센다. 주소를 확인하지 못한 요청은 403이다. 넘으면 429와 `Retry-After: 60`을 보낸다.

|대상|한도|이유|
|---|---|---|
|`POST /login`|31회까지 즉시, 이후 분당 10회|회사, 학교, 이동통신망에서는 여러 사람이 한 주소를 쓴다. 약 30명이 동시에 로그인하거나 몇 명이 여러 번 틀려도 막히지 않는다. 한 주소에서 여러 계정을 시험하는 공격은 시간당 약 600회로 묶인다|
|`GET /login`, `GET /oauth2/authorize`|합쳐서 101회까지 즉시, 이후 분당 60회|로그인 한 번에 세 번 쓴다. 위 한도보다 먼저 걸리지 않으면서 Auth 메모리에 세션이 쌓이는 속도를 제한한다|

한 계정에 대한 추측은 Auth의 잠금(5회 실패, 15분)이 막는다. Auth 056fffa는 틀린 비밀번호 한 번을
두 번으로 세어 실제로는 3회에 잠근다. `AccountLogin`이 로그인 필터와 전역 인증 관리자에 모두
등록되어 실패하면 다시 시도하기 때문이며 auth-service에서 고쳐야 한다. 이 잠금 때문에 남이 일부러 틀려
계정을 잠글 수 있다. 여러 주소로 나눈 공격은 주소별 제한으로 막지 못한다. 카운터는 nginx
메모리에 있어 재생성하면 초기화된다.

### 로그

같은 접근 로그에 `auth-authorize`, `auth-login`, `auth-style`, `auth-home`, `auth-other`로 구분해 남긴다. 주소, 쿼리,
쿠키, 본문은 남기지 않는다. 형식은 [web-edge.md](web-edge.md#원본-장애-진단과-로그-관리)와 같다.

## 가입과 이메일 인증

`ggyaal.com`에서 아래 두 요청만 BFF로 보낸다. 기본은 닫힘이며 이때는 다른 닫힌 경로처럼 404다.
Auth의 직접 가입 API(`/api/v1/accounts`)는 어느 상태에서도 공개하지 않는다.

|요청|표시 파일(`LAUNCH_WEB_DIR` 바로 아래)|
|---|---|
|`POST /api/v1/registrations`|`.registration-open`|
|`POST /api/v1/email-verifications`|`.email-verification-open`|

### 켜고 끄기

```sh
bash scripts/launch-web.sh signup open         # 둘 다 켬. 승인 필요
bash scripts/launch-web.sh signup verify-only  # 가입만 닫고 메일 확인은 유지
bash scripts/launch-web.sh signup close        # 둘 다 닫음
bash scripts/launch-web.sh status              # 현재 상태
```

- nginx가 요청마다 파일을 확인하므로 바로 적용된다. 재시작이나 설정 다시 읽기가 필요 없다.
- 표시 파일은 릴리스 밖에 있어 `switch`와 `rollback` 뒤에도 상태가 유지된다.
- `.edge-ready`가 없으면 켜져 있어도 503이다. `close`는 가입 표시도 지운다. 그래서 사이트를 다시 열어도
  가입은 닫혀 있고, 다시 받으려면 `signup open`을 실행해야 한다.
- 링크는 표시 파일로 인정하지 않는다.

### 문제가 생겼을 때

1. **가입부터 닫는다** — `signup verify-only`. 이미 보낸 메일의 링크(유효 30분)는 계속 동작한다.
   릴리스 추가 중이라 `Another release command is running`이 나오면 기다리지 말고
   `rm -f -- "$LAUNCH_WEB_DIR/.registration-open"`을 실행한다. 효과가 같다.
2. 접근 로그에서 `POST registration`이 404인지 확인한다. 대기 중인 메일과 Kafka 지연은 감시 도구로 본다.
   outbox나 오프셋을 초기화하지 않는다.
3. 메일 확인 자체가 문제이거나 토큰이 로그에 남은 것을 발견하면 `signup close`로 둘 다 닫는다.
4. 로그인이나 세션까지 문제이면 `close`로 사이트 전체를 503으로 바꾼다.
5. 원인을 해결하고 `signup verify-only`, `signup open` 순으로 다시 연다.

### 검사와 제한

- 메서드와 원본 경로가 정확히 일치해야 한다. 쿼리가 붙어도 404다.
- 가입에는 `Idempotency-Key` 하나가 필요하다. BFF와 같은 소문자 UUIDv7 형식이 아니거나 없거나 중복이면
  nginx가 400으로 끝낸다. 다른 요청에 붙은 키와 허용 목록 밖의 헤더는 버린다.
- Origin, 쿠키, CSRF 토큰, Content-Type은 기존 경로처럼 그대로 전달하고 BFF가 검사한다.
- 본문은 8 KB까지다. 버퍼도 같은 크기라 비밀번호와 토큰이 임시 파일에 남지 않는다. BFF의 한도는 4 KB다.
- 가입과 메일 확인을 따로 센다. 접속자(IPv4 주소, IPv6 /64)마다 각각 31회까지 즉시, 이후 분당 10회다.
  로그인 제출과 같은 값이며, 짧은 폭주가 BFF와 Redis에 닿지 않게 하는 용도다. 넘으면 429와
  `Retry-After: 60`을 보낸다. 실제 가입량은 BFF의 더 좁은 한도(출처별 시간당 30건 등)가 정한다.
- 접근 로그에는 `registration`과 `email-verification`으로 구분해 남는다. 본문, 키, 쿼리는 남지 않고
  요청 오류 로그는 버린다.

### 켜기 전에 사람이 확인할 것

자동 시험은 nginx까지만 확인한다. 하나라도 확인하지 못하면 켜지 않는다.

- [ ] 메일 링크의 첫 요청 `GET /verify?token=…`은 Cloudflare와 터널을 지난다. 승인된 비공개 환경에서
      합성 토큰으로 열어 보고 Cloudflare의 로그·분석 화면과 cloudflared 로그에 그 값이 없는지 확인한다.
      nginx를 멈춘 상태에서도 반복한다.
- [ ] Cloudflare가 `/verify`와 `/api/`를 캐시하지 않고, 두 POST의 본문을 기록하는 규칙이 없다.
- [ ] 서로 다른 실제 접속자의 주소가 따로 전달된다.
- [ ] 발신 도메인 인증, 발송 예산과 `BFF_REGISTRATION_TOTAL_LIMIT`가 승인됐고 실제 메일이 도착한다.
- [ ] 감시 경보가 담당자에게 도착하고, 담당자가 `signup verify-only`를 실행할 수 있다.

## 기동과 재생성

`OPS.env`에 `LAUNCH_WEB_DIR`을 추가한다. `app` 배열은 서비스 문서의 것을 쓴다.

```sh
"${app[@]}" up -d --wait nginx     # 터널 없이 nginx만
"${app[@]}" --profile tunnel up -d --wait --force-recreate nginx cloudflared   # 터널 연결. 승인 필요
```

nginx만 재시작하면 cloudflared가 이전 네트워크 네임스페이스에 남아 접속이 끊긴다.
설정·인증서·이미지 교체 또는 수동 복구 시에는 승인과 운영 의도를 확인하고 위 두 번째 명령으로
둘을 함께 재생성한다. PC나 Docker 재시작 뒤에도 둘의 실행 상태와 외부 접속을 확인한다.
자동 복구를 승인한 경우 중지되거나 사라진 컨테이너도 복구 대상이다.

### 선택 사항 — 자동 복구

로컬 Docker를 쓰는 Linux 호스트에서 root로 실행한다. /opt/infrastructure에 신뢰할 수 있는
체크아웃과 OPS.env를 두고 /etc/launch/edge-recovery.env에 `RELEASE=/절대/릴리스/경로`를
기록한다(위 release.env의 부모, 홈 디렉터리 밖). root만 수정할 수 있게 한다.
비밀 디렉터리는 OPS.env의 LAUNCH_SECRET_DIR을 사용한다. 호스트에 Compose v2, nsenter,
curl, flock, timeout이 필요하다. **활성화 전** 서비스의 [Unit] 드롭인에 `OnFailure=`로
운영 중인 경보 단위를 연결하고 수신을 확인한다. 설치 예시는 다음과 같다.

```sh
sudo install -m 0644 docs/systemd/launch-edge-recover.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
# 터널 연결 승인 후 수동으로 두 컨테이너를 기동하고 확인한 경우에만
sudo install -m 0600 /dev/null /etc/launch/edge-recovery.enabled
sudo systemctl enable --now launch-edge-recover.timer
```

승인 파일은 재부팅 뒤에도 두 컨테이너가 실행 중이어야 한다는 뜻이다. 토큰이나 프로필만으로
이 의도를 추정하지 않는다. root 소유의 일반 파일만 허용하고 링크와 그룹·기타 사용자 쓰기
권한을 거부한다. 상위 디렉터리도 root만 수정할 수 있게 한다.

**철회·중지·배포·비밀 변경 전** `sudo systemctl stop launch-edge-recover.timer`로 타이머를
멈추고 진행 중인 서비스가 끝난 것을 확인한다. 컨테이너를 내리기 전에 승인 파일부터 지운다.
파일 삭제만으로 실행 중인 터널이 종료되지는 않는다. PR #102의 설치와 되돌리기 양쪽 모두
`/etc/launch/edge-recovery.env`의 `RELEASE`도 실제 적용할 릴리스 디렉터리로 변경한다.
기동과 승인 상태를 확인한 뒤에만 위 절차로 승인 파일을 복원하고 타이머를 다시 시작한다.

부팅 2분 후부터 실행 종료 1분 뒤마다 검사한다. Docker 서비스가 비활성이면 소켓을 호출하지
않고 건너뛴다. 승인 상태에서 컨테이너가 없거나 멈춰 있으면 `EDGE_INACTIVE`를 기록하고
해당 회차는 복구에 성공해도 1로 끝낸다. 재부팅이나 재생성 실패로 남은 중지 상태도 다음
점검에서 같은 제한 안에 재시도한다. 둘 다 실행 중이면 /proc의 네트워크 네임스페이스와
그 안의 원본 GET / 응답(200, 닫힘 503)을 확인한다.
3초 간격 두 번 실패하면 잠금 안에서 같은 컨테이너인지와 장애 지속 여부를 다시 검사하고
둘만 재생성한다. Docker 조회 오류는 복구하지 않고 실패로 알린다. 실패한 시도도 포함해
최근 1시간에 3회 시도했으면 추가 복구 없이 실패한다. `journalctl -u launch-edge-recover.service`에서
`EDGE_RECOVERY_RATE_LIMIT`을 경보로 수집하고 원인과 Docker 상태를 조사한다.
실제 PC 재부팅과 실제 터널 연결은 시험하지 못했다. 이 검사는 외부 접속을 보장하지 않는다.

기존 호스트 cloudflared가 같은 터널을 계속 실행하면 일부 요청이 호스트의 8080으로 간다.
전환할 때 먼저 중지한다. 터널의 원본 주소는 `http://127.0.0.1:8080`이다.

cloudflared 로그 수준은 `fatal`이다. 그보다 낮으면 nginx가 멈췄을 때 요청 주소가 남을 수 있고,
메일 인증 주소에는 토큰이 있다. 연결 상태는 상태 검사로 본다.
nginx 접근 로그는 컨테이너 로그로 나가며 Docker가 10 MB씩 5개로 순환한다.

## 정적 파일 릴리스

`LAUNCH_WEB_DIR`은 nginx에 읽기 전용으로 마운트된다. 전체가 한 파일시스템에 있어야 한다.

```text
releases/<커밋 SHA>/   빌드 파일
manifests/<커밋 SHA>   파일별 SHA-256
current → releases/…   지금 제공하는 버전
previous → releases/…  직전 버전
```

```sh
export LAUNCH_WEB_DIR=…
bash scripts/launch-web.sh add dist "$SHA"     # 복사와 대조. 아직 제공하지 않음
bash scripts/launch-web.sh approve "$SHA"      # 검수한 뒤 .edge-ready 표시
bash scripts/launch-web.sh switch "$SHA"       # 전환
bash scripts/launch-web.sh rollback            # 직전 버전으로 복귀
bash scripts/launch-web.sh close               # 웹과 API 모두 503. 가입도 닫음
```

- 전환은 링크 하나를 바꾸는 원자적 동작이고 nginx를 다시 읽지 않는다.
- 복사, 대조, 전환 중 어디서 멈춰도 `current`는 바뀌지 않는다. 같은 명령을 다시 실행하면 된다.
- 전환 직전에 멈췄다면 `previous`가 현재 버전을 가리킬 수 있다. 이때 `rollback`은 거부되므로
  `switch`에 SHA를 직접 지정한다.
- 전환과 복귀 전에 파일을 다시 대조한다. 없어지거나 손상된 파일이 있으면 거부한다.
- 릴리스 안의 링크와 특수 파일은 추가, 승인, 전환, 복귀 때 거부한다. nginx도 `current`와 `previous`
  자체만 따라가고 그 아래의 링크는 제공하지 않는다.
- 전환 전에 열린 화면도 동작하도록 `/assets/`는 직전 버전에서도 찾는다.
- 이전 버전은 자동으로 지우지 않는다. 지울 때 `current`와 `previous`가 가리키는 것은 남긴다.

## 닫힌 경로

다른 사람 프로필과 `GET /api/v1/profiles/{userId}/image`는 404다. 가입과 이메일 인증은
[켜기](#가입과-이메일-인증) 전까지 404다.

`auth.ggyaal.com`에서는 [로그인](#로그인-authggyaalcom)에 적은 요청 말고 모두 404다.

## 시험

`launch.yaml`의 `edge`와 `signup` 모드가 실제 BFF와 nginx로 확인한다. cloudflared 자리에는 같은
네임스페이스에 합류한 대체 컨테이너를 쓴다.

|항목|확인하는 것|
|---|---|
|격리|호스트와 다른 네트워크에서 8080 거부. 전체 주소로 수신하는 대조 포트는 감지됨|
|mTLS|인증서 없음, 다른 CA, 내부 서버 인증서 거부. 시간 초과나 접속 실패는 거부로 세지 않음. 두 CA 병행 신뢰와 제거. nginx의 인증서가 틀리면 502|
|접속자 주소|메일 확인만 켜고, 위조 헤더를 넣어도 같은 출처로 집계되는지 확인|
|Auth 연결|인증서 없음, 다른 CA, 내부 서버 인증서 거부. 인증서 이름이 다르면 502|
|로그인|사이트에서 시작해 세션까지, 틀린 비밀번호, 잠금, CSRF 거부. 리다이렉트 대상, 쿠키 속성, 응답 헤더. nginx의 응답과 Auth의 응답을 구분|
|관리자|비밀번호가 맞아도 로그인 기록과 코드가 없음. `/login/mfa` GET과 POST 404|
|로그인 경로|닫힌 경로, 메서드, 인코딩, 이중 슬래시, 점 경로, 대소문자. Auth에 전달되지 않음|
|요청 제한|429, 위조 헤더, 다른 접속자, IPv6 /64|
|로그|코드, state, 쿠키, CSRF 토큰, 비밀번호, 이메일이 nginx와 Auth 로그에 없음|
|경로|이미지, 백채널 로그아웃 404. 켜지 않은 가입과 인증 404|
|가입 경로(`signup`)|기본 닫힘, 켬, 가입만 닫음, 사이트 닫기. 다른 Origin, CSRF, 형식, 크기, 메서드, 중복 키 거부|
|가입 종단(`signup`)|실제 웹 번들과 Chrome으로 가입, 시험 메일 수신, 링크 확인, 로그인, 프로필 수정, 로그아웃. 토큰이 링크의 첫 요청 말고는 URL과 Referer에 없음|
|릴리스|전환, 복귀, 손상된 버전 거부, 닫기|
|재연결|BFF 재생성, nginx 단독 재시작의 단절 감지, 함께 재생성, Docker 재시작|
|cloudflared|고정한 실제 이미지가 네트워크 없이 토큰 파일을 읽고 합성 값을 거부|

가입 경로의 요청 제한과 경로 변형은 `scripts/web-edge-check.sh`가 모의 BFF로 확인한다.
`signup` 모드의 웹은 `launch.yaml`에 고정한 platform-web 커밋을 빌드한 것이다. 브라우저는 CI 실행기에 설치된
Chrome이고 구동 도구는 platform-web의 잠금 파일에 있는 playwright-core다. TLS는 시험용 nginx가 대신한다.

`scripts/launch-web-test.sh`는 컨테이너 없이 릴리스 도구의 실패와 강제 종료를 시험한다.
실제 터널 연결, Cloudflare가 보내는 헤더, 공개 DNS와 인증서, 실제 메일 발송은 이 시험의 범위가 아니다.

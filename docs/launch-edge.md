# 첫 공개 외부 접속 구성

[서비스 구성](launch-services.md)의 `compose.launch.yaml`에 nginx와 cloudflared가 들어 있다.
주소 검사, 허용 경로, 로그 형식의 근거는 [web-edge.md](web-edge.md)에 있다.
이 저장소의 어떤 시험도 실제 터널에 연결하거나 DNS를 바꾸지 않는다.

```text
접속자 → Cloudflare → cloudflared ─(127.0.0.1:8080)→ nginx ─(mTLS)→ web-bff:29081
                      └── nginx의 네트워크 네임스페이스 ──┘
```

- nginx가 네임스페이스를 소유하고 cloudflared가 `network_mode: service:nginx`로 합류한다.
- nginx는 그 안의 127.0.0.1:8080만 수신한다. 게시한 포트가 없어 호스트나 다른 컨테이너는 접속할 수 없다.
- cloudflared는 `tunnel` 프로필에 있다. 프로필 없이 실행한 `up`은 터널을 연결하지 않는다.

|내부망|구성원|주소|
|---|---|---|
|edge-bff|nginx, web-bff|각각 .2와 .3 고정. 외부 접속 불가|
|edge-out|nginx(와 합류한 cloudflared)|터널이 Cloudflare에 연결할 때 사용|

기본 대역 172.29.253.0/29가 겹치면 `OPS.env`의 `LAUNCH_EDGE_PREFIX`에 빈 대역의 앞 세 옥텟을 둔다.
nginx는 `web-bff.internal`을 고정 주소로 찾으므로 BFF를 재생성해도 다시 읽을 필요가 없다.

## 인증서

web-bff는 전용 CA(`bff-client-ca.crt`)가 서명한 클라이언트 인증서가 없는 연결을 거부한다.
이 CA는 내부 서버 인증서를 서명한 `ca.crt`와 달라야 한다. CA의 개인키는 서버에 두지 않는다.

|파일|보유|용도|
|---|---|---|
|`edge-client.crt`, `edge-client.key`|nginx|브라우저 요청 전달|
|`auth-client.p12`|auth-service|백채널 로그아웃|
|`web-bff-probe.p12`|web-bff|자기 상태 검사|

세 인증서 모두 확장 키 용도를 clientAuth로 제한한다. PKCS12 암호는 `changeit`으로 고정이며
키는 파일 권한으로 보호한다. `launch-secrets-check.sh`가 CA 분리, 용도, 키 쌍, 키 중복을 확인한다.

**남은 한계** — 첫 공개 뒤에 처리하기로 했다. BFF는 인증서가 유효한지만 보고 누구의 것인지 구분하지 않는다. 그래서 Auth의
인증서로도 브라우저 경로에 연결할 수 있다. Auth의 주소는 신뢰 프록시가 아니므로 접속자 주소를
위조할 수는 없다. 경로별로 막으려면 web-bff에서 인증서 주체를 읽어 nginx는
`backchannel-logout`을 뺀 경로만, Auth는 `backchannel-logout`만, 상태 검사는 `session`만
허용해야 한다.

### 만료 점검

클라이언트 인증서가 만료되면 웹 API가 502가 되고 BFF 상태 검사와 백채널 로그아웃이 실패한다.
매일 아래를 root로 실행한다. 30일 안에 만료되거나 읽을 수 없는 파일이 있으면 0이 아닌 값으로 끝난다.

```bash
status=0
check() { openssl x509 -noout -enddate -checkend 2592000 || status=1; }
for file in bff-client-ca.crt edge-client.crt ca.crt web-bff.crt; do
  echo "$file"; check <"$LAUNCH_SECRET_DIR/$file"
done
for file in auth-client.p12 web-bff-probe.p12; do
  echo "$file"; check < <(openssl pkcs12 -in "$LAUNCH_SECRET_DIR/$file" -passin pass:changeit -clcerts -nokeys)
done
(exit "$status")
```

`bff-client-ca.crt`에 CA가 둘 들어 있는 교체 중에는 첫 번째만 확인한다.

### 교체

같은 CA로 인증서만 바꿀 때는 3번만 한다. 파일을 바꿀 때마다 `launch-secrets-check.sh`를 먼저 통과시킨다.
서비스를 재생성하는 동안 API가 잠시 끊긴다. `app` 배열은 서비스 문서의 것을 쓴다.

1. 새 CA와 새 클라이언트 인증서 세 개를 만들고, 현재 파일 다섯 개(CA, nginx의 인증서와 키, PKCS12 두 개)를
   안전한 곳에 보관한다.
2. **병행 신뢰** — `bff-client-ca.crt`에 구 CA와 새 CA를 이어 붙이고 BFF를 재생성한다.
   `"${app[@]}" up -d --no-deps --wait --force-recreate web-bff`
3. **인증서 교체** — `edge-client.*`, `auth-client.p12`, `web-bff-probe.p12`를 새것으로 바꾸고 차례로
   재생성한다. `auth-service`와 `web-bff`는 2번 명령에서 이름만 바꿔 하나씩, nginx와 터널은
   [기동과 재생성](#기동과-재생성)의 명령으로 함께 한다. 로그인, 세션, 로그아웃을 확인한다.
4. **구 CA 제거** — `bff-client-ca.crt`에 새 CA만 남기고 BFF를 재생성한다. 3번을 확인하기 전에는 하지 않는다.

**되돌리기** — 4번 전에는 보관한 인증서와 키를 되돌리고 3번처럼 재생성한다. 4번 뒤에는 두 CA를
이어 붙인 파일로 BFF부터 재생성한 다음 같은 순서로 되돌린다. 구 CA의 키가 유출돼 교체하는
경우에는 되돌리지 않고, 병행 신뢰 없이 한 번에 바꾼다.

## 접속자 주소

`BFF_TRUSTED_PROXIES`는 Compose가 nginx의 고정 주소 하나로 설정한다. cloudflared도 같은 주소를
쓰지만 클라이언트 키가 없어 BFF에 연결할 수 없다. 대역으로 넓히지 않는다.

## 기동과 재생성

`OPS.env`에 `LAUNCH_WEB_DIR`을 추가한다. `app` 배열은 서비스 문서의 것을 쓴다.

```sh
"${app[@]}" up -d --wait nginx     # 터널 없이 nginx만
"${app[@]}" --profile tunnel up -d --wait --force-recreate nginx cloudflared   # 터널 연결. 승인 필요
```

nginx만 재시작하면 cloudflared가 이전 네트워크 네임스페이스에 남아 접속이 끊긴다.
설정·인증서·이미지 교체 또는 수동 복구 시에는 승인과 운영 의도를 확인하고 위 두 번째 명령으로
둘을 함께 재생성한다. PC나 Docker 재시작 뒤에도 둘의 실행 상태와 외부 접속을 확인한다.
중지된 컨테이너는 자동 복구 대상에서 제외하므로 필요한 경우 운영자가 직접 기동한다.

### 선택 사항 — 자동 복구

로컬 Docker를 쓰는 Linux 호스트에서 root로 실행한다. /opt/infrastructure에 신뢰할 수 있는
체크아웃과 OPS.env를 두고 /etc/launch/edge-recovery.env에 `RELEASE=/절대/릴리스/경로`를
기록한다(위 release.env의 부모, 홈 디렉터리 밖). root만 수정할 수 있게 한다.
호스트에 Compose v2, nsenter, curl, flock, timeout이 필요하다. 설치 예시는 다음과 같다.

```sh
sudo install -m 0644 docs/systemd/launch-edge-recover.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
# 터널 연결 승인 후 수동으로 두 컨테이너를 기동하고 확인한 경우에만
sudo install -m 0600 /dev/null /etc/launch/edge-recovery.enabled
sudo systemctl enable --now launch-edge-recover.timer
```

승인 파일은 재부팅 뒤에도 남는다. 토큰 보유나 Compose 프로필만으로 운영자의 연결 승인을
추정하지 않는다. **철회·정비 전** 먼저 타이머를 멈추고 진행 중인 서비스가 끝난 것을 확인한 뒤
승인 파일을 지우고 컨테이너를 중지한다. 파일 삭제만으로 실행 중인 터널이 종료되지는 않는다.

부팅 2분 후부터 실행 종료 1분 뒤마다 검사한다. 두 컨테이너가 모두 실행 중일 때만
/proc의 네트워크 네임스페이스와 그 안의 원본 GET / 응답(200, 닫힘 503)을 확인한다.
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
bash scripts/launch-web.sh close               # 웹과 API 모두 503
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

다른 사람 프로필, `GET /api/v1/profiles/{userId}/image`, 가입, 이메일 인증은 404다.
가입과 이메일 인증은 다음 단계에서 연다.

**`auth.ggyaal.com`은 아직 nginx를 통과하지 못하고 404다.** 브라우저가 로그인하려면 발급자용
가상 호스트가 필요하다. 허용할 경로와 요청 제한을 정한 뒤 별도로 추가한다.

## 시험

`launch.yaml`의 `edge` 모드가 실제 BFF와 nginx로 확인한다. cloudflared 자리에는 같은
네임스페이스에 합류한 대체 컨테이너를 쓴다.

|항목|확인하는 것|
|---|---|
|격리|호스트와 다른 네트워크에서 8080 거부. 전체 주소로 수신하는 대조 포트는 감지됨|
|mTLS|인증서 없음, 다른 CA, 내부 서버 인증서 거부. 시간 초과나 접속 실패는 거부로 세지 않음. 두 CA 병행 신뢰와 제거. nginx의 인증서가 틀리면 502|
|접속자 주소|시험용 두 번째 nginx로 인증 경로를 열고, 위조 헤더를 넣어도 같은 출처로 집계되는지 확인|
|경로|이미지, 가입, 인증, 백채널 로그아웃 404|
|릴리스|전환, 복귀, 손상된 버전 거부, 닫기|
|재연결|BFF 재생성, nginx 단독 재시작의 단절 감지, 함께 재생성, Docker 재시작|
|cloudflared|고정한 실제 이미지가 네트워크 없이 토큰 파일을 읽고 합성 값을 거부|

`scripts/launch-web-test.sh`는 컨테이너 없이 릴리스 도구의 실패와 강제 종료를 시험한다.
실제 터널 연결, Cloudflare가 보내는 헤더, 공개 DNS와 인증서, 실제 웹 빌드는 이 시험의 범위가 아니다.

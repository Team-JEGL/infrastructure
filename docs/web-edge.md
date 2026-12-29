# ggyaal.com 동일 출처 전환안

운영용 컨테이너, 클라이언트 인증서, 정적 릴리스 명령은 [첫 공개 외부 접속 구성](launch-edge.md)이
기준이다. 이 문서는 그 구성이 쓰는 `config/web/ggyaal.conf`의 근거와 전환 조건을 설명한다.

2026-12-28 KST 공개 조회에서 루트 A/AAAA는 Cloudflare, HTTPS HEAD /는 502였다.
엣지 인증서 만료일은 2027-03-05 UTC다. 공개 TLS 1.3 호스트 검증은 성공했다.
같은 날 01:01:33 KST의 cloudflared 기록에서 루트 요청과 규칙 0의 로컬 HTTP
8080 연결 거절이 일치했다. 당시 수신 프로세스가 없었다. 이 구간에는 TLS가 없다.
infrastructure GitHub Deployments 조회는 0건이고 연결 프로젝트 Git 이력에서도
마지막 정상 웹 릴리스를 특정하지 못했다. 수동 배포가 없었다는 의미는 아니다.
www 이름은 해석되지 않았다. 루트 MX·TXT·CAA와 _dmarc TXT 응답은 비었다.
MX가 없어도 발신용 하위 도메인이나 A/AAAA 수신 대체 경로가 있을 수 있다.
기존 사이트 소유자와 Cloudflare 원본·터널·리디렉션·캐시 규칙, 메일 담당자와
MX/SPF/DKIM/DMARC 및 발신 도메인을 확인하고 기존 설정과 복귀 대상을 보존한다.
이 제안에는 DNS 변경이 없다.

## 공개 범위 결정

- 정적 안내만 제공하려면 승인된 원본과 TLS, 검수된 정적 산출물이 필요하다.
  이때 API는 전부 404로 두고 BFF 프록시 블록을 제외한다. platform-web 6f90762의
  src/shared/api에는 .gitkeep만 있다. 실제 출시 SHA와 API 연동을 따로 확인한다.
- 기존 계정 로그인·세션·내 프로필 후보는 web-bff 769f043의 경로를 기준으로 한다.
  Java 25 BFF 전용 Redis ACL과 세션 수명, auth-service와 user-service,
  PostgreSQL 서비스별 계정과 마이그레이션·복구 시험, Kafka SASL_SSL·ACL과
  auth.account.events 등 필요한 토픽을 준비한다. compose.data.production.yaml은
  compose.data.yaml의 덮어쓰기 파일이며 compose.production.yaml은 Kafka 단독 구성이다.
  데이터 계층 구성만으로 앱을 시작할 수 없다.
- BFF_BROWSER_ORIGIN=https://ggyaal.com, 콜백 https://ggyaal.com/api/v1/auth/callback,
  같은 출처의 로그아웃 복귀 URI와 별도 공개 HTTPS issuer를 등록한다. discovery,
  JWKS, client ID, openid와 프로필 권한·audience, 개인 RS256 JWK 읽기 전용 마운트와
  회전 절차를 검증한다. OP 전용 JWKS 접근과 backchannel-logout은 별도 내부 TLS 경로로
  검증한다. 브라우저용 서버에서는 열지 않는다. OP 세션 종료까지 별도 시험한다.
- 가입은 제외한다. 인증 메일 서비스 토큰, 내부 HTTPS, notification-service의
  운영 Resend 발신자 인증·비밀 주입·비용 승인과 수신 시험이 선행돼야 한다.
  Mailpit·모의 서버·MN56은 격리 전용이다. Community URL과 스코프를 설정하지 않고
  Community 서비스 및 선택 기능은 기동하지 않는다.
- 운영 접근 승인·호스트 사양·운영 키 준비 상태는 미확인이다. 로컬 Docker
  호스트의 16 논리 CPU, 메모리 13 GiB, 여유 디스크 354 GiB를 운영 용량으로
  간주하지 않는다. docs/resource-measurement.md의 ARM 실측 공백을 해소하고
  동시 로그인 피크, DB·Kafka 보존량, 백업 공간과 두 릴리스 공존 여유를 확인한다.

## 프록시가 확인하는 BFF 신원

구현한 경로는 cloudflared → 루프백 HTTP 8080 → Nginx → 전용망 web-bff.internal의 HTTPS 29081이다.
Nginx는 전용 클라이언트 인증서를 제시하고 BFF는 인증서 없는 연결을 거부한다.
Nginx는 매 연결에서 전용 CA 체인과 web-bff.internal 이름을 검증하고 SNI를 보낸다.
검증 전에는 쿠키·CSRF·콜백 쿼리를 전송하지 않는다. 연결 거절, 평문, 다른 이름,
미신뢰 인증서에는 502로 종료한다. 평문 대체 경로나 다른 서버 재시도는 없다.

**운영 선행 조건** — BFF가 직접 TLS를 종료하고 web-bff.internal DNS SAN이 있는
서버 인증서와 전용 개인키를 사용해야 한다. 다른 서비스와 키·와일드카드 인증서를
공유하지 않는다. 전용 발급 범위와 키 접근 격리를 확인하고 프록시에는 공개 CA만
/etc/nginx/web-bff-ca.pem에 읽기 전용으로 제공한다. 파일이 없으면 nginx -t가
실패한다. 회전 시 신·구 신뢰 체인과 복귀할 인증서의 유효기간을 확인한다.
다른 프로세스가 가로챌 수 있는 평문 TCP로 TLS 종단 뒤에 재전달하지 않는다.
이 PR은 운영 인증서 발급·BFF 서버 TLS 설정·호스트 접근 제어를 수행하지 않는다.
해당 조건을 입증하지 못하면 준비 표시를 두지 않고 503을 유지한다.

## 실제 접속자 IP 전달과 BFF 요청 제한 설정

web-bff 00e6432는 가입과 이메일 인증을 접속 출처별로 제한한다. BFF_TRUSTED_PROXIES에
등록한 주소에서 온 요청만 X-Forwarded-For의 마지막 값을 출처로 쓴다. 이 절의 설정은
가입·인증 경로를 열지 않는다. 두 경로는 운영자가 [켜기](launch-edge.md#가입과-이메일-인증) 전까지 404다.

| 구간 | 연결 주소 | 접속자 IP를 담는 헤더 | 확인 상태 |
| --- | --- | --- | --- |
| 접속자 → Cloudflare | 접속자 주소 | 없음. 접속자가 보낸 헤더는 근거가 아니다 | 루트가 Cloudflare 주소임은 공개 조회로 확인 |
| Cloudflare → cloudflared → Nginx 8080 | cloudflared의 연결 대상은 127.0.0.1:8080 | CF-Connecting-IP를 기대 | 연결 대상은 운영 경로 조사로 확인. Nginx가 보는 연결 주소, 헤더 전달과 덮어쓰기는 **미확인** |
| Nginx → BFF 29081 | 전용망의 nginx 고정 주소 | X-Forwarded-For 값 하나 | 모의 BFF와 CI의 실제 BFF로 시험. 운영 PC에서는 **미확인** |

cloudflared, Nginx, BFF의 서비스 정의는 `compose.launch.yaml`에 있다.

- Nginx는 연결 주소가 정확히 127.0.0.1일 때만 CF-Connecting-IP를 읽는다. 다른
  루프백 주소와 사설망은 신뢰하지 않는다. 접속자가 보낸 X-Forwarded-For, X-Real-IP,
  Forwarded는 어떤 경우에도 쓰지 않고 BFF에도 전달하지 않는다.
- 값은 포트 없는 IPv4 또는 IPv6 주소 하나여야 한다. X-Forwarded-For는 덧붙이지 않고
  통째로 바꾸므로 검증한 주소가 유일한 값이자 마지막 값이다.
- 헤더가 없거나 중복이거나 형식이 틀리거나 아래 정책이 허용하지 않는 주소이면 실제
  IP를 모르는 것으로 본다. 이때 허용된 API도 BFF로 보내지 않고 403으로 거부한다.
  빈 값으로 보내면 모든 접속자가 한 출처로 묶이기 때문이다. 로그인과 세션도 함께
  막히지만 정적 화면은 열린다. 응답은 사유와 관계없이 같고, 사유는 접근 로그의
  마지막 고정 분류값으로만 구분한다.
- IPv6는 전체 주소를 표준 표기로 전달하고 BFF가 /64 단위로 묶는다. IPv4가 매핑된
  IPv6 주소는 BFF가 IPv4로 센다. Nginx는 IPv4 루프백에서만 수신하므로 ::1은
  신뢰 목록에 넣지 않는다.
- 접속자 IP는 접근 로그에 추가하지 않는다. log_format에 remote_addr,
  realip_remote_addr, edge_client_ip, http_cf_connecting_ip를 넣지 않는다.
- Nginx에는 realip 모듈이 필요하다. 없으면 `nginx -t`가 실패한다. 중복 헤더를
  거부하려면 1.23 이상이어야 한다.

127.0.0.1을 신뢰하는 것은 cloudflared만 8080에 연결할 수 있을 때만 안전하다. 같은
네임스페이스의 다른 프로세스는 CF-Connecting-IP를 위조할 수 있다. 아래 전환 절차의
호스트 격리를 먼저 입증한다.

Nginx는 cloudflared와 같은 루프백을 쓰도록 배치한다. 일반 Docker 네트워크의 컨테이너로
띄우고 포트를 게시하면 두 가지가 어긋난다. 현재 설정은 컨테이너 안의 127.0.0.1에서만
수신하므로 게시한 포트로 연결되지 않는다. 수신 주소를 넓히면 연결 주소가 127.0.0.1이
아니라 Docker 게이트웨이로 보여 API가 모두 403(분류값 `peer`)이 될 수 있다. 이를
사설망 전체나 Docker 대역을 신뢰해 해결하면 안 된다. 같은 대역의 다른 컨테이너나
게이트웨이를 거친 다른 프로세스가 접속자 IP를 위조할 수 있다. 배치를 고쳐 연결 주소를
127.0.0.1로 맞춘다.

### 접속자 주소 허용 정책

IANA의 [IPv4](https://www.iana.org/assignments/iana-ipv4-special-registry/),
[IPv6](https://www.iana.org/assignments/iana-ipv6-special-registry/) 특수 목적 주소 목록
원문(IPv4 2026-12-08, IPv6 2025-10-09 갱신본)을 2026-12-28에 확인했다. 기본은 거부이고 일반 유니캐스트만 허용한다.

- **IPv4**: 0.0.0.0부터 223.255.255.255까지 허용하고 목록의 대역을 모두 뺀다. 224.0.0.0/4
  멀티캐스트는 이 목록이 아니라 IANA IPv4 주소 공간 목록에 있으며 역시 거부한다.
- **IPv6**: 2000::/3만 허용하고 그 안의 2001::/23, 2001:db8::/32, 2002::/16,
  2620:4f:8000::/48, 3fff::/20을 뺀다. 나머지 특수 대역은 2000::/3 밖이라 거부된다.
- **IPv4가 매핑된 IPv6**: 안에 든 IPv4 주소에 IPv4 정책을 적용한다.
- 목록에 전역 도달 가능으로 표시된 AS112, AMT 같은 서비스용 대역도 거부한다. 일반
  접속자의 출발 주소가 아니라고 본 것은 목록의 내용이 아니라 이 설정의 판단이다.
  Teredo와 6to4도 거부하므로 이 방식의 접속자는 API를 쓸 수 없다.
- 2000::/3 안의 미할당 대역은 앞으로 할당될 수 있어 따로 막지 않는다. 목록이 바뀌면
  설정과 시험을 함께 갱신한다.

### BFF 운영 설정

| 설정 | 값 | 주의 |
| --- | --- | --- |
| `BFF_TRUSTED_PROXIES` | 전용망의 nginx 고정 주소 하나. Compose가 설정한다 | BFF가 실제로 보는 Nginx 주소만 단일 주소로 지정한다. 0.0.0.0/0이나 사설망 전체를 쓰지 않는다 |
| `BFF_REGISTRATION_TOTAL_LIMIT` | 메일 공급자 한도와 예상 가입량으로 결정. 기본값 300 | 모든 접속자를 합친 가입 상한이다. 시간 창은 `BFF_REGISTRATION_TOTAL_WINDOW`이며 기본 1시간이다. 운영 값은 미정이다 |
| `server.forward-headers-strategy` | `none` | BFF가 실제 연결 주소를 봐야 한다. 다른 값이면 기동하지 않는다. `server.tomcat.remoteip.remote-ip-header` 또는 `server.tomcat.remoteip.protocol-header`가 설정돼 있어도 기동하지 않는다 |
| `BFF_SIGNING_JWK` | 비공개 JWK 파일 경로 | 모든 인스턴스에 같은 키를 마운트한다. 키가 다르면 제한 카운터가 나뉘어 실제 한도가 늘어난다. 교체하면 카운터가 새로 시작된다. 키를 저장소나 로그에 남기지 않는다 |

BFF_TRUSTED_PROXIES가 비었거나 실제 프록시 주소와 다르면 Nginx가 올바른 값을 보내도
모든 접속자가 한 출처로 묶여 가입 전체가 기본 1시간 30건으로 제한된다. 비어 있을
때는 BFF가 기동 로그에 경고하지만 주소가 틀렸을 때는 경고하지 않는다.

### 최초 웹 전환의 필수 조건

가입 공개 여부와 관계없이 승인된 비공개 환경에서 모두 확인한다. 하나라도 확인하지
못하면 `.edge-ready`를 두지 않고 전환하지 않는다. 로그인과 세션도 같은 검사를 거친다.

1. **연결 주소** — Nginx가 보는 cloudflared의 연결 주소가 127.0.0.1이고 다른 프로세스는
   8080에 접속할 수 없다. 분류값이 `peer`이면 연결 주소가 다른 것이다.
2. **헤더 존재** — 엣지를 거친 정상 요청에 CF-Connecting-IP가 하나만 있다. 이 헤더를
   제거하거나 바꾸는 엣지 설정이 없다.
3. **외부 입력 덮어쓰기** — 외부에서 CF-Connecting-IP에 문서용 주소를 넣어 보내도 실제
   주소로 바뀐다. 분류값이 `nonpublic`이나 `multiple`이면 덮어쓰지 않은 것이다. 대소문자를
   바꾸거나 중복해서 보낸 경우도 확인한다.
4. **IPv4·IPv6 전달** — IPv4와 IPv6 접속자 각각의 실제 주소가 BFF에 도달한다. 분류값
   `ok`는 공개 주소라는 뜻일 뿐 실제 주소와 같다는 증거가 아니다. 접속자 본인의 주소와
   비교하되 주소를 로그에 남기지 않는다.
5. **BFF가 보는 주소** — BFF가 보는 Nginx 주소가 BFF_TRUSTED_PROXIES와 같다.

가입을 공개하려면 서로 다른 접속자가 따로 집계되고 위조 헤더를 바꿔도 같은 출처로
집계되는지 추가로 확인한다. 공개는 별도로 결정한다.

## 승인 후 전환 및 복귀

1. 기존 터널의 루프백 HTTP 8080과 ggyaal.com Host를 보존한다. 외부 HTTPS만
   허용하고 엣지 캐시를 우회한다. 프록시는 IPv4 루프백에서만 수신한다.
   실제 터널의 주소 계열과 Host·CF-Ray·X-Forwarded-Proto 전달을 확인한다.
   "최초 웹 전환의 필수 조건"을 모두 확인한다.
   헤더는 로컬에서 위조할 수 있다. 기존 터널의 다른 경로까지 보존하면서
   터널과 전용 프록시를 관리 도구와 분리한 네트워크 네임스페이스 또는 동등한
   호스트 격리가 검증돼야 한다. 중단 중에도 다른 프로세스의 8080 점유와
   cloudflared 이외의 직접 접속을 막지 못하면 전환하지 않는다. 이 PR은
   운영 격리 정책을 변경하지 않는다. BFF는 전용 프록시만 접근하게 한다.
   BFF로 보낼 헤더는 허용 목록으로 제한하고 HTTPS·호스트·포트를 재설정한다.
   쿼리·쿠키·토큰 기록 없이 상태별 집계를 준비한다.
2. 검수한 Vite dist만 /srv/web/releases/<SHA>에 두고 이전 해시 자산도 유지한다.
   Nginx http 문맥에 upstream 정의를 포함한 config/web/ggyaal.conf를 포함하고 nginx -t로 확인한다. 외부 포트를 열지 않는다.
3. 이전 링크·설정·BFF 이미지 digest를 기록한다. 별도 후보 환경에서 실제 빌드,
   Secure/HttpOnly 쿠키, CSRF, 로그인·콜백·프로필 GET/PATCH·로그아웃과
   금지 경로를 합성 계정으로 검증한다. 실패하면 전환하지 않는다.
4. 검수한 릴리스에만 운영자가 빈 파일 `.edge-ready`를 둔다. 빌드 산출물에
   이 파일이 이미 들어 있으면 거부한다. 호환되는 BFF를 먼저 준비하고 같은 파일시스템에서 임시 심볼릭 링크를
   mv -Tf로 /srv/web/current에 교체한다. 설정 변경은 검사 후 graceful reload한다.
   5xx 증가, API 403 급증, 로그인 루프 또는 세션 오류가 발생하면 직전 링크와 upstream 설정을
   복구하고 검사·reload 후 동일 시험을 반복한다. API 403은 접근 로그의 분류값으로
   사유를 확인하며, 신뢰 범위를 넓히거나 IP 검사를 빼서 해소하지 않는다. 직전 정상 버전이 없거나 불명확하면
   `.edge-ready`가 없는 빈 점검 디렉터리로 current 링크를 원자적으로 교체한다.
   프록시와 포트 격리를 유지하고 공개 웹·API 모두 503인지 확인한다.
   프록시 자체가 죽으면 기존 터널의 502를 허용하고 임시 서버를 연결하지 않는다.
   DNS·터널·메일은 유지하고 원인을 해결한 뒤 검증된 릴리스로만 재개한다. DB·볼륨·키는 되돌리거나 삭제하지 않는다. 이전 앱과 스키마가
   호환되지 않으면 전환을 보류한다.

## 경로, 응답 헤더와 브라우저 계약

- 수정 전 격리 시험에서 중복 슬래시, %73으로 시작하는 session, 상위 경로를 거친
  session이 200으로 처리됐다. 끝의 %0A는 curl이 정상 HTTP 응답으로 읽지 못했다.
  정적 검토에서 제기한 경로 해석 차이로 다른 API에 접근하거나 권한을 우회한
  사례는 확인하지 못했다.
- 원본 경로와 정규화 경로가 같은 경우에만 허용 목록으로 전달한다. 정규식은
  절대 끝에서 종료하며 proxy_pass에 디코딩된 URI를 조립하지 않는다. 경로의
  퍼센트 인코딩, 역슬래시, 세미콜론, 중복 슬래시와 점 세그먼트를 거부한다.
  현재 SPA와 자산도 인코딩이 필요 없는 경로를 전제로 한다. 쿼리는 별도로 다루며
  콜백의 인코딩된 값과 순서를 보존한다. 잘못된 경로 16개는 격리 시험에서
  400 또는 404였고 모의 BFF 요청은 0건이었다.
- SPA는 frame-ancestors 'none'과 nosniff를 사용한다. Nginx 이미지에
  /etc/nginx/mime.types가 필요하다. HTML은 text/html, JS는 application/javascript,
  CSS는 text/css로 응답해야 한다. 누락된 자산은 404로 처리하고 실제 빌드의
  확장자와 압축 자산도 전환 전에 확인한다.
- 일반 화면은 strict-origin, /verify와 /verify-email 및 API는 no-referrer를 쓴다.
  외부 통신을 가로챈 Chromium 합성 시험에서 동일 출처 폼 POST는 no-referrer에서
  Origin이 문자열 null이었고 strict-origin에서는 출처가 유지됐다. 두 정책 모두
  동일 출처 fetch POST의 Origin은 유지됐고 Referer에 쿼리가 포함되지 않았다.
  SPA 내부 이동은 기존 문서의 정책을 유지하므로 인증 URL을 즉시 정리한다.
- platform-web 87821de의 로그아웃은 API POST다. web-bff 0b3e73f는
  X-CSRF-Token을 요구하므로 일반 폼 단독 제출은 지원하지 않는다. 폼 UI는
  submit을 가로채 동일 출처 fetch에 CSRF 헤더를 넣어야 한다. 프록시는 Origin을
  만들어내지 않는다. Auth 서버의 로그아웃 폼과 해당 문서의 정책은 별도 검증한다.
  모의 POST/PATCH 시험은 본문, Origin, CSRF, 쿠키, If-Match 전달을 검증한다.
  로그인 302 Location과 Set-Cookie 속성 보존도 확인한다. 실제 세션 종료나
  브라우저의 쿠키 저장까지 입증하는 시험은 아니다.

## 인증 링크와 가입 제한의 출시 조건

- 격리 Chromium에서 /verify와 /verify-email의 합성 문서에 no-referrer를 적용했다.
  초기 스크립트, replaceState 전후 fetch 등 6건에 Referer가 없었다. 실제 프론트
  번들 시험은 별도다. web-edge CI는 두 경로와 대소문자 변형의 헤더, 강제로
  Referer에 합성 값을 넣은 세션 요청, 상위 서버 중단 시 502를 확인한다.
  모의 BFF 요청 기록과 Nginx 접근·오류 로그, 응답 헤더·본문에 합성 표식이
  남으면 실패한다. BFF로 Referer를 전달하지 않는다.
- **운영 로그는 미검증이다.** 최초 GET의 쿼리는 브라우저와 엣지·터널에 도달한다.
  특히 원본 연결 실패 시 프록시보다 앞선 터널 진단 로그에 요청 URL이 기록될
  수 있다. CDN·터널·APM·분석 도구의 쿼리/Referer 수집 제외와 오류 시 비노출을
  승인된 비공개 환경에서 합성 링크로 확인할 때까지 메일 인증을 공개하지 않는다.
  이를 보장할 수 없다면 Auth와 웹이 URL fragment로 토큰을 전달하는 계약을
  검토한다. 기존 메일 링크 형식은 변경하지 않았다.
- **가입·인증 경로는 기본으로 404다.** 켠 뒤의 nginx 제한은
  [외부 접속 구성](launch-edge.md#가입과-이메일-인증)에 있다. web-bff 0b3e73f의 RegistrationHttp는
  유효한 가입·인증 요청을 Redis 세션 ID별로 합산해 60초에 10건으로 제한한다.
  멱등성 키도 세션에 종속된다. 새 익명 세션에는 새 카운터가 생긴다.
  Cloudflare의 운영 정책은 조회하지 않았다.
- **출시 제안** — 세션 생성, 가입, 인증 POST에 대해 요청 본문 처리 전 신뢰된
  엣지에서 세션과 무관한 클라이언트별 단기·지속 제한을 둔다. 가입 메일은
  서버에서 정규화한 수신자별 재발송 간격과 전체 발송 상한도 적용한다.
  초과 시 계정 존재 여부와 관계없이 429와 Retry-After를 반환하고 제한 저장소
  장애 시 발송을 보류한다. NAT 공유·IPv6 주소 교체와 메일 공급 한도를 고려해
  임계치를 정하고 쿠키·멱등성 키를 교체해도 한도가 유지되는지 검증한다.
- 루프백 연결의 원래 주소는 터널 주소다. CF-Ray는 요청 식별자이며 클라이언트
  신원 근거로 쓰지 않는다. 프록시는 중복·누락·형식 오류를 거부하지만 원본 직접
  접근 차단, 전용 커넥터 인증·격리, 엣지의 클라이언트 IP 헤더 덮어쓰기는 운영
  환경에서 입증해야 한다. 그 전에는 웹을 전환하지 않고 가입 경로도 계속 닫는다. 이 PR은 운영 제한 정책 및 권한을 변경하지 않는다.

## 로컬 확인

Kafka UI는 루프백 19080 고정이다. 예전 KAFKA_UI_PORT=8080은 무시된다.
기존 컨테이너의 매핑은 자동 변경되지 않는다. 재시작 정책과 종전 매핑도 확인한다.
`bash scripts/web-port-check.sh`는 Docker Compose, jq, Python 3, PyYAML로
기본 포트·내보낸 환경 변수·구형 UI 설정을 검사한다. 정적 YAML의 host 및
미검토 network_mode와 렌더링된 로컬 Compose의 host 모드를 거부한다.
MN56 네 가지 렌더링 조합도 오프라인 검사한다. 별도 .env나 수동 override는
실제 적용할 Compose 조합을 config --format json으로 렌더링하고 ports 필드만
검사한다. 8080 또는 29081 포함 범위, 임의 포트, host 네트워크는 허용하지 않는다.
MN56 진입점은 직접 지정과 저장된 오프셋 계산 결과를 모두 검사한다.
예를 들어 18080 + 11001은 BFF와 충돌하므로 거부한다. 이전 충돌 state는
stop/reset에서만 안전한 기본 포트로 모델을 읽는다. 중단은 stop을 사용한다.
수동 Compose 실행과 다른 프로세스의 bind는 저장소 검사로 통제할 수 없다.
관리 도구를 터널 네임스페이스에서 실행하지 않는다.

PR의 web-edge CI는 고정 digest 이미지를 먼저 받아 같은 격리 시험을 실행한다.
시험 스크립트는 외부 MN56_PORT_*를 지우고 자체 음성 사례를 주입한다.
실제 사전 검사인 web-port-check.sh는 호출자의 변수를 그대로 검사한다.
OpenSSL과 고정한 Nginx 이미지가 로컬에 있을 때 `bash scripts/web-edge-check.sh`를 실행한다.
외부 네트워크와 포트 공개 없이 임시 정적 파일 및 모의 upstream으로 GET 경로,
전달 헤더, 차단 목록, 최초·중단 503, 링크 전환·복귀를 확인한다. 임시 CA로 BFF 중단,
평문 점유, 동일 CA의 잘못된 이름, 미신뢰 CA의 동일 이름, 정상 재기동을 시험하고
대체 서버 요청 로그에 합성 쿠키와 콜백이 없는지 검사한다. 운영 TLS·OIDC·쓰기는 별도다.

## 가입 기능을 열기 전 확인할 사항

**도메인 차단 사유** — 기존 8080 경로의 소유자와 전용 격리 여부를 확인해야 한다.
별도 Auth 호스트(후보 auth.ggyaal.com)의 DNS·인증서·원본 라우팅과 발신 도메인
검증도 미확정이다. www는 루트 접속의 필수 조건이 아니다. 원본을 복구해도 아래
서비스 준비가 끝나기 전에는 가입을 열 수 없다.

**배포 차단 사유** — Auth 4ac214c, user-service 1fa8a97 및
config/kafka/topic-contracts.json 기준이다. 아래 값은 등록 계획이며 권한을 부여하지 않는다.

1. Auth issuer의 브라우저 진입점은 GET /oauth2/authorize, GET·POST /login,
   필요한 경우 GET·POST /login/mfa, discovery의 end_session_endpoint
   (/connect/logout 및 확인 폼)이다. Auth 자체 세션·CSRF와 리디렉션을 보존한다.
   앱의 POST /api/v1/auth/logout과 OP 로그아웃은 각각 확인한다. Auth가 요구하는
   id_token_hint와 BFF의 토큰 비노출 방식이 호환되는지 확인 전에는 통합 로그아웃을
   보장할 수 없다. discovery·JWKS·토큰 엔드포인트는 서비스에서 접근 가능해야 한다.
   Auth 경로를 앱 SPA로 보내거나 Auth API 전체를 공개하지 않는다.
2. Auth의 web-bff 클라이언트 service-scopes에만 auth.account:register를 계획한다.
   BFF 서버가 private_key_jwt로 client_credentials 토큰(aud=auth-service)을 받아
   내부 HTTPS POST /api/v1/accounts 및 /api/v1/email-verifications에 사용한다.
   사용자 BFF_SCOPES·브라우저·Vite 환경에는 넣지 않는다. 진행 중인 BFF의 실제 외부
   POST 경로와 요청 규격, CSRF·요청 제한·계정 열거 방지 시험이 확정된 뒤에만
   해당 두 경로를 별도로 허용한다. 현재 설정은 Auth 직접 호출을 차단한다.
3. auth.account.verification-page 후보는 https://ggyaal.com/verify 이다.
   Auth가 token 쿼리를 붙인다. 프론트 라우트 합의 후 확정하고, 직접 새로고침 시
   SPA를 반환한다. 토큰을 메모리로 읽고 즉시 주소에서 제거한다. 외부 분석 스크립트와
   쿼리 로깅을 금지한다. 메일 스캐너의 GET만으로 활성화하지 않고 사용자 확인 뒤
   BFF로 POST한다. 만료·재사용·잘못된 토큰도 시험한다.
4. svc-auth-service의 notification.email:send(aud=notification-service),
   HTTPS notification-url 및 token-uri, 발송 outbox의 공유 32바이트 AES 키
   (auth.account.verification-outbox-key), notification DB와 발송 공급자가 필요하다.
   미발송 건이 남은 동안 키를 유지한다.
5. 이메일 확인 성공 시 Auth PostgreSQL에서 활성화와 outbox 삽입을 함께 커밋한다.
   릴레이가 auth.account.events에 auth.account.activated.v1을 발행하고
   user-service-profile 그룹이 소비한다. 생산·소비·그룹 ACL, 별도
   USER_PROFILE_DEAD_LETTER_TOPIC과 쓰기 ACL, user DB 마이그레이션 및
   USER_PROFILE_SEARCH_CURSOR_SECRET을 준비한다. user-service는 inbox 이벤트 ID와
   사용자 ID로 중복 생성을 막는다. 합성 계정으로 중복 전달 후에도 프로필 한 건,
   BFF GET /api/v1/me/profile 성공과 소비 지연·DLT를 확인한다. 활성화 직후에는
   프로필이 늦게 생성될 수 있어 제한적으로 다시 조회하고 가입을 재전송하지 않는다.
6. 장애 시 신규 가입 진입을 먼저 닫고 기존 링크 유효기간 동안 검증 경로와
   호환되는 버전을 유지한다. outbox와 Kafka 오프셋을 초기화하지 않는다.

## 프로필 수정을 열기 전 확인할 사항

PATCH /api/v1/me/profile은 Auth가 user.profile:write(aud=user-service)를 담아 발급한
사용자 토큰이 필요하다. Auth 4ac214c, web-bff 9bcf750, user-service 1fa8a97 기준의
설정 계획이며 운영 값을 바꾸거나 권한을 부여하지 않는다.

1. 두 곳에 user.profile:read와 user.profile:write를 함께 등록한다.
   - Auth의 web-bff 클라이언트 user-scopes
     (AUTH_OAUTH_CLIENTS_<N>_USER_SCOPES, <N>은 web-bff의 순번)
   - BFF의 BFF_SCOPES
   기존 목록에 추가하고 다른 scope를 지우지 않는다. BFF_USER_SERVICE_BASE_URL도 확인한다.
2. Auth에 먼저 반영하고 BFF를 나중에 반영한다. BFF가 등록되지 않은 scope를 요청하면
   Auth가 invalid_scope로 거부해 모든 로그인이 실패한다. 되돌릴 때는 BFF가 먼저다.
3. 이미 로그인한 세션은 토큰을 갱신해도 처음 승인된 scope만 받는다. 반영 뒤
   다시 로그인해야 수정할 수 있다.
4. service-scopes와 svc-* 클라이언트, 브라우저·Vite 환경에는 넣지 않는다. Auth는
   이 scope를 사용자 위임으로만 정의한다. 별도 토큰 교환(RFC 8693) 정책은 없으며
   코드 교환과 refresh가 위 user-scopes를 따른다.
5. 합성 계정으로 본인 수정과 재조회 200, write가 없는 토큰의 403
   AUTH_INSUFFICIENT_SCOPE, 다른 사용자의 프로필이 바뀌지 않음을 확인한다.

## 원본 장애 진단과 로그 관리

기본 서버는 접근 로그를 끄고 두 서버 모두 오류 로그를 폐기한다. 오류 메시지에는
콜백 쿼리가 들어갈 수 있으므로 장애 조사 중에도 켜지 않는다. 사이트 서버는
`/var/log/nginx/web-edge.log`에 응답 상태, upstream 상태, upstream 연결 시간(초),
전체 요청 시간(초), HTTP 메서드, 고정 분류(page, asset, api, verification),
앞단 검사 결과만 순서대로 기록한다. 분류는 요청 경로 기준이며 실제 라우팅 성공을 뜻하지 않는다.
메서드는 GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS만 그대로 남기고 나머지는
`other`로 기록한다. 사이트 선택 전에 기본 서버가 처리하는 414와 일부 400은
접근 로그에 남지 않는다.
원본 URI, 쿼리, Referer, 쿠키는 기록하지 않는다. upstream 값이 없으면 `-`로 표시된다.

앞단 검사 결과는 아래 고정값 중 하나이며 주소나 헤더 값을 담지 않는다. 여러 문제가
있으면 표에서 먼저 나온 값만 남는다. 정적 화면에도 기록되지만 `peer`부터
`nonpublic`까지는 API만 403으로 거부한다.

| 값 | 뜻 |
| --- | --- |
| `proto` | X-Forwarded-Proto가 https가 아님 |
| `ray` | CF-Ray가 없음 |
| `peer` | 연결 주소가 127.0.0.1이 아님 |
| `missing` | CF-Connecting-IP가 없거나 비어 있음 |
| `multiple` | CF-Connecting-IP가 중복되거나 쉼표가 있음 |
| `invalid` | 주소 형식이 아님 |
| `nonpublic` | 허용하지 않는 주소이거나 주소로 해석할 수 없음 |
| `ok` | 검사를 통과함. 403이고 upstream 상태도 403이면 BFF가 거부한 것 |

최초 설정 검사(`nginx -t`)와 기동 전에 로그 파일이 없는지 확인하고
`install -m 0640 -o "$LOG_OWNER" -g "$LOG_GROUP" /dev/null /var/log/nginx/web-edge.log`로
미리 만든다. 소유자와 그룹은 호스트의 Nginx 로그 기준을 따른다. 기존 파일에는
내용을 지우는 위 명령을 실행하지 않고 `chmod 0640`으로 권한만 조정한다.

공개 전 호스트의 logrotate에 이 파일이 한 번만 포함되도록 확인한다. 매일 순환하고
7개를 보관하며 지연 압축한다. logrotate는 새 파일을 0640으로 만들 때 기존 소유자와 그룹을 사용한다.
순환 직후 Nginx 마스터에 USR1을 보내 새 파일을 열게 한다.
root로 실행되는 마스터는 이때 파일 소유자를 Nginx 작업자 계정으로 바꾼다.
예를 들어 `root:adm`으로 만든 파일은 작업자 계정 소유가 되고 그룹은 `adm`으로 유지된다.
비공개 환경에서 소유자와 그룹, 권한을 확인하고 합성 요청으로
새 파일 기록과 이전 파일의 쓰기 중단을 확인한다. 이 저장소는 호스트 설정을 적용하지 않는다.

502와 연결 시간만으로 연결 거절과 TLS 실패를 구분할 수 없다. 승인된 환경에서
공개 인증서와 BFF 인증서를 각각 공개 전, 갱신 후, 매일 다음 순서로 확인한다.

1. 공개 호스트는 외부 점검 지점에서, BFF는 원본 프록시와 같은 네트워크에서 점검한다.
   아래 변수에는 각 대상의 호스트:포트, 인증서 DNS 이름, 신뢰 번들을 지정한다.
   공개 호스트는 시스템 CA를 사용하고 BFF는 proxy_ssl_name과 전용 CA 설정을 따른다.
2. HTTP 요청 없이 연결과 체인·호스트 이름 검증을 확인한다. 연결 거절이면 리스너와
   포트를, 검증 실패면 SAN, SNI, 중간 인증서, 신뢰 번들과 시스템 시각을 점검한다.
   검증에 성공한 경우에만 리프 인증서의 만료일을 읽는다.

   ```bash
   chain=$(timeout 10 openssl s_client -connect "$TARGET" -servername "$DNS_NAME" \
     -verify_hostname "$DNS_NAME" -verify_return_error -CAfile "$CA_FILE" </dev/null) &&
     printf '%s\n' "$chain" | openssl x509 -noout -enddate -checkend 1209600
   ```

3. 만료까지 14일 이하이거나 명령이 실패하면 담당자에게 알리고 갱신 또는 복구 후
   두 대상 모두 재검증한다. BFF 전용 CA의 만료도 별도로
   `openssl x509 -in "$CA_FILE" -noout -enddate -checkend 1209600`으로 확인한다.

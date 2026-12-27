# ggyaal.com 동일 출처 전환안

2026-12-28 KST 공개 조회에서 루트 A/AAAA는 Cloudflare, HTTPS HEAD /는 502였다.
엣지 인증서 만료일은 2027-03-05 UTC다. 원본 TLS 상태나 502 원인은 알 수 없다.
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
- 원본 주소·접근 승인·호스트 사양·운영 키 준비 상태는 미확인이다. 로컬 Docker
  호스트의 16 논리 CPU, 메모리 13 GiB, 여유 디스크 354 GiB를 운영 용량으로
  간주하지 않는다. docs/resource-measurement.md의 ARM 실측 공백을 해소하고
  동시 로그인 피크, DB·Kafka 보존량, 백업 공간과 두 릴리스 공존 여유를 확인한다.

## 승인 후 전환 및 복귀

1. 동일 호스트의 신뢰된 TLS 종단만 루프백 18080에 접근하도록 격리한다.
   Cloudflare에서 원본 인증서와 이름을 검증하고 HTTPS만 전달한다. Host를 보존하고
   외부 전달 헤더는 제거한다. API 캐시를 우회하고 전체 경로에서 쿼리·쿠키·토큰
   기록을 금지한다. 요청 로그 대신 상태별 집계를 준비한다.
2. 검수한 Vite dist만 /srv/web/releases/<SHA>에 두고 이전 해시 자산도 유지한다.
   Nginx http 문맥에 별도 upstream web_bff를 정의한다. 예시는 같은 호스트의
   전용 BFF 소켓을 쓰는 `upstream web_bff { server 127.0.0.1:18081; }`이다.
   config/web/ggyaal.conf를 포함하고 nginx -t로 확인한다. 외부 포트를 열지 않는다.
3. 이전 링크·설정·BFF 이미지 digest를 기록한다. 별도 후보 환경에서 실제 빌드,
   Secure/HttpOnly 쿠키, CSRF, 로그인·콜백·프로필 GET/PATCH·로그아웃과
   금지 경로를 합성 계정으로 검증한다. 실패하면 전환하지 않는다.
4. 호환되는 BFF를 먼저 준비하고 같은 파일시스템에서 임시 심볼릭 링크를
   mv -Tf로 /srv/web/current에 교체한다. 설정 변경은 검사 후 graceful reload한다.
   5xx 증가, 로그인 루프 또는 세션 오류가 발생하면 직전 링크와 upstream 설정을
   복구하고 검사·reload 후 동일 시험을 반복한다. 최초 전환이면 기존 원본 라우팅도
   복귀한다. DB·볼륨·키는 되돌리거나 삭제하지 않는다. 이전 앱과 스키마가
   호환되지 않으면 전환을 보류한다.

## 로컬 확인

고정한 Nginx 이미지가 로컬에 있을 때 `bash scripts/web-edge-check.sh`를 실행한다.
외부 네트워크와 포트 공개 없이 임시 정적 파일 및 모의 upstream으로 GET 경로,
전달 헤더, 차단 목록, 링크 전환·복귀를 확인한다. 실제 TLS·OIDC·쓰기 동작은 별도다.

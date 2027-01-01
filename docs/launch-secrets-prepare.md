# 비밀 파일 준비 초안

새 환경 전용이다. 기존 DB, Kafka, 암호화된 큐 또는 세션에 새 값을 덮어쓰면 접근이 끊기거나 복호화가 불가능해진다. OS 재설치 여부와 계정 권한 회수 시점을 먼저 정한다. 실제 준비와 기동에는 별도 승인이 필요하다.

1. 신뢰하는 서버의 비공개 상위 경로에서 Bash, OpenSSL, Node, Python 3로 `bash scripts/launch-secrets-prepare.sh NEW_DIRECTORY [PRIVATE_INPUT_DIRECTORY]`를 실행한다. 새 경로만 허용한다. 셸 추적, 터미널 녹화, 결과물 업로드를 피한다.
2. [목록](../config/launch/secrets.tsv) 41개 중 아래 두 파일을 제외한 39개를 자동 생성한다. DB·Redis 암호와 ACL, Kafka JAAS, 큐·커서 키, 서명 JWK와 공개 JWKS, 서버 및 전용 클라이언트 CA와 인증서·키가 포함된다. 인증서는 365일짜리 초안으로 만료 전 교체 계획이 필요하다. Kafka 설정과 키는 별도 하위 폴더에 생성한다. src는 CA 개인키까지 포함하므로 마운트하지 않고 별도 보호한다.
3. 사용자가 제공하는 파일은 발송 전용 Resend 키 `resend.secret`과 공개 시점의 터널 토큰 `tunnel.token`이다. 입력 폴더는 본인 소유 0700, 파일은 0400 또는 0600의 한 줄로 준비한다. 없는 값은 파일명만 보고하고 생략한다. 발신 주소 LAUNCH_MAIL_FROM과 Kafka 클러스터 ID도 별도 설정이다.
4. 준비 폴더의 secrets는 소유권 적용 전 사본이다. 실패하거나 누락된 상태로 배포하지 않는다. 승인 후 관리자가 목록의 UID·GID·모드를 새 서비스용 경로에 적용하고 Kafka 설정도 별도 배치한다. 전체 검사는 `sudo bash scripts/launch-secrets-check.sh "$LAUNCH_SECRET_DIR"`로 실행한다. 터널 토큰이 없으면 전체 검사는 실패한다. 검사 기준을 완화하지 않는다.
5. tunnel 프로필을 빼면 토큰을 마운트하는 서비스가 없다. 실제 메일 키 없이 가입까지 확인하는 범위는 격리 시험 구성과 합성 키, 모의 수신기로 한정한다. 기본 알림 서비스는 키 파일을 요구한다. 실제 발송과 외부 공개는 검증 범위 밖이다.

합성 검증은 `bash scripts/launch-secrets-prepare-test.sh`로 수행한다. 실제 파일을 읽지 않는다.

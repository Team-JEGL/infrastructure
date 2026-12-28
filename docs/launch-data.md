# 첫 공개 데이터 구성

별도 프로젝트에서 compose.launch-data.yaml을 단독 사용한다. Kafka는 기존
compose.production.yaml의 SASL_SSL 브로커와 전용 네트워크를 그대로 사용한다.
앱만 필요한 네트워크에 연결한다. 기존 개발 볼륨 재사용과 초기화 실패 후
자동 복구는 지원하지 않는다. 초기화 표식이 없으면 원인을 확인한다.

3개 DB의 암호화 백업과 빈 환경 복구는 [PostgreSQL 백업·복구 절차](postgres-offsite.md)를 따른다.
CI에서는 모의 S3로만 검증했다. 실제 R2 버킷 잠금과 키 권한을 확인하고 실패 알림 수신 및
이 구성으로 전환하는 복구 훈련을 마치기 전에는 공개하지 않는다.

LAUNCH_SECRET_DIR은 저장소 밖의 접근 제한된 디렉터리다. postgres.password,
auth.password, user.password, notification.password에는 서로 다른 한 줄 값을 둔다.
postgres.crt와 redis.crt에는 각각 서비스명 DNS SAN과 체인을 포함한다.
ca.crt는 신뢰 루트다. postgres.key는 root만 읽고 tmpfs에 복사한다.
redis.key와 redis.acl은 Redis 실행 사용자, 앱 DB 암호는 postgres 실행 사용자가
읽을 수 있도록 소유권을 맞춘다. 파일 마운트는 호스트 권한을 따른다.

- JDBC는 각 서비스의 이름에 맞춰 postgres의 auth_db, user_db, notification_db에
  각각 auth_service, user_service, notification_service로 연결한다.
  sslmode=verify-full 및 sslrootcert=/run/secrets/ca.crt 필수.
  서버는 비TLS를 거부한다. 서버가 클라이언트의 이름 검증 여부를 강제할 수 없으므로
  앱 구성에서도 검증을 확인해야 한다.
- Redis는 TLS 전용이며 클라이언트에서 CA와 redis 호스트명을 검증한다.
  web-bff만 별도 암호 파일을 사용한다. 제한된 디렉터리에서
  `bash scripts/launch-redis-acl.sh redis.acl <web-bff.password`로 해시 ACL을 만든다.
  같은 디렉터리의 임시 파일을 완성한 뒤에만 mv로 교체한다. 빈 암호는 거부한다.
  교체한 파일은 0600이므로 Redis가 읽을 수 있게 소유권을 맞추고 컨테이너를
  재생성한다. 빈 파일이나 기본 사용자 차단 행이 없는 파일은 기동 전에 거부한다.
  기본 사용자는 꺼진다. AtomicRedisSessionRepository, 프로필 잠금, 로그아웃,
  가입 멱등성 및 RegistrationLimits의 키와 Lua 명령만 허용한다.
  나머지 세 서비스에는 Redis 계정이 없다.

## Kafka 계약

검토한 서비스 커밋은 auth-service 056fffa (ActivationOutbox),
user-service ad302ff (ActivationConsumer, RewardGrowth, BadgeOwnership,
TitleOwnership, ProfileOutbox), notification-service c7a04c7 (EmailOutbox,
EmailEventListener, WebNotificationEvents), web-bff 05410a5 (Kafka 사용 없음).
N은 NOTIFICATION_CONSUMER_GROUP, D는 NOTIFICATION_DLT_TOPIC이다.
대문자 변수는 배포 시 실제 리터럴로 치환한다. 생산자는 토픽 Write/Describe,
소비자는 토픽 Read/Describe와 그룹 Read, DLT 발행자는 해당 DLT Write/Describe다.
각 주체는 config/kafka/acls.json의 User:<서비스명>-service를 뜻한다.

|토픽|생산자|소비자 / 그룹|소비자가 쓰는 DLT|
|---|---|---|---|
|auth.account.events|auth|user / user-service-profile|USER_PROFILE_DEAD_LETTER_TOPIC|
|user.profile.events|user|없음|없음|
|NOTIFICATION_DELIVERY_TOPIC|notification|notification / N|D|
|reward.experience.events|범위 밖|user / user-service-growth|reward.experience.events.user-service.dlt|
|reward.level.events|범위 밖|user / user-service-growth|reward.level.events.user-service.dlt|
|reward.level.events|범위 밖|notification / N.web|D|
|challenge.participation.events|범위 밖|notification / N.web|D|
|badge.award.events|범위 밖|notification / N.web|D|

첫 공개 앱 설정에서 USER_BADGE_AWARD_CONSUMER_ENABLED,
USER_BADGE_REVOCATION_CONSUMER_ENABLED, USER_TITLE_AWARD_CONSUMER_ENABLED를
모두 false로 지정한다. 첫 값은 기본 true다. 생략하면 user에 badge.award.events
Read/Describe, user-service-badge Read, badge.award.events.user-service.dlt
Write/Describe도 필요하다. title.award.events와 user-service-title은 제외한다.
성장 및 웹 리스너에는 개별 시작 스위치가 없어 외부 생산자가 없어도 구독을 준비한다.
Auth에서 Notification으로의 메일 요청은 HTTP다.

### 토픽과 ACL 준비 순서

1. 전용 브로커를 기동한다. 자동 생성은 꺼져 있다. 위 네 환경 변수
   (NOTIFICATION_DELIVERY_TOPIC, NOTIFICATION_CONSUMER_GROUP,
   NOTIFICATION_DLT_TOPIC, USER_PROFILE_DEAD_LETTER_TOPIC)를 앱과 동일하게
   설정하고 각 DLT 이름이 원본 및 다른 DLT와 겹치지 않는지 확인한다.
2. `export KAFKA_ACLS_FILE=config/launch/kafka-acls.json` 후
   `bash scripts/kafka-acls.sh --plan`으로 위 표와 대조한다. 이 선언은
   `dltReplay: false`로 재처리 그룹까지 제외한다. 기본 전체 선언을 적용하지 않는다.
3. 관리 클라이언트의 SASL_SSL 설정으로 표의 원본 7개와 DLT 4개를 먼저 준비한다.
   단일 브로커 기준 복제 계수 1, 원본은 브로커 기본 3개 파티션, DLT는 원본과
   같은 파티션 수로 만든다. 공유 DLT는 모든 입력 파티션을 수용해야 한다.
   `user.profile.events`는 `cleanup.policy=compact`, 나머지는 `delete`와
   브로커 기본 보존 기간을 쓴다. 각 토픽에 대해 브로커 컨테이너 안에서
   다음 형식으로 생성하고 기존 토픽도 --describe로 설정을 확인한다.

   ```sh
   /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:29092 \
     --command-config "$ADMIN_CONFIG" --create --if-not-exists --topic "$TOPIC" \
     --partitions 3 --replication-factor 1 --config "cleanup.policy=$POLICY"
   ```

4. 승인된 관리자가 같은 KAFKA_ACLS_FILE로 `bash scripts/kafka-acls.sh --apply`
   후 `--verify`를 실행한다. 두 명령 모두
   `--container "$CONTAINER" --bootstrap kafka:29092 --command-config "$ADMIN_CONFIG"`
   를 붙인다. 검증은 미선언 권한도 거부하므로 공유 브로커에서 임의로 권한을
   제거하지 않는다. **토픽·ACL 적용 및 검증 후 앱을 기동한다.**
   실제 클러스터 반영과 앱 연결은 별도 검증 대상이다.

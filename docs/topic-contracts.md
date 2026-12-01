# Kafka Topic·DLT 선언 (T-D)

[선언 목록](../config/kafka/topic-contracts.json)은 서비스 계약 인계와 환경별 설정 확인에 사용한다. 기준은 ai-team `docs/common-platfom/EVENT_CONTRACT_PLAN.md` §1–5, `DECISIONS.md` D-V3-05, `ROADMAP.md` T-D다. GAP-18은 기존 볼륨의 DB 프로비저닝을 다루며 이 목록은 T-D의 Kafka 산출물이다.

## 확인 범위

- `sourceRevisions`는 인프라 작업 기준 커밋과 로컬 서비스 `origin/main` 스냅샷이다. `brokerInventory: unverified`는 환경별 브로커에 실제 생성된 토픽이나 배포 이력을 확인하지 않았다는 뜻이다.
- `producer-implemented`는 발행 코드가 있고, `consumer-implemented`는 소비 코드를 확인했으나 현재 발행자는 확인되지 않았다는 뜻이다. `producer-configured`는 환경 변수로 이름을 받는다. `smoke-only`는 인프라 검증 전용이다. `consumers: []`는 확인한 소스에서 소비자가 식별되지 않았다는 뜻이다.
- Reward의 T-B 구현(`RewardResultEvents.kt`, `RewardOutboxRelay.kt`)이 XP와 레벨을 발행하므로 두 토픽의 상태는 계약 계획 §1의 초기 목록에서 달라졌다. 레벨 발행은 설정된 정책에서 레벨이 상승할 때 발생한다.
- `badge.award.events`의 Notification 소비자가 검사하는 봉투는 E3-04에도 유지한다. 선언의 `<awardId>`는 UUID 자리표시자이며 Kafka key도 같은 값이다.
- `plannedTopics`의 `candidate`와 `draft`는 단계별 계약 작업에서 확정할 이름이다. `schedule.events`는 이름 규칙의 예외다. `notification.events`는 보류, `reward.point.events`는 미발행 초안의 폐기 제안이다. 내부 발송의 실제 이름은 `NOTIFICATION_DELIVERY_TOPIC`으로 확인하며 `notification.delivery.events` 초안과의 일치 여부는 환경별로 미확인이다.

## 소비자와 DLT

`topics[].consumers[].deadLetter`는 `deadLetters[].id`를 참조한다. User의 `ProfileKafka.kt`는 `user.profile.dead-letter-topic`을 읽으며 README는 `USER_PROFILE_DEAD_LETTER_TOPIC`을 지정한다. Reward의 `RewardKafkaListener.kt`는 코드에 고정된 DLT를 사용한다. Notification의 `DeliveryRecovery.kt`와 `application.yml`은 내부 발송과 웹 소비 실패에 같은 `NOTIFICATION_DLT_TOPIC`을 사용한다. 웹 소비자 그룹에는 `.web`이 붙는다.

D-V3-05의 소비자 그룹별 패턴을 적용하면 User 예시는 `auth.account.events.user-service-profile.dlt`다. Reward의 기존 이름은 이미 패턴과 일치한다. Notification 웹의 경우 각 입력 토픽 뒤에 실제 그룹 이름(`NOTIFICATION_CONSUMER_GROUP` 값에 `.web`을 붙인 값)과 `.dlt`를 붙이는 형태다. 다른 기존 DLT의 이름이나 공유 방식을 바꾸려면 별도 전환 작업에서 실제 설정과 소비자 영향을 확인한다.

이 목록은 선언 전용이다. 브로커 자동 생성은 현재 Compose 구성에서 꺼져 있다. 토픽을 프로비저닝하는 후속 작업은 환경별 이름, 파티션 수, 복제 계수, 보존 정책과 ACL을 확인한 뒤 별도로 진행한다.

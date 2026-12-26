# Kafka Topic·DLT 선언 (T-D)

[선언 목록](../config/kafka/topic-contracts.json)은 서비스 계약 인계와 환경별 설정 확인에 사용한다. 기준은 ai-team `docs/common-platfom/EVENT_CONTRACT_PLAN.md` §1–5, `DECISIONS.md` D-V3-05, `ROADMAP.md` T-D다. GAP-18은 기존 볼륨의 DB 프로비저닝을 다루며 이 목록은 T-D의 Kafka 산출물이다.

## 확인 범위

- `sourceRevisions`는 인프라 작업 기준 커밋과 로컬 서비스 `origin/main` 스냅샷이다. `brokerInventory: unverified`는 환경별 브로커에 실제 생성된 토픽이나 배포 이력을 확인하지 않았다는 뜻이다.
- `producer-implemented`는 발행 코드가 있고, `consumer-implemented`는 소비 코드를 확인했으나 현재 발행자는 확인되지 않았다는 뜻이다. `producer-configured`는 환경 변수로 이름을 받는다. `smoke-only`는 인프라 검증 전용이다. `consumers: []`는 확인한 소스에서 소비자가 식별되지 않았다는 뜻이다.
- Reward의 T-B 구현(`RewardResultEvents.kt`, `RewardOutboxRelay.kt`)이 XP와 레벨을 발행하므로 두 토픽의 상태는 계약 계획 §1의 초기 목록에서 달라졌다. 레벨 발행은 설정된 정책에서 레벨이 상승할 때 발생한다.
- `badge.award.events`의 Notification 소비자가 검사하는 봉투는 E3-04에도 유지한다. 선언의 `<awardId>`는 UUID 자리표시자이며 Kafka key도 같은 값이다.
- `badge.award.events`의 `badge.award.revoked.v1`(D-V41-59, common-contracts 1.7.0, 봉투 1.6.0)은 reward-service #19·#21(`reward.badge.revocation.enabled` / `REWARD_BADGE_REVOCATION_ENABLED`, 기본 `false`)이 발행하고 user-service #31이 소비한다. 지급(`badge.award.granted.v1`)과 같은 토픽, 봉투(`source=/badge-service`, `subject=award/<awardId>`, `dataschema=urn:team-jegl:contracts:badge-service:event:<type>`), Kafka key(`awardId`), User 소비 그룹(`user-service-badge`, `USER_BADGE_AWARD_CONSUMER_GROUP`)과 DLT(`badge.award.events.user-service.dlt`, `USER_BADGE_AWARD_DEAD_LETTER_TOPIC`)를 쓰므로 토픽·DLT·ACL을 따로 만들지 않는다. User는 `USER_BADGE_AWARD_CONSUMER_ENABLED`(기본 `true`)로 지급 소비를, `USER_BADGE_REVOCATION_CONSUMER_ENABLED`(기본 `false`)로 회수 소비를 제어한다. 환경 변수로 그룹이나 DLT 이름을 바꾸면 ACL도 같은 이름으로 바꿔야 한다. notification-service는 `badge.award.revoked.v1`을 처리하지 않고 커밋한다. 활성화 순서: 토픽·ACL 준비 → 모든 user-service 인스턴스 `USER_BADGE_REVOCATION_CONSUMER_ENABLED=true` → reward-service `REWARD_BADGE_REVOCATION_ENABLED=true`.
- `ai.agent.events`(`plannedTopics`, `draft`)는 ai-agent-service가 봉투 1.6.0으로 발행하며 key는 `agentId`다. 발행은 `AI_AGENT_KAFKA_ENABLED`(기본 `false`)로 켠다. 등록된 소비자가 없어 DLT가 없다. 선언만 하며 MN56·운영 적용은 별도 승인 대상이다(DL-P01).
- `plannedTopics`의 `candidate`는 단계별 계약에서 검토할 후보이며, `draft`는 계약 초안에 이름과 이벤트를 선언한 상태다. `schedule.events`는 이름 규칙의 예외다. `notification.events`는 보류, `reward.point.events`는 미발행 초안의 폐기 제안이다. 내부 발송의 실제 이름은 `NOTIFICATION_DELIVERY_TOPIC`으로 확인하며 `notification.delivery.events` 초안과의 일치 여부는 환경별로 미확인이다.

## Social·Content·Community 계약

Social 관계와 Content 카탈로그는 E1 v0.1.0, Community 공간·멤버십·정책은 Community v0.1.0의 토픽 및 이벤트 목록을 따른다. 다섯 토픽은 모두 `plannedTopics`에 `draft`로 선언한다. D-V41-07에 따라 그룹 기능이 Community로 이관되어 `social.group.events`는 선언 목록에서 제거했다. [E1 v0.1.0](https://github.com/Team-JEGL/ai-team/blob/ffbaafdc644ceb4df91610f3a174ecfa2ef1cb53/contracts/common-platform/e1-v0.1.0/README.md) · [Community v0.1.0](https://github.com/Team-JEGL/ai-team/blob/ffbaafdc644ceb4df91610f3a174ecfa2ef1cb53/contracts/common-platform/community-v0.1.0/README.md)

## 소비자와 DLT

`topics[].consumers[].deadLetter`는 `deadLetters[].id`를 참조한다. User의 `ProfileKafka.kt`는 `user.profile.dead-letter-topic`을 읽으며 README는 `USER_PROFILE_DEAD_LETTER_TOPIC`을 지정한다. Reward의 `RewardKafkaListener.kt`는 코드에 고정된 DLT를 사용한다. Notification의 `DeliveryRecovery.kt`와 `application.yml`은 내부 발송과 웹 소비 실패에 같은 `NOTIFICATION_DLT_TOPIC`을 사용한다. 웹 소비자 그룹에는 `.web`이 붙는다.

D-V3-05의 소비자 그룹별 패턴을 적용하면 User 예시는 `auth.account.events.user-service-profile.dlt`다. Reward의 기존 이름은 이미 패턴과 일치한다. Notification 웹의 경우 각 입력 토픽 뒤에 실제 그룹 이름(`NOTIFICATION_CONSUMER_GROUP` 값에 `.web`을 붙인 값)과 `.dlt`를 붙이는 형태다. 다른 기존 DLT의 이름이나 공유 방식을 바꾸려면 별도 전환 작업에서 실제 설정과 소비자 영향을 확인한다.

Community 입력 토픽에도 D-V3-05의 `<topic>.<consumer-group>.dlt` 패턴을 적용한다. 토픽별 형태는 `community.space.events.<consumer-group>.dlt`, `community.membership.events.<consumer-group>.dlt`, `community.policy.events.<consumer-group>.dlt`다. 실제 소비자 그룹을 정할 때 구체적인 DLT 이름을 선언한다.

`title.award.events`는 지급(`title.award.granted.v1`)과 회수(`title.award.revoked.v1`, D-V41-59, common-contracts 1.6.0·1.7.0, 봉투 1.5.0)를 같은 공유 토픽으로 사용한다. 두 이벤트 모두 `source=/reward-service`, `subject=title-award/<awardId>`, `dataschema=urn:team-jegl:contracts:reward-service:event:<type>`, Kafka key `awardId`를 쓰므로 회수용 토픽·DLT·ACL을 따로 만들지 않는다. Reward의 칭호 회수 발행은 reward-service #21의 `reward.title.revocation.enabled`(`REWARD_TITLE_REVOCATION_ENABLED`, 기본 `false`)로 제어한다. User 소비 그룹은 `user-service-title`, DLT는 기존 User 규칙에 따라 `title.award.events.user-service.dlt`다. 두 이름은 user-service #24에서 정한 기본값이며 `USER_TITLE_AWARD_CONSUMER_GROUP`, `USER_TITLE_AWARD_DEAD_LETTER_TOPIC`으로 바꿀 수 있다. User는 별도 회수 flag 없이 `user.title-award.consumer.enabled`(`USER_TITLE_AWARD_CONSUMER_ENABLED`, 기본 `false`) 하나로 지급과 회수를 함께 켠다(user-service #24·#25·#31). 활성화 순서: 토픽 준비 → user-service 소비자 flag(`USER_TITLE_AWARD_CONSUMER_ENABLED=true`) → reward 생산자 flag(`REWARD_TITLE_REVOCATION_ENABLED=true`). 참고로 common-contracts 1.7.0의 `title.award.revoked.v1.schema.json`에는 `x-consumers` 키가 없고 `common-contracts/docs/events/title.award.revoked.v1.md`에도 소비자 서비스명이 없으며, 소비자 `user-service`는 ai-team `EVENTS.md`에 명시되어 있다. 환경 변수로 이름을 바꾸면 ACL도 같은 이름으로 바꿔야 한다. 이 토픽은 처음으로 [DLT 재처리 도구](../scripts/kafka-dlt-replay.sh)를 갖는다. [ACL 선언](../config/kafka/acls.json)은 모든 토픽을 함께 다루며 토픽별 생산자·소비자·그룹·DLT와 인가 전환 절차는 [Kafka ACL 전체 선언](kafka-acls.md)에 있다. 토픽의 `relay` 값은 Reward 릴레이를 켜기 전에 [런북](title-award-events.md)의 권한·재처리 확인이 필요하다는 뜻이다.

이 목록은 선언 전용이다. 브로커 자동 생성은 현재 Compose 구성에서 꺼져 있다. 토픽을 프로비저닝하는 후속 작업은 환경별 이름, 파티션 수, 복제 계수, 보존 정책과 ACL을 확인한 뒤 별도로 진행한다.

# Kafka Topic·DLT 선언 (T-D)

[선언 목록](../config/kafka/topic-contracts.json)은 서비스 계약 인계와 환경별 설정 확인에 사용한다. 기준은 ai-team `docs/common-platfom/EVENT_CONTRACT_PLAN.md` §1–5, `DECISIONS.md` D-V3-05, `ROADMAP.md` T-D다. GAP-18은 기존 볼륨의 DB 프로비저닝을 다루며 이 목록은 T-D의 Kafka 산출물이다.

## 확인 범위

- `sourceRevisions`는 인프라 작업 기준 커밋과 로컬 서비스 `origin/main` 스냅샷이다. `brokerInventory: unverified`는 환경별 브로커에 실제 생성된 토픽이나 배포 이력을 확인하지 않았다는 뜻이다.
- `producer-implemented`는 발행 코드가 있고, `consumer-implemented`는 소비 코드를 확인했으나 현재 발행자는 확인되지 않았다는 뜻이다. `producer-configured`는 환경 변수로 이름을 받는다. `smoke-only`는 인프라 검증 전용이다. `consumers: []`는 확인한 소스에서 소비자가 식별되지 않았다는 뜻이다.
- Reward의 T-B 구현(`RewardResultEvents.kt`, `RewardOutboxRelay.kt`)이 XP와 레벨을 발행하므로 두 토픽의 상태는 계약 계획 §1의 초기 목록에서 달라졌다. 레벨 발행은 설정된 정책에서 레벨이 상승할 때 발생한다.
- `badge.award.events`의 Notification 소비자가 검사하는 봉투는 E3-04에도 유지한다. 선언의 `<awardId>`는 UUID 자리표시자이며 Kafka key도 같은 값이다.
- `badge.award.events`의 `badge.award.revoked.v1`(D-V41-59, common-contracts 1.7.0, 봉투 1.6.0)은 reward-service #19·#21(`reward.badge.revocation.enabled` / `REWARD_BADGE_REVOCATION_ENABLED`, 기본 `false`)이 발행하고 user-service #31이 소비한다. 지급(`badge.award.granted.v1`)과 같은 토픽, 봉투(`source=/badge-service`, `subject=award/<awardId>`, `dataschema=urn:team-jegl:contracts:badge-service:event:<type>`), Kafka key(`awardId`), User 소비 그룹(`user-service-badge`, `USER_BADGE_AWARD_CONSUMER_GROUP`)과 DLT(`badge.award.events.user-service.dlt`, `USER_BADGE_AWARD_DEAD_LETTER_TOPIC`)를 쓰므로 토픽·DLT·ACL을 따로 만들지 않는다. User는 `USER_BADGE_AWARD_CONSUMER_ENABLED`(기본 `true`)로 지급 소비를, `USER_BADGE_REVOCATION_CONSUMER_ENABLED`(기본 `false`)로 회수 소비를 제어한다. 환경 변수로 그룹이나 DLT 이름을 바꾸면 ACL도 같은 이름으로 바꿔야 한다. notification-service는 `badge.award.revoked.v1`을 처리하지 않고 커밋한다. 활성화 순서: 토픽·ACL 준비 → 모든 user-service 인스턴스 `USER_BADGE_REVOCATION_CONSUMER_ENABLED=true` → reward-service `REWARD_BADGE_REVOCATION_ENABLED=true`.
- `badge.award.events`의 `badge.award.definition-exposure-changed.v1`(D-V41-132, ai-team `777bb6c`, 봉투 1.6.0 형식)은 기존 `badge.award.events` 토픽, `source=/badge-service`, `dataschema=urn:team-jegl:contracts:badge-service:event:<type>`, User 소비 그룹(`user-service-badge`, `USER_BADGE_AWARD_CONSUMER_GROUP`)과 DLT(`badge.award.events.user-service.dlt`, `USER_BADGE_AWARD_DEAD_LETTER_TOPIC`)를 공유하므로 토픽·DLT·ACL을 따로 만들지 않는다. 지급·회수 이벤트(`subject=award/<awardId>`, `partitionkey` 및 Kafka key `<awardId>`)와 달리 정의 ID 기준으로 `subject=badge-definition/<badgeId>`, `partitionkey` 및 Kafka key `<badgeId>`를 사용한다. `notification-service`는 `badge.award.granted.v1` 외 타입을 처리하지 않고 커밋한다.
- 정의 공개 상태 이벤트(`badge.award.definition-exposure-changed.v1`, `title.award.definition-exposure-changed.v1`)는 소비 서비스가 처리 기능을 먼저 배포한 뒤에 발행을 켠다.
- `ai.agent.events`(`plannedTopics`, `draft`)는 ai-agent-service가 봉투 1.6.0으로 발행하며 key는 `agentId`다. 발행은 `AI_AGENT_KAFKA_ENABLED`(기본 `false`)로 켠다. 등록된 소비자가 없어 DLT가 없다. 선언만 하며 MN56·운영 적용은 별도 승인 대상이다(DL-P01).
- `plannedTopics`의 `candidate`는 단계별 계약에서 검토할 후보이며, `draft`는 계약 초안에 이름과 이벤트를 선언한 상태다. `schedule.events`는 이름 규칙의 예외다. `notification.events`는 보류, `reward.point.events`는 미발행 초안의 폐기 제안이다. 내부 발송의 실제 이름은 `NOTIFICATION_DELIVERY_TOPIC`으로 확인하며 `notification.delivery.events` 초안과의 일치 여부는 환경별로 미확인이다.

## Social·Content·Community 계약

Social 관계와 Content 카탈로그는 E1 v0.1.0, Community 공간·멤버십·정책은 Community v0.1.0의 토픽 및 이벤트 목록을 따른다. 다섯 토픽은 모두 `plannedTopics`에 `draft`로 선언한다. D-V41-07에 따라 그룹 기능이 Community로 이관되어 `social.group.events`는 선언 목록에서 제거했다. [E1 v0.1.0](https://github.com/Team-JEGL/ai-team/blob/ffbaafdc644ceb4df91610f3a174ecfa2ef1cb53/contracts/common-platform/e1-v0.1.0/README.md) · [Community v0.1.0](https://github.com/Team-JEGL/ai-team/blob/ffbaafdc644ceb4df91610f3a174ecfa2ef1cb53/contracts/common-platform/community-v0.1.0/README.md)

## 소비자와 DLT

`topics[].consumers[].deadLetter`는 `deadLetters[].id`를 참조한다. User의 `ProfileKafka.kt`는 `user.profile.dead-letter-topic`을 읽으며 README는 `USER_PROFILE_DEAD_LETTER_TOPIC`을 지정한다. Reward의 `RewardKafkaListener.kt`는 코드에 고정된 DLT를 사용한다. Notification의 `DeliveryRecovery.kt`와 `application.yml`은 내부 발송과 웹 소비 실패에 같은 `NOTIFICATION_DLT_TOPIC`을 사용한다. 웹 소비자 그룹에는 `.web`이 붙는다.

D-V3-05의 소비자 그룹별 패턴을 적용하면 User 예시는 `auth.account.events.user-service-profile.dlt`다. Reward의 기존 이름은 이미 패턴과 일치한다. Notification 웹의 경우 각 입력 토픽 뒤에 실제 그룹 이름(`NOTIFICATION_CONSUMER_GROUP` 값에 `.web`을 붙인 값)과 `.dlt`를 붙이는 형태다. 다른 기존 DLT의 이름이나 공유 방식을 바꾸려면 별도 전환 작업에서 실제 설정과 소비자 영향을 확인한다.

Community 입력 토픽에도 D-V3-05의 `<topic>.<consumer-group>.dlt` 패턴을 적용한다. 토픽별 형태는 `community.space.events.<consumer-group>.dlt`, `community.membership.events.<consumer-group>.dlt`, `community.policy.events.<consumer-group>.dlt`다. 실제 소비자 그룹을 정할 때 구체적인 DLT 이름을 선언한다.

`title.award.events`는 지급(`title.award.granted.v1`)과 회수(`title.award.revoked.v1`, D-V41-59, common-contracts 1.6.0·1.7.0, 봉투 1.5.0)를 같은 공유 토픽으로 사용한다. 두 이벤트 모두 `source=/reward-service`, `subject=title-award/<awardId>`, `dataschema=urn:team-jegl:contracts:reward-service:event:<type>`, Kafka key `awardId`를 쓰므로 회수용 토픽·DLT·ACL을 따로 만들지 않는다. Reward의 칭호 회수 발행은 reward-service #21의 `reward.title.revocation.enabled`(`REWARD_TITLE_REVOCATION_ENABLED`, 기본 `false`)로 제어한다. User 소비 그룹은 `user-service-title`, DLT는 기존 User 규칙에 따라 `title.award.events.user-service.dlt`다. 두 이름은 user-service #24에서 정한 기본값이며 `USER_TITLE_AWARD_CONSUMER_GROUP`, `USER_TITLE_AWARD_DEAD_LETTER_TOPIC`으로 바꿀 수 있다. User는 별도 회수 flag 없이 `user.title-award.consumer.enabled`(`USER_TITLE_AWARD_CONSUMER_ENABLED`, 기본 `false`) 하나로 지급과 회수를 함께 켠다(user-service #24·#25·#31). 활성화 순서: 토픽 준비 → user-service 소비자 flag(`USER_TITLE_AWARD_CONSUMER_ENABLED=true`) → reward 생산자 flag(`REWARD_TITLE_REVOCATION_ENABLED=true`). 참고로 common-contracts 1.7.0의 `title.award.revoked.v1.schema.json`에는 `x-consumers` 키가 없고 `common-contracts/docs/events/title.award.revoked.v1.md`에도 소비자 서비스명이 없으며, 소비자 `user-service`는 ai-team `EVENTS.md`에 명시되어 있다. 환경 변수로 이름을 바꾸면 ACL도 같은 이름으로 바꿔야 한다. 이 토픽은 처음으로 [DLT 재처리 도구](../scripts/kafka-dlt-replay.sh)를 갖는다. [ACL 선언](../config/kafka/acls.json)은 모든 토픽을 함께 다루며 토픽별 생산자·소비자·그룹·DLT와 인가 전환 절차는 [Kafka ACL 전체 선언](kafka-acls.md)에 있다. 토픽의 `relay` 값은 Reward 릴레이를 켜기 전에 [런북](title-award-events.md)의 권한·재처리 확인이 필요하다는 뜻이다.

`title.award.events`에는 정의 공개 상태 이벤트 `title.award.definition-exposure-changed.v1`(D-V41-132, ai-team `777bb6c`, 봉투 1.6.0 형식)도 선언한다. 기존 `title.award.events` 토픽, `source=/reward-service`, `dataschema=urn:team-jegl:contracts:reward-service:event:<type>`, User 소비 그룹(`user-service-title`, `USER_TITLE_AWARD_CONSUMER_GROUP`)과 DLT(`title.award.events.user-service.dlt`, `USER_TITLE_AWARD_DEAD_LETTER_TOPIC`)를 공유하므로 토픽·DLT·ACL을 따로 만들지 않는다. 지급·회수 이벤트(`subject=title-award/<awardId>`, `partitionkey` 및 Kafka key `<awardId>`)와 달리 정의 ID 기준으로 `subject=title-definition/<titleId>`, `partitionkey` 및 Kafka key `<titleId>`를 사용한다.

이 목록은 선언 전용이다. 브로커 자동 생성은 현재 Compose 구성에서 꺼져 있다. 토픽을 프로비저닝하는 후속 작업은 환경별 이름, 파티션 수, 복제 계수, 보존 정책과 ACL을 확인한 뒤 별도로 진행한다.

## C2 운영 토픽 준비

### 운영 적용 차단 조건

**현재 운영 적용 금지.** 아래 조건을 모두 충족하고 별도 운영 승인을 받기 전까지 `user.profile.events`의 compact 신규 생성·전환과 Community 운영 소비 활성화를 금지한다. `productionDisabledServices`에 선언한 `community-service`는 운영 비활성이다. 검사에서 선언 누락과 기본 ACL 편입을 거부한다. 이 선언은 서비스 실행을 제어하지 않는다. Community 권한은 격리 검사에만 존재하며 운영 기본 ACL에서 제외한다. 현재 두 소비자는 null을 무시하며 마지막 이벤트로 활성 사용자의 존재를 복원할 수 있다는 사실만으로는 탈퇴 ID의 삭제를 보장할 수 없다.

- 계정 탈퇴 전파 계약에서 삭제 신호의 출처와 키, 순서, 처리 기한을 정한다. 발행자가 삭제 신호를 신뢰성 있게 발행하고 누락을 탐지·복구하며 Community와 Social이 각각 투영을 멱등 삭제해야 한다. 아래 tombstone 방식은 제안이다.
- **삭제 실패 처리도 운영 전제조건이다.** 두 소비자는 삭제가 영속적으로 완료되기 전까지 해당 오프셋을 커밋하지 않는다. 실패한 레코드를 건너뛰거나 같은 파티션의 후속 커밋으로 실패 지점을 넘기지 않는다. 파티션 처리를 중단하고 경보 후 멱등 재시도한다. 사용자 ID·키·원문·개인정보가 포함된 헤더나 예외를 DLT에 적재하지 않는다. 진단에는 개인정보 없는 파티션·오프셋·오류 코드만 사용한다. 격리 환경에서 삭제 실패를 주입해 커밋 위치가 진행하지 않고 DLT에 개인정보가 남지 않으며 복구 후에만 커밋되는지 확인한다.
- 지연·중복 이벤트와 과거 기록 재생 후에도 탈퇴 ID가 다시 등록되지 않는지 검증한다. 삭제 신호가 유실되거나 장기 중단으로 tombstone 보존 기간을 넘긴 경우 기존 DB에 단순 재생하지 않는다. 빈 투영을 재구축하거나 원본과 대조해 재동기화하고 두 서비스의 존재 조회 결과를 검증한 뒤에만 재개한다.
- 기존 토픽·양쪽 투영·outbox의 잔존 데이터를 조사하고 정리 결과를 확인한다. 백업 보존과 복원 후 재정리 절차도 검증한다.

**MN56 격리 검증**은 합성 ID와 전용 임시 브로커·DB·볼륨만 사용한다. [기존 격리 절차](mn56-social-content-e2e.md)를 바탕으로 Community까지 포함해 활성 ID는 남고 탈퇴 ID는 초대·관계 대상 조회에서 사라지는지 위 장애 조건마다 확인한다. 기존 Social 중복 발행 검사나 ACL CI만으로는 이를 검증할 수 없다. 격리 검증 통과만으로 운영 적용을 승인하지 않는다.

### 삭제 지연 점검과 장애 시 중단

- `segment.ms`와 `segment.bytes`가 낮은 발행량에서도 필요한 시간 안에 세그먼트를 닫을 수 있는지 확인한다. `min.compaction.lag.ms`, `max.compaction.lag.ms`, `min.cleanable.dirty.ratio`를 함께 확인하고 cleaner 가동 상태·적체와 실제 삭제 완료 시간을 측정한다. 최대 압축 지연은 정리 대상이 되는 시점에 관한 값이며 물리 삭제 완료 기한을 보장하지 않는다.
- `delete.retention.ms`는 두 그룹 중 더 긴 중단·복구·전체 재생 시간과 여유를 감당해야 한다. `compact` 단독에서는 `retention.ms`로 마지막 ID가 만료되지 않는다. 처리 기한, 허용 중단 시간, 세그먼트·압축·보존 설정과 실측 근거가 미결이면 전환을 중단한다.
- 삭제 발행 실패·소비 누락·기한 초과 또는 장기 중단으로 삭제 반영 여부를 입증하지 못하면 전환과 해당 투영 기반 처리를 차단한다. 공유 토픽이므로 기존 Social의 팔로우·차단 대상 존재 판정과 Community 초대 대상 판정을 모두 점검한다. 오래된 투영으로 요청을 허용하지 않는다. 기존 Social ACL을 제거해도 DB의 ID는 사라지지 않는다.
- 발행 이력과 양쪽 그룹의 파티션별 오프셋·지연을 대조하고 실패한 삭제를 복구한다. tombstone 누락 가능성이 있으면 위 재동기화를 수행한다. 활성 ID 유지, 탈퇴 ID 부재, 지연 이벤트 재생 후 미복원을 양쪽에서 확인하고 별도 승인 후에만 차단을 해제한다.

### 승인 후 생성 및 확인

기존 테스트 스택이 `topics`를 자동 순회하므로 C2 네 토픽은 `plannedTopics`에 유지한다. 여기에 기록한 발행자·소비자는 코드 기준이며 `config`는 운영 목표값이다. `bash scripts/kafka-acl-check.sh --contracts-only`로 브로커 없이 계약과 ACL을 검사한다.

1. 운영 Compose의 `KAFKA_AUTO_CREATE_TOPICS_ENABLE=false`와 대상 브로커의 실효 설정을 확인한다. 승인된 관리 클라이언트 설정 파일 경로와 대상 주소를 사용한다. 각 브로커의 실효 `authorizer.class.name=org.apache.kafka.metadata.authorizer.StandardAuthorizer`, `allow.everyone.if.no.acl.found=false`, 자동 생성 비활성, BROKER SASL_SSL과 CONTROLLER SSL, 승인된 관리자 전용 `super.users` 및 주체 매핑을 확인한다. Community의 우회 권한이나 익명 접근, 설정 미확인 시 중단한다. Compose 검사만으로 외부 마운트와 런타임 설정을 입증할 수 없다. 서비스에는 생성 권한을 주지 않는다.
2. `user.profile.events`, `community.space.events`, `community.membership.events`, `community.policy.events` 각각에 대해 아래 조회를 먼저 수행한다. 파티션 수, 복제 계수, 보존 기간과 Community 세 토픽의 정리 정책은 미결이다. 처리량·순서 보장·복구 범위와 브로커 수를 검토해 확정하기 전에는 생성하지 않는다. 테스트 스택 수치를 운영에 그대로 쓰지 않는다.
3. 목록 조회가 성공하고 토픽이 없을 때만 승인된 값으로 생성한다. 기존 토픽은 덮어쓰지 않는다. 아래 Bash 변수에는 해당 토픽별 승인값만 사용한다. 미결 항목은 기본값으로 대체하지 않는다.

```bash
admin=(--bootstrap-server "${BOOTSTRAP:?}" --command-config "${ADMIN_CONFIG:?}")
kafka-topics.sh "${admin[@]}" --list
# 아래는 누락된 토픽 한 개에 대해서만 실행
args=(
  --config "retention.ms=${RETENTION_MS:?}"
  --config "segment.ms=${SEGMENT_MS:?}"
  --config "segment.bytes=${SEGMENT_BYTES:?}"
  --config "min.compaction.lag.ms=${MIN_COMPACTION_LAG_MS:?}"
  --config "max.compaction.lag.ms=${MAX_COMPACTION_LAG_MS:?}"
  --config "min.cleanable.dirty.ratio=${MIN_CLEANABLE_DIRTY_RATIO:?}"
  --config "delete.retention.ms=${DELETE_RETENTION_MS:?}"
)
case "${TOPIC:?}" in
  user.profile.events) args+=(--config cleanup.policy=compact) ;;
  community.space.events|community.membership.events|community.policy.events) args+=(--config "cleanup.policy=${COMMUNITY_CLEANUP_POLICY:?}") ;;
  *) exit 1 ;;
esac
kafka-topics.sh "${admin[@]}" --create --topic "$TOPIC" \
  --partitions "${PARTITIONS:?}" --replication-factor "${REPLICATION_FACTOR:?}" "${args[@]}"
```

4. 기존·신규 토픽 모두 다음 명령으로 파티션 수, 복제 계수, 리더와 ISR, 실효 `cleanup.policy`, `retention.ms`, `segment.ms`, `segment.bytes`, `min.compaction.lag.ms`, `max.compaction.lag.ms`, `min.cleanable.dirty.ratio`, `delete.retention.ms`를 토픽별 승인값과 대조한다. 압축 관련 항목은 압축 정책에서만 효력이 있다. 프로필은 `compact` 단독이어야 한다. 불일치하면 중단하고 별도 변경 승인을 받는다. 기존 데이터의 키와 외부 소비자도 확인한 뒤 [ACL 검증](kafka-acls.md)을 마친다. 이 절차에는 Community 운영 활성화 단계가 없다.

```bash
kafka-topics.sh "${admin[@]}" --describe --topic "${TOPIC:?}"
kafka-configs.sh "${admin[@]}" --describe --entity-type topics --entity-name "$TOPIC" --all
```

### 프로필 압축과 탈퇴 처리

2026-12-27 결정에 따라 프로필만 압축한다. User `1fa8a97`의 `ProfileOutbox.kt`는 생성·수정 모두 userId 문자열을 partition_key에 저장하고 릴레이가 그대로 Kafka 키로 보낸다. 서비스 main 검색에서 찾은 두 소비자 모두 키와 본문 ID를 대조한다. Community `7436e10`의 `ProfileProjection.kt`와 Social `dc44715`의 `ProfileConsumer.kt`·`KnownUsers.kt`는 created.v1과 updated.v1 어느 쪽으로도 존재를 중복 없이 기록한다. 따라서 마지막 수정만 남아도 현재 투영을 복원할 수 있다. 이력이나 생성 시점에만 필요한 처리, 다른 의미의 이벤트 또는 새 소비자를 추가할 때는 압축 적합성을 재검토한다. 압축은 파티션별이므로 키 직렬화나 파티션 수 변경도 사전 검토한다.

**탈퇴 처리 제안(미확정·미구현)** — 압축만으로 마지막 사용자 ID는 사라지지 않는다. 같은 키에 Kafka null 값인 tombstone을 발행하고 두 소비자가 키로 투영을 삭제하도록 먼저 준비하는 방안을 권장한다. 현재 소비자는 이 삭제를 지원하지 않는다. 지연된 수정의 재발행을 막고 최대 소비 중단·재구축 시간에 맞춰 tombstone 보존과 누락 시 재동기화를 설계한다. 실제 정리는 비동기이며 백업 삭제도 별도다. 대안은 별도 탈퇴 이벤트로 삭제를 추적하는 방법이다. 이것만으로 원래 토픽의 ID는 지워지지 않아 토픽 재구축 등 추가 정리가 필요하다.

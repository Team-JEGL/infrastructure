# 칭호 지급·회수 이벤트 토픽·DLT·권한 (랩 05)

Reward가 발행하는 `title.award.granted.v1`, `title.award.revoked.v1`, `title.award.definition-exposure-changed.v1` 이벤트를 User가 받기 위한 Kafka 구성입니다. 이름은 [토픽 선언](../config/kafka/topic-contracts.json)에, 권한은 [ACL 선언](../config/kafka/acls.json)에 둡니다.

## 이름

| 항목 | 이름 | 근거 |
| --- | --- | --- |
| 토픽 | `title.award.events` | Reward `GrantTitle.kt`, `RevokeTitle.kt`, common-contracts 1.7.0 스키마 및 ai-team `777bb6c`(D-V41-132) 스키마의 `x-topic`. 지급·회수·정의 공개 상태 공유 토픽이며 기존 `badge.award.events`와 같은 `<도메인>.<엔터티>.events` 규칙 |
| 이벤트 타입 | `title.award.granted.v1`, `title.award.revoked.v1`, `title.award.definition-exposure-changed.v1` | CloudEvents `type`. 토픽 이름이 아니다. 모두 `source=/reward-service`, `dataschema=urn:team-jegl:contracts:reward-service:event:<type>`를 쓴다. 지급·회수 이벤트(`title.award.granted.v1`, `title.award.revoked.v1`)는 `subject=title-award/<awardId>`, `partitionkey` 및 Kafka key `awardId`를, 정의 공개 상태 이벤트(`title.award.definition-exposure-changed.v1`)는 `subject=title-definition/<titleId>`, `partitionkey` 및 Kafka key `titleId`를 사용한다 |
| 소비 그룹 | `user-service-title` | User 랩 04(user-service #24·#25·#31)의 `USER_TITLE_AWARD_CONSUMER_GROUP` 기본값. 기존 그룹 `user-service-badge` 등과 같은 규칙 |
| DLT | `title.award.events.user-service.dlt` | User 랩 04의 `USER_TITLE_AWARD_DEAD_LETTER_TOPIC` 기본값. `<topic>.user-service.dlt` 규칙으로 배지·XP·레벨 DLT와 같다 |
| 재처리 그룹 | `ops-dlt-replay` | `scripts/kafka-dlt-replay.sh`가 DLT에서 보낸 위치를 기록한다 |

User의 칭호 소비자는 별도 회수 flag 없이 `user.title-award.consumer.enabled`(`USER_TITLE_AWARD_CONSUMER_ENABLED`, 기본 `false`) 하나로 지급과 회수를 함께 켭니다(user-service #24·#25·#31). `title.award.revoked.v1`(D-V41-59, common-contracts 1.6.0·1.7.0, 봉투 1.5.0)은 지급과 같은 공유 토픽·소비 그룹·DLT·ACL을 쓰므로 별도 토픽이나 ACL을 추가하지 않습니다. Reward의 칭호 회수 생산자 flag(`reward.title.revocation.enabled` / `REWARD_TITLE_REVOCATION_ENABLED`, 기본 `false`, reward-service #21)는 토픽·ACL 준비와 모든 User 인스턴스의 칭호 소비자 활성화 뒤에 켭니다. 활성화 순서: 토픽 준비 → user-service 소비자 flag(`USER_TITLE_AWARD_CONSUMER_ENABLED=true`) → reward 생산자 flag(`REWARD_TITLE_REVOCATION_ENABLED=true`). 그룹이나 DLT 이름을 환경 변수로 바꾸면 `config/kafka/acls.json`과 토픽 선언도 같은 이름으로 바꿔야 합니다. 그렇지 않으면 인가기가 있는 환경에서 소비와 DLT 쓰기가 거부됩니다.

정의 공개 상태 이벤트 `title.award.definition-exposure-changed.v1`(D-V41-132, ai-team `777bb6c`, 봉투 1.6.0 형식)도 기존 `title.award.events` 공유 토픽·소비 그룹(`user-service-title`)·DLT(`title.award.events.user-service.dlt`)·ACL을 쓰므로 별도 토픽이나 ACL을 추가하지 않습니다. 지급·회수 이벤트와 달리 정의 ID 기준으로 `subject=title-definition/<titleId>`, `partitionkey` 및 Kafka key `titleId`를 사용합니다.

토픽과 DLT는 선언에서 읽어 MN56 격리 스택(`scripts/resource-stack.sh`의 `provision_topics`)이 생성합니다. 브로커 자동 생성은 꺼져 있습니다.

## 권한

운영 브로커(`compose.production.yaml`)는 `StandardAuthorizer`와 `allow.everyone.if.no.acl.found=false`를 사용하므로 선언에 없는 접근은 거부됩니다. 아래는 `config/kafka/acls.json` 중 이 토픽에 관한 허용 목록입니다. 쓰기·읽기 권한에는 Describe가 함께 붙습니다. 모든 토픽의 선언, 인가를 켜는 순서와 롤백은 [Kafka ACL 전체 선언](kafka-acls.md)에 있습니다.

| 주체 | `title.award.events` | `title.award.events.user-service.dlt` | 그룹 |
| --- | --- | --- | --- |
| `User:reward-service` | 쓰기 | 거부 | 없음 |
| `User:user-service` | 읽기 (쓰기 거부) | 쓰기 | `user-service-title` 읽기 |
| `User:ops-dlt-replay` | 쓰기 | 읽기 (쓰기 거부) | `ops-dlt-replay` 읽기 |
| 그 밖의 서비스 | 거부 | 거부 | 거부 |

`scripts/kafka-acls.sh`는 선언 전체를 출력·적용·검사·제거합니다. 이 토픽만 따로 적용하지 않습니다. 사용법은 [Kafka ACL 전체 선언](kafka-acls.md#도구)을 따릅니다.

한계는 다음과 같습니다.

- 로컬·개발 구성(`compose.yaml`, `compose.local.yaml`)과 MN56 격리 스택은 PLAINTEXT이고 인가기가 없어 ACL이 적용되지 않습니다. 이 환경의 권한 분리는 서비스 코드의 토픽 이름에만 의존합니다.
- ACL 선언은 모든 토픽을 함께 다루며 운영에는 한 번에 적용합니다. 환경 변수로 이름이 정해지는 토픽·그룹이 있어 적용 전에 그 값을 확인해야 합니다([확인 필요](kafka-acls.md#확인-필요)).
- 주체 이름은 서비스명 그대로 `User:<서비스>`이며 SASL 사용자 이름도 같게 만듭니다. 재처리는 전용 계정 `User:ops-dlt-replay`로만 하고, 그 자격 증명은 사용자가 서버 터미널에서 직접 입력합니다.
- 운영 SASL 자격 증명 발급과 적용은 별도 승인 작업입니다.

## 검증

`scripts/kafka-acl-check.sh`는 `compose.yaml`과 같은 Kafka 이미지로 네트워크 없는 일회용 브로커를 띄웁니다. SASL_PLAINTEXT/PLAIN, `StandardAuthorizer`, `allow.everyone.if.no.acl.found=false`를 쓰고 비밀번호는 실행마다 무작위로 만듭니다. 선언된 ACL 전체를 `scripts/kafka-acls.sh --apply`로 적용한 뒤 모든 토픽의 권한을 확인하고([목록](kafka-acls.md#격리-검증)), 이 토픽에 대해 다음을 확인합니다.

- 쓰기: 토픽에는 Reward와 재처리 계정만 쓰고, 소비자인 User는 `TopicAuthorizationException`으로 거부됩니다. DLT에는 User만 쓰고 재처리 계정은 거부됩니다.
- 읽기: User는 `user-service-title` 그룹으로 읽고, 다른 서비스는 같은 그룹으로 읽지 못합니다.
- 재처리: 아래 절차를 그대로 실행해 DLT 레코드가 같은 키·값으로 원본 토픽에 돌아가는지, 두 번째 실행에서 다시 보내지 않는지, 다른 서비스 주체로는 실패하는지 확인합니다.
- 재처리 실패: 구간을 동시에 실행하기 위해 이 두 확인은 같은 구조의 다른 DLT(`badge.award.events`, `reward.level.events`의 User DLT)로 합니다. 프로듀서가 출력 없이 종료 코드 1로 끝나거나 원본 토픽 쓰기가 거부되면 재처리가 실패하고 레코드가 대기 상태로 남는지, 원인을 없앤 뒤 한 번만 보내지는지 확인합니다. null 값 레코드가 있으면 아무것도 보내지 않는지도 확인합니다.

CI의 `Infrastructure checks / kafka` 작업이 `scripts/smoke.sh` 끝에서 이 검사를 실행합니다. 로컬에서는 Linux Docker 호스트에서 `bash scripts/kafka-acl-check.sh`로 실행합니다.

## DLT 재처리

User의 `DeadLetterPublishingRecoverer`는 실패한 레코드의 키와 값을 DLT에 그대로 씁니다. 원인(코드 결함, 누락된 참조 데이터 등)을 먼저 고친 뒤 재처리합니다. User의 칭호 소비자는 이벤트 ID와 `awardId`로 중복을 무시하므로 같은 레코드가 두 번 들어가도 소유 상태는 한 번만 반영됩니다.

1. 재처리 주체(`ops-dlt-replay`)의 클라이언트 설정을 Kafka 컨테이너의 보호된 경로에 준비합니다. 다른 서비스 주체로는 실행하지 않습니다.
2. 대기 중인 레코드를 확인합니다. 아무것도 보내지 않습니다.

   ```bash
   bash scripts/kafka-dlt-replay.sh --container <kafka 컨테이너> --bootstrap kafka:29092 \
     --command-config <재처리 클라이언트 설정> --dlt title.award.events.user-service.dlt
   ```

   파티션별 오프셋 범위와 키(지급·회수는 `awardId`, 정의 공개 상태는 `titleId`)를 출력합니다. 값(이벤트 본문)은 출력하지 않습니다.
3. 같은 명령에 `--execute`를 붙여 보냅니다. 원본 토픽은 토픽 선언에서 DLT를 가진 소비자의 토픽으로 정해지며 지정할 수 없습니다. 시작 시점의 끝 오프셋까지만 보내고, 모든 레코드가 `acks=all`로 확인된 뒤에만 `ops-dlt-replay` 그룹의 DLT 오프셋을 끝으로 옮깁니다. 키나 값이 null이거나 빈 레코드가 있으면 dry-run과 `--execute` 모두 아무것도 보내지 않고 멈춥니다. null은 실행마다 무작위로 만든 표시 문자열로 출력받아 구분하므로, 값이 글자 `null`인 레코드와 섞이지 않습니다. 레코드를 읽은 소비자가 시간 초과나 신호로 끝났거나, 브로커가 알려 준 파티션과 조회한 오프셋의 파티션이 하나라도 다르거나, 재처리 그룹의 오프셋 조회가 "그룹 없음"이 아닌 오류로 끝나도 아무것도 보내지 않고 멈춥니다.
4. 재처리는 최소 한 번(at-least-once) 전달입니다. 보낸 뒤 오프셋을 옮기기 전에 실패하면 다음 실행에서 같은 레코드를 다시 보냅니다. 오프셋은 모든 파티션을 한 번에 기록하고, 기록 명령이 정상으로 끝나고 출력한 오프셋이 기대한 값과 모두 같을 때만 `REPLAYED`를 표시합니다. 아니면 0이 아닌 코드로 끝나며 다시 보내질 수 있다고 알립니다. 프로듀서의 종료 코드가 0이 아니거나(timeout, `docker exec` 실패 포함) 송신 오류가 기록되면 실패로 끝나고 오프셋은 옮기지 않으므로 원인을 고친 뒤 다시 실행합니다. 일부가 이미 보내졌다면 다시 보내지지만 소비자가 중복을 무시합니다.
5. Kafka UI에서 `user-service-title` 그룹의 지연이 0으로 돌아오고 DLT에 새 레코드가 쌓이지 않는지 확인합니다.

DLT 헤더(예외 클래스, 원래 오프셋)는 원본 토픽으로 옮기지 않습니다. 필요하면 재처리 전에 Kafka UI에서 확인합니다.

## Reward 릴레이를 켜는 순서

Reward의 `title.award.events` 아웃박스 릴레이는 다음이 모두 끝난 뒤에만 켭니다. 토픽 선언의 `relay` 값 `blocked-until-acl-and-replay-verified`가 이 조건을 뜻합니다.

1. 대상 환경에 토픽과 DLT가 생성되어 있습니다.
2. 대상 환경에서 위 권한 표가 적용되고 허용·거부가 확인되었습니다. 인가기가 없는 환경이면 그 사실과 한계를 기록하고 승인을 받습니다.
3. 대상 환경에서 DLT 재처리 절차를 실행해 원본 토픽으로 돌아가는 것을 확인했습니다.
4. User의 칭호 지급·회수 소비자(user-service #24·#25·#31)가 모든 인스턴스에 배포되고 `USER_TITLE_AWARD_CONSUMER_ENABLED=true`로 켜져 있으며, 그룹과 DLT 이름이 위 표와 같습니다. Reward의 칭호 회수 생산자 flag(`reward.title.revocation.enabled` / `REWARD_TITLE_REVOCATION_ENABLED`, 기본 `false`, reward-service #21)도 이 조건을 충족한 뒤 켭니다.

저장소의 격리 검증(`scripts/kafka-acl-check.sh`)은 1–3의 절차가 맞다는 근거일 뿐이며 환경별 확인을 대신하지 않습니다. MN56과 운영 적용은 사용자 승인 후 별도 작업으로 합니다.

# Kafka ACL 전체 선언과 인가 전환

운영 브로커에 인가를 켤 때 모든 토픽의 ACL을 한 번에 넣기 위한 선언과 절차입니다. 일부 토픽에만 ACL을 넣고 인가를 켜면 나머지 토픽의 생산·소비가 모두 끊기므로, 선언은 항상 통째로 적용·검사·제거합니다.

- 선언: [config/kafka/acls.json](../config/kafka/acls.json)
- 적용·제거·검사 도구: [scripts/kafka-acls.sh](../scripts/kafka-acls.sh)
- 격리 검증: [scripts/kafka-acl-check.sh](../scripts/kafka-acl-check.sh)
- DLT 재처리: [scripts/kafka-dlt-replay.sh](../scripts/kafka-dlt-replay.sh), 절차는 [칭호 지급·회수 이벤트 런북](title-award-events.md#dlt-재처리)

이 문서와 선언은 저장소 변경만 다룹니다. MN56이나 운영 Kafka에 적용하는 일은 권한 변경이므로 사용자 승인을 받은 뒤 별도 작업으로 합니다.

## 토픽별 생산자·소비자·그룹·DLT

**Community 네 행은 격리 검사 전용입니다.** 기본 선언에는 Community 주체·발행·소비·그룹 권한이 없습니다. 기본 적용은 기존 Social의 프로필 읽기와 그룹 권한을 유지합니다. 기존 Community 권한이 있다면 적용만으로 사라지지 않습니다. 기본 검증에서 `EXTRA`로 탐지하면 전환을 중단하고 권한 출처와 영향을 조사합니다. 승인 없이 제거하거나 예외 처리하지 않습니다. C2 코드 기준은 `topic-contracts.json`의 Community `7436e10`, Social `dc44715`입니다.

[토픽 선언](../config/kafka/topic-contracts.json)과 각 서비스 저장소 `origin/main`의 코드·설정을 읽어 정리했습니다. 기준 커밋은 `acls.json`의 `sourceRevisions`입니다(auth `559dbc1`, challenge `4b76fab`, reward `754bdcc`, user `1fa8a97`, notification `06be1fb`, social `2fc0ca4`, content `0b0a344`, ai-agent `f4c8b81`, activity `a93e5b8`). 근거를 찾지 못한 칸은 "확인 필요"로 둡니다.

| 토픽 | 생산자 | 소비자 | 소비 그룹 | DLT | 근거 |
| --- | --- | --- | --- | --- | --- |
| `auth.account.events` | auth-service | user-service | `user-service-profile` | `USER_PROFILE_DEAD_LETTER_TOPIC` 값 (운영 값 확인 필요) | auth `ActivationOutbox.kt`; user `ActivationConsumer.kt`, `ProfileKafka.kt` |
| `challenge.participation.events` | challenge-service | reward-service | `reward-service` | `challenge.participation.events.reward-service.dlt` | challenge `CompletionRelay.kt`; reward `RewardKafkaListener.kt` |
| | | notification-service | `NOTIFICATION_CONSUMER_GROUP` 값 + `.web` (운영 값 확인 필요) | `NOTIFICATION_DLT_TOPIC` 값 (운영 값 확인 필요) | notification `WebNotificationEvents.kt`, `DeliveryRecovery.kt` |
| `reward.level.events` | reward-service | notification-service | `NOTIFICATION_CONSUMER_GROUP` 값 + `.web` | `NOTIFICATION_DLT_TOPIC` 값 | reward README·스키마 `x-topic`; notification `WebNotificationEvents.kt` |
| | | user-service | `user-service-growth` | `reward.level.events.user-service.dlt` | user `RewardGrowth.kt`, `ProfileKafka.kt` |
| `reward.experience.events` | reward-service | user-service | `user-service-growth` | `reward.experience.events.user-service.dlt` | reward README·스키마 `x-topic`; user `RewardGrowth.kt` |
| `badge.award.events` | reward-service | notification-service | `NOTIFICATION_CONSUMER_GROUP` 값 + `.web` | `NOTIFICATION_DLT_TOPIC` 값 | reward `GrantBadge.kt`, `RevokeBadge.kt`; notification `WebNotificationEvents.kt` |
| | | user-service | `user-service-badge` | `badge.award.events.user-service.dlt` | user `BadgeOwnership.kt`, `ProfileKafka.kt`, `application.yml` |
| `title.award.events` | reward-service | user-service | `user-service-title` | `title.award.events.user-service.dlt` | reward `GrantTitle.kt`, `RevokeTitle.kt`; user `TitleOwnership.kt`, `ProfileKafka.kt`, `application.yml` |
| `NOTIFICATION_DELIVERY_TOPIC` 값 (운영 값 확인 필요) | notification-service | notification-service | `NOTIFICATION_CONSUMER_GROUP` 값 | `NOTIFICATION_DLT_TOPIC` 값 | notification `EmailOutbox.kt`, `EmailEventListener.kt`, `application.yml` |
| `user.profile.events` | user-service | social-service | `social-service-profile` | 없음 (DLT 발행 코드 없음) | user `ProfileOutbox.kt`; social `ProfileConsumer.kt` |
| `user.profile.events` | user-service | community-service | `community-profile-v1` | 없음 | 격리 전용 · Community `ProfileProjection.kt` |
| `community.space.events` | community-service | 없음 | — | 없음 | 격리 전용 · `CommunityEvents.kt` |
| `community.membership.events` | community-service | 없음 | — | 없음 | 격리 전용 · `CommunityEvents.kt` |
| `community.policy.events` | community-service | 없음 | — | 없음 | 격리 전용 · `CommunityEvents.kt` |
| `social.relationship.events` | social-service | 확인 필요 (확인한 저장소에 소비자 없음) | 확인 필요 | 확인 필요 | social `RelationshipOutboxRelay.kt` |
| `content.catalog.events` | content-service | activity-service | `activity-content-reference` | 없음 (DLT 발행 코드 없음) | content `ContentEvents.kt`(`topicOf`), `OutboxAdapters.kt`; activity `ReferenceConsumers.kt` |
| `content.preference.events` | content-service | 확인 필요 (확인한 저장소에 소비자 없음) | 확인 필요 | 확인 필요 | content `ContentEvents.kt`(`topicOf`), `OutboxAdapters.kt` |
| `ai.agent.events` | ai-agent-service | 없음 (등록된 소비자 없음) | — | — | ai-agent `AgentEvents.kt`(`AGENT_TOPIC`), `AgentOutboxRelay.kt` |
| `activity.record.events` | activity-service | 없음 (등록된 소비자 없음) | — | — | activity `RecordEvents.kt`(`RECORD_TOPIC`), `RecordRelay.kt` |

[C2 운영 토픽 준비](topic-contracts.md#c2-운영-토픽-준비)를 먼저 확인합니다.

`user.profile.events`, `social.relationship.events`, `content.*` 세 토픽은 토픽 선언에서 아직 `plannedTopics`(`draft`)이지만, 발행 코드가 기본으로 켜져 있어 ACL에 넣었습니다. 인가를 켠 뒤 ACL이 없으면 발행이 거부되기 때문입니다.

ACL에 넣지 않은 토픽은 다음과 같습니다.

- `phase01.smoke.events`: `scripts/smoke.sh`가 인가기 없는 로컬 브로커에서만 씁니다.

`ai.agent.events`는 DL-P01에서 토픽 선언(`plannedTopics`, `draft`)과 ACL(생산자 `User:ai-agent-service`의 Write·Describe)을 함께 추가했습니다. ai-agent-service의 발행은 아직 기본으로 꺼져 있습니다(`AI_AGENT_KAFKA_ENABLED=false`). 봉투는 platform-common CloudEvent 봉투 1.6.0(common-contracts 1.7.0)이 `/ai-agent-service`와 `ai.*`를 허용합니다. 소비자가 없으므로 소비 그룹·DLT·재처리 대상은 없으며, 소비자가 생기면 그 서비스 PR에서 소비자·DLT ACL과 재처리 대상을 같이 추가합니다. MN56·운영 브로커에 토픽을 만들고 ACL을 적용하는 일은 별도 사용자 승인 뒤에 합니다.

activity-service의 권한은 `content.catalog.events` Read, 그룹 `activity-content-reference` Read, `activity.record.events` Write와 두 토픽의 Describe가 전부입니다. Describe는 [권한 규칙](#권한-규칙)이 생산자와 소비자 모두에게 함께 펼치는 권한입니다. Kafka에서는 Read나 Write를 허용하면 같은 리소스의 Describe도 허용되므로 실제 접근 범위는 넓어지지 않습니다. 그룹은 `application.yml`의 `group-id`가 아니라 리스너 ID입니다. DLT, 토픽 생성, 클러스터 권한은 없습니다. 감상 기록은 ggyaal.com 첫 공개 범위가 아니므로 첫 공개용 ACL에는 넣지 않습니다. 토픽 생성과 ACL 적용은 별도 사용자 승인 뒤에 합니다.

`badge.award.events`의 배지 회수 이벤트 `badge.award.revoked.v1`(D-V41-59, common-contracts 1.7.0)과 `title.award.events`의 칭호 회수 이벤트 `title.award.revoked.v1`(D-V41-59, common-contracts 1.6.0·1.7.0)은 각각 지급과 같은 공유 토픽·키(`awardId`)·생산자(`User:reward-service`)·소비자(`User:user-service`)·기존 소비 그룹(`user-service-badge`, `user-service-title`)·DLT·재처리 대상을 사용합니다. 따라서 회수 이벤트 선언에 따른 새 ACL 추가는 없습니다. 정의 공개 상태 이벤트 `badge.award.definition-exposure-changed.v1`과 `title.award.definition-exposure-changed.v1`(D-V41-132)도 각각 같은 공유 토픽과 ACL을 사용하며, 키는 정의 ID(`<badgeId>`, `<titleId>`)입니다. `USER_BADGE_AWARD_CONSUMER_GROUP`, `USER_BADGE_AWARD_DEAD_LETTER_TOPIC`, `USER_TITLE_AWARD_CONSUMER_GROUP`, `USER_TITLE_AWARD_DEAD_LETTER_TOPIC`으로 기본 이름을 바꾸면 `acls.json`도 같은 이름으로 바꿔야 합니다. MN56·운영 브로커 적용은 별도 사용자 승인 뒤에 합니다.

## 권한 규칙

`scripts/kafka-acls.sh`가 `acls.json`의 토픽 목록을 아래 규칙으로 펼칩니다. 모든 ACL은 literal ALLOW이고 와일드카드나 prefix 패턴은 쓰지 않습니다. 주체 이름은 서비스명 그대로 `User:<서비스>`입니다.

| 역할 | 리소스 | 권한 |
| --- | --- | --- |
| 생산자 | 자기 토픽 | Write, Describe |
| 소비자 | 자기 토픽 | Read, Describe |
| 소비자 | 자기 소비 그룹 | Read |
| DLT를 쓰는 소비자 | 자기 DLT | Write, Describe |
| `User:ops-dlt-replay` | 재처리 대상 DLT | Read |
| `User:ops-dlt-replay` | 그 DLT의 원본 토픽 | Write |
| `User:ops-dlt-replay` | 그룹 `ops-dlt-replay` | Read (재처리한 DLT 오프셋을 기록) |

`ops-dlt-replay`는 서비스 계정을 재사용하지 않는 재처리 전용 계정입니다. 선언 도구는 이 주체가 생산자나 소비자로 쓰이면 거부합니다. 재처리 대상 DLT는 원본 토픽이 하나이고 원래 레코드(키와 값)를 그대로 담는 다섯 개입니다.

- `challenge.participation.events.reward-service.dlt`
- `reward.level.events.user-service.dlt`
- `reward.experience.events.user-service.dlt`
- `badge.award.events.user-service.dlt`
- `title.award.events.user-service.dlt`

다음 DLT는 재처리 대상이 아닙니다.

- `NOTIFICATION_DLT_TOPIC`: 여러 토픽이 함께 쓰고, 값이 원래 레코드가 아니라 위치 정보(토픽·파티션·오프셋)입니다.
- `USER_PROFILE_DEAD_LETTER_TOPIC`: 이름이 환경 변수라 토픽 선언에 이름이 없고, 재처리 도구는 이름이 선언된 DLT만 받습니다. 운영 이름을 정해 선언에 넣으면 재처리 대상에 추가할 수 있습니다.

원본 토픽을 여러 그룹이 읽으면 재처리한 레코드가 모든 그룹에 다시 전달됩니다. `challenge.participation.events`, `reward.level.events`, `badge.award.events`가 그렇습니다. 확인한 코드에서는 Notification(`WebNotificationStore`의 `ON CONFLICT (event_id)`), Reward(`reward_inbox`), User(`profile_*_inbox`)가 이벤트 ID로 중복을 무시합니다.

### 환경별 이름

다음 이름은 환경 변수로 정해지므로 `acls.json`에 `{"env": "<변수>"}`로 선언했습니다. `kafka-acls.sh`는 실행할 때 같은 이름의 환경 변수를 읽고, 하나라도 비어 있으면 `--apply`, `--remove`, `--verify`, `--plan`을 거부합니다. 선언이 부분적으로 적용되는 것을 막기 위해서입니다.

| 변수 | 쓰는 곳 |
| --- | --- |
| `NOTIFICATION_DELIVERY_TOPIC` | Notification 내부 발송 토픽 |
| `NOTIFICATION_DLT_TOPIC` | Notification DLT |
| `NOTIFICATION_CONSUMER_GROUP` | Notification 발송 소비 그룹, 웹 소비 그룹은 값 + `.web` |
| `USER_PROFILE_DEAD_LETTER_TOPIC` | User 프로필 소비자의 DLT |

각 서비스에 설정한 값과 같은 값을 써야 합니다. 서비스의 그룹이나 DLT 이름을 바꾸면 `acls.json`(literal 이름)이나 위 변수 값도 함께 바꿉니다.

## 도구

```bash
bash scripts/kafka-acls.sh            # 적용할 ACL을 한 줄에 하나씩 출력 (비어 있는 변수는 <VAR>로 표시)
bash scripts/kafka-acls.sh --plan     # 이름을 풀어 쓴 ACL·소비자·재처리 목록 (TSV)

# 기본 선언은 Community 권한을 부여하지 않습니다.
# 아래 셋은 관리자 클라이언트 설정으로 Kafka 컨테이너 안에서 실행합니다.
opts=(--container <kafka 컨테이너> --bootstrap kafka:29092 --command-config /etc/kafka/secrets/<관리자 클라이언트 설정>)
bash scripts/kafka-acls.sh --apply "${opts[@]}"    # 선언한 ACL 전부 추가 (이미 있으면 그대로)
bash scripts/kafka-acls.sh --verify "${opts[@]}"   # 브로커 ACL과 선언 비교
bash scripts/kafka-acls.sh --remove "${opts[@]}"   # 선언한 ACL 전부 제거 (롤백)
```

`--verify`는 선언에 있는데 브로커에 없는 ACL을 `MISSING`, 브로커에 있는데 선언에 없는 ACL을 `EXTRA`로 출력하고, 하나라도 있으면 실패합니다. 둘 다 없으면 `VERIFIED`를 출력합니다.

## 인가를 켜는 순서

아래 절차는 기본 선언에만 적용됩니다. [C2 운영 적용 차단 조건](topic-contracts.md#운영-적용-차단-조건)을 준수합니다. 이 절차로 Community를 활성화할 수 없습니다. 인가기가 없거나 미등록 리소스를 기본 허용하는 전환 구간에도 Community를 기동하지 않습니다.

승인 후 순서는 **ACL 적용 → 검사 → 인가 켜기**입니다.

KRaft 브로커는 인가기(`authorizer.class.name`)가 설정되어 있어야 ACL을 저장합니다. 그래서 "ACL 먼저"는 인가기를 열린 상태(`allow.everyone.if.no.acl.found=true`)로 둔 채 ACL을 넣는다는 뜻입니다. 열린 상태에서도 ACL이 하나라도 생긴 리소스는 바로 ACL대로 제한됩니다. 그러므로 3단계는 일부만 나눠서 넣지 않고 `--apply` 한 번으로 전체를 넣습니다.

1. **준비**
   - 위 환경별 이름 네 개의 운영 값을 확인해 셸 환경 변수로 설정합니다.
   - 각 서비스가 서비스명과 같은 SASL 사용자로 접속하도록 자격 증명을 준비합니다. 재처리 계정 `ops-dlt-replay`도 준비합니다(아래 자격 증명 참고).
   - `bash scripts/kafka-acls.sh --plan`이 성공하고 출력이 기대와 같은지 확인합니다.
2. **인가기를 열린 상태로 켜기**: 브로커가 인가기 없이 돌고 있다면 `StandardAuthorizer`와 `allow.everyone.if.no.acl.found=true`, `super.users`를 설정해 재시작합니다. `super.users`에는 관리자 주체뿐 아니라 브로커 간 통신과 컨트롤러가 쓰는 주체도 넣습니다. 빠지면 ACL이 생긴 뒤 복제·메타데이터 요청이 거부될 수 있습니다. `compose.production.yaml`은 최종 상태(`false`)를 선언하므로, 이 단계의 `true`는 서버에만 두는 임시 덮어쓰기로 설정합니다. 이미 `false`로 돌고 있다면 이 단계와 5단계는 필요 없고, 3단계 ACL 적용이 곧 복구입니다. 이 경우에도 4단계 검사는 반드시 합니다.
3. **ACL 적용**: `bash scripts/kafka-acls.sh --apply "${opts[@]}"`
4. **검사**
   - `bash scripts/kafka-acls.sh --verify "${opts[@]}"`가 `VERIFIED`를 출력합니다.
   - 서비스 로그에 `TopicAuthorizationException`, `GroupAuthorizationException`이 없고, 각 소비 그룹 지연이 정상입니다.
   - `ops-dlt-replay`로 재처리 대상 DLT 하나에 dry run을 실행해 목록이 나오는지 확인합니다(아무것도 보내지 않습니다).
5. **인가 켜기**: 임시 덮어쓰기를 지워 `allow.everyone.if.no.acl.found=false`(`compose.production.yaml`의 값)로 재시작합니다.
6. **다시 검사**: 4단계를 반복합니다. 이제 선언에 없는 접근은 모두 거부됩니다.

## 롤백

- **5단계 이후 접근이 막혔을 때**: `allow.everyone.if.no.acl.found=true`로 되돌려 재시작합니다. ACL이 없는 리소스는 다시 열립니다. ACL이 있는 리소스는 계속 ACL대로 동작하므로 빠진 권한은 선언에 추가하고 `--apply`로 넣습니다(추가만 하므로 기존 ACL은 그대로입니다).
- **선언 전체를 되돌릴 때**: 먼저 위처럼 `true`로 되돌린 뒤 `bash scripts/kafka-acls.sh --remove "${opts[@]}"`를 실행합니다. 선언한 ACL만 지우고 다른 ACL은 남깁니다. 순서를 바꿔 `false` 상태에서 지우면 모든 접근이 거부됩니다.
- **인가기 자체를 끌 때**: `authorizer.class.name`을 지우고 재시작합니다. 인증된 모든 접근이 허용되고, 저장된 ACL은 다시 켤 때까지 쓰이지 않습니다.

각 롤백 뒤에도 `--verify`로 브로커 상태를 확인합니다. 제거 뒤에는 선언 전체가 `MISSING`으로 나오는 것이 정상입니다.

## ops-dlt-replay 자격 증명

`ops-dlt-replay` 계정의 비밀번호나 자격 증명은 **사용자가 서버 터미널에서 직접 입력합니다.** 에이전트나 자동화는 만들거나 다루지 않습니다.

- 비밀번호는 저장소, PR, 이슈, 채팅, 로그에 남기지 않습니다. 명령 인자로도 넘기지 않습니다(프로세스 목록과 셸 기록에 남습니다). 화면에 표시되지 않는 입력(`read -rs` 등)을 씁니다.
- 클라이언트 설정 파일은 Kafka 컨테이너에 읽기 전용으로 마운트되는 보호된 비밀 디렉터리(`KAFKA_SECRET_DIR` → `/etc/kafka/secrets`)에 권한 `600`으로 둡니다. 재처리 명령에는 그 경로만 `--command-config`로 넘깁니다.
- 브로커에 사용자를 등록하는 방법은 운영 SASL 메커니즘에 따라 다르며, 이것도 사용자가 서버에서 직접 합니다.
- 서비스 계정 자격 증명으로 재처리하지 않습니다. 격리 검증에서도 다른 서비스 주체로 재처리하면 실패하는 것을 확인합니다.

## 격리 검증

`bash scripts/kafka-acl-check.sh`(CI의 `Infrastructure checks / kafka`가 `scripts/smoke.sh` 끝에서 실행)는 네트워크 없는 일회용 SASL 브로커를 `allow.everyone.if.no.acl.found=false`로 띄우고 비밀번호를 실행마다 무작위로 만듭니다. 환경별 이름에는 검사 전용 값(`acl-check.*`)을 씁니다.

- 계약의 `productionDisabledServices`에서 Community 비활성을 확인하고 기본 프로필 권한을 User의 Write·Describe와 Social의 Read·Describe 및 그룹 Read로 한정합니다. 외부 ACL·계약 파일 경로를 초기화하고 로컬 Docker 소켓만 씁니다. 운영 Compose 선언은 오프라인으로 검사합니다. 격리 브로커에서 인가 클래스, 자동 생성 비활성, PLAIN 설정을 조회하고 ACL 적용 전 Community의 프로필 읽기 거부를 확인합니다. 운영 브로커의 실효 설정은 [승인 후 별도 확인](topic-contracts.md#승인-후-생성-및-확인)합니다.
- 모의 Docker로 기본 적용에서 Community가 제외되고 Social 읽기가 유지되는지 확인합니다. 검사 임시 디렉터리에서만 Community 권한 9개를 합칩니다. 격리 브로커에서 합친 선언은 검증에 통과하고 기본 선언으로 검증하면 누락 없이 9개 모두 `EXTRA`로 실패해야 합니다.
- 선언 대조: 토픽 선언의 모든 생산자·소비자·그룹·DLT에 ACL이 있고, ACL의 모든 토픽이 토픽 선언에 있으며, 재처리 DLT의 원본 토픽이 양쪽에서 같은지 확인합니다.
- `--apply` 뒤 `--verify`가 `VERIFIED`인지 확인합니다.
- 쓰기: 토픽마다 쓰기 권한이 있는 모든 주체의 쓰기가 성공하고, 권한 없는 주체(가능하면 그 토픽의 소비자)는 `TopicAuthorizationException`으로 거부되며, 토픽마다 허용된 쓰기 수만큼만 레코드가 쌓였는지 확인합니다.
- 읽기: 소비자마다 자기 그룹으로 읽히고, 다른 주체는 같은 그룹으로 읽지 못하며, 소비자도 선언에 없는 그룹으로는 읽지 못하는지 확인합니다.
- activity-service: 선언된 권한이 위 다섯 ACL과 정확히 같은지 비교합니다. 허용된 쓰기·읽기와 함께 다른 토픽 쓰기, 다른 서비스 그룹 읽기, 다른 서비스의 `activity.record.events` 쓰기가 거부되는지 확인합니다. 토픽이 겹치지 않는 세 DLT 재처리 검사와 동시에 실행하고, 모두 끝난 뒤 롤백을 검사합니다. 각 구간은 클라이언트를 하나씩만 띄우므로 합쳐도 병렬도 4를 넘지 않습니다.
- 판정: 클라이언트가 바깥 `timeout`(124)이나 신호(128 이상)로 끝나면 출력에 거부 메시지나 레코드가 있어도 실패입니다. 작업 목록마다 예정된 수와 끝난 수를 출력하고, 다르면 실패합니다. 쓰기·읽기·dry run은 권한 선언에서 따로 구한 사용자·토픽·그룹·허용 여부 조합과 실행 결과의 조합이 같아야 하며, 빠진 항목은 `NOT RUN`으로 표시합니다. 이 판정과 여러 파티션의 재처리, 재처리의 중단 조건은 `bash scripts/kafka-acl-check-test.sh`가 브로커 없이 시험합니다.
- 재처리: 다섯 DLT 모두 `ops-dlt-replay`로 dry run이 되는지, 여러 파티션에 남은 레코드를 한 번에 모두 보내는지, `title.award.events` DLT로 실제 재처리와 중복 방지가, `badge.award.events`와 `reward.level.events`의 User DLT로 송신 실패와 null 값 처리가 맞는지 확인합니다.
- 롤백: 선언에 없는 ACL이 있으면 `--verify`가 실패하고, `--remove`가 선언한 ACL만 지우며 그 뒤 쓰기가 거부되는지 확인합니다.

격리 검증은 절차가 맞다는 근거일 뿐이며, 운영 브로커의 실제 상태 확인을 대신하지 않습니다.

## 확인 필요

- 환경별 이름 네 개(`NOTIFICATION_DELIVERY_TOPIC`, `NOTIFICATION_DLT_TOPIC`, `NOTIFICATION_CONSUMER_GROUP`, `USER_PROFILE_DEAD_LETTER_TOPIC`)의 운영 값. 저장소에는 MN56 격리 스택용 값만 있습니다.
- 운영 브로커가 지금 인가기를 켠 상태인지. `compose.production.yaml`은 `false`를 선언하지만 배포 상태는 확인하지 않았습니다(토픽 선언의 `brokerInventory: unverified`).
- 운영 SASL 메커니즘, 사용자 등록 방식, `super.users`, 헬스체크(`health.properties`)와 Kafka UI 같은 운영 도구가 쓰는 주체. 저장소에 선언이 없습니다. 관리자가 아닌 주체를 쓰는 도구가 있으면 ACL을 추가해야 합니다.
- `social.relationship.events`, `content.preference.events`의 소비자. 확인한 서비스 저장소에는 소비자가 없습니다. 소비자가 생기면 그룹·DLT와 함께 ACL을 추가합니다.
- `ai.agent.events`를 켤 시점과 그때의 토픽 선언·ACL.
- `USER_PROFILE_DEAD_LETTER_TOPIC`을 재처리 대상으로 넣을지(운영 이름 확정 필요).

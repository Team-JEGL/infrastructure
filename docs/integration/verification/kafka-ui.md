# Kafka UI 읽기 검증

격리된 MN56 테스트 스택의 승인된 내부 오리진에서 `/integration/kafka-ui/`를 엽니다. 로그인 또는 터널 등 실제 접근 방식은 환경 태스크가 제공한 값을 사용합니다. 설치된 UI의 클러스터 이름이 격리 테스트 프로젝트와 일치하는지 먼저 확인합니다. 토픽과 DLT의 기대값은 [선언 파일](../../../config/kafka/topic-contracts.json)과 해당 스택의 환경 변수에서 읽습니다. 토픽 자동 생성이 꺼져 있으므로 환경에서 필요한 토픽을 선생성해야 합니다.

| 확인 | UI 절차 | 통과 기준 |
| --- | --- | --- |
| 토픽 | **Topics**에서 `auth.account.events`, `challenge.participation.events`, `reward.experience.events` 등 이번 테스트에서 사용하는 토픽을 검색합니다. Notification 전달 토픽은 실제 `NOTIFICATION_DELIVERY_TOPIC` 값을 검색합니다. | 대상 토픽의 상세 화면에서 파티션과 오프셋을 볼 수 있습니다. 누락된 필수 토픽은 환경 구성 실패로 기록합니다. |
| 메시지 | 합성 픽스처로 챌린지 완료를 실행합니다. **Topics → challenge.participation.events → Messages**에서 테스트 시각 또는 해당 파티션·오프셋 주변만 조회합니다. 같은 방법으로 `reward.experience.events`를 확인합니다. | 합성 실행과 연결되는 `challenge.participation.completed.v1` 및 픽스처가 경험치를 지급하도록 설정된 경우 `reward.experience.granted.v1`을 볼 수 있습니다. 가입·메일 인증을 실행한 경우 `auth.account.events`의 `auth.account.activated.v1`도 확인합니다. |
| Consumer Group | **Consumers**의 `reward-service`(`challenge.participation.events`), `user-service-profile`(`auth.account.events`), `user-service-growth`(`reward.experience.events`, `reward.level.events`), `<NOTIFICATION_CONSUMER_GROUP>.web`(`challenge.participation.events`, `reward.level.events`, `badge.award.events`)을 열고 관련 토픽 탭에서 파티션별 committed offset, end offset, lag를 확인합니다. Notification 전달 그룹은 접미사 없는 설정값을 확인합니다. | 해당 그룹이 기대 토픽을 소비하며, 합성 이벤트 발행 전후 오프셋이 진행하고 허용 시간 안에 해당 이벤트를 지나갑니다. 유휴 상태나 지연의 판정에는 그룹 상태와 파티션 오프셋을 함께 사용합니다. |
| DLT 목록과 읽기 | **Topics**에서 `challenge.participation.events.reward-service.dlt`, `reward.experience.events.user-service.dlt`, `reward.level.events.user-service.dlt`, `USER_PROFILE_DEAD_LETTER_TOPIC`과 `NOTIFICATION_DLT_TOPIC`의 실제 값으로 검색합니다. 각 대상의 **Messages**를 열고 조회를 실행합니다. | 대상 DLT의 목록·상세·메시지 조회가 동작합니다. 빈 결과는 조회 성공으로, 대상 토픽 없음 또는 조회 오류는 실패로 기록합니다. |
| DLT 기록 확인 | 격리 QA 실행이 만든 합성 실패 픽스처의 파티션과 오프셋 범위를 E2E 담당자로부터 받아 해당 DLT에서 조회합니다. | 기대 DLT의 합성 레코드를 읽을 수 있습니다. Notification DLT는 전달 포인터 형식일 수 있습니다. 실패 픽스처가 없으면 이 항목은 미실행으로 기록합니다. |

한 번의 성공으로 토픽·메시지·Consumer Group·DLT를 모두 통과 처리하지 말고 각 행을 판정합니다. 레벨 상승·배지 지급 토픽은 해당 시나리오가 실행되었을 때 추가로 조회합니다. Kafka UI에서 메시지 발행·재처리·삭제, 오프셋 재설정, 토픽 설정 변경을 실행하지 않습니다. 읽기 전용 클러스터가 UI에 표시되며 쓰기 제어를 사용할 수 없는 상태인지 화면으로 확인합니다.

기록에는 테스트 스택 식별자, 환경·서비스 리비전, 시각, 토픽명, 그룹명, 파티션, 관련 오프셋·lag, 확인한 이벤트 유형과 판정만 남깁니다. 레코드의 키·값·헤더 원문, 사용자 정보, 인증 헤더·쿠키·토큰은 증적에서 제외합니다.

## 2026-12-08 MN56 읽기 전용 확인 결과

루프백 프록시 `http://127.0.0.1:18086/integration/kafka-ui/`의 Kafka UI API로 GET 조회만 실행했습니다.

| 확인 | 결과 |
| --- | --- |
| 클러스터 | `mn56-integration` ONLINE, 브로커 1개, `readOnly=true` |
| 토픽 | 위 계약 토픽과 DLT 5종(`challenge.participation.events.reward-service.dlt`, `reward.experience.events.user-service.dlt`, `reward.level.events.user-service.dlt`, 사용자·알림 DLT 설정값) 조회 가능, 각 3 파티션 |
| Consumer Group | `reward-service`, `user-service-profile`, `user-service-growth`, 알림 전달 그룹과 `.web` 그룹 모두 STABLE, lag 0 |
| 메시지·DLT 읽기 | 메시지 조회 API가 응답하며 스모크 토픽의 레코드를 소비했습니다. 확인 시점에 계약 토픽과 DLT에는 레코드가 없어 이벤트 내용과 DLT 기록은 E2E 실행 후 확인 대상입니다. |

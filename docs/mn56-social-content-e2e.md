# MN56 Social·Content E2E

이 문서는 매니저가 실행을 지시한 뒤 사용할 절차입니다. 이번 변경의 검증 범위는 Compose 설정과 스크립트 정적 검사입니다.

## 실행 조건

- `scripts/mn56-social-content-revisions.tsv`에 고정한 서비스 리비전으로 실행합니다. Auth #18, Web BFF #5, Social #3, Content #7의 병합 커밋이 반영되어 있습니다.
- MN56의 승인된 로컬 Docker Unix 소켓과 준비된 빌드 환경을 사용합니다. 새 JAR 출력 경로와 아직 존재하지 않는 전용 `STATE`를 사용합니다. 기존 개발·운영 스택의 state와 볼륨은 공유하지 않습니다.
- [MN56 Test Guard와 Janitor](mn56-test-guard.md)를 적용합니다. 기존 테스트 세트가 종료된 뒤 한 세트만 실행합니다. 테스트 전용 JAR·DB 설정·OAuth 키·토큰은 Git에 추가하지 않습니다.

## 실행 절차

Content 등록까지만 확인할 때는 init의 `--admin-delegation`을 생략합니다. 관리자 승인까지 확인하려면 이 옵션을 사용합니다.

```bash
bash scripts/resource-build.sh "$JARS" scripts/mn56-social-content-revisions.tsv
bash scripts/mn56-stack.sh init-social-content "$STATE" "$JARS" --admin-delegation
bash scripts/mn56-stack.sh check "$STATE"
bash scripts/mn56-test-run.sh "$STATE" -- \
  timeout 1800 bash scripts/mn56-auth-e2e.sh "$STATE" --core --social-content
```

기존 12개 회귀 시나리오는 `--core`로 실행합니다. `--social-content`는 신규 시나리오를 추가합니다. 기본 루프백 포트는 Social 18087, Content 18088입니다. 기존 `MN56_PORT_OFFSET`를 init 시 적용할 수 있습니다. PostgreSQL·Kafka는 호스트에 공개하지 않습니다. 일회성 래퍼가 실패나 신호에도 정리를 수행하고 볼륨은 보존합니다. Janitor는 기존 Guard 소유권과 TTL 규칙을 그대로 사용합니다.

## 확인 항목

- [ ] 전용 state에서 Social·Content를 포함한 E2E 1세트를 실행하고 아래 시나리오의 결과를 기록합니다.
- [ ] 같은 실행 중 `scripts/mn56-test-usage.sh`로 테스트 세트의 RAM·swap과 호스트 가용 메모리를 관찰하고 기동 및 시나리오 구간의 최대 관측값을 기록합니다. Social·Content JVM과 공유 PostgreSQL의 사용량은 실측 필요 항목입니다.
- [ ] 래퍼 종료 후 테스트 세트가 정리됐는지 확인합니다.

| 시나리오 | 확인하는 결과 |
| --- | --- |
| 가입·팔로우·차단 | 이메일 인증, Kafka 프로필 이벤트의 Social 반영, BFF 팔로우·언팔로우·재팔로우·차단 및 관계 조회, 같은 변경 요청의 응답 일치, v2 관계 이벤트(팔로우 생성 → `UNFOLLOWED` 삭제 → 재생성 → 차단 생성 → `BLOCKED` 삭제)와 `data` 필드 구성 |
| 관계 이벤트 버전 | 엔터티 키(`relationshipId`, `blockId`)의 레코드를 (파티션, Kafka 레코드 키) 단위로 묶어 오프셋 순서로 `data.version`이 1 → 2 → 3 → 4, 차단은 1인지 확인. Kafka 키와 payload `partitionkey`가 다르거나 같은 키가 여러 파티션에 나오면 실패 |
| 중복 규칙 | 같은 CloudEvent `id`이면서 Kafka 키와 payload 바이트가 모두 같은 레코드만 중복으로 보고 하나로 셉니다. 하나라도 다르면 실패합니다. 건수 검사, 버전 검사, Outbox 재전송 검사(동일 레코드가 정확히 1건 늘어나는지)가 같은 규칙을 씁니다 |
| 스키마 검증 | 관측한 관계 이벤트를 ai-team v2 JSON 스키마(`config/contracts/social-service`, ajv 2020-12)로 검증합니다. `subject`·`dataschema` 등 필수 봉투 필드, `via`·`reason` enum, `mutual` 타입, `format`이 포함됩니다 |
| 콘텐츠 등록 | BFF 등록, 동일 idempotency key 재시도, 소유자 상세 조회, 다른 사용자의 승인 전 상세·검색 차단, 등록 이벤트 |
| 관리자 승인 | 일반 사용자 승인 거절, Auth에서 테스트 ADMIN 계정의 실제 TOTP 인증과 관리자 scope 확인, 승인 대기열·승인·동일 요청 재시도, 승인 이벤트, 다른 사용자의 승인 후 검색·상세 조회 |
| Outbox 재전송 | Social·Content에서 시나리오가 발행한 행만 조작해 유효 리스 중 발행 1건과 만료 후 동일 Kafka 키·CloudEvent의 재발행을 확인 |
| 중복 소비 | 캡처한 `user.profile.created.v1`을 재전송하고 Social 소비 그룹이 해당 레코드까지 처리한 뒤 프로필 행 버전이 유지되는지 확인 |

Social 관계 이벤트는 Social #3부터 v2로 발행됩니다(ai-team `contracts/common-platform/e1-v0.1.0/social-service`). v2 `data`는 v1 필드에 필수 `version`을 더한 것이며, 같은 엔터티(`relationshipId` 또는 `blockId`)의 이벤트 종류가 버전 하나를 공유합니다. `config/kafka/topic-contracts.json`도 v2 이벤트 타입으로 맞췄습니다.

`follow-requested.v2`(비공개 계정 팔로우 요청)와 `block-deleted.v2`(차단 해제)는 이 E2E 흐름에서 발생하지 않습니다. 따라서 Kafka에서 **미관측**입니다. 이 두 타입은 `topic-contracts.json` 등록과 스키마 사본의 예시 검사(Docker·Kafka 없이 실행하며 고정된 ajv는 npm에서 설치, `scripts/mn56-social-events-check.sh`)만 확인합니다.

Social의 실제 입력 소비 그룹은 `social-service-profile`입니다. `social.relationship.events`와 `content.catalog.events`에는 확인된 제품 소비자가 없어 별도 Kafka 콘솔 소비자로 키·이벤트 ID·본문을 검증합니다. Content의 승인과 검색은 BFF #5의 릴레이 범위 밖이므로 Auth가 위임한 토큰으로 Content에 직접 요청합니다.

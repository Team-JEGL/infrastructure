# MN56 Social·Content E2E

이 문서는 매니저가 실행을 지시한 뒤 사용할 절차입니다. 관리자 승인과 후기 공개 범위 검증에는 전용 테스트 계정을 사용합니다.

## 실행 조건

- `scripts/mn56-social-content-revisions.tsv`에 고정한 서비스 리비전으로 실행합니다. Auth #26, Web BFF #7, Social #5, Content #9, Reward #10의 병합 커밋이 반영되어 있습니다.
- MN56의 승인된 로컬 Docker Unix 소켓과 준비된 빌드 환경을 사용합니다. 새 JAR 출력 경로와 아직 존재하지 않는 전용 `STATE`를 사용합니다. 기존 개발·운영 스택의 state와 볼륨은 공유하지 않습니다.
- [MN56 Test Guard와 Janitor](mn56-test-guard.md)를 적용합니다. 기존 테스트 세트가 종료된 뒤 한 세트만 실행합니다. 테스트 전용 JAR·DB 설정·OAuth 키·토큰은 Git에 추가하지 않습니다.

## 실행 절차

Content 등록까지만 확인할 때는 init의 `--admin-delegation`을 생략합니다. 관리자 승인과 후기 검증까지 확인하려면 이 옵션을 사용합니다.

```bash
bash scripts/resource-build.sh "$JARS" scripts/mn56-social-content-revisions.tsv
bash scripts/mn56-stack.sh init-social-content "$STATE" "$JARS" --admin-delegation
bash scripts/mn56-stack.sh check "$STATE"
bash scripts/mn56-test-run.sh --reset "$STATE" -- \
  timeout 1800 bash scripts/mn56-auth-e2e.sh "$STATE" --core --social-content
```

기존 12개 회귀 시나리오는 `--core`로 실행합니다. `--social-content`는 신규 시나리오를 추가합니다. 기본 루프백 포트는 Social 18087, Content 18088입니다. 기존 `MN56_PORT_OFFSET`를 init 시 적용할 수 있습니다. PostgreSQL·Kafka는 호스트에 공개하지 않습니다. 일회성 래퍼가 실패나 신호에도 정리를 수행하고 위 명령의 `--reset`은 볼륨도 제거합니다. 종료 후 전용 state와 임시 인증 파일을 삭제합니다. Janitor는 기존 Guard 소유권과 TTL 규칙을 그대로 사용합니다.

## 확인 항목

- [ ] 전용 state에서 Social·Content를 포함한 E2E 1세트를 실행하고 아래 시나리오의 결과를 기록합니다.
- [ ] 같은 실행 중 `scripts/mn56-test-usage.sh`로 테스트 세트의 RAM·swap과 호스트 가용 메모리를 관찰하고 기동 및 시나리오 구간의 최대 관측값을 기록합니다. 30초마다 호스트 온도도 기록합니다.
- [ ] 래퍼 종료 후 테스트 세트가 정리됐는지 확인합니다.

| 시나리오 | 확인하는 결과 |
| --- | --- |
| 가입·팔로우·차단 | 이메일 인증, Kafka 프로필 이벤트의 Social 반영, BFF 팔로우·언팔로우·재팔로우·차단 및 관계 조회, 같은 변경 요청의 응답 일치, v2 관계 이벤트(팔로우 생성 → `UNFOLLOWED` 삭제 → 재생성 → 차단 생성 → `BLOCKED` 삭제)와 `data` 필드 구성 |
| 관계 이벤트 버전 | 엔터티 키(`relationshipId`, `blockId`)의 레코드를 (파티션, Kafka 레코드 키) 단위로 묶어 오프셋 순서로 `data.version`이 1 → 2 → 3 → 4, 차단은 1인지 확인. Kafka 키와 payload `partitionkey`가 다르거나 같은 키가 여러 파티션에 나오면 실패 |
| 중복 규칙 | 같은 CloudEvent `id`이면서 Kafka 키와 payload 바이트가 모두 같은 레코드만 중복으로 보고 하나로 셉니다. 하나라도 다르면 실패합니다. 건수 검사, 버전 검사, Outbox 재전송 검사(동일 레코드가 정확히 1건 늘어나는지)가 같은 규칙을 씁니다 |
| 스키마 검증 | 관측한 관계 이벤트를 ai-team v2 JSON 스키마(`config/contracts/social-service`, ajv 2020-12)로 검증합니다. `subject`·`dataschema` 등 필수 봉투 필드, `via`·`reason` enum, `mutual` 타입, `format`이 포함됩니다 |
| 콘텐츠 등록 | BFF 등록, 동일 idempotency key 재시도, 소유자 상세 조회, 다른 사용자의 승인 전 상세·검색 차단, 등록 이벤트 |
| 관리자 승인 | 일반 사용자 승인 거절, Auth에서 테스트 ADMIN 계정의 실제 TOTP 인증과 관리자 scope 확인, 승인 대기열·승인·동일 요청 재시도, 승인 이벤트, 다른 사용자의 승인 후 검색·상세 조회 |
| 후기 공개 범위 | 승인된 콘텐츠에서 FOLLOWERS 후기의 상세·목록을 검사합니다. 비로그인은 401, 비팔로워와 언팔로우한 사용자는 상세 404 및 목록 제외, 팔로워는 상세·목록 모두 조회 가능해야 합니다. |
| 양방향 차단 | 두 계정이 번갈아 차단하면 서로의 후기가 숨겨져야 합니다. 해제하면 PUBLIC은 다시 보이고 FOLLOWERS는 다시 팔로우해야 보입니다. |
| Social 장애 | 해당 Compose 프로젝트의 Social만 중지합니다. 다른 사람의 PUBLIC과 FOLLOWERS는 숨겨지고 본인 후기는 유지되어야 합니다. 재기동 후 두 후기를 다시 조회합니다. |
| Outbox 재전송 | Social·Content에서 시나리오가 발행한 행만 조작해 유효 리스 중 발행 1건과 만료 후 동일 Kafka 키·CloudEvent의 재발행을 확인 |
| 중복 소비 | 캡처한 `user.profile.created.v1`을 재전송하고 Social 소비 그룹이 해당 레코드까지 처리한 뒤 프로필 행 버전이 유지되는지 확인 |

Social 관계 이벤트는 Social #3부터 v2로 발행됩니다(ai-team `contracts/common-platform/e1-v0.1.0/social-service`). v2 `data`는 v1 필드에 필수 `version`을 더한 것이며, 같은 엔터티(`relationshipId` 또는 `blockId`)의 이벤트 종류가 버전 하나를 공유합니다. `config/kafka/topic-contracts.json`도 v2 이벤트 타입으로 맞췄습니다.

후기 단계에서는 차단을 해제합니다. `block-deleted.v2`와 비공개 계정의 `follow-requested.v2`는 Kafka 단언 범위 밖이며 `scripts/mn56-social-events-check.sh`에서 예시 스키마를 검사합니다.

테스트 전용 `svc-content`는 별도 RSA 키로 Auth에 인증합니다. ai-team의 `INTERNAL_RELATIONSHIP_LOOKUP.md`와 Social #5에 따라 서비스 scope는 `social.relationship.internal:read`, audience는 `social-service`입니다. Content는 내부 Social 주소와 Auth 토큰 URL, 조회 예산 500 ms, 동시성 32, 상세 응답 패딩 750 ms를 사용합니다.

`svc-activity`는 `social.relationship.internal:read`(audience `social-service`)만 받도록 Auth에 등록합니다. 이 스택은 activity-service를 띄우지 않으므로 키를 만들거나 공개하지 않으며, 그 상태에서는 토큰이 발급되지 않습니다. `activity.record:read`와 `activity.record:write`는 Auth의 `web-bff` `user-scopes`와 BFF의 `bff.scopes`에만 넣습니다. 기본 `mn56` 구성과 첫 공개 구성에는 넣지 않습니다. BFF에는 아직 감상 기록 경로가 없어 이 권한을 쓰는 요청은 시험하지 않습니다. 이 변경 전에 만든 state에는 반영되지 않으므로 새 state를 `init`합니다.

Reward #10의 relay는 기본 스택이 생성하는 `title.award.events`를 사용합니다. 공개 칭호 API는 목록·내 칭호 조회만 제공합니다. 정의 생성·지급 경로가 없어 `title.award.granted.v1` 발행·봉투·버전·중복 여부는 **미검증**입니다. User의 칭호 이벤트 소비자는 **미구현**입니다.

Social의 실제 입력 소비 그룹은 `social-service-profile`입니다. `social.relationship.events`에는 확인된 제품 소비자가 없고 `content.catalog.events`의 소비자인 activity-service는 이 스택에 없어 별도 Kafka 콘솔 소비자로 키·이벤트 ID·본문을 검증합니다. Content의 승인과 검색은 BFF #7의 릴레이 범위 밖이므로 Auth가 위임한 토큰으로 Content에 직접 요청합니다.

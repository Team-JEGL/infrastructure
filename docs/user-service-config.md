# user-service 비밀값·연동 설정

user-service #28(`da37778`) 이후 MN56과 운영에서 user-service에 넣어야 하는 값입니다. 이 문서에는 이름과 주입 방법만 적습니다. 실제 값은 저장소, Compose 파일, 로그, 이슈와 PR에 남기지 않습니다.

## 값 목록

| 환경 변수 (설정 키) | 필수 | 내용 |
| --- | --- | --- |
| `USER_PROFILE_SEARCH_CURSOR_SECRET` (`user.profile.search.cursor-secret`) | 필수 | 프로필 검색 커서를 암호화하고 인증하는 비밀값. 32자 이상. 없거나 짧으면 서비스가 시작되지 않습니다. 기본값은 없습니다. |
| `USER_SOCIAL_BASE_URL` (`user.social.relation.base-url`) | 선택 | social-service 내부 관계 조회 API의 기준 URL |
| `USER_SOCIAL_TOKEN_URL` (`user.social.relation.token-url`) | 선택 | Auth 토큰 엔드포인트 URL (`private_key_jwt` 클라이언트 자격 증명 요청) |
| `USER_SOCIAL_CLIENT_KEY` (`user.social.relation.client-key`) | 선택 | `svc-user` 클라이언트의 개인 RSA JWK(JSON 문자열). user-service 안에서 client assertion 서명에만 사용하고 토큰 엔드포인트로 보내지 않습니다. Auth에는 공개 키(JWKS)만 등록합니다. |

`USER_SOCIAL_CLIENT_ID`(기본 `svc-user`), `USER_SOCIAL_RELATION_TIMEOUT`(기본 `PT0.5S`), `USER_SOCIAL_RELATION_MAX_CONCURRENT`(기본 `32`)는 기본값이 있으므로 바꿀 때만 지정합니다.

## 커서 비밀값

- **모든 인스턴스가 같은 값을 써야 합니다.** 한 인스턴스가 발급한 커서를 다른 인스턴스가 받을 수 있습니다. 값이 다르면 로드 밸런싱된 다음 페이지 요청이 실패합니다.
- **값을 바꾸면 이미 발급한 커서는 모두 400이 됩니다.** 회전은 배포 시점에 한 번에 바꾸고, 클라이언트가 검색을 첫 페이지부터 다시 시작해야 한다는 점을 공지합니다. 이전 값과 새 값을 함께 받는 기간은 없습니다.
- 생성 예: `openssl rand -base64 48` (64자). 출력은 비밀 저장소에 바로 넣고 터미널 기록이나 파일에 남기지 않습니다.

## social 연동 값

세 값(`USER_SOCIAL_BASE_URL`, `USER_SOCIAL_TOKEN_URL`, `USER_SOCIAL_CLIENT_KEY`) 중 하나라도 비어 있으면 서비스는 정상으로 시작합니다. 대신 FOLLOWERS 공개 범위 항목은 소유자 본인에게만 보이고 다른 사용자에게는 숨겨집니다(fail-closed). 팔로워에게 FOLLOWERS 항목을 보여 주려면 세 값을 모두 넣고, Auth에 `svc-user` 클라이언트와 공개 JWKS를, social-service에 내부 관계 조회 권한을 등록해야 합니다.

## 주입 방법

| 환경 | 방법 |
| --- | --- |
| CI·로컬 smoke·측정 (`scripts/resource-fixtures.sh`, `measurement`·`smoke` 모드) | fixture가 실행할 때마다 `openssl rand`로 커서 비밀값을 새로 만들어 `user-service/application.properties`(0600 fixture 디렉터리)에 씁니다. social 값은 넣지 않으므로 FOLLOWERS 항목은 숨겨집니다. |
| MN56 테스트 스택 (`mn56` 모드) | 위와 같이 state마다 새로 생성합니다. state를 새로 만들면 이전 state에서 받은 커서는 400이 됩니다. social 값은 넣지 않습니다. |
| MN56 장기 실행·운영 | 비밀 저장소에서 꺼낸 값을 컨테이너나 서비스 프로세스의 환경 변수로 주입합니다. 모든 인스턴스에 같은 커서 비밀값을 넣습니다. Compose 파일이나 `.env`를 커밋하지 않습니다. systemd에서는 `EnvironmentFile=`(0600, 저장소 밖 경로)이나 credentials를 사용합니다. |

MN56 리비전 목록(`scripts/mn56-revisions.tsv`)의 user-service는 아직 `280f4a4`입니다. 이 목록을 `da37778` 이후로 올릴 때 MN56 장기 실행 환경에 커서 비밀값을 먼저 준비합니다.

# MN56 이미지 생성 API

단일 Linux 호스트용 서비스다. 기본 설치는 이 폴더만 사용하며 illustrator의 관리자·학습 코드와 DB를 가져오지 않는다. Python 3.14에서 아래 명령으로 로컬 검증한다. 테스트는 임시 DB와 루프백 서버, 가짜 키만 사용한다.

```sh
uv venv .venv
uv pip install --require-hashes -r requirements.txt
timeout 60 .venv/bin/python -B -m unittest -v
```

## R-21 인물 모의 포트 v1

이 절이 아래의 과거 자유 입력·참조 편집 예시보다 우선한다. 운영 LoRA 정책은 서버가 관리하는
`badge`, `profile-frame` 템플릿의 빈 text 요청과 사전 검토한 고정 문장만 받는다.
`IMAGE_ARTWORK_SHA256`은 UTF-8 문장의 소문자 SHA-256을 위 두 용도 또는 기록집 삽화 전용 `chronicle-illustration`에 매핑한
JSON 객체이며 기본값은 빈 객체다. 등록하지 않은 요청은 `400 artwork_only`로 막는다.
기록집은 `mode=free`에서 등록 문장과 `look=weak`, `image_size=landscape_16_9`가 모두
일치해야 한다. 서버의 weak 구성도 v0001 0.5와 v0002 0.15 두 항목으로 고정한다.
기록집 용도는 템플릿이나 호출자 지정 필드로 받지 않는다. 프로필 생성·참조 편집은 허용하지 않는다.
등록 담당자가 문장 용도를 확인해야 하며 생성물의 사후 전용은 이 검사로 막을 수 없다.
기존 자유 문장과 다른 템플릿 ID는
자동 이관되지 않는다. 설정 담당자가 템플릿의 모든 조건·후보와 문장을 검토해야 한다.
과거 작업은 기존 호출자·멱등 키·요청 지문이 모두 일치하고 차단 문구가 없을 때만 결과 조회를
허용한다. 이 경우 새 생성 계획이나 가격 조회 없이 기존 상태를 사용한다.

| 경로 | 유지 | 신규 차단 |
| --- | --- | --- |
| [art-review](../art-review/README.md) | 공통 `artwork.py`로 사전 검사한 뒤 image-api가 다시 승인 범위를 검사하는 배지·테두리·기록집 삽화, 저장 원본 검수 | 인물 생성, 손·얼굴 재그림 |
| [illustrator](../illustrator/README.md) | 기존 결과 조회·수집 | 독립 학습, 생성, 샘플 제출 |
| [hand-edit](../hand-edit/README.md) | 감지와 기존 티켓 수집 | 신규 원화 편집 |

독립 도구에서 fal로 바로 보내는 요청은 image-api의 검토된 내용과 동일함을 입증할 수 없어 차단한다.
새 배지·테두리는 image-api의 템플릿이나 등록 문장으로 요청한다. 용도 이름만으로 승인하지 않는다.
서버 설정의 검토, 결과 그림의 의미 판별, 별도 설치본이나 다른 호스트의 통제는 이 코드 밖이다.

### 모의 원장 경계

실행 포트는 원장 객체·파일명·디렉터리를 받지 않는다. 고정 경로는
`/var/lib/mn56-image/portrait-ledger.db`이고 별도 식별 파일은
`/etc/mn56-image/portrait-ledger.pin`이다. 모의 시험에서만 두 경로를 격리된 임시 경로로
대체한다. 초기화와 승인 등록은 `test_portrait.py`의 합성 시험 준비 코드에만 있다.
실행 시 SQLite를 `mode=rw`로 열고 절대 경로, 장치·inode, DB 내부 인스턴스 ID를 식별 파일과
대조한다. 누락·교체·링크·권한 오류나 불일치 시 복구나 초기화 없이 차단한다.
운영 파일을 생성하거나 연결하는 절차는 포함하지 않는다. 상태 디렉터리가 심볼릭 링크로
노출되는 환경도 차단하므로 실제 서비스의 파일 시스템 구성은 별도 확인이 필요하다.
같은 inode에 같은 인스턴스의 과거 내용을 복원하거나 관리자 권한으로 식별 파일까지 함께
되돌리는 상황은 이 검사만으로 검출할 수 없다.

`portrait.PortraitAdapterV1.exchange`는 Kotlin `PortraitContractV1`과 JSON 문자열을 주고받는
비공개 모의 포트다. `prepare`는 같은 계약을 Python 사전으로 받는다.
기존 `PortraitV1.generate`와 `review`는 단계별 문자열 반환을 유지한다. 기본 OFF이며 합성 시험에서만
`simulate=True`와 정확히 `MockProvider`를 사용한다. HTTP 경로, 실제 키 로더, 결제 스위치,
R2 쓰기, 공개 기능이 없다. 인물 키는 FAL_PORTRAIT_KEY 슬롯 이름으로만 표시한다.
기존 키를 대체 사용하지 않는다. 큐 URL 모양과 보관 헤더는 모의 계약이며 실제 제공사와
검증하지 않았다. Flare가 기본이고 Sunburst는 별도 명시한 승인 범위에서만 선택한다.

AI 유저 저장 측이 비공개 외모 버전과 불변 입력 참조를 함께 보관하고 다음 다섯 필드만 넘긴다.
버전은 양의 정수이고 참조는 경로나 URL이 아닌 내부 ID다. 저장 측에서 기본 그림을 유지하며
`default_notify`를 알림으로 처리한다. 실제 이벤트 구독과 알림 전송은 이 모듈 밖이다.

공통 합성 사례 [portrait-v1.json](portrait-v1.json)은 ai-agent-service
`35768d6f962d7243ec5ab2365070ac8e8855f58c`의 `agent/src/test/resources/portrait-v1.json`과 동일하다.
`persona_id`, `approval_id`, `input_ref`는 소문자 표준 UUID 문자열 그대로 사전 등록한 범위와
대조한다. `appearance_version`과 `attempt`는 정수다. 재그림은 같은 요청에서 `attempt`만
1에서 2로 바꾼다. 내부 선점 ID와 호출자 한도는 받지 않는다.

| status | 추가 필드와 의미 |
| --- | --- |
| `default_notify` | `reason`은 한도 초과 LIMIT, 범위·제출 거절 REJECTED, 안전 미확인·격리·불통과 SAFETY, 시간 초과 TIMEOUT, 불명 UNKNOWN 중 하나다. |
| `redraw` | `defect`는 HANDS, FACE, CROPPED_EARS_OR_HAT, TEXT, CIRCLE_OR_FRAME, STYLE 중 하나다. |
| `private_preview` | `original_ref`는 제출 결과 원본 PNG, `profile_ref`는 별도 후처리 모의 결과 PNG의 서로 다른 비공개 UUID다. 중간 cutout 경로나 서명 주소를 반환하지 않는다. |

모의 검수 자료는 다섯 필드로 구성된 내부 키에 안전 판정, 품질 판정과 합성 프로필 PNG를 연결한다.
검수 자료는 요청 본문에 포함하지 않는다. 검수 전에는 미리보기 참조를 반환하지 않는다.
원본과 검증된 프로필은 격리 시험 DB에만 저장하고 실제 배경 제거·공개·외부 저장은 실행하지 않는다.

- 한 호스트의 모든 작업자가 같은 비공개 SQLite 파일을 사용한다. 파일이 없으면 예약이 실패한다.
  합성 시험 준비자만 새 파일을 한 번 초기화하고 승인 ID별로 모델, 인물·버전·참조, 허용 시도,
  유효 구간(시작 포함, 종료 제외, Unix 초), 총 장수와 총액, 1회 확정 상한을 등록한다.
  모든 금액은 정수 마이크로달러다. 제안 단가나 호출자 한도는 사용하지 않는다.
- `BEGIN IMMEDIATE`에서 승인 전체 잔량, 모든 승인에 걸친 인별 누적액과 KST 월 합계를 검사하고
  1장과 상한 전액을 먼저 커밋한다. 인물·버전·시도가 같으면 승인 ID 변경으로도 재제출할 수 없다.
  실패·불명·거절도 차감하며 복구 시 재전송하지 않는다. 재등록과 원장 자동 재생성은 금지한다.
  별도 DB나 복원된 과거 사본 사이의 합산, 실제 청구 대조는 보장하지 않는다.
- 정상 응답에서 안전 필드만 빠지면 `missing_signal`로 격리한다. 기존 포트는 `quarantine`을 반환한다.
  이전 원장의 `quarantine`은 비정상값과 구별할 수 없어 해제하지 않는다. 명시 거절·위험·비정상값도
  종료한다. 필드가 없거나 `[false]`인 경우 모두 별도 안전 통과와
  손·얼굴·잘림·글자·테두리·화풍 판정이 모두 필요하다. 신뢰한 검수 측만 `review`를 호출한다.
  art-review의 판정만 받을 수 있고 보정 호출은 없다. 안전 통과 후 품질 탈락 시 허용된 경우에만
  같은 승인과 입력의 2차 시도를 새로 예약한다. 재그림 사유는 고정 문장으로만 추가한다.
  공개 승인 절차는 분리되어 있으며 이 포트에서 공개할 수 없다.

## 호출 계약

시스템 AI, AI 유저, 백엔드는 각각 다른 서비스 토큰을 사용한다. 외부에 포트를 공개하지 않는다. 원격 호출은 별도로 승인된 내부 TLS 경로에서만 허용한다. 프록시도 Authorization, 요청 본문, 응답 URL을 기록하지 않아야 한다.

**운영 규칙: Cloudflare 터널(cloudflared)에 127.0.0.1:8787을 연결하지 않는다. 이미지 API는 같은 호스트의 내부 호출 전용이다.** 터널 ingress, 공개 호스트 이름, 역방향 프록시 어느 것으로도 8787을 노출하지 않는다.

```http
POST /v1/images HTTP/1.1
Content-Type: application/json
Authorization: Bearer <service-token>
Idempotency-Key: <stable-operation-id>

{"mode":"free","prompt":"파란 별 배지","image_size":"square_hd"}
{"mode":"template","template":"profile-frame"}
```

요청 방식은 두 가지다. 본문 형식은 images.py의 parse()가 정의하고, HTTP와 나중에 붙일 MCP가 같은 parse()와 Service.generate()를 거친다.

- 사전 등록 문장(free): prompt는 UTF-8 8000바이트 이하, image_size는 fal 프리셋(square_hd, square, portrait_4_3, portrait_16_9, landscape_4_3, landscape_16_9) 중 하나이고 생략하면 square_hd다. mode가 없는 기존 {"prompt":...} 본문도 free로 처리한다.
- 템플릿(template): template은 설정 파일의 템플릿 ID이고, text는 생략하거나 비워 둔다. 크기와 고정 조건은 템플릿이 정한다. 구도는 템플릿의 시점·포즈·거리·빛 후보에서 서버가 고른다.

### 그림별 화풍 선택

두 모드 모두 `look`을 생략하면 기존 설정과 멱등 지문을 유지한다. 예전 작업의 재시도는 저장된 메타데이터를 그대로 반환한다. 새 작업은 생략 시 `look: "default"`로 기록한다. 같은 키로 선택을 바꾸면 409다. 등록하지 않은 이름은 제출 전 400 `unknown_look`으로 거부한다.

기본 LoRA 설정은 그대로 두고 운영자가 선택 환경 변수 `IMAGE_LOOKS`에 JSON을 넣는다. 다음은 기본 조합에 v0001과 v0002가 있을 때의 예다.

```sh
IMAGE_LOOKS='{"sample-a":{"v0001":0.75},"sample-b":{"v0001":1,"v0002":0.4}}'
```

- 이름은 영문·숫자·밑줄·점·하이픈 1~32자다. `none`은 내장 이름이고 `default`는 기록 전용이다. 단일 가중치는 `IMAGE_LORA_VERSION`을 사용한다.
- 각 화풍은 기본 파일 중 하나 이상을 버전별로 한 번만 쓰며 강도는 0 초과 2 이하, 소수 두 자리까지다. 새 파일, 중복 키, 빈 조합, 예약 이름은 시작 시 거부한다. 합계 파일 크기가 늘지 않아 기존 할증 규칙과 비용 상한을 유지한다.
- 요청은 `{"prompt":"파란 별 배지","look":"sample-a"}`처럼 이름만 보낸다. `{"mode":"template","template":"badge","look":"none"}`은 같은 모델에 트리거 없이 `loras: []`를 보낸다. LoRA 없는 생성은 실제 호출로 확인하지 않았다.
- 응답·PNG·DB와 R2 객체 메타데이터에 `look`과 `loras`(버전·강도 목록, none은 빈 배열)를 남긴다. R2의 목록은 JSON 문자열이다. 주소는 남기지 않는다.
- 강도만 바꾸면 같은 그림체의 세기만 달라질 수 있다. 화풍을 구분하려면 화풍별 고정 문구도 준비해 템플릿 조건이나 프롬프트에 넣는다. 이름 선택만으로 문구가 추가되지는 않는다.

키는 영숫자와 _.:- 로 된 1~128자다. 키는 호출자 단위로 영속 보관한다. 모델·LoRA·시드·가격·버킷 재정의나 정의되지 않은 필드는 400이다. 멱등 지문은 호출자가 보낸 요청(mode와 입력값)으로 계산하므로, 같은 키로 재시도하면 처음 고른 시드와 구도를 그대로 쓴다. 200 응답은 id, state=stored, path=illustrations/<id>.png, url, expires_in=300, ai_generated=true, metadata(mode, model, style_id, lora_version, seed, template_id, template_version, composition, generation, training_use=prohibited)를 담는다. generation은 fal에 실제로 보낸 num_inference_steps, guidance_scale, acceleration, enable_prompt_expansion 값이다. 서명 URL은 소지자가 접근할 수 있어 공유와 로그 기록을 금한다.

**url은 내부용이다.** 응답의 url(5분 서명 GET)은 Asset 서비스가 새 그림을 가져갈 때만 쓴다. 응답에도 url_use=asset_ingest_only로 표시한다. 사이트 화면에 넣거나 사용자·브라우저·외부에 전달하지 않는다. 사이트 표시용 공개 제공(공개 버킷, CDN, 공개 도메인)은 이 서비스 범위가 아니다. 별도 설계 작업에서 다루며, 그때까지 R2 버킷은 비공개로 둔다.

두 방식 모두 다음을 같은 순서로 거친다.

1. 금지 요청 검사: 사용자 입력(prompt 또는 text)과, 템플릿·트리거를 합친 최종 프롬프트를 검사한다. 먼저 NFKD와 대소문자 접기를 하고 결합 기호와 한글 채움 문자(U+115F, U+1160, U+3164, U+FFA0)를 지운다. 그다음 두 형태를 만든다. 하나는 NFC로 음절을 재조합한 뒤 문자·숫자만 남긴 것이고, 다른 하나는 문자·숫자만 남긴 뒤 NFC를 적용해 띄어 쓴 자모를 다시 붙인 것이다. 이 두 형태 중 하나에서 금지 목록의 단어(terms)와 동시 출현 조합(combinations)을 찾는다. 걸리면 400 blocked이며 원장·fal 호출이 없고 로그에는 호출자 이름만 남는다. 전각 문자, 악센트·결합 기호, 띄어쓰기·구두점·폭 없는 문자 끼우기, 띄어 쓴 호환 자모(ㄴ ㅜ ㄷ ㅡ), 금지어 뒤에 붙인 받침 자모(누드 ㄳ), 보이지 않는 한글 채움 문자는 잡는다. 템플릿 조건과 자유 문장이 합쳐져 조합 금지어가 되는 경우도 최종 프롬프트 검사에서 막는다. FreeRequest·TemplateRequest는 생성 시점에 스스로 검증하므로 parse()를 거치지 않는 진입점(MCP 등)도 크기·길이 제한을 우회할 수 없다. 철자 바꾸기·은어·외국어 우회는 규칙으로 막지 못하므로 2단계가 필요하다.
2. 예산 예약(기존 403)과 하루 한도(429 daily_limit): 한국 시간 날짜 기준으로 호출자별(IMAGE_DAILY_PER_CALLER)과 전체(IMAGE_DAILY_TOTAL) 새 작업 수를 센다. 같은 키 재시도는 새 작업이 아니다. 실패·unsafe·제출 불명 작업도 예약이 남으므로 센다. 두 값 모두 기본 0이라 설정 전에는 새 생성이 닫혀 있다. 호출자는 서비스 토큰 단위다. 꺌 사용자 한 명 단위 한도는 백엔드가 맡는다.
3. 생성: fal-ai/flux-2/lora에 선택한 LoRA(기본 단일 강도 1), 서버가 고른 시드, enable_safety_checker=true로 한 번만 제출한다. none을 제외하고 프롬프트 맨 앞에 학습 트리거 단어(IMAGE_LORA_TRIGGER)를 붙인다.
4. fal 안전 검사: 결과의 has_nsfw_concepts가 정확히 [false]가 아니면(true이거나 값이 없으면) 422 unsafe로 끝내고 저장하지 않는다. 예약은 유지한다.
5. AI 그림 표시와 메타데이터: PNG의 IHDR 바로 뒤에 iTXt 두 개를 넣는다. XMP(IPTC DigitalSourceType=trainedAlgorithmicMedia)와 MN56-Metadata(JSON)다. 같은 값이 SQLite jobs.meta에 남고, R2 객체 메타데이터에는 ASCII 값만(ai-generated, training-use, mode, style-id, lora-version, look, loras, seed, template-id) 들어간다. 자유 문장과 구도 후보 문구는 R2 메타데이터에 넣지 않는다. 화면의 "AI 그림" 표시는 응답의 ai_generated를 보고 꺌 프런트엔드가 붙인다. 이미지 픽셀에 워터마크를 넣지는 않는다.

- 202 busy/queued는 수 초 후 같은 요청을 반복한다. 이 API는 호출이 진행을 구동하므로 완료까지 폴링해야 한다. URL 재발급도 같은 POST를 사용한다.
- 503 queued는 제출 응답에서 받아 jobs.fal_queue에 저장한 status_url/response_url로만 조회한다. 두 URL은 https://queue.fal.run(포트·사용자 정보·쿼리 없음)의 /fal-ai/flux-2…/requests/<request_id> 형식이어야 하고, 저장할 때와 조회할 때 모두 검사한다. fal 키가 이 URL로 가므로 다른 호스트는 조회하지 않는다. URL이 없거나 형식이 틀린 행은 경로를 짐작해 만들지 않고 503 queued로 남는다(이 변경 전에 제출된 queued 작업이 해당한다). 배포 전에 MN56 jobs.db에 fal_queue가 비어 있는 queued 행(이전 trial.py 행 포함)이 있는지 확인하고, 있으면 운영자가 fal 요청 이력과 대조해 처리한다. 반복 실패나 만료 시 운영자가 해당 ID로 확인한다. 503 storage_pending은 SQLite에 보관한 PNG만 사용한다. HEAD에서 길이와 sha256 메타데이터가 맞으면 PUT을 생략한다. 불일치 시 덮어쓰지 않는다. 503 stored는 서명만 재시도한다.
- 409 submission_unknown은 제출 전 예약 이후 ID 기록 전까지의 장애를 포함한다. 자동 재제출과 예약 해제는 없다. 운영자가 승인 내역, fal 요청 ID와 청구 기록을 대조할 때까지 중지한다. 새 키로 우회하지 않는다. 409 key_conflict는 같은 호출자·키에 다른 프롬프트를 사용한 경우다.
- 422 failed는 fal이 명시한 생성 실패다. 이후 조회·제출을 중단하고 예약을 유지한다. 응답 유실이나 일시적인 조회 오류는 같은 키로만 복구한다.
- 422 unsafe는 fal 안전 검사에 걸린 결과다. 재조회·재제출하지 않는다.
- 400 입력 오류({} 또는 blocked, unknown_template), 401 인증 실패, 403 예산 거부, 429 daily_limit, 503 model_unavailable은 모델·LoRA·그림체 설정 누락 또는 미지원 모델이다. 전송 오류도 원래 키로만 복구한다.

## 사용 가이드 (호출·응답·오류·한도 확인)

### 독립 사용과 책임 경계

이 서비스는 별도 Media/Asset 서비스가 없어도 같은 호스트의 승인된 호출자(`IMAGE_CALLERS`에 등록된 서비스 토큰 보유자)가 `POST http://127.0.0.1:8787/v1/images`만으로 **프롬프트 입력 → 이미지 생성 → 비공개 R2 저장 → 내부 수집용 서명 URL 반환**까지 독립적으로 사용할 수 있다. 외부 서비스 의존성은 fal 큐(`fal-ai/flux-2/lora`)와 비공개 R2 버킷뿐이다.

다만 아래 책임은 이 API 범위에 포함되지 않는다.

- **공개 URL·사이트 표시:** 응답 `url`은 5분(`expires_in=300`) 유효한 R2 SigV4 서명 GET URL이며 `url_use=asset_ingest_only`로 제한된다. 비공개 버킷에는 공개 도메인이 없으며 서명 없는 GET은 거부된다. 브라우저·외부 사용자에게 전달할 공개 URL 제공은 별도 Media/Asset 수집·배포 계층이 맡는다.
- **최종 사용자별 한도:** `IMAGE_DAILY_PER_CALLER`는 서비스 토큰(호출자) 단위다. 개별 최종 사용자 단위 제한은 백엔드가 강제한다.
- **템플릿 설정:** 코드에 `mode=template`이 구현돼 있으나 `IMAGE_TEMPLATES`가 비어 있으면 `400 unknown_template`을 반환하고 사전 등록 문장(`mode=free`)만 동작한다. 2026-12-25 현재 MN56에는 `IMAGE_TEMPLATES`가 설정돼 있지 않다.

### 호출 예시 (curl)

호출자별 서비스 토큰을 환경 변수 `IMAGE_TOKEN`에 담아 사용한다. 토큰과 반환된 서명 URL은 터미널 기록·로그에 남기지 않는다.

#### 1) 사전 등록 문장 (`mode: "free"`)

`image_size`는 `square_hd`(기본, 1024×1024), `square`, `portrait_4_3`, `portrait_16_9`, `landscape_4_3`, `landscape_16_9`만 허용한다.

```sh
IDEM_KEY="req-$(date +%Y%m%d%H%M%S)-001"
curl -sS -X POST http://127.0.0.1:8787/v1/images \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $IMAGE_TOKEN" \
  -H "Idempotency-Key: $IDEM_KEY" \
  -d '{"mode":"free","prompt":"파란 별 배지","image_size":"square_hd"}'
```

#### 2) 템플릿 (`mode: "template"`)

`IMAGE_TEMPLATES`에 등록하고 검토한 배지 또는 테두리 템플릿만 사용한다. 추가 문장은 허용하지 않는다.

```sh
IDEM_KEY="tpl-$(date +%Y%m%d%H%M%S)-001"
curl -sS -X POST http://127.0.0.1:8787/v1/images \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $IMAGE_TOKEN" \
  -H "Idempotency-Key: $IDEM_KEY" \
  -d '{"mode":"template","template":"profile-frame"}'
```

#### 3) 진행 폴링과 서명 URL 재발급

첫 요청은 보통 `202 {"id":"...","state":"queued"}`를 반환한다. 이 API는 호출자가 폴링할 때 상태를 전진시키므로, **같은 `Idempotency-Key`와 같은 요청 본문**으로 수 초(예: 3~5초) 간격으로 `200`이 나올 때까지 반복 호출한다. `200` 응답의 서명 URL이 5분 뒤 만료된 경우에도 같은 키와 본문으로 다시 `POST`하면 추가 과금·재생성 없이 새 서명 URL만 발급된다.

```sh
# 202(queued/busy)일 때 동일 IDEM_KEY·동일 본문으로 재호출해 200(stored)까지 완료
curl -sS -X POST http://127.0.0.1:8787/v1/images \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $IMAGE_TOKEN" \
  -H "Idempotency-Key: $IDEM_KEY" \
  -d '{"mode":"free","prompt":"파란 별 배지","image_size":"square_hd"}'
```

### 응답 형식

#### 진행 중 (`202 Accepted`)

```json
{"id": "<32자리 hex job id>", "state": "queued"}
```

동일 키 요청이 이미 처리 중이면 `state`는 `"busy"`다.

#### 완료 (`200 OK`)

```json
{
  "id": "<32자리 hex job id>",
  "state": "stored",
  "path": "illustrations/<job id>.png",
  "url": "<300초 유효 R2 SigV4 서명 GET URL>",
  "expires_in": 300,
  "url_use": "asset_ingest_only",
  "ai_generated": true,
  "metadata": {
    "ai_generated": true,
    "training_use": "prohibited",
    "mode": "free",
    "model": "fal-ai/flux-2/lora",
    "style_id": "starlit",
    "lora_version": "v0001:1+v0002:0.3",
    "seed": 928370440,
    "template_id": null,
    "template_version": null,
    "composition": {},
    "generation": {
      "num_inference_steps": 28,
      "guidance_scale": 2.5,
      "acceleration": "regular",
      "enable_prompt_expansion": false
    }
  }
}
```

- `url`은 내부 수집 전용이다. 다운로드한 PNG에는 `IHDR` 직후 `XML:com.adobe.xmp`(`DigitalSourceType=trainedAlgorithmicMedia`)와 `MN56-Metadata` iTXt 청크가 포함된다.
- 템플릿 모드에서는 `metadata.template_id`, `metadata.template_version`, `metadata.composition`(`viewpoint`, `pose`, `distance`, `lighting`)이 채워진다.

### 오류 코드

| HTTP | 응답 본문 | 원인 | 권장 대응 |
| --- | --- | --- | --- |
| `400` | `{}` | 잘못된 JSON·`Content-Type`, `Idempotency-Key` 형식 위반, `Content-Length` 누락, 미지원 필드(`model`·`seed` 등), 잘못된 `image_size`, 빈 프롬프트/길이 초과 | 요청 형식과 헤더를 수정해 재전송 |
| `400` | `{"error":"blocked"}` | 금지어 또는 조합 금지 규칙에 걸림 (원장 미기록, fal 미호출) | 프롬프트/텍스트 수정 |
| `400` | `{"error":"unknown_template"}` | 없는 템플릿 ID이거나 `IMAGE_TEMPLATES` 미설정 (원장 미기록, fal 미호출) | 템플릿 ID 또는 운영 `IMAGE_TEMPLATES` 설정 확인 |
| `400` | `{"error":"unknown_reference"}` | 기능 OFF 또는 미등록 ID | 활성화 상태와 등록 ID 확인 |
| `503` | `{"error":"reference_unavailable"}` | 참조 파일 접근 또는 검증 실패 | 소유자·권한·링크·PNG 규격·해시 확인 |
| `503` | `{"error":"edit_key_unavailable"}` | 참조 기능은 켜졌으나 `FAL_EDIT_KEY`가 없거나 비어 있음 (예약·외부 호출 없음, 문장 생성은 정상) | "편집 전용 키 배포" 절차 확인 |
| `503` | `{"id":"...","state":"queued","error":"edit_key_unavailable"}` | 진행 중인 참조 작업을 조회할 `FAL_EDIT_KEY`가 없음 (외부 호출 없음) | 키를 복구하고 재시작한 뒤 동일 키·동일 본문으로 재호출 |
| `503` | `{"error":"price_unavailable"}` | 편집 도우미 로드 또는 가격 확인 실패 | 설치 파일·가격 조회 권한·통화·단위·단가 확인 전 중단 |
| `503` | `{"error":"blend_unavailable"}` | 기본 배합 불일치 | 기본 LoRA 순서와 강도 1.0 + 0.3 확인 |
| `401` | `{}` | `Authorization: Bearer ...` 누락 또는 토큰 불일치 | 호출자 토큰 확인 |
| `403` | `{"error":"budget_denied"}` | 누적 예약액 + 건별 예약액(문장 `IMAGE_COST_CENTS`, 참조 21센트)이 `IMAGE_BUDGET_CENTS` 초과(또는 `IMAGE_COST_CENTS < 6`) | 운영자 예산 확인·승인 전까지 중단 |
| `404` | `{}` | `POST /v1/images` 외 경로·메서드 (`/health` 등 진단 경로는 의도적으로 미제공) | 경로와 메서드(`POST /v1/images`) 확인 |
| `409` | `{"error":"key_conflict"}` | 같은 호출자·`Idempotency-Key`에 다른 요청 본문 전송 | 새 작업이면 새 키 발급, 재조회면 원래 본문 사용 |
| `409` | `{"id":"...","state":"submission_unknown"}` | 예산 예약 후 fal 제출·큐 URL 저장 전 장애 | **자동 재제출·새 키 우회 금지.** 운영자가 fal 이력·청구 대조 후 처리 |
| `413` | `text/plain` 본문(JSON 아님) | 요청 본문 16384B 이상 — 앱에 도달하기 전에 waitress가 거부 | 프롬프트/텍스트를 줄여 재전송 |
| `410` | `{"id":"...","state":"reference_output_gone"}` | 참조 큐 등록 1시간 경과 후 결과 CDN이 403·404·410 반환 | 조회·재제출 중단, 예약 유지 및 청구 대조 |
| `422` | `{"id":"...","state":"failed"}` | fal 생성 실패(종결 상태, 예약 유지) | 재폴링·재제출 중단 |
| `422` | `{"id":"...","state":"unsafe"}` | fal 안전 검사 미통과(`has_nsfw_concepts != [false]`, 미저장, 예약 유지) | 재폴링·재제출 중단, 프롬프트 검토 |
| `429` | `{"error":"daily_limit"}` | 한국 시간(KST) 기준 호출자별(`IMAGE_DAILY_PER_CALLER`) 또는 전체(`IMAGE_DAILY_TOTAL`) 일일 한도 도달 | 다음 KST 날짜까지 대기 (동일 키 재조회·URL 재발급은 가능) |
| `503` | `{"error":"model_unavailable"}` | 모델·LoRA·스타일·트리거 설정 누락 또는 불일치 | 운영자 설정 확인 |
| `503` | `{"id":"...","state":"queued"\|"storage_pending"\|"stored"}` | 일시적 fal 조회·R2 저장·서명 오류 | **동일 키·동일 본문으로 재호출해 복구** (`storage_pending`은 SQLite 보관 PNG로 R2만 재시도) |
| `503` | `{"error":"unavailable"}` | 처리되지 않은 내부 예외 | 서비스 로그(`journalctl -u mn56-image`) 확인 |

### 한도와 예산 확인 방법

공개 진단·잔여량 HTTP 엔드포인트는 제공하지 않는다. MN56 운영자가 읽기 전용으로 설정값과 SQLite 원장(`/var/lib/private/mn56-image/jobs.db`)을 확인한다.

1. **설정 한도 확인(비밀 값 제외):** `/etc/mn56-image/service.env`에서 한도·예산 키만 필터링해 읽는다.

```sh
sudo grep -E '^IMAGE_(DAILY_TOTAL|DAILY_PER_CALLER|BUDGET_CENTS|COST_CENTS)=' /etc/mn56-image/service.env
```

2. **남은 예산 및 금일(KST) 사용량 조회(SQLite 읽기 전용):**

```sh
sudo python3 -c '
import sqlite3
from datetime import datetime, timedelta, timezone
today = datetime.now(timezone(timedelta(hours=9))).date().isoformat()
db = sqlite3.connect("file:/var/lib/private/mn56-image/jobs.db?mode=ro", uri=True)
print("total_jobs, reserved_cents:", db.execute("SELECT count(*), coalesce(sum(cost),0) FROM jobs").fetchone())
print("today_kst_total:", today, db.execute("SELECT count(*) FROM jobs WHERE day=?", (today,)).fetchone()[0])
print("today_kst_by_caller:", db.execute("SELECT caller, count(*) FROM jobs WHERE day=? GROUP BY caller", (today,)).fetchall())
print("by_state:", db.execute("SELECT state, count(*) FROM jobs GROUP BY state").fetchall())
db.close()
'
```

- 남은 원장 예산은 `IMAGE_BUDGET_CENTS - reserved_cents`다.
- `jobs.db`의 `cost`는 건당 보수적 예약액(`IMAGE_COST_CENTS`, 최소 6센트)이며, 실제 fal 청구 금액은 fal 대시보드 또는 청구 조회 권한이 있는 키로 별도 대조한다.

## 이전 템플릿 설정 (IMG-01~09, R-21 생성 대상에서 제외)

템플릿은 코드가 아니라 IMAGE_TEMPLATES가 가리키는 JSON 파일이다. IMAGE_TEMPLATES 값은 JSON 문자열이 아니라 **파일 경로**다. 서비스는 기동할 때 images.load_templates로 한 번 읽는다. 파일을 바꾸면 재시작해야 반영된다. 형식은 templates.example.json과 같다. 저장소의 두 항목(example-profile, example-wide)은 구조 예시일 뿐 운영 템플릿이 아니다. 운영 템플릿(IMG-01~09)의 문구는 저장소에 넣지 않는다. .gitignore가 templates.json과 templates.draft.json을 막는다.

```json
{"version": "structure-example-1",
 "templates": {"example-profile": {
   "title": "사람이 읽는 설명",
   "image_size": "square_hd",
   "conditions": ["single character portrait", "face clearly visible"],
   "composition": {"viewpoint": ["eye level", "slightly high angle"], "pose": ["..."], "distance": ["..."], "lighting": ["..."]}}}}
```

### 스키마

| 위치 | 규칙 (서비스 로더) | 추가 규칙 (check_templates.py) |
|---|---|---|
| 최상위 | 키는 정확히 version, templates | 중복 키 금지. json은 마지막 값을 조용히 쓴다 |
| version | 영숫자와 `_.:-`, 1~128자. 작업 metadata의 template_version에 남는다 | — |
| templates | ID → 템플릿 객체 | 1개 이상 |
| 템플릿 ID | 영숫자와 `_.:-`, 1~128자. 요청의 template 값과 정확히 같아야 한다 | — |
| title | 선택. 사람이 읽는 설명이고 프롬프트에 들어가지 않는다 | 문자열, 한 줄, 200자 이하 |
| image_size | 필수. square_hd, square, portrait_4_3, portrait_16_9, landscape_4_3, landscape_16_9 중 하나. 모두 1MP 이하라 건당 예약액이 유지된다 | — |
| conditions | 필수. 문자열 목록(빈 목록 가능). 각 항목은 공백만 있으면 안 되고 200자 이하 | 제어 문자·앞뒤 공백 금지 |
| composition | 필수. viewpoint, pose, distance, lighting 네 축만, 모두 있어야 한다. 축마다 서로 다른 후보 2~32개, 각 200자 이하 | 제어 문자·앞뒤 공백 금지 |
| 그 밖의 키 | 400이 아니라 **기동 실패**다(prompt_override 같은 재정의 금지) | — |
| 최종 프롬프트 | 길이 상한 없음 | 최악의 경우(트리거 64바이트 + 조건 + 축별 최장 후보 + 자유 문장 2000바이트 + 구분자)가 자유 프롬프트 상한 8000바이트 이하 |

- 자리표시 변수는 없다. `{name}` 같은 치환을 하지 않는다. 호출자가 바꿀 수 있는 것은 자유 문장 text(선택, UTF-8 2000바이트 이하) 하나뿐이다.
- 고정하는 것은 image_size와 conditions뿐이다.
- 새 작업마다 서버가 시드(0~2^31-1)를 무작위로 정하고, 그 시드에서 축별 후보를 결정적으로 고른다. 고른 값과 시드, version은 metadata에 남아 같은 설정 버전에서 재현된다. 후보 순서나 내용을 바꾸면 version을 올린다.
- 최종 프롬프트는 "트리거, 고정 조건, 시점, 포즈, 거리, 빛, 자유 문장" 순서로 쉼표로 잇는다. 이 최종 프롬프트도 금지 목록 검사를 받는다.
- IMAGE_TEMPLATES가 비어 있으면 템플릿 요청은 400 unknown_template이고 사전 등록 문장만 동작한다. 값이 있는데 파일이 없거나 형식이 틀리면 서비스가 기동하지 않는다(로그에는 "Invalid service configuration"만 남는다).

### 오프라인 검사

```sh
python -EsB check_templates.py templates.json --blocklist blocklist.json
```

- 서비스와 같은 로더로 읽은 뒤 위 표의 추가 규칙을 검사한다. 통과하면 서비스도 그 파일로 기동한다.
- `--blocklist`를 주면 고정 조건만으로, 또는 고정 조건과 후보 하나를 합쳐서 금지 목록에 걸리는지 본다. 조건이 걸리면 그 템플릿 요청은 모두 400 blocked가 된다. 후보 셋 이상의 조합까지는 보지 않는다.
- 주어진 파일만 읽고 통신하지 않는다. 출력에는 version, 템플릿 ID, 크기, 오류 위치(예: `IMG-03.composition.pose[2]`)만 나오고 문구는 나오지 않는다. 그래서 비공개 파일을 검사해도 로그에 문구가 남지 않는다.
- 종료 코드: 0 통과, 1 불합격, 2 사용법 오류. images.py가 botocore를 불러오므로 서비스 .venv(또는 requirements.txt로 만든 venv)의 python으로 실행한다.

### 운영 적용 절차 (MN56, 관리자 승인 후)

설정 변경과 재시작은 별도 승인을 받은 뒤에만 한다. 아래 순서대로 진행한다. 비밀 값은 출력하지 않는다.

1. **사전 검사(무료, 오프라인):** 저장소 체크아웃의 이 디렉터리에서 준비한 파일을 검사한다. `/opt/mn56-image/.venv/bin/python -EsB check_templates.py <준비한 파일> --blocklist /opt/mn56-image/blocklist.json`. blocklist.json과 templates.json은 0644라 sudo가 필요 없다. 결과가 `ok`이고 ID 목록이 기대와 같아야 다음으로 간다.
2. **백업:** `sudo cp -p /etc/mn56-image/service.env /etc/mn56-image/service.env.bak-<날짜>-pre-templates`. 현재 설치 디렉터리(`readlink -f /opt/mn56-image`)를 기록한다.
3. **파일 위치와 권한:** `sudo install -o root -g root -m 0644 <준비한 파일> /opt/mn56-image/templates.json`. 링크를 따라 현재 설치 디렉터리(`/opt/.mn56-image-<sha>`)에 들어간다. 비밀이 아니고 DynamicUser가 읽어야 하므로 /etc/mn56-image(0700)가 아니라 여기에 0644로 둔다. 다시 검사한다: `/opt/mn56-image/.venv/bin/python -EsB check_templates.py /opt/mn56-image/templates.json --blocklist /opt/mn56-image/blocklist.json`.
4. **env 설정:** service.env에 `IMAGE_TEMPLATES=/opt/mn56-image/templates.json` 한 줄을 둔다(링크 경로만 쓴다). 이미 빈 IMAGE_TEMPLATES 줄이 있으면 그 줄을 바꾸고, 없으면 추가한다. 파일 내용을 화면에 출력하지 않는다. `sudo grep -c '^IMAGE_TEMPLATES=' /etc/mn56-image/service.env`가 1이어야 한다.
5. **서비스가 읽는지 확인(무료):** 서비스와 같은 환경으로 로더만 실행한다. `sudo systemd-run --pipe --wait --collect -p EnvironmentFile=/etc/mn56-image/service.env -p WorkingDirectory=/opt/mn56-image /opt/mn56-image/.venv/bin/python -EsB -c 'import os, images; v, t = images.load_templates(os.environ["IMAGE_TEMPLATES"]); print(v, sorted(t))'`. version과 ID 목록만 출력된다.
6. **재시작:** `sudo systemctl restart mn56-image` 후 `systemctl is-active mn56-image`가 active이고, `systemctl show -p NRestarts mn56-image`가 늘지 않으며, `journalctl -u mn56-image -n 20`에 "Invalid service configuration"이 없어야 한다. `ss -ltn`에서 127.0.0.1:8787만 열려 있어야 한다.
7. **확인용 무료 호출:** 파일에 **없는** ID로 템플릿 요청을 한 번 보낸다. 새 키라도 원장 행을 만들지 않고 fal을 부르지 않는다. 호출자 토큰은 환경에서만 읽고 출력하지 않는다.

    ```sh
    sudo systemd-run --pipe --wait --collect -p EnvironmentFile=/etc/mn56-image/service.env \
      /opt/mn56-image/.venv/bin/python -IB -c '
    import json, os, urllib.error, urllib.request
    token = next(iter(json.loads(os.environ["IMAGE_CALLERS"]).values()))
    req = urllib.request.Request("http://127.0.0.1:8787/v1/images", method="POST",
        data=b"{\"mode\":\"template\",\"template\":\"example-not-installed\"}",
        headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                 "Idempotency-Key": "templates-check-free-1"})
    try:
        print(urllib.request.urlopen(req, timeout=10).status)
    except urllib.error.HTTPError as e:
        print(e.code, e.read().decode())'
    ```

    `400 {"error": "unknown_template"}`이면 정상이다. 이 응답은 fal과 정책 준비가 끝난 뒤에만 나온다. 503 model_unavailable이면 준비가 안 된 것이니 롤백한다. 등록된 ID로 보내는 요청은 **실제 생성(유료)** 이므로 이 단계에서 하지 않는다. 템플릿별 첫 생성은 비용 승인을 따로 받는다(fal 기준 1MP당 $0.021, 건당).
8. **롤백:** 백업한 service.env를 되돌리고(`sudo cp -p /etc/mn56-image/service.env.bak-<날짜>-pre-templates /etc/mn56-image/service.env`) `sudo systemctl restart mn56-image`한다. 템플릿 요청은 다시 400 unknown_template이 되고 자유 프롬프트는 그대로 동작한다. templates.json은 남겨 둬도 된다. jobs.db는 건드리지 않는다. 이미 만든 작업의 metadata(template_id, template_version)는 그대로 남는다.
9. **이후 재배포:** 새 설치 디렉터리를 만들 때 templates.json도 복사한다. 빠뜨리면 IMAGE_TEMPLATES가 없는 파일을 가리켜 서비스가 기동하지 않는다.

금지 목록은 IMAGE_BLOCKLIST가 가리키는 JSON({"version", "terms", "combinations"})이며 필수다. blocklist.example.json은 형식만 보여 주는 최소 예시다. 운영 목록(카테고리: 성적 콘텐츠·미성년자 성적 표현, 폭력·유혈·자해, 혐오·차별, 실존 인물·사칭, 저작권 캐릭터·브랜드·화풍, 불법 행위, 개인정보, 프롬프트 우회)은 사용자가 정하고 **저장소에 커밋하지 않는다**. MN56에서만 /opt/mn56-image/blocklist.json(root 소유, 서비스가 읽을 수 있는 0644)으로 배포하며, .gitignore가 blocklist.json과 초안 blocklist.draft.json을 막는다. 검사는 공백·구두점을 지운 부분 문자열 일치라서 짧은 단어는 오탐이 크다(예: 고어→고어텍스, 로리→칼로리). 짧은 단어는 combinations로만 쓴다. 두 파일 모두 비밀이 아니고 DynamicUser가 읽어야 하므로 /etc/mn56-image(0700)가 아니라 /opt/mn56-image에 root 소유 0644로 둔다. 변경은 서비스 재시작 후 적용된다.

## 정책 D64 반영

- 모델은 fal FLUX.2 [dev] LoRA 엔드포인트(fal-ai/flux-2/lora) 하나다. 현재 fal 키의 허용 모델은 fal-ai/flux-2-trainer-v2와 fal-ai/flux-2/lora뿐이다.
- 생성(추론)은 fal에서만 한다. MN56이나 다른 GPU에서 LoRA로 직접 추론하는 코드는 없고 만들지 않는다. 가중치는 키 형식 검사(.safetensors, 상대 경로, .. 금지)까지만 한다.
- LoRA 출처는 아래 셋 중 정확히 하나만 설정한다. 둘 이상 있거나 모두 없으면 새 생성은 503이다.
  - IMAGE_LORA_R2_KEY(현재 ggyaal-illustrator/styles/first/v0001/adapter/model.safetensors): 제출 직전 그 한 번을 위해 600초(상한 900초) R2 서명 GET URL을 만들어 fal의 loras.path로만 넘긴다(사용자 승인). 이 URL은 로그, 응답, DB, PNG·R2 메타데이터, 오류 메시지에 남기지 않으며 Fal 객체에도 보관하지 않는다. 같은 키 재시도는 재제출하지 않으므로 다시 서명하지 않는다. R2 토큰은 이 객체와 illustrations/에 대한 GET·HEAD·PUT 범위만 필요하다.
  - IMAGE_LORA: 쿼리·사용자 정보·포트가 없는 https://*.fal.media URL(fal 학습 결과 URL)만 허용한다.
  - IMAGE_LORAS(조합): 한 그림체에 R2 LoRA 2~3개를 각자 scale로 함께 적용한다. 형식은 `버전:scale:R2키`를 쉼표로 이은 것이다. 예: `v0001:0.8:ggyaal-illustrator/styles/first/v0001/adapter/model.safetensors,v0002:0.4:ggyaal-illustrator/styles/first/v0002/adapter/model.safetensors`. scale은 0 초과 2 이하(소수 2자리까지), 버전과 키는 서로 달라야 한다. 형식이 틀리면 503이다. 제출마다 키별로 IMAGE_LORA_R2_KEY와 같은 600초 서명 URL을 만들어 `loras: [{path, scale}, …]`로 순서대로 보낸다. [fal 스키마](https://fal.ai/api/openapi/queue/openapi.json?endpoint_id=fal-ai/flux-2/lora)는 최대 3개, scale 0~4를 받는다. [요금](https://fal.ai/models/fal-ai/flux-2/lora)은 LoRA **합계** 크기가 2 GB를 넘을 때만 할증(2~3 GB 1.5배 …)하므로 합계 크기를 확인하고 IMAGE_COST_CENTS를 그에 맞춘다.
  - 조합일 때 응답·PNG·DB 메타데이터의 lora_version과 R2 메타데이터 lora-version은 IMAGE_LORAS에서 만든 `v0001:0.8+v0002:0.4` 형식이다. IMAGE_LORA_VERSION은 비우거나 같은 값이어야 하며, 다르면 새 생성은 503이다. 조합 표기는 IMAGE_LORAS 없이 IMAGE_LORA_VERSION에 쓸 수 없다.
- **LoRA R2 키 만드는 법:** illustrator가 가중치를 `styles.prefix(<버전>)` 아래에 저장하므로 키는 `ggyaal-illustrator/styles/first/<스타일 버전>/adapter/model.safetensors`다. v0001은 `ggyaal-illustrator/styles/first/v0001/adapter/model.safetensors`, v0002는 `ggyaal-illustrator/styles/first/v0002/adapter/model.safetensors`다. 접두어 없는 `adapter/model.safetensors`는 버킷에 없는 키다. preflight의 HEAD는 404(lora_object not_found)이고, 서비스는 HEAD 없이 서명만 하므로 fal이 가중치를 받아오는 단계에서 모든 생성이 실패한다. 버전을 바꿀 때는 IMAGE_LORA_R2_KEY와 IMAGE_LORA_VERSION을 같은 버전으로 함께 바꾸고, 재시작 전에 preflight의 lora_object가 present인지 확인한다.
- preflight도 IMAGE_LORA_R2_KEY(조합이면 IMAGE_LORAS의 모든 키)로 해당 객체를 HEAD만 한다. 조합은 모든 키가 있을 때만 present이고, IMAGE_LORA_R2_KEY와 함께 있거나 형식이 틀리면 invalid_key다. service.env에 fal.media URL을 쓰는 경우 IMAGE_LORA_R2_KEY는 점검 전용 환경에만 둔다.
- 그림체 ID(IMAGE_STYLE_ID), LoRA 버전(IMAGE_LORA_VERSION), 트리거 단어(IMAGE_LORA_TRIGGER, 현재 ggyaal_starlit)는 설정값이다. 하나라도 없으면 새 생성은 503 model_unavailable이다.
- fal 키는 서버 환경 파일에만 있고 응답·로그에 나오지 않는다.
- 생성한 그림으로 학습하지 않는다. 모든 결과에 training_use=prohibited(R2: training-use)를 남긴다. fal 서면 확인 전에는 결과물을 학습 데이터 경로로 옮기지 않는다.

## 기본 모델 시험(trial) 경로 영향

trial.py의 BaseTrial은 fal-ai/flux-2(LoRA 없는 기본 모델)를 호출한다. 현재 fal 키 허용 목록에 이 모델이 없어 실행하면 제출 단계에서 403이 난다. 이 경우 원장에는 예약만 남고 submission_unknown으로 멈추므로, 실행 전 키 허용 목록에 fal-ai/flux-2를 추가하거나 시험을 취소해야 한다. 이번 변경은 trial이 운영 정책을 타지 않도록 TrialPolicy(고정 프롬프트, 기존 sha256(prompt) 멱등 지문, 메타데이터·한도 없음, 100센트 상한)를 명시적으로 넘기게 한 것뿐이다. 시험 순서와 원장 형식은 그대로다.

## 배포 전 확인 사항

1. [fal FLUX.2 dev LoRA](https://fal.ai/models/fal-ai/flux-2/lora)와 [스키마](https://fal.ai/models/fal-ai/flux-2/lora/api)의 loras.path, scale=1, image_size 프리셋, seed, enable_safety_checker, num_inference_steps, guidance_scale, acceleration, enable_prompt_expansion, PNG 1장을 사용한다. 2026-12-22 공개 OpenAPI(queue/openapi.json?endpoint_id=fal-ai/flux-2/lora)에서 입력 이름과 기본값(steps 28, guidance 2.5, acceleration regular, prompt expansion false, safety checker true)과 has_nsfw_concepts(array[bool]) 출력을 확인했다. 기본값이 바뀌어도 같은 시드 결과가 유지되도록 명시해서 보낸다. [Queue](https://docs.fal.ai/model-apis/model-endpoints/queue) 제출은 한 번만 한다. fal 내부 재시도는 별개다. 결과 다운로드는 HTTPS fal.media 하위 도메인까지 허용한다. 운영 전 실제 Ggyaal 가중치의 기반 모델, 해시, 크기, 접근 가능 기간과 학습 완료 상태를 확인한다.
2. 운영 공급 제안(미적용) — 관리자 승인 후 필요한 FAL_KEY, R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET만 선별해 아래 서비스 전용 필수 파일에 함께 공급한다. 상위 디렉터리와 파일은 root 소유로 각각 0700, 0600을 권장한다. systemd가 시작할 때마다 읽으며 파일이나 필수 인증값이 없으면 기동하지 않는다. 점검 종료 시 삭제되는 /run/ggill-check 파일을 복사하거나 관리자 환경 전체를 공유하지 않는다. 재부팅 시 파일 공급 여부와 전용 비공개 버킷의 GET/HEAD/PUT 범위를 확인한다. 공개 도메인은 사용하지 않는다. [R2 조건부 PUT](https://developers.cloudflare.com/r2/api/s3/conditional-operations/)과 [SigV4 GET](https://developers.cloudflare.com/r2/api/s3/presigned-urls/)을 사용한다.
3. 보호된 /etc/mn56-image/service.env에 IMAGE_CALLERS(고정 호출자 이름에서 서로 다른 무작위 32자 이상 ASCII 토큰으로 매핑한 JSON), IMAGE_MODEL(정확히 fal-ai/flux-2/lora), IMAGE_LORA(검증된 fal.media 가중치 URL) 또는 IMAGE_LORA_R2_KEY(R2 버킷 상대 경로, 예: ggyaal-illustrator/styles/first/v0001/adapter/model.safetensors, 둘 중 하나만), IMAGE_STYLE_ID, IMAGE_LORA_VERSION, IMAGE_LORA_TRIGGER, IMAGE_BLOCKLIST, IMAGE_TEMPLATES(선택), IMAGE_DAILY_PER_CALLER, IMAGE_DAILY_TOTAL을 설정한다. 생성 설정은 선택이며 비우면 기본값을 쓴다: IMAGE_STEPS(정수 4–50, 기본 28), IMAGE_GUIDANCE(0–20, 소수 3자리까지, 기본 2.5), IMAGE_ACCELERATION(none/regular/high, 기본 regular), IMAGE_PROMPT_EXPANSION(true/false, 기본 false). 범위를 벗어나면 서비스가 기동하지 않는다. 프롬프트 확장을 켜면 fal이 금지어 검사 이후에 프롬프트를 바꾸므로 끈 상태를 유지한다. 이름 변경은 멱등 범위를 바꾼다. 설정·학습·키 변경은 관리자만 수행한다.
4. IMAGE_BUDGET_CENTS와 IMAGE_COST_CENTS는 기본 0이다. 각각 DB 전체 누적 승인 한도와 건별 보수적 예약액(USD 센트 정수)이다. 문서 조회 시 MP당 $0.021에 2GB 초과 LoRA 할증이 있어 최소 6센트로 제한했다. 실제 과금 단위·반올림·가중치 할증을 재확인하고 상한 이상으로 설정한다. 이 원장은 실제 청구 조회를 대체하지 않는다. 기존 승인·요청 ID를 대조하고 기존 작업을 신규 키로 재입력하지 않는다. 초과분은 별도 승인 전까지 차단한다.
5. 배포 승인 후 아래 "배포 절차"대로 설치한다. 127.0.0.1:8787만 수신한다. 상태 디렉터리(DynamicUser라 실제 경로는 /var/lib/private/mn56-image, jobs.db가 있다)의 SQLite와 파일 잠금은 단일 로컬 디스크 전용이다. 디스크 용량과 접근을 보호하고 DB 삭제·과거 백업 복원·버킷 변경 시 중복 청구나 경로 유실 위험이 있으므로 먼저 중지하고 원장을 대조한다. 롤백은 아래 "롤백"을 따르며 상태를 보존한다. 실검증은 별도 승인된 한 건으로 완료 및 URL 만료, 동일 키 재조회, 청구를 확인한다.

## 배포 절차 (MN56 실제 구조)

- **설치 디렉터리** 커밋마다 기존 설치 링크와 같은 상위 디렉터리에 `.mn56-image-<sha>`(커밋 해시 앞 12자리)를 새로 만든다. requirements.txt, templates.json, blocklist.json과 전용 .venv를 준비한다. 설치 파일은 root 소유로 서비스가 읽을 수 있어야 한다. 별도 운영자 점검 환경에는 preflight.py도 포함한다.
- **필수 Python 파일** `artwork.py`, `service.py`, `providers.py`, `images.py`, `references.py`를 항상 함께 설치한다. 참조가 꺼져 있어도 하나라도 빠지면 기동에 실패한다.
- **참조 활성화 시 추가** 같은 커밋의 hand-edit에서 `fal_edit.py`를 가져와 필수 파일 옆에 설치한다. 누락하면 가격 검증에 실패한다.
- **링크:** `/opt/mn56-image`는 현재 디렉터리를 가리키는 심볼릭 링크다. 유닛 파일(WorkingDirectory, ExecStart)과 IMAGE_BLOCKLIST·IMAGE_TEMPLATES는 링크 경로만 쓴다. 새 버전은 새 디렉터리를 다 준비한 뒤 링크만 바꾸고 `systemctl restart mn56-image`로 적용한다. 이전 디렉터리는 코드 롤백용으로 남겨 두며, 링크를 되돌리고 재시작하면 이전 버전으로 돌아간다. blocklist.json과 templates.json은 저장소에 없으므로 새 디렉터리에 직접 복사한다.
- **유닛:** 저장소의 mn56-image.service를 설치하고 `systemctl enable --now mn56-image`로 시작한다. 시작 후 `ss -ltn`에서 127.0.0.1:8787만 열렸는지 확인한다.
- **비밀 값:** /etc/mn56-image(0700)의 service.env(0600)에만 둔다. R2 값을 넣을 때 쓰는 임시 입력 스크립트 `set-r2.sh`는 입력을 마친 즉시 삭제한다. 값을 명령 인자, 셸 기록, 로그, 다른 파일에 남기지 않는다.
- 비밀 값이 필요한 점검 코드는 값을 출력하지 않도록 `sudo systemd-run --pipe --wait --collect -p EnvironmentFile=/etc/mn56-image/service.env /opt/mn56-image/.venv/bin/python -IB <스크립트>`처럼 환경 파일을 프로세스에만 주입해 실행한다.
- 한도(IMAGE_DAILY_PER_CALLER, IMAGE_DAILY_TOTAL, IMAGE_BUDGET_CENTS)는 기본 0이라 설정 전에는 새 생성이 닫혀 있다. 승인된 값으로만 올린다.

## 롤백

- **즉시 차단:** service.env의 IMAGE_DAILY_PER_CALLER와 IMAGE_DAILY_TOTAL을 0/0으로 바꾸고 `systemctl restart mn56-image`한다. 새 작업은 fal 제출 전에 거부된다(보통 429 daily_limit, 그보다 먼저 판정되는 400·403·503일 수도 있다). 같은 키 재시도는 새 작업이 아니므로 진행 중 작업의 조회와 URL 재발급은 계속 동작해 이미 청구된 작업을 정리할 수 있다.
- **완전 제거:** `systemctl disable --now mn56-image`로 중지한 뒤 유닛 파일을 지우고 `systemctl daemon-reload`한다. `/opt/mn56-image` 링크와 `/opt/.mn56-image-<sha>` 디렉터리를 지운다. /etc/mn56-image의 처리는 관리자가 정한다.
- **jobs.db는 지우지 않는다.** 롤백과 제거 모두 상태 디렉터리(/var/lib/private/mn56-image)를 그대로 둔다. jobs.db는 예산 원장, 멱등 키, fal 요청 ID 기록이라 지우거나 과거 백업으로 되돌리면 같은 작업이 다시 제출되어 중복 청구가 날 수 있다.

## 배포 전 읽기 전용 점검 준비

승인된 운영자가 점검에 필요한 값만 별도로 프로세스 환경으로 주입한 경우에만 전용 CLI `.venv/bin/python -EsB preflight.py --read-only`를 사용할 수 있다. 서비스 시작이나 HTTP 요청으로는 실행되지 않는다. 운영 환경 파일 자체를 파싱하거나 출력하지 않는다. 인자 누락은 통신 없이 종료 코드 2로 끝난다. 점검 시 세 항목 모두 성공하면 0, 일부 미확인은 1이다.

| 항목 | 허용된 요청 | 해석 |
|---|---|---|
| fal_auth | api.fal.ai의 모델 요청 이력 GET, 무인증 거부 후 키 인증 | 200만 authenticated. 403은 조회 권한 부족일 수 있다. 이력 본문을 읽지 않으며 생성 권한이나 잔액을 보증하지 않는다. |
| r2_bucket | 기존 R2_BUCKET에 HeadBucket | reachable은 버킷 조회 성공만 의미한다. |
| lora_object | 같은 버킷에서 관리자가 명시한 IMAGE_LORA_R2_KEY에 HeadObject | 키가 없으면 not_configured. 버킷 확인 후 객체 404만 not_found다. 403이나 연결 오류로 부재를 단정하지 않는다. |

IMAGE_LORA_R2_KEY는 버킷 상대 경로다. 운영자가 IMAGE_LORA와 동일한 대상인지 따로 확인해야 한다. 임의 URL을 따라가거나 객체를 다운로드하지 않는다. present도 학습 완료, 파일 무결성, 추론 호환성을 보증하지 않는다. 현재 완료된 가중치는 미확인이다. 점검 결과는 CLI에 상태 코드만 표시하며 공개 상태 엔드포인트는 제공하지 않는다. 테스트에는 합성 응답과 가짜 가중치 URL만 사용한다.

## 초기 생성·저장 시험 계획 (운영과 분리, 아직 실행 금지)

- 이 작업만 담당한다. 초기 시험 전체 승인 상한은 누적 USD 1이다. 운영 예산은 0으로 둔다. trial.py는 시작 명령이 없는 별도 모듈이며 운영 설치 대상에서 제외한다. 로컬 검증은 `timeout 30 .venv/bin/python -B -m unittest -v test_trial`로 한다.
- 매니저가 무료 연결 실사 결과를 전달한 뒤에만 진행한다. 인증·버킷 조회 성공, 공개 도메인 비활성화와 비공개 설정, R2 Standard 무료 잔여량, 가중치 부재 또는 미설정을 각각 확인한다. 불확실하면 중단한다. 요청 이력 GET 인증 점검은 이력 대조를 대신하지 않는다.
- 기존 승인과 fal 대시보드의 해당 시험 요청 ID, 청구액, 진행 중 요청, 로컬 원장을 대조한다. 담당자가 검증한 결과만 trial.run의 manager_checks, prior_ids, prior_cents에 전달한다. 이 함수는 외부 이력을 자동 조회하지 않는다. 최초에는 관련 ID가 없고 기사용액이 0이어야 한다. 복구는 원장에 기록된 ID 1개와 정확히 일치해야 한다. 불일치·제출 불명·청구 불명은 수동 대조 전까지 중단한다.
- [기본 FLUX.2 dev](https://fal.ai/models/fal-ai/flux-2) [입력 규격](https://fal.ai/models/fal-ai/flux-2/api)에 맞춰 별도 BaseTrial에만 fal-ai/flux-2를 명시한다. LoRA 없이 512×512 PNG 1장이다. MP당 $0.012로 0.262144MP를 1MP로 올려 예상 상한 $0.012, 내부 추정은 2센트로 올림한다. [R2 Standard](https://developers.cloudflare.com/r2/pricing/) 무료 범위 내 추가 비용 $0을 전제한다. 실제 과금 보장은 아니므로 직전 가격과 잔여량을 다시 확인한다.
- 이 작업의 단일 보호 영속 디렉터리와 고정 키 mn56-initial-v1을 계속 사용한다. 첫 제출 전 원장에 100센트 전액을 한 번 예약해 추가 생성을 막는다. 예약은 청구액이 아니다. DB를 초기화하거나 다른 디렉터리에서 재실행하지 않는다. 저장 장애는 기존 PNG로만 복구한다.
- 성공 조건은 동일 객체 경로, 서명 없는 S3 GET 401·403 또는 InvalidArgument 400(ArgumentName 또는 해당 필드가 없을 때 Message가 정확히 Authorization), 300초 서명 GET 200과 PNG SHA-256 일치다. 이 검사는 별도 공개 도메인 유무나 실제 만료까지 보장하지 않는다. URL·키·본문을 기록하지 않는다. base_only_verified는 기본 모델 시험만 의미한다. 실제 LoRA 적용, 학습, 운영 배포는 포함하지 않는다.

### 별도 승인 범위

fal_once.py는 MN56의 기존 보호 파일에서 FAL_KEY만 선택하여 인증 GET을 한 번 보낸다. 사전 익명 조회, 재시도, 리디렉션, 본문 읽기와 R2 접근은 없다. trainer_totals.report는 별도 승인된 기간의 학습 이력과 청구만 집계한다. 인증 점검을 반복하지 않는다. 두 파일은 운영 API에 설치하지 않는다. [계정 범위](https://fal.ai/docs/documentation/setting-up/authentication)는 키 발급 계정에 한정된다. [요청 이력](https://fal.ai/docs/platform-apis/v1/models/requests/by-endpoint)과 [청구 이벤트](https://fal.ai/docs/platform-apis/v1/models/billing-events)는 각각 독립된 권한이 필요하다. 전체 페이지를 확인하지 못하면 미확인으로 처리한다. 인증 성공만으로 모델별 조회나 비용 조회를 보증하지 않는다.

## 비공개 원화 참조 (기본 OFF)

아래는 이전 구현의 기록이다. R-21 정책에서 새 참조 편집 요청은 차단한다.

기존 free 요청에만 `reference_id`를 추가한다. 예시는
`{"mode":"free","prompt":"Keep the lighting, change the shapes","reference_id":"sample-01"}`이다.
개별 원화가 있으면 그 ID와 유지할 특징을, 없으면 화풍용 ID와 바꿀 대상을 명시한다.
화풍만 분리하거나 얼굴·세부 형태를 보존한다는 보장은 없다. 다른 원화의 특징이 섞일 수 있어
비공개로 대조한 뒤 게시 여부를 결정한다. ID는 결과 PNG에도 기록되므로 개인 정보를 넣지 않는다.
모든 기존 인증 호출자가 등록 ID를 사용할 수 있다. URL·업로드·look 변경은 받지 않는다.

### fal 공식 문서 대조 (2026-12-31)

[fal 입력과 가격](https://fal.ai/models/fal-ai/flux-2/lora/edit/api) 기준 참조 최대 4장,
LoRA 최대 3개(각 0~4), 정수 seed, 출력 각 변 512~2048 또는 프리셋을 지원한다.
guidance_scale은 문장 반영 정도다. 별도 참조 유사도 조절 필드는 명시되지 않았다.
응답의 `has_nsfw_concepts`는 필수 불리언 배열이다. 누락 시 안전 판정을 할 수 없어 결과를 폐기한다.
입력마다 과금되며 여러 그림의 역할 분리는 검증되지 않았다. 첫 비교에서 원화별 영향을 구분하고 예약액을 고정하기 위해
여기서는 참조 1장, square_hd 출력 1장, 기존 기본 배합 1.0 + 0.3과 서버 난수를 사용한다.
입출력 MP당 $0.021, 입력 1MP 조정, LoRA 합계 2GB 초과 시 최대 5GB까지 1.5~2.5배다.
공식 예시에 따른 할증 전 예상액은 $0.042다. 예약은 hand-edit 방식으로 1024²를
입출력 각각 2MP로 올리고 최대 할증을 적용해 21센트다. 실제 청구는 별도 대조한다.
새 요청은 가격 API에서 해당 모델의 USD 단위와 단가가 일치해야 진행한다.
기존 일일 한도와 누적 예산을 공유한다. 결과 metadata에 reference_id, loras, seed,
unit_usd, estimated_usd, reserved_cents를 남긴다.

[플랫폼 헤더](https://fal.ai/docs/documentation/model-apis/common-parameters)와
[보관 정책](https://fal.ai/docs/documentation/model-apis/media-expiration)을 기준으로 다음을 구분한다.

- 요청 이력의 JSON 입출력은 기본 90일이다. 편집은 `X-Fal-Store-IO: 0`으로 이력 본문 저장을 끄고
  `X-Fal-No-Retry: 1`로 큐 자동 재시도를 막는다. 원화는 JSON 안의 데이터 URI로 전달하며 별도 CDN 업로드를 하지 않는다.
  처리 중 임시 사본의 수명, 모델 측 로그 보관 기간 및 즉시 완전 삭제 여부는 미확인이다.
- 2026-12-31 [fal 큐 경로 제출 명세](https://fal.ai/docs/api-reference/inference-api/queue/submit-path.md)와
  [보관 정책의 큐 예시](https://fal.ai/docs/documentation/model-apis/media-expiration.md)를 확인했다.
  참조 편집 큐 POST에만 `X-Fal-Object-Lifecycle-Preference: {"expiration_duration_seconds":3600}`을 보내
  생성 파일의 보관 기간을 1시간으로 요청한다. 문장 생성에는 보내지 않는다.
  실제 만료 시각과 삭제 이행, 입력 원화 임시 사본과 모델 로그의 보관 기간은 미확인이다.
  활성화 전 운영자가 계정의 보관 기간과 삭제 권한, 모델의 처리 범위를 확인하고 동의를 받아야 한다.
- 같은 키와 본문으로 완료까지 조회한다. 조회가 멈추면 fal 결과 수집도 멈춘다.
  PNG 검증과 표시 후 로컬 원장에 저장한 다음 R2로 복사한다. storage_pending부터는 로컬 사본으로 복구한다.
  서비스는 5분마다 이 버전에서 큐 등록 후 30분이 지난 미수집 참조 작업 수만
  `warning reference_uncollected`로 기록한다. 경고 시 기존 키로 즉시 조회한다.
  큐 대기 시간과 파일 보관 시간은 다르다. 결과 CDN의 403·404·410은 큐 등록 후 1시간 미만이거나
  등록 시각이 없으면 503 queued로 응답한다. 같은 키로 다시 조회하고 403이면 권한도 확인한다.
  등록 후 1시간 이상 경과한 뒤 같은 오류를 받으면 실제 삭제 여부와 관계없이
  최종 오류 HTTP 410 (`reference_output_gone`)으로 기록한다. 큐 상태·결과 JSON 조회의 404는 시간이 지나도 503 queued다.
  다운로드가 거부되면 `download_failed <작업 ID> <HTTP 상태>`만 기록한다. 상태가 200이면 크기 초과다.
  URL, 본문, 인증정보는 남기지 않는다. 시간 초과처럼 응답이 없는 오류에는 상태 코드가 없다.
  다른 전송 오류는 만료로 단정하지 않는다.
  예약액은 유지되며 기존 키로 다시 생성하지 않는다. 청구 확인 전 새 키로 재제출하지 않는다.
- 작업 완료 후 운영자는 `DELETE https://api.fal.ai/v1/models/requests/{request_id}/payloads`로 요청 본문과 연결된 출력 CDN 파일을 삭제하고 결과를 확인한다.
  입력 CDN 파일은 제외된다. 본문 저장을 끈 경우에도 출력 연결이 유지되는지는 미확인이다.
  개별 소유 파일은 [CDN 삭제 안내](https://fal.ai/docs/documentation/model-apis/fal-cdn)에 따라
  `assets:write` 권한으로 `POST https://rest.fal.ai/storage/files/delete`에 `file_url`을 전달한다.
  이 서비스는 삭제를 자동 실행하지 않는다. 로컬 원화와 별도 저장소의 결과는 fal 삭제 대상에 포함되지 않는다.

### 설치와 되돌리기

1. 배포 승인 후 위 배포 절차의 필수 파일과 참조용 추가 파일을 설치한다. 서비스는 fal_edit.py를 단가 검증·예약 계산에만 사용하고 그 안의 키 파일 함수는 호출하지 않는다.
   편집 키는 아래 "편집 전용 키 배포"를 따른다. 운영자가 편집 키의 편집 모델·가격 조회 허용 여부,
   입력 이미지 외부 처리 동의, LoRA 크기와 예산 여유를 확인한다. 키 값은 출력하지 않는다.
2. 서비스 상태 디렉터리 아래 references 디렉터리(0700)에 서비스가 읽을 수 있는
   `<ID>.png`(0600, 링크 금지)를 준비한다. 1024² RGB 8비트, 비인터레이스,
   부가 청크 없는 PNG, 최대 5 MiB다. 준비한 파일의 SHA-256을 계산하고
   IMAGE_REFERENCES에 ID(영숫자·밑줄·하이픈 1~64자)에서 소문자 64자리 해시로 가는
   JSON 객체를 설정한다. 변경 시 새 ID를 쓴다. 원화와 등록표는 저장소 밖에 둔다.
   DynamicUser의 숫자 UID를 고정하지 않는다. 기본 OFF로 먼저 기동해 만든 상태 디렉터리의 소유자·그룹을
   그대로 적용한다. 아래는 승인된 운영자가 STATE에 실제 상태 디렉터리, SOURCE에 준비한 사본,
   ID에 검증한 신규 ID를 지정한 뒤 실행할 예시다. 서비스가 읽을 수 있는지 재시작 후에도 확인한다.

   ```sh
   set -eu
   : "${STATE:?}" "${SOURCE:?}" "${ID:?}"
   case "$ID" in *[!A-Za-z0-9_-]*) exit 1 ;; esac
   test "${#ID}" -le 64
   dir="$STATE/references"
   file="$dir/$ID.png"
   sudo test ! -L "$dir"
   sudo install -d -m 0700 "$dir"
   sudo chown --reference="$STATE" "$dir"
   sudo test ! -e "$file"
   sudo test ! -L "$file"
   sudo install -m 0600 "$SOURCE" "$file"
   sudo chown --reference="$STATE" "$file"
   sudo sha256sum "$file"
   ```

3. 활성화 전에 같은 키와 본문으로 R2 저장 완료까지 조회할 호출자를 확보한다.
   서비스는 자동 수집하지 않는다. 제출 시간 초과로 큐 등록을 확인하지 못한 작업은 미수집 경고에서
   빠지므로 운영자가 fal 이력과 청구를 수동 대조한다.
   IMAGE_REFERENCES를 먼저 준비한다. IMAGE_REFERENCE_ENABLED=true인데 등록표가 없으면 문장 생성을 포함한 서비스 전체가 기동하지 않는다.
   아래 무료 점검과 별도 활성화 승인 후 기능을 켜고 재시작한다. 미등록 ID의 400을 먼저 확인한다.
   hand-edit와 같이 검증한 바이트만 PNG 데이터 URI로 fal에 보내며 LoRA는 단기 서명한다.
   [큐 옵션](https://docs.fal.ai/model-apis/model-endpoints/queue)으로 입력·출력 본문 저장과
   자동 재시도를 끈다. HTTP 본문과 서명 URL은 로깅하지 않는다. 결과 미디어 보관은 별개다.
   제출 불명 시 예약을 유지하고 청구를 확인한다. 새 키로 재전송하지 않는다.
4. 중단하려면 IMAGE_REFERENCE_ENABLED를 제거하고 재시작한다. 신규 편집은 차단되고
   기존 키 조회는 유지된다. 진행 중인 작업을 정리한 뒤 필요하면 기존 릴리스로 복귀한다.
   원장과 상태 디렉터리는 보존한다.

### 편집 전용 키 배포

참조 생성의 가격 조회, 제출, 큐 상태와 결과 조회는 `FAL_EDIT_KEY`만, 문장 생성은 `FAL_KEY`만 사용한다.
서로 대신 쓰지 않는다. 결과 파일 다운로드에는 어느 키도 보내지 않는다. 재시작 뒤에는 원장 metadata의
`reference_id`로 참조 작업을 구분하므로 기능을 끈 뒤에도 진행 중인 참조 작업은 편집 키로 조회한다.
기능이 꺼져 있으면 `FAL_EDIT_KEY` 없이도 기동한다. 켜져 있는데 키가 없으면 참조 요청만 503이다.

승인된 운영자는 `APP`, `SERVICE_ENV`, `STATE`에 각각 신뢰할 수 있는 설치 디렉터리, 서비스 환경 파일,
상태 디렉터리의 절대 경로만 지정한다. 설치 파일은 root만 변경할 수 있어야 하며 설정 디렉터리는 root 소유 0700으로 유지한다.
환경 파일은 한 줄에 한 항목씩 `NAME=value` 형식으로 관리하고 동시에 수정하지 않는다. 셸 추적과 코어 덤프를 끈다.
아래 단계는 순서대로 진행한다. 배포·키 이전, 무료 점검, 활성화는 각각 관리자 승인이 필요하다.

**1단계. 기본 OFF로 재시작.** `IMAGE_REFERENCE_ENABLED`가 없는 상태에서 새 릴리스와 참조용 추가 파일을 설치하고
재시작한다. 기존 문장 작업의 저장 결과 조회를 확인한다. 전환 전 구버전의 진행 중인 참조 작업은 먼저 수집하고 청구를 대조한다.

**2단계. 편집 키만 옮기기.** hand-edit가 쓰는 기존 보관 파일에서 `FAL_EDIT_KEY` 한 줄만 service.env로 복사한다.
원본은 hand-edit가 계속 쓰므로 그대로 둔다. 두 파일 모두 root 소유 0600 일반 파일이어야 하며 링크면 거부한다.
다른 항목은 바꾸지 않는다. 키를 화면, 명령 인자, 셸 기록에 쓰지 않도록 편집기나 `cat`, `grep`, `echo` 대신 아래만 사용한다.

```sh
set -eu
set +x
ulimit -c 0
cd "${APP:?}"
sudo .venv/bin/python -EsB - "${SERVICE_ENV:?}" <<'PY'
import os, re, stat, sys
import fal_edit
path = sys.argv[1]
try:
    key = fal_edit.edit_key()
    if not re.fullmatch(r"[A-Za-z0-9._:/+=-]+", key):
        raise ValueError
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if (info.st_uid != os.geteuid() or info.st_nlink != 1
                or info.st_mode != stat.S_IFREG | 0o600):
            raise ValueError
        lines = source.read().rstrip(b"\n").split(b"\n")
    if any(line.endswith(b"\\") or (line.strip() and not line.startswith(b"#")
            and not re.match(rb"[A-Z][A-Z0-9_]*=", line)) for line in lines):
        raise ValueError
    lines = [line for line in lines if not line.startswith(b"FAL_EDIT_KEY=")]
    lines.append(b"FAL_EDIT_KEY=" + key.encode())
    fal_edit.write_private(path + ".new", b"\n".join(lines) + b"\n")
    os.rename(path + ".new", path)
except Exception:
    raise SystemExit("edit_key_not_installed") from None
print("edit_key_installed")
PY
```

`edit_key_not_installed`면 기존 service.env는 바뀌지 않는다. `service.env.new`가 남았다면
키가 들어 있을 수 있으므로 내용을 열지 말고 보호 상태로 격리해 원인을 확인한다. 성공하면 기능은 끈 채로 다시 재시작한다.

**3단계. 무료 가격 점검 1회.** 서비스와 같은 코드로 가격 API에 GET을 한 번만 보낸다. 재시도, 제출, 원장 기록은 없다.
키는 환경 파일에서 프로세스로만 전달되고 명령줄과 출력에는 나타나지 않는다.

```sh
sudo systemd-run --pipe --wait --collect -p LimitCORE=0 -p "EnvironmentFile=${SERVICE_ENV:?}" \
  -p "WorkingDirectory=${APP:?}" "$APP/.venv/bin/python" -EsB -c '
import logging, os
import references
from providers import Fal
logging.disable(logging.CRITICAL)
try:
    quote = references.quote(Fal(os.environ), references.edit_helpers())
except Exception as error:
    print("price_unavailable", getattr(error, "status", "-"))
    raise SystemExit(1) from None
print("price_ok", quote["unit_usd"], quote["reserved_cents"])
'
```

`price_ok 0.021 21`만 통과다. `price_unavailable` 뒤의 숫자는 HTTP 상태이고, `-`는 키 누락, 연결 오류,
단위·단가 불일치 중 하나다. 실패하면 활성화하지 않는다. 서비스도 단가를 확인하지 못하면 제출 전에 계속 막는다.
**가격 조회 성공은 편집 모델의 실행 권한, 잔액, 큐 조회 권한을 보장하지 않는다.** 실행 권한은
별도 승인된 첫 유료 요청에서만 확인된다. 권한이 없으면 예약이 남고 `submission_unknown`으로 멈춘다.

**4단계. 별도 승인 후 활성화.** 참조 등록과 예산을 확인하고 `IMAGE_REFERENCE_ENABLED=true`를 설정해 재시작한다.

**되돌리기.** `IMAGE_REFERENCE_ENABLED`를 제거하고 재시작해 새 참조 요청부터 막는다. 진행 중인 참조 작업이
끝날 때까지 `FAL_EDIT_KEY`와 이 릴리스를 유지한다. 이전 릴리스는 참조 작업도 `FAL_KEY`로 조회하므로 먼저 되돌리지 않는다.
다음 명령으로 상태별 건수만 확인한다.

```sh
sudo python3 -c '
import sqlite3, sys
from pathlib import Path
db = sqlite3.connect(Path(sys.argv[1], "jobs.db").as_uri() + "?mode=ro", uri=True)
print("open_references:", db.execute("""SELECT state, count(*) FROM jobs
    WHERE json_extract(meta, ?) IS NOT NULL AND state IN (?, ?, ?)
    GROUP BY state""", ("$.reference_id", "queued", "submission_unknown", "storage_pending")).fetchall())
db.close()
' "${STATE:?}"
```

`queued`와 `storage_pending`은 원래 키와 본문으로 재호출해 끝낸다. `submission_unknown`은 재호출로 끝나지 않으므로
fal 이력·청구와 수동 대조한다. `queued`가 없으면 아래 명령으로 키 줄만 지우고 재시작할 수 있다. 원장은 지우지 않는다.

```sh
sudo sed -i '/^FAL_EDIT_KEY=/d' "${SERVICE_ENV:?}"
```

**키 교체.** 먼저 기능을 끄고 재시작한 뒤 위 방법으로 `queued`를 모두 끝낸다. 그다음 보관 파일의 키를 교체하고
2~4단계를 다시 진행한다. 이전 키는 `queued`가 없어진 뒤 폐기한다. 유출 등으로 먼저 폐기해야 하면 진행 중 작업은
503 queued로 남는다. 새 키로 이전 작업을 조회할 수 있는지는 확인되지 않았고 결과 보관도 1시간만 요청했으므로
결과를 잃을 수 있다. 이때도 예약을 유지하고 새 멱등 키로 다시 제출하지 말고 fal 이력·청구와 대조한다.

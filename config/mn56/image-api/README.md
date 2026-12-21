# MN56 이미지 생성 API

단일 Linux 호스트용 서비스다. 이 폴더만 별도로 설치하며 illustrator의 관리자·학습 코드와 DB를 가져오지 않는다. Python 3.14에서 아래 명령으로 로컬 검증한다. 테스트는 임시 DB와 루프백 서버, 가짜 키만 사용한다.

```sh
uv venv .venv
uv pip install --require-hashes -r requirements.txt
timeout 60 .venv/bin/python -B -m unittest -v
```

## 호출 계약

시스템 AI, AI 유저, 백엔드는 각각 다른 서비스 토큰을 사용한다. 외부에 포트를 공개하지 않는다. 원격 호출은 별도로 승인된 내부 TLS 경로에서만 허용한다. 프록시도 Authorization, 요청 본문, 응답 URL을 기록하지 않아야 한다.

```http
POST /v1/images HTTP/1.1
Content-Type: application/json
Authorization: Bearer <service-token>
Idempotency-Key: <stable-operation-id>

{"prompt":"봄날의 골목길"}
```

키는 영숫자와 _.:- 로 된 1~128자, 프롬프트는 UTF-8 8000바이트 이하다. 키는 호출자 단위로 영속 보관한다. 모델·가격·버킷 재정의는 거부한다. 200 응답은 id, state=stored, path=illustrations/<id>.png, url, expires_in=300을 담는다. 서명 URL은 소지자가 접근할 수 있어 공유와 로그 기록을 금한다.

- 202 busy/queued는 수 초 후 같은 요청을 반복한다. 이 API는 호출이 진행을 구동하므로 완료까지 폴링해야 한다. URL 재발급도 같은 POST를 사용한다.
- 503 queued는 저장된 fal ID로만 조회한다. 반복 실패나 만료 시 운영자가 해당 ID로 확인한다. 503 storage_pending은 SQLite에 보관한 PNG만 사용한다. HEAD에서 길이와 sha256 메타데이터가 맞으면 PUT을 생략한다. 불일치 시 덮어쓰지 않는다. 503 stored는 서명만 재시도한다.
- 409 submission_unknown은 제출 전 예약 이후 ID 기록 전까지의 장애를 포함한다. 자동 재제출과 예약 해제는 없다. 운영자가 승인 내역, fal 요청 ID와 청구 기록을 대조할 때까지 중지한다. 새 키로 우회하지 않는다. 409 key_conflict는 같은 호출자·키에 다른 프롬프트를 사용한 경우다.
- 422 failed는 fal이 명시한 생성 실패다. 이후 조회·제출을 중단하고 예약을 유지한다. 응답 유실이나 일시적인 조회 오류는 같은 키로만 복구한다.
- 400 입력 오류, 401 인증 실패, 403 예산 거부, 503 model_unavailable은 설정 누락 또는 미지원 모델이다. 전송 오류도 원래 키로만 복구한다.

## 배포 전 확인 사항

1. [fal FLUX.2 dev LoRA](https://fal.ai/models/fal-ai/flux-2/lora)와 [스키마](https://fal.ai/models/fal-ai/flux-2/lora/api)의 loras.path, scale=1, square_hd, PNG 1장을 사용한다. [Queue](https://docs.fal.ai/model-apis/model-endpoints/queue) 제출은 한 번만 한다. fal 내부 재시도는 별개다. 결과 다운로드는 HTTPS fal.media 하위 도메인까지 허용한다. 운영 전 실제 Ggyaal 가중치의 기반 모델, 해시, 크기, 접근 가능 기간과 학습 완료 상태를 확인한다.
2. 운영 공급 제안(미적용) — 관리자 승인 후 필요한 FAL_KEY, R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET만 선별해 아래 서비스 전용 필수 파일에 함께 공급한다. 상위 디렉터리와 파일은 root 소유로 각각 0700, 0600을 권장한다. systemd가 시작할 때마다 읽으며 파일이나 필수 인증값이 없으면 기동하지 않는다. 점검 종료 시 삭제되는 /run/ggill-check 파일을 복사하거나 관리자 환경 전체를 공유하지 않는다. 재부팅 시 파일 공급 여부와 전용 비공개 버킷의 GET/HEAD/PUT 범위를 확인한다. 공개 도메인은 사용하지 않는다. [R2 조건부 PUT](https://developers.cloudflare.com/r2/api/s3/conditional-operations/)과 [SigV4 GET](https://developers.cloudflare.com/r2/api/s3/presigned-urls/)을 사용한다.
3. 보호된 /etc/mn56-image/service.env에 IMAGE_CALLERS(고정 호출자 이름에서 서로 다른 무작위 32자 이상 ASCII 토큰으로 매핑한 JSON), IMAGE_MODEL(정확히 fal-ai/flux-2/lora), IMAGE_LORA(검증된 HTTPS 가중치 URL)를 설정한다. 이름 변경은 멱등 범위를 바꾼다. 설정·학습·키 변경은 관리자만 수행한다.
4. IMAGE_BUDGET_CENTS와 IMAGE_COST_CENTS는 기본 0이다. 각각 DB 전체 누적 승인 한도와 건별 보수적 예약액(USD 센트 정수)이다. 문서 조회 시 MP당 $0.021에 2GB 초과 LoRA 할증이 있어 최소 6센트로 제한했다. 실제 과금 단위·반올림·가중치 할증을 재확인하고 상한 이상으로 설정한다. 이 원장은 실제 청구 조회를 대체하지 않는다. 기존 승인·요청 ID를 대조하고 기존 작업을 신규 키로 재입력하지 않는다. 초과분은 별도 승인 전까지 차단한다.
5. 배포 승인 후 /opt/mn56-image에 service.py, providers.py, requirements.txt 및 전용 .venv를 준비한다. 별도 운영자 점검 환경에는 preflight.py도 포함한다. mn56-image.service를 설치한다. 127.0.0.1:8787만 수신한다. /var/lib/mn56-image의 SQLite와 파일 잠금은 단일 로컬 디스크 전용이다. 디스크 용량과 접근을 보호하고 DB 삭제·과거 백업 복원·버킷 변경 시 중복 청구나 경로 유실 위험이 있으므로 먼저 중지하고 원장을 대조한다. 롤백은 서비스 중지 후 상태를 보존한다. 실검증은 별도 승인된 한 건으로 완료 및 URL 만료, 동일 키 재조회, 청구를 확인한다.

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

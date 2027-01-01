# hand-edit: 손 부분 편집 1장 시험 도구 (MN56, 관리자 수동 실행)

## R-21 적용 범위

아래 과거 `run` 절차는 닫혀 있다. 손 부분 편집은 승인된 배지·테두리 문장으로도 원본 픽셀과
편집 영역의 용도를 확인할 수 없다. LoRA 목록이 비어 있어도 신규 편집은 차단한다.
기존 `detect`, `collect`와 결과 확인은 유지한다. 새 배지·테두리는
[image-api의 검토된 템플릿 또는 등록 문장](../image-api/README.md)으로 생성한다.
기존 원화를 직접 수정하는 대체 경로는 제공하지 않는다.

## 이전 절차와 참고 자료

저장된 그림 한 장에서 손 하나를 고친다. 방식은 "FLUX.2 [dev] LoRA 편집 + 로컬 마스크 합성"이다.

1. **손 찾기 (로컬 CPU, 무료)**: deepghs 애니 손 감지로 손 상자를 찾는다. 점수 0.5 이상만 편집 대상이고, 0.3~0.5는 시트에 "제외"로만 표시한다. 손 번호는 상자 중심 x좌표 기준 왼쪽부터 #1, #2…이다. 검토 AI가 준 좌표는 입력으로 받지 않는다.
2. **마스크**: 손 상자 1.35배 + DWPose 손목→팔꿈치 방향 45% 팔뚝 캡슐(폭 = 상자 짧은 변 0.6배)을 그리고, 16px 팽창, 24px 페더를 준다. 손목이 상자 근처(대각선 0.5배 이내)에 없으면 상자 1.8배로 대신한다. 매개변수와 sha256은 `prep.json`에 남는다.
3. **잘라내기**: 마스크 범위 1.6배 정사각형, 768~1024, 16의 배수, 그림 안으로 맞춘다(보통 768×768). 잘라낸 영역은 항상 그림 안에 있다.
   - 짧은 변이 768px보다 작은 그림은 **거절**한다. 작은 크기로 잘라내지 않는다. 감지·키 읽기·가격 조회·제출 전에 `STOP image WxH is smaller than the minimum crop 768px`로 멈춘다. 768px 미만 편집 입력은 품질 확인을 하지 않았기 때문이다.
4. **편집 (유료 1회)**: 잘라낸 PNG를 data URI로 `fal-ai/flux-2/lora/edit`에 보낸다. LoRA는 생성 때와 같은 blend(예: v0001 1.0 + v0002 0.3)를 600초 R2 서명 GET URL로 넘긴다. 프롬프트는 `트리거, 원래 프롬프트, 손 교정 지시`이다. 시드는 `H(원래 시드, "edit", k) mod 2^31`이고 원장에 남는다.
5. **합성**: 편집 결과를 잘라낸 크기로 맞추고 페더 마스크로만 원본에 붙인다(링 영역 평균·분산 색 맞춤). 마스크 값이 0인 픽셀이 원본과 바이트 단위로 같은지 검사하고, 다르면 실패한다.
6. **비교 시트**: `sheet.html` 한 장(0600, 이미지 내장, 외부 요청 없음, noindex). 원본, 손 상자, 마스크·팔 선·잘라낼 영역, 편집 입력, 편집 결과, 합성 결과, 손 부분 확대, 원장 기록을 나란히 보여준다.

저장소에는 코드만 둔다. 원본 그림, 결과물, 실제 계획 파일(프롬프트·트리거), 키, 버킷 이름은 넣지 않는다.

## 안전장치

| 항목 | 동작 |
|---|---|
| 호출 상한 | `--max-calls` 기본 3. 코드 하드 상한도 3이다. 거절·미전송도 1회로 센다 |
| 금액 상한 | `--max-usd` 기본 0.20. 코드 하드 상한도 0.20이다. 제출한 모든 시도의 예상액 합계로 판단한다. NaN·inf·음수 상한과 예상액은 거부한다 |
| 가격 재확인 | 매 실행 직전 무료 가격 API(`GET api.fal.ai/v1/models/pricing?endpoint_id=fal-ai/flux-2/lora/edit`)로 단가를 다시 읽는다. 실패하거나 단위가 메가픽셀·USD가 아니거나 $0.03/MP를 넘으면 제출하지 않는다 |
| 예상 비용 | 입력과 출력을 각각 MP 올림(최소 1MP)으로 보수적으로 계산한다. 768²~992² → 1+1 = 2MP × $0.021 = $0.042, 1008²~1024² → 2+2 = 4MP = $0.084(이 크기는 $0.20 안에서 2회까지만 가능). 실행 전 화면에 표시한다 |
| 확인 | `/dev/tty`에 예상 비용을 보여 주고 매번 새 8자리 코드를 입력받는다. 틀리면 아무것도 보내지 않는다 |
| 재시도 없음 | 한 번 실행에 POST 한 번. `X-Fal-No-Retry: 1`, 리디렉션 따라가지 않음 |
| 제출 불명 | 전송 후 응답을 모르면 원장에 `unknown`을 쓰고 종료 코드 3으로 멈춘다. 이후 같은 출력 폴더의 모든 제출을 거부한다. 운영자가 fal 청구 내역을 직접 확인해야 한다 |
| 결과 즉시 저장 | 받은 PNG를 다른 처리 전에 `edit-<k>.png`(0600, 새 파일, fsync)로 저장하고 sha256을 원장에 남긴다 |
| 대기 | 상태 조회가 10분을 넘으면 `pending`으로 종료(코드 2). `collect`가 저장된 queue URL로만 이어서 조회한다(무료 GET, 재제출 없음) |
| 원장 | `ledger.jsonl` 추가 전용, 기록마다 fsync. 키·서명 URL·data URI는 기록하지 않는다 |
| 입력 고정 | 계획 파일의 `image_sha256`과 같은 바이트일 때만 그림을 연다. 기존 `prep.json`과 그림 sha256·마스크·잘라내기가 다르면 멈춘다 |
| 동시 실행 | `run`·`collect`는 출력 폴더의 `.lock`에 비차단 배타 `flock`을 잡는다. 같은 폴더를 다른 프로세스가 쓰고 있으면 아무것도 보내지 않고 종료 코드 1로 멈춘다 |

## 키

- 편집 키: `/etc/ggyaal-illustrator/edit.env`(root:root 0600)의 `FAL_EDIT_KEY`만 읽는다. `--edit-env`로 경로를 바꿀 수 있다.
  - 파일이 없거나, 링크이거나, 소유자·권한이 맞지 않거나, `FAL_EDIT_KEY`가 없으면 오류로 멈춘다.
  - 같은 파일에 `FAL_KEY`가 있어도 읽지 않는다. 기존 `FAL_KEY`로 대체하지 않는다.
  - 키 값은 출력·로그·원장·예외 메시지에 남기지 않는다.
- R2(LoRA 서명용): `--r2-env` 기본 `/etc/ggyaal-illustrator/env`에서 `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET`만 읽는다. 서명은 로컬 계산(SigV4 GET)이며 R2에 쓰지 않는다. 편집 입력은 data URI라 R2 업로드가 없다.

## 모델 (해시 고정)

`fetch-models`가 Hugging Face의 고정 커밋에서 내려받고 크기와 sha256이 `models.json`과 같을 때만 `<이름>.onnx`로 둔다. 실행 중에는 내려받지 않는다.

| 이름 | 저장소 @ 커밋 | 파일 | sha256 | 라이선스 |
|---|---|---|---|---|
| hand | deepghs/anime_hand_detection @ dba2c5b | hand_detect_v1.0_s/model.onnx | 408750ad…899c0 | OpenRAIL (사용 제한 조항 있음, 상업 사용 가능) |
| person | deepghs/anime_person_detection @ e39c744 | person_detect_v1.1_m/model.onnx | c80365a9…3467c | MIT |
| dwpose | yzd-v/DWPose @ 1a71441 | dw-ll_ucoco_384.onnx | 724f4ff2…b1843 | Apache-2.0 |

전처리·후처리는 dghs-imgutils 0.19(MIT)의 `yolo_predict`, `dwpose_estimate`와 같게 직접 구현했다(imgutils·OpenCV·ultralytics 미사용). 샘플 25장 비교에서 손 개수·점수·상자 좌표가 imgutils와 같다(DWPose 손목 좌표는 보간 차이로 수 px 다를 수 있다).
Python 의존성은 `requirements.txt`(Python 3.14 wheel 6개, PyPI 메타데이터와 해시 대조)이다. onnxruntime·numpy MIT/BSD, Pillow MIT-CMU, protobuf BSD, flatbuffers·packaging Apache-2.0.

## 계획 파일 (저장소 밖, 비공개)

LoRA 없이 편집할 때는 계획에 `"loras": []`를 명시한다. 필드를 생략하거나 강도를 0으로 지정하면 거부한다. 기존 필수 필드인 `trigger`는 형식을 검사하되 빈 목록이면 프롬프트에 붙이지 않고 R2 서명 설정도 읽지 않는다. 비용 상한과 제출 확인 절차는 같다. 빈 목록으로 실제 fal 편집 호출은 확인하지 않았다.

`plan.example.json` 형식이다. `image`, `image_sha256`, `prompt`(생성 때 프롬프트, 트리거 제외), `trigger`, `seed`(생성 시드), `generation`(steps·guidance·acceleration), `loras`(`v0001`/`v0002`와 scale), 선택 `fix`(손 교정 지시, 기본값은 `fal_edit.DEFAULT_FIX`), 선택 `hand`(손 번호, 대상 손이 하나면 생략).

## 명령

종료 코드: 0 완료, 1 거부·실패, 2 대기 중(`collect` 필요), 3 제출 결과 불명(정지).

```bash
# 관리자 전용 체크아웃의 config/mn56/hand-edit 에서. 설치(최초 1회)
sudo /usr/bin/python3 -m venv /opt/ggill-hand-edit/venv
sudo /opt/ggill-hand-edit/venv/bin/pip install --require-hashes --only-binary=:all: --no-deps -r requirements.txt
sudo /opt/ggill-hand-edit/venv/bin/python -IB hand_edit.py fetch-models --dest /opt/ggill-hand-edit/models

PY="sudo /opt/ggill-hand-edit/venv/bin/python -IB hand_edit.py"
OUT=/var/lib/ggyaal-illustrator/hand-edit/<작업 이름>      # root 0700, 시도 3회·$0.20은 이 폴더 단위
# 1) 무료: 감지·마스크·잘라내기·시트만
$PY detect --plan <계획.json> --models /opt/ggill-hand-edit/models --out $OUT
# 2) 유료 1회 (가격 확인 → 예상 비용 표시 → TTY 코드 입력 → 제출 → 결과 저장 → 합성 → 시트)
$PY run --plan <계획.json> --models /opt/ggill-hand-edit/models --out $OUT
# 3) 대기 중(코드 2)이면
$PY collect --plan <계획.json> --out $OUT
# 시트만 다시 만들기
$PY sheet --out $OUT
```

한 번의 `run`은 편집 1회다. 두 번째·세 번째 시도는 `run`을 다시 실행한다(새 시드, 같은 마스크). 감지 결과가 처음 `prep.json`과 다르면 멈춘다.

## 오프라인 테스트

```bash
python -B check_offline.py --models <모델 폴더> --samples <샘플 PNG 폴더> --image <손이 보이는 PNG>
```

- 감지·마스크·합성은 실제 모델과 샘플 그림으로 실행한다(손 상자 전체·손목이 마스크 안, 마스크 밖 픽셀 동일, 같은 입력 → 같은 마스크 sha256).
- 모델·그림 없이도 도는 거절 검사: 512² 그림 제출 전 거절, 같은 출력 폴더 동시 실행 거절, 다른 그림의 `prep.json` 거절, 1024² 3회 예상액 상한 초과, NaN·inf·음수 상한 거절.
- fal은 가짜 전송 계층으로 대체한다: 정상, detect만 실행했을 때 시트 "원본" 패널, 호출 상한, 금액 상한, 제출 불명 후 정지, 422 거절·미전송 집계, 대기 후 collect, 가격 API 실패·고가, 확인 거부, 키 파일 없음, 그림 해시 불일치, 출력에 키 없음.
- 모델이나 샘플이 없으면 건너뛰지 않고 실패한다. 그림이 저장소 밖에 있어 GitHub Actions에는 넣지 않았다(워크플로 변경 없음).

## 알려진 한계

- data URI 입력은 fal 스키마상 URL 배열이라 문서로는 확인하지 못했다. 거절되면(422) 1회로 세고 멈춘다.
- 768² 출력이 0.59MP로 과금되는지 1MP로 올림되는지, 입력도 올림되는지는 첫 실행 청구로 확인한다. 예상은 입력·출력 모두 올림 기준이다.
- 프롬프트만으로 손 구조가 고쳐지는지, t2i LoRA가 편집 모드에서 화풍을 유지하는지는 유료 시험으로만 확인된다.

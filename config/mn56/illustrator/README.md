# MN56 Illustrator 수동 점검

관리자 본인만 MN56에서 실행한다. 에이전트에 sudo나 키를 제공하지 않는다.
PR #35의 검토한 최신 커밋을 관리자 전용 깨끗한 체크아웃에 준비한다.
저장소 루트에서 아래 1~3단계의 조건에 따라 Bash 블록을 하나씩 실행한다. 첫 블록의 SHA는 PR의 전체 HEAD로 교체한다.
실패하면 중단하고 기존 계정·권한·파일을 수정하거나 부분 설치를 덮어쓰지 않는다.

## 1. 사전 점검 및 최초 설치

requirements.txt는 Python 3.14에서 검증한 wheel 5개의 버전과 SHA-256을 고정한다.
각 해시는 공식 PyPI의 해당 버전 배포 메타데이터와 실제 wheel을 대조했다.
해시 불일치 시 설치를 중단한다. 검사를 해제하거나 다른 배포 파일로 대체하지 않는다.

환경 파일은 stat으로 메타데이터만 검사한다. 기존 ggill 계정과 설정은 그대로 둔다.

```bash
(
set -eu
test "$(git rev-parse HEAD)" = '<PR_HEAD_SHA>'
changes=$(git status --porcelain)
test -z "$changes"
cd config/mn56/illustrator
test "$(cat /sys/class/dmi/id/product_name)" = MN56
test "$(getent passwd ggill | cut -d: -f7)" = /usr/sbin/nologin
test "$(id -Gn ggill)" = ggill
test "$(sudo stat -c %u:%a /etc/ggyaal-illustrator)" = 0:700
case "$(sudo stat -c '%f:%u' /etc/ggyaal-illustrator/env)" in
  '8180:0'|'8100:0') ;;
  *) exit 1 ;;
esac
base=/opt/ggill-check
units=(ggill-check-fal.service ggill-check-r2.service)
for unit in "${units[@]}"; do
  test "$(systemctl show -p LoadState --value "$unit")" = not-found
  sudo test ! -e "/etc/systemd/system/$unit"
  sudo test ! -L "/etc/systemd/system/$unit"
done
sudo mkdir -m 755 "$base"
sudo python3 -I -m venv "$base/venv"
sudo "$base/venv/bin/python" -I -m pip --isolated install --require-hashes --only-binary=:all: --no-deps -r requirements.txt
sudo "$base/venv/bin/python" -I -m pip check
sudo install -m 644 verify.py plan.json "$base/"
sudo mkdir -p "$base/styles/first/v0001"/{dataset,manifest,adapter}
sudo systemd-analyze verify "${units[@]}"
sudo install -m 644 "${units[@]}" /etc/systemd/system/
sudo systemctl daemon-reload
for unit in "${units[@]}"; do
  test "$(systemctl show -p FragmentPath --value "$unit")" = "/etc/systemd/system/$unit"
  overrides=$(systemctl show -p DropInPaths --value "$unit")
  test -z "$overrides"
  test "$(systemctl show -p UnitFileState --value "$unit")" = static
done
echo '설치 성공'
)
```

## 2. fal 단독 확인

‘설치 성공’ 확인 후 한 번만 실행한다. [인증 필수 목록 조회](https://fal.ai/docs/platform-apis/v1/models/requests/by-endpoint)에서 무인증 거부와 인증 200을 모두 요구한다. 실패 시 권한을 확대하지 않는다.

```bash
if sudo systemctl start ggill-check-fal.service >/dev/null 2>&1; then
  echo 'fal 성공'
else
  echo 'fal 실패'
fi
```

## 3. 선택 사항인 R2 단독 확인

**무료 범위를 확인하지 못하면 이 블록 전체를 건너뛰고 R2 미검증으로 기록한다.**
Standard 저장 등급, 저장 및 Class A·B 요청 무료 잔여량, 전용 접두사 단독 쓰기,
자동 이벤트·보존 잠금 없음이 모두 확인된 경우에만 한 번 실행한다.

```bash
if sudo systemctl start ggill-check-r2.service >/dev/null 2>&1; then
  echo 'R2 성공'
else
  echo 'R2 실패'
fi
```

[조건부 PUT](https://developers.cloudflare.com/r2/api/s3/conditional-operations/) 후 32바이트 일치, 30초 서명 GET, S3 주소 익명 거부, 재확인 후 삭제까지 검사한다.
별도 공개 도메인은 검사하지 않는다. 삭제는 원자적 비교가 아니다. 실패 시 잔여 가능성이 있으므로 재시도나 일괄 삭제 없이 관리자가 전용 접두사를 확인한다.

## 4. 결과 전달

oneshot 종료까지 기다리는 위 명령의 결과만 전달한다. 설치는 성공 문구가 없으면 실패다.
각 검증 실패는 해당 절차 전체의 실패다. 실행하지 않은 항목은 미검증으로 표시한다.

- 설치 — 성공 / 실패
- fal — 성공 / 실패 / 미검증
- R2 — 성공 / 실패 / 미검증

키, URL, 명령 출력, 로그, 화면 캡처는 전달하지 않는다. 환경 파일 열람·source, 디버그,
환경 덤프, status·journal 출력, 부팅 활성화와 자동 재시도는 금지한다.

## 비활성 계획

plan.json은 비활성 계획이다. 향후 권리 확인한 데이터셋과 해시, 호환 학습 엔드포인트,
승인과 예산을 확정하기 전 제출하지 않는다. 버전마다 새 디렉터리를 사용하고 manifest에
기반 모델, 데이터 해시, 설정, 산출물 해시를 기록한다. 원본과 가중치는 Git에 넣지 않는다.

## 개발자용 오프라인 검사 (관리자 설치 절차와 별도)

일반 사용자 오프라인 검사는 이 디렉터리에서 새 임시 venv를 활성화하고
`WHEELHOUSE`에 검증한 wheel 5개가 있는 디렉터리 경로를 지정한 뒤 실행한다.

```bash
python -I -m pip --isolated install --no-index --find-links="$WHEELHOUSE" --require-hashes --only-binary=:all: --no-deps -r requirements.txt
python -I -m pip check
python -B test_checks.py
```

기본값 검사는 큐 비활성, 예산 0, 미승인, 학습 엔드포인트 미지정만 확인한다.
verify.py는 plan.json을 읽지 않는다. 별도 오프라인 검사는 합성 환경과 HTTPS 전송 대역으로
실제 CLI 진입점을 실행한다. fal 조회와 R2 점검의 요청 대상·순서를 검사하고 train과 generate는
요청 없이 종료하는지 확인한다. 인증 성공은 제작 승인이 아니다. 실제 큐·워커가 없어
운영 환경의 승인 집행, 예산 차감 또는 외부 서비스 동작은 보장하지 않는다.

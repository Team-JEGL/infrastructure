# MN56 Illustrator 수동 점검

관리자가 검토한 이 디렉터리에서만 진행한다. 기존 ggill이 nologin이고 추가 그룹이 없으며
설정 디렉터리가 root 전용인지 확인한다. 환경 파일은 일반 파일, root 소유, 0600 또는
0400인지 stat으로만 확인한다. 다르면 중단한다. 기존 설치 경로와 계정은 수정하지 않는다.
아래는 새 경로 전용이다. 일부 설치된 경우 덮어쓰거나 재실행하지 않는다.

```bash
set -eu
test "$(cat /sys/class/dmi/id/product_name)" = MN56
test "$(getent passwd ggill | cut -d: -f7)" = /usr/sbin/nologin
test "$(id -Gn ggill)" = ggill
test "$(sudo stat -c %u:%a /etc/ggyaal-illustrator)" = 0:700
sudo stat -c '%F %u %a' /etc/ggyaal-illustrator/env
```

메타데이터 확인 후 별도 셸에서 실행한다. 검증 코드는 ggill이 바꿀 수 없는 위치에 둔다.

```bash
set -eu
base=/opt/ggill-check
for unit in ggill-check-{fal,r2}.service; do
  test "$(systemctl show -p LoadState --value "$unit")" = not-found
done
sudo mkdir -m 755 "$base"
sudo python3 -I -m venv "$base/venv"
sudo "$base/venv/bin/python" -I -m pip --isolated install --only-binary=:all: --no-deps -r requirements.txt
sudo "$base/venv/bin/python" -I -m pip check
sudo install -m 644 verify.py plan.json "$base/"
sudo mkdir -p "$base/styles/first/v0001"/{dataset,manifest,adapter}
sudo systemd-analyze verify ggill-check-*.service
sudo install -m 644 ggill-check-*.service /etc/systemd/system/
sudo systemctl daemon-reload
```

1. `sudo systemctl start ggill-check-fal.service`로 [인증 필수 목록 조회](https://fal.ai/docs/platform-apis/v1/models/requests/by-endpoint)만 수행한다. 무인증 거부와 인증 200을 함께 요구한다. 조회 권한 부족 시 키 범위를 확대하지 않는다.
2. R2 무료 할당량과 Standard 저장 등급, 전용 접두사 단독 쓰기, 자동 이벤트·보존 잠금 없음이 확인된 경우에만 `sudo systemctl start ggill-check-r2.service`를 실행한다. [조건부 PUT](https://developers.cloudflare.com/r2/api/s3/conditional-operations/) 후 32바이트 일치, 30초 서명 GET, S3 주소 익명 거부, 재확인 후 삭제까지 검사한다. 별도 공개 도메인은 검사하지 않는다. 삭제는 원자적 비교가 아니다. 통신 중단이나 불일치 시 잔여 가능성이 있으므로 재시도나 일괄 삭제 없이 관리자가 전용 접두사를 확인한다.
3. 각 명령의 종료 상태만 확인한다. 자동 시작·재시도·환경 출력 금지. 실패는 점검 전체 실패로 해석한다.

plan.json은 비활성 계획이다. 향후 권리 확인한 데이터셋과 해시, 호환 학습 엔드포인트,
승인과 예산을 확정하기 전 제출하지 않는다. 버전마다 새 디렉터리를 사용하고 manifest에
기반 모델, 데이터 해시, 설정, 산출물 해시를 기록한다. 원본과 가중치는 Git에 넣지 않는다.
테스트는 일반 사용자 임시 venv에서 requirements.txt 설치 후 `python -B test_checks.py`로 실행한다.
큐 테스트는 정책 모의 실험이며 실제 서비스나 워커는 없다.

# MN56 Illustrator 관리자 수동 점검

독립 리뷰에서 승인한 PR #35 전체 HEAD를 관리자 전용 깨끗한 체크아웃에 준비한다.
관리자만 MN56에서 실행한다. 에이전트에 권한이나 키를 주지 않는다. 각 단계의 FAIL 또는
종료 중단 시 다음 단계로 넘어가지 않는다. 자동 실행, 부팅 활성화, 운영 배포는 하지 않는다.

## 1. 최초 설치

저장소 루트에서 아래 SHA를 교체한다. 로컬 계정 전체를 열거할 수 있고 외부 NSS에
숨겨진 동일 UID가 없음을 확인할 수 있는 호스트에서만 진행한다. 확인 불가 시 중단한다.
기존 ggill은 nologin, UID·기본 GID 모두 양수, UID 단독 사용, 전용 그룹 하나여야 한다.
기존 계정, 공통 환경 파일, 기존 설치 경로의 권한은 변경하지 않는다.

```bash
(
set -eu
test "$(git rev-parse HEAD)" = '<PR_HEAD_SHA>'
changes=$(git status --porcelain)
test -z "$changes"
cd config/mn56/illustrator
sudo /usr/bin/python3 -IB admin.py install
)
```

설치기는 새 /opt/.ggill-stage-* 디렉터리에서만 작업한다. Python 3.14용 wheel 5개의
SHA-256은 공식 PyPI 배포 메타데이터와 대조했다. pip는 --require-hashes, --only-binary=:all:,
--no-deps를 강제한다. 해시 오류는 원인 확인 전 재시도하지 않는다. 새 상태 디렉터리만
ggill 소유로 만든다. systemd 정적 검사 후 수동 유닛 3개를 배타적으로 연결하고 재로딩한다.
PASS는 설치 검사를 의미하며 실제 인증을 보장하지 않는다.

### 설치 실패와 재실행

이후 명령은 같은 체크아웃의 config/mn56/illustrator에서 실행한다. 동시 작업을 금지한다.

- 사전 검사 또는 최초 링크 생성 전 실패 시 기존 자산을 그대로 둔다. 새로 생긴 미연결
  스테이징 디렉터리는 보존한다. 기존 경로 충돌은 관리자가 출처를 확인할 때까지 중단한다.
- 이번 설치가 /opt/ggill-check 링크를 만든 뒤 venv, 해시, pip check, 복사, 유닛 검사,
  일부 링크, 재로딩 또는 설치 확인에서 실패한 경우에만 아래 명령을 사용한다.
  관리자 본인이 이번 시도의 링크와 미완료 표시임을 확인해야 한다.

```bash
sudo /usr/bin/python3 -IB admin.py rollback
```

- 복구는 미완료 표시와 링크 대상을 확인하고 유닛이 비활성인 경우 해당 링크만 분리한다.
  재로딩 후 기본 링크를 해제하며 스테이징과 데이터는 보존한다. 복구 도중 중단되면
  같은 표시와 링크가 유지된 경우에만 rollback을 다시 실행한다. PASS 후 원인을 해결하고
  1단계를 처음부터 실행한다. 완료된 설치, 교체된 파일, 소유 불명 자산은 자동 복구하지 않는다.
  완료 표시 제거 직후 출력이 유실되면 성공 여부를 관리자에게 확인하고 재설치하지 않는다.

## 2. fal 확인

설치 PASS 후 관리자 전용 로컬 TTY에서 직접 실행한다. 입력은 승인된 비밀 관리 원본에서
관리자가 직접 제공한다. 기존 /etc/ggyaal-illustrator/env는 열거나 복사·분석·source하지 않는다.
별도 입력을 안전하게 준비할 수 없으면 미검증으로 둔다. 녹화·디버그 세션은 사용하지 않는다.

```bash
sudo /usr/bin/python3 -IB admin.py fal
```

관리자 도구는 화면에 표시하지 않고 fal에는 FAL_KEY만, R2와 복구에는 R2_ACCOUNT_ID,
R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET만 입력받는다. 빈 값, 줄바꿈,
허용 문자 밖의 입력은 거부한다. 검증 프로세스 시작 전에 해당 목록만 root 전용
/run/ggill-check 아래 임시 EnvironmentFile로 작성하고 동기 실행 후 제거한다.
직접 systemctl start를 사용하지 않는다. 관리자 도구가 강제 종료되어 임시 경로가 남으면
추가 실행을 중단한다. 관리자가 세 유닛이 모두 종료됐는지, 이번 실행에서 생성한 root 전용
일반 파일과 디렉터리인지 메타데이터로 확인한 뒤 해당 임시 파일과 빈 디렉터리만 정리한다.
출처 불명 파일이나 링크는 건드리지 않는다.

[fal 조회](https://fal.ai/docs/platform-apis/v1/models/requests/by-endpoint)는 무인증 거부 후 인증 200을 요구한다.
조회 실패 시 권한을 확대하지 않는다. 인증 성공은 제작 승인이 아니다.

## 3. R2 단독 확인 및 중단 복구

**무료 범위 미확인 시 신규 점검과 복구 모두 실행하지 않는다.** Standard 저장 및 Class A·B
요청 무료 잔여량, 전용 접두사 단독 쓰기, 자동 이벤트와 보존 잠금 없음, 동일 계정·버킷을
확인한 경우에만 아래 신규 점검을 한 번 실행한다. 플래그는 관리자의 확인이며 요금 조회 기능은 없다.

```bash
sudo /usr/bin/python3 -IB admin.py r2 --free-confirmed
```

[조건부 PUT](https://developers.cloudflare.com/r2/api/s3/conditional-operations/) 전에
/opt/ggill-check/state/pending.json에 임의 ID, 대상 지문과 32바이트 합성 본문의 SHA-256을
배타적으로 기록하고 파일과 디렉터리를 동기화한다. 객체는 ggyaal-illustrator/probes/ 아래
그 ID 하나뿐이다. 읽기 일치, 30초 서명 GET, 익명 거부를 확인한다. 별도 공개 도메인은 검사하지 않는다.
삭제 직전 다시 본문을 대조한다. 비교와 삭제는 원자적이지 않으므로 다른 쓰기 주체가 있으면 실행 금지다.

PUT 응답 유실, 타임아웃, 강제 종료, 삭제 실패 시 새 PUT을 재시도하지 않는다.
기록이 있으면 위 무료 조건과 독점 쓰기, 상태 디렉터리 무결성을 다시 확인한 뒤 아래 명령만 실행한다.

```bash
sudo /usr/bin/python3 -IB admin.py recover --free-confirmed
```

복구는 대상 지문과 ID 형식을 검사하고 해당 객체만 인증 GET한다. 길이와 해시가 일치할 때만
DELETE하며 204 후 기록을 지운다. 복구 PASS는 원래 인증 점검의 성공을 의미하지 않는다.
404, 불일치, 불완전한 기록, 통신 오류는 자동 삭제하지 않는다. 삭제 응답 유실 등으로 404이면
관리자가 지연된 쓰기가 끝났고 정확한 ID가 없는지 별도로 확인한 후에만 해당 기록을 별도 보존 경로로
옮긴다. 확정할 수 없으면 중단한다. 일괄 삭제, 접두사 순회, 임의 객체 삭제는 금지한다.

## 4. 결과 전달

설치, fal, R2, 필요시 복구 각각 성공·실패·미검증만 전달한다. PASS만 성공이며 실행하지 않은
항목은 미검증이다. 키·URL·응답·예외·로그·스크린샷은 전달하지 않는다. 환경 덤프와 journal 출력은 금지한다.

## 비활성 계획 및 오프라인 검사

plan.json은 FLUX.2 [dev] 기반 첫 스타일 LoRA 계획이다. 승인과 예산, 데이터 권리와 해시,
호환 엔드포인트 확정 전 제출하지 않는다. styles/first/v0001 아래 dataset, manifest, adapter를
구분하고 새 버전마다 별도 경로를 사용한다. 원본·가중치는 Git에 넣지 않는다.

일반 사용자 새 임시 venv에서 WHEELHOUSE를 검증한 wheel 디렉터리로 지정한다.

```bash
python -I -m pip --isolated install --no-index --find-links="$WHEELHOUSE" --require-hashes --only-binary=:all: --no-deps -r requirements.txt
python -I -m pip check
python -B -m unittest discover
```

기본값 검사는 큐 비활성, 예산 0, 미승인, 학습 엔드포인트 미지정만 확인한다. verify.py는
plan.json을 읽지 않는다. 합성 환경과 전송 대역으로 실제 CLI의 요청 범위와 train·generate
전송 0건을 확인한다. 실제 큐·워커, 비용 집행, 관리자 설치와 외부 인증은 모의 검사 범위 밖이다.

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
--no-deps를 강제한다. 해시 오류는 원인 확인 전 재시도하지 않는다. 상태와 원장은 root 전용이며 ggill에는 쓰기 권한을 주지 않는다. systemd 정적 검사 후 수동 유닛 3개를 배타적으로 연결하고 재로딩한다.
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
허용 문자 밖의 입력은 거부한다. R2에는 실행별 소켓 식별자 GGILL_SESSION을 추가한다. 이 목록을 시작 전에 root 전용
/run/ggill-check 아래 임시 EnvironmentFile로 작성하고 동기 실행 후 제거한다.
직접 systemctl start를 사용하지 않는다. 관리자 도구가 강제 종료되어 임시 경로가 남으면
추가 실행을 중단한다. 관리자가 세 유닛이 모두 종료됐는지, 이번 실행에서 생성한 root 전용
일반 파일과 디렉터리인지 메타데이터로 확인한 뒤 해당 임시 파일과 빈 디렉터리만 정리한다.
출처 불명 파일이나 링크는 건드리지 않는다.

[fal 조회](https://fal.ai/docs/platform-apis/v1/models/requests/by-endpoint)는 무인증 거부 후 인증 200을 요구한다.
조회 실패 시 권한을 확대하지 않는다. 인증 성공은 제작 승인이 아니다.

## 3. R2 점검과 읽기 전용 복구

**무료 범위가 불명확하면 점검·복구·추가 조회 모두 건너뛴다.** 매번 관리자가 Standard 저장과
Class A·B 요청 무료 잔여량, 정리 전까지 남을 수 있는 32바이트의 저장 비용, 동일 계정·버킷,
전용 접두사 독점 쓰기, 자동 이벤트와 보존 잠금 없음을 확인한다. 잔여 객체를 안전하게
관리할 수 없으면 시작하지 않는다. 자동 요금 조회나 비용 보장은 없다.

신규 점검은 한 번만 실행한다.

```bash
sudo /usr/bin/python3 -IB admin.py r2 --free-confirmed
```

플래그와 별도로 화면에 표시되는 이번 실행의 확인 코드를 조건 확인 후에만 직접 입력한다.
확인 코드는 저장하지 않는다. 매 실행마다 관리자 도구가 새 Linux 추상 Unix 소켓을 만들고
서비스 UID·GID와 systemd MainPID, 작업 종류 및 계정·버킷 지문을 대조한다. 서비스는 상대
UID 0을 확인하고 각 HTTP 요청 직전에 같은 연결로 순서별 허가를 받아야 한다. 직접 CLI,
단독 서비스 실행, 종료된 관리자의 임시 파일이나 이전 확인만으로는 R2에 요청할 수 없다.
이미 전송을 허가한 요청은 중단 시 완료 여부가 불명확할 수 있다.

### 기록과 복구

- 관리자 도구만 임의 ID와 32바이트 합성 본문을 생성한다. 새 설치의 root:root 스테이징
  디렉터리(0755), state와 state/ledger(0700), 기록(0600, 단일 링크 일반 파일)을 사용한다.
  이전 ggill 소유 상태는 재사용·권한 변경하지 않는다. 경로와 소유가 맞지 않으면 중단한다.
- [조건부 PUT](https://developers.cloudflare.com/r2/api/s3/conditional-operations/) 전에
  /opt/ggill-check/state/pending.json에 ID·대상 지문·본문 SHA-256을 남기고 독립된
  ledger/<id>에 기록의 SHA-256을 동기화한다. 대상은 ggyaal-illustrator/probes/<id> 하나다.
  PUT 200 후 서비스가 다음 조회를 요청하면 관리자 도구가 <id>.ack를 남긴다.
  이어서 본문 일치, 30초 서명 GET, 익명 거부를 점검한다. 공개 도메인은 별도다.
- **정상 종료와 중단 모두 자동 DELETE는 없다.** 로컬 원장과 ack는 요청 의도와 클라이언트가
  관찰한 진행 단계를 나타낸다. 동일 내용으로 교체된 객체나 생성 주체를 증명하지 못한다.
  pending이 있으면 신규 점검을 차단한다. 중단·응답 유실 시 새 PUT을 보내지 않는다.

복구가 필요하면 동일한 무료·독점 조건을 다시 확인하고 새 코드를 입력한다.

```bash
sudo /usr/bin/python3 -IB admin.py recover --free-confirmed
```

복구는 대상 지문과 독립 원장을 대조하고 <id>.used를 배타적으로 기록한 뒤 인증 GET을 한 번만
허가한다. PASS는 길이와 해시 일치만 뜻한다. 중단·404·통신 오류가 나더라도 사용 표시를
지우거나 재실행하지 않는다. 변조·보관·사용된 기록은 거부한다.

### 관리자 수동 확인 및 정리

1. 추가 조회도 무료임을 확인하고, 관리자 전용 화면에서 정확한 객체 ID에 대한 제공자 측
   생성 이력, 시각, 전용 작성 주체와 최초 조건부 생성 성공을 로컬 원장과 독립적으로 대조한다.
   응답 유실 시에도 로컬 기록만으로 생성 성공을 추정하지 않는다.
2. 생성 이후 모든 쓰기 이력과 현재 객체의 동일성, 독점 쓰기 지속 여부를 확인한다.
   본문 해시나 ETag만으로 판정하지 않는다. 교체·변조·재사용 의심, 이력 부재, 주체 불명,
   동시 쓰기 가능성 중 하나라도 있으면 삭제하지 않고 기록을 보존한다.
3. 원래 객체임이 입증되고 교체가 불가능한 경우에만 관리자가 해당 단일 객체를 직접 정리한다.
   지연 쓰기가 끝나고 대상 부재가 확정되면 관리자만 pending.json을 같은 파일시스템의
   ledger/<id>.closed로 덮어쓰기 없이 이동한다. 원장·사용 표시는 계속 보존한다.
   일괄 삭제와 접두사 순회는 금지한다.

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

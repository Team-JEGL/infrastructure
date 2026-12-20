# MN56 Illustrator 관리자 수동 점검

경로 검증 수정이 병합된 뒤 해당 PR의 독립 리뷰 승인 전체 HEAD를 관리자 전용 깨끗한 체크아웃에 준비한다.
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

MN56에서 systemd가 FragmentPath로 /etc/systemd/system 아래의 링크 자체를 보고하면
기존 #35 검증이 실패할 수 있다. 수정 전 코드로 재시도하거나 .installing을 직접 지우지 않는다.
관리자는 수정본의 전체 SHA와 깨끗한 상태를 위와 같이 확인하고 **설치 명령은 건너뛴 뒤**
아래 읽기 전용 확인부터 진행한다.

```bash
(
set -eu
base=/opt/ggill-check
stage=$(readlink "$base")
[[ $stage =~ ^/opt/\.ggill-stage-[a-z0-9_]{8}$ ]]
stat -c '%F %u %a %N' "$base" "$stage" "$stage/.installing"
for unit in ggill-check-{fal,r2,recover}.service; do
  systemctl show "$unit" -p FragmentPath -p UnitFileState -p LoadState -p DropInPaths -p ActiveState
  stat -c '%F %u %a %N' "/etc/systemd/system/$unit" "$stage/$unit"
  stat -Lc '%d:%i %n' "/etc/systemd/system/$unit" "$base/$unit" "$stage/$unit"
done
)
```

세 링크가 모두 생성된 이번 유형에서는 첫 번째와 루프 내 `stat -c` 출력으로 링크를
따라가지 않고 확인한다. base와 세 시스템 링크는 root 소유 심볼릭 링크여야 한다.
stage 자체는 디렉터리, .installing과 stage의 각 유닛 자체는 일반 파일이어야 하며
모두 UID 0이고 그룹·기타 쓰기 권한이 없어야 한다. 각 시스템 링크는 해당
`$stage/$unit`을 직접 가리키고 `stat -L`의 장치 번호와 inode 세 쌍이 일치해야 한다.
FragmentPath는 해당 유닛의 `/etc/systemd/system/$unit`, `$base/$unit`, `$stage/$unit`
중 하나만 허용한다. linked, loaded, 빈 DropInPaths, inactive 또는 failed를 확인한다.
명령 실패나 불일치가 하나라도 있으면 중단한다. rollback 자체는 유닛 파일 유형을 검사하지 않는다.
아래 rollback PASS 후 기본 링크와 세 유닛 링크가 사라지고 세 LoadState가 모두 not-found인지
확인한 뒤 수정본으로 1단계를 진행한다. 이전 스테이징과 원장은 보존한다.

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

설치 PASS 후 독립 리뷰 및 병합을 마친 관리자 전용 체크아웃에서만 진행한다.
비녹화 로컬 TTY에서 관리자가 직접 실행한다. 디버그 세션은 사용하지 않는다.
기존 설치를 교체하지 않는다. 재사용하려면 아래 명령 실행 후 일회용 코드를 직접 입력한다.

```bash
sudo /usr/bin/python3 -IB admin.py fal --reuse-key
```

재사용은 admin.py 점검 전용이다. /etc/ggyaal-illustrator 디렉터리(root:root 0700)와
그 안의 env 일반 파일(root:root 0600, 단일 링크)만 허용한다. 링크를 따라가지 않는다.
최대 64 KiB, 줄당 4096바이트로 제한한다. 빈 줄, #으로 시작하는 주석, 단순 NAME=value만
지원한다. 따옴표·역슬래시가 있는 할당, CR, NUL, 필수 키 누락·중복 등은 거부한다.
행 단위로 검사해 점검 종류별 허용 필드만 보관한다. 전체 파일 로딩, source, 복사,
환경변수 일괄 등록, 값 출력 및 인자 전달은 금지한다. 실패 시 파일이나 권한을 변경하지 않는다.
별도 비밀 관리 원본에서 직접 숨김 입력하려면 기존 명령을 사용한다.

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

기존 PASS가 불명확하면 반복하지 않는다. 신규 점검은 한 번만 실행한다.
재사용 시 아래 명령에서 r2 뒤에 --reuse-key를 추가한다. recover도 같은 순서를 사용한다.
--free-confirmed와 관리자 일회용 코드 및 복구 절차는 그대로 필요하다.
이 옵션은 학습·업로드 등 manual.py 명령에는 적용되지 않는다.

```bash
sudo /usr/bin/python3 -IB admin.py r2 --free-confirmed
```

r2와 recover 모두 수동 입력과 키 재사용에 같은 두 단계 승인을 적용한다.

1. 첫 코드는 자격 증명 읽기만 승인한다. 거부하면 파일을 열거나 키를 입력받지 않는다.
2. 읽은 계정 ID와 버킷 이름의 형식을 검사한다. 관리자 전용 비녹화 /dev/tty에서
   작업 이름과 대상 지문을 확인한다. 지문은 소문자 계정 ID, 슬래시 한 개, 버킷 이름을
   순서대로 연결한 ASCII 바이트의 SHA-256 전체 64자리다. 공백과 끝 줄바꿈은 제외한다.
   관리자에게 별도로 확인된 대상의 지문과 전부 대조한다. 원문이나 키를 명령 인자에 넣지 않는다.
   해당 비공개 대상의 Standard 저장·Class A/B 무료 잔여량과 32바이트 잔여 객체 비용,
   접두사 독점 쓰기, 이벤트·보존 잠금 없음, 안전한 정리 가능 여부를 다시 확인한 뒤에만
   두 번째 새 코드를 입력한다. 대조 근거가 없거나 하나라도 다르면 중단한다.

두 번째 승인 전에는 임시 환경 파일을 만들거나 서비스를 시작하지 않는다. 승인 후에는
같은 메모리 값만 전달하며 원본을 다시 읽지 않는다. 승인 중 파일을 교체해도 이번 대상은
바뀌지 않는다. 대상 변경 시 중단하고 처음부터 새로 승인한다. TTY가 없으면 중단한다.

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

## 별빛 서고 오프라인 준비

MN56 일반 사용자로 이 디렉터리에서 `timeout 60 python3 -IB starlit.py`를 실행한다.
사전에 별도로 확인한 두 ZIP의 SHA-256과 대조한다. 함께 전달된 매니페스트만으로
출처나 권리를 증명할 수 없다. 원본은 ~/ggyaal-illustrator/incoming 아래 고정된
Starter 및 Starlit 24 파일만 읽는다. 다른 패키지나 임의 ZIP 검사에 사용하지 않는다.

전달 도구의 데이터 해시 대조와 계획 분리 방식을 채택했다. 전송·서명·승인·재시도는
관리자 점검 범위를 벗어나므로 포함하지 않았다. 기존 plan.json과 서비스는 그대로 둔다.
파일 목록, 링크, 크기, 압축률을 제한하고 메모리에서 Starter의 manifest.json과
번호별 PNG/TXT만 읽는다. 전달 스크립트, HTML, 지시문은 실행하거나 설치하지 않는다.
현재 RGB PNG 구조의 CRC, 압축 해제 길이, 필터, 크기, 해시, 캡션과 트리거를 검사한다.
중복 검사는 필터 적용 상태의 스캔라인과 정리한 캡션 기준이다. 재인코딩 및 유사 구도는
별도 검토한다. FAIL이면 제출하지 않고 원본과 검증 기준을 확인한다.

PASS 시 ~/ggyaal-illustrator 아래 매번 새 starlit-private-* 디렉터리(0700)에
manifest.json(0600)을 만든다. 번호는 같은 이름의 PNG/TXT 쌍을 가리킨다.
트리거와 해시는 비공개로 유지한다. 결과는 로컬 검토용이며 제출 형식이 아니다.
복구 시 새 결과를 사용 중지하고 이전 검증본을 선택한다. 원본, 인증 상태와 기존 계획은
덮어쓰지 않으므로 복구를 위해 서비스를 변경할 필요가 없다.

별빛 서고 24쌍의 권리 확인과 외부 전송 동의는 이미 받았다. 인물·개인정보 노출,
메타데이터, 유사 이미지 및 캡션 품질을 최종 검수한다.
이 오프라인 결과 자체로는 학습·생성을 허가하지 않는다. 이 단계에는 관리자 설치, 인증, R2 쓰기나 fal 호출이 필요 없다.

## 별빛 서고 v0001 관리자 수동 실행

아래 절차는 독립 리뷰 및 병합 후에만 사용한다. 기존 #35 점검 설치가 PASS이면 **재설치하지
않는다**. 미설치 시 위 1~3단계를 먼저 완료한다. 기존 fal·R2 PASS와 계정·버킷이 동일한지
관리자가 대조한다. PASS 증적이 불명확하면 중단한다. 신규 R2 점검을 반복하지 않는다.
기존 설치·유닛·계정·권한을 교체하지 않는다. 별도 상주 서비스나 자동 실행은 없다.

관리자 전용 신뢰 경로의 깨끗한 체크아웃에서 사본 및 경로 검증 수정을 모두 포함한 리뷰 승인 전체 HEAD와 대조한다. 사용자 쓰기
가능 경로에서 sudo로 코드를 실행하지 않는다. 아래 검사가 모두 성공한 뒤에만 같은 터미널에서
진행한다. SHA는 squash 커밋 대신 실제 리뷰한 PR HEAD를 쓴다.

```bash
head_sha=$(git rev-parse HEAD) &&
  test "$head_sha" = '<REVIEWED_COPY_PR_HEAD_SHA>' &&
  changes=$(git status --porcelain --untracked-files=all) &&
  test -z "$changes" &&
  cd config/mn56/illustrator
```

모든 명령은 **각각 따로** 비녹화 로컬 TTY에서 관리자 본인이 실행한다. 명령마다 기존
점검과 동일한 별도 비밀 관리 원본에서 R2 네 필드를 숨김 입력한다. upload 이외에는
FAL_KEY도 입력한다. 공통 env 파일을 읽거나 복사·source하지 않는다. 설치·두 점검 PASS,
리뷰·병합, 동일 계정, 공개 도메인 없는 비공개 버킷, 독점 쓰기, 이벤트·잠금 없음,
데이터·결과 보관과 모든 요청의 무료 잔여량을 확인한 뒤에만 일회용 코드를 입력한다.
이는 관리자의 실시간 확인이며 도구가 외부 승인이나 잔여량을 자동 조회하지 않는다.

### 1. 준비와 비공개 업로드

일반 사용자 ggyaal이 위 오프라인 검사와 로컬 육안 검수를 끝낸 뒤 진행한다. 24쌍 전체를
원본 크기로 보고 구도 중복·깨짐·손·문자·워터마크·캡션 일치와 caBX 내 개인정보를 점검한다.
원본 두 ZIP과 검수한 비공개 사본은 그대로 보존한다. ggyaal이 사본 ZIP만 재압축 없이
기존 incoming 디렉터리에 `Ggyaal_Starlit_24_clean.zip`으로 복사한다. 기존 파일을 덮어쓰지
않고 ggyaal 소유의 일반 파일(0600)로 준비한다. 링크는 허용하지 않는다. 관리자는 독립적으로
확인한 Starter, 원본 데이터, 학습용 사본 순으로 SHA-256을 숨김 입력한다. 해시와 트리거는 공유하지 않는다.

```bash
sudo /usr/bin/python3 -IB manual.py upload
```

ggill 작업자가 읽기 전용으로 받은 세 ZIP을 메모리에서 해시 대조한다. Starter로 원본
24쌍을 검증한 뒤 PNG의 caBX만 제거하고 캡션 바이트를 유지해 001부터 024까지 PNG, TXT
순으로 ZIP을 재구성한다. 사본과 ZIP 전체가 다르면 전송 전에 중단한다. 재압축이나 추가
파일도 허용하지 않는다. 검증한 메모리 내 사본만
ggyaal-illustrator/styles/first/v0001/dataset/24.zip에 조건부 PUT하고 인증 GET으로
대조한다. Starter와 원본 데이터는 전송하지 않는다. 원장에는 R2 대상 지문과 해시 및 트리거를 남긴다.

### 2. 학습 1회

```bash
sudo /usr/bin/python3 -IB manual.py train
```

기존 500스텝 승인은 무효다. 관리자가 **실행 직전** [공식 요금과 규격](https://fal.ai/models/fal-ai/flux-2-trainer/api)을
직접 재확인하고 1,000스텝 총 USD 금액을 입력한다. 기준 단가 0.0064 × 1,000 = 6.40이다.
별빛 서고 fal-ai/flux-2-trainer 1,000스텝 1회, 총 USD 6.40 이하만 조건부 승인됐다.
비용 미확정·충전·추가 비용·재시도는 허용하지 않는다. 입력부터 전송 허가까지 120초를 넘기면
차단한다. [서명 GET](https://developers.cloudflare.com/r2/api/s3/presigned-urls/)은
900초 동안 소지자가 사용할 수 있으므로 fal에만 전달한다. [큐](https://fal.ai/docs/model-apis/model-endpoints/queue)
시작 제한은 600초이며 자동 재시도와 입출력 장기 저장을 끈다. PASS는 제출 ID 기록 완료다.

### 3. 학습 완료 직후 결과 보관

```bash
sudo /usr/bin/python3 -IB manual.py archive
```

[큐 결과 보관 시간](https://fal.ai/docs/api-reference/inference-api)이 짧다. 관리자 화면에서 완료를
확인하면 즉시 실행한다. 기존 ID만 조회하고 fal.media에서 최대 1 GB의 가중치를 받아
safetensors 헤더, F16·BF16·F32 텐서의 형상과 실제 바이트 수 및 범위를 확인한다. 다른 자료형은 거부한다. adapter/model.safetensors와 manifest/result.json을
동일 버전 아래 조건부 저장하고 다시 읽어 대조한다. 형식 검사로 모델 호환성을 보증하지 않는다.

### 4. 별도 유료 생성 승인 후에만

현재 승인에는 [첫 생성](https://fal.ai/models/fal-ai/flux-2/lora/api)이 포함되지 않는다.
승인과 요금을 별도로 확인한 관리자만 첫 명령의 플래그와 확인 코드를 사용한다.
저장된 가중치를 서명해 1024×1024 PNG 한 장만 요청한다.

```bash
sudo /usr/bin/python3 -IB manual.py generate --generation-approved
```

생성 완료 직후 별도로 실행한다.

```bash
sudo /usr/bin/python3 -IB manual.py preview
```

안전 판정과 RGB PNG 구조·해상도를 확인해 preview/first.png에 저장한다. 지원하지 않는
호스트·색상·부가 청크는 거부한다. 관리자가 결과의 스타일과 품질을 직접 비교한다.

### 중단과 보안 경계

- PASS(0)만 다음 단계로 진행한다. archive 또는 preview의 PENDING(2)은 아직 처리 중이다.
  완료 후 동일 조회 명령만 실행한다. FAIL(1)·강제 종료·응답 유실은 즉시 중단하고
  관리자 화면과 원장을 대조한다. 로그·키·URL·응답·예외를 전달하지 않는다.
- 기존 /opt 잠금 아래 root만 state/ledger/starlit-v0001-* 기록을 배타 생성하고 동기화한다.
  intent 이후 같은 변경을 다시 허가하지 않는다. 원장 삭제·초기화·재설치·버전 변경·자동
  삭제·덮어쓰기로 우회하지 않는다. 일부 저장되거나 요청이 실제 처리됐을 수 있다.
- systemd-run으로 최대 600초간 ggill 작업자를 실행한다. 관리자와 작업자는 추상 Unix 소켓의
  상대 자격과 서비스 MainPID를 확인한다. 키는 명령행·파일에 넣지 않고 소켓으로만 전달한다.
  관리자 프로세스가 요청 순서별로 허가하며 중단 시 이미 허가한 요청은 완료될 수 있다.
  강제 중단 시 작업자 종료와 설치 경로 내 manual-* 임시 코드의 출처를 관리자가 확인한다.
- 모의 검사는 일반 사용자 테스트 환경에서 `timeout 60 python3 -B -m unittest discover`로
  실행한다. 실제 소켓과 파일 디스크립터를 쓰되 관리자 권한·systemd·HTTPS는 대역이다.

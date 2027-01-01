# MN56 Illustrator 관리자 수동 점검

## R-21 적용 범위

아래 과거 실행 예시 중 `train`, `train-v2`, `generate`, 신규 `sample-set`은 중단했다.
기존 확인 플래그, 재시도, 스타일 버전, 블렌드도 예외가 없다. 독립 실행기는 검토된 배지·테두리
등록부를 확인하지 않고 직접 제출하므로 샘플 이름이나 문장으로 용도를 추측하지 않는다.
기존 `sample-set --collect`, 보관과 결과 조회는 유지한다. 배지·테두리 신규 생성은
[image-api의 검토된 템플릿 또는 등록 문장](../image-api/README.md)을 사용한다.
이 변경은 다른 설치본의 실행이나 이미 제출된 작업을 중지하지 않는다.

## 이전 절차와 참고 자료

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
manual.py의 키 재사용 범위와 승인 절차는 아래 업로드·학습·보관 절을 따른다.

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
  익명 GET은 401·403 또는 400의 4,096바이트 이하 DTD 없는 UTF-8 Error XML에서
  Code가 `InvalidArgument`이고 ArgumentName(없을 때만 Message)이 정확히
  `Authorization`인 경우만 차단으로 인정한다.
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

모든 명령은 **각각 따로** 비녹화 로컬 TTY에서 관리자 본인이 실행한다. 기본값은 명령마다 기존
점검과 동일한 별도 비밀 관리 원본에서 R2 네 필드를 숨김 입력한다. upload 이외에는
FAL_KEY도 입력한다. 공통 env 파일을 직접 열거나 복사·source하지 않는다.

`manual.py upload --reuse-key`, `manual.py train --reuse-key`, `manual.py archive --reuse-key`,
`manual.py generate --generation-approved --reuse-key`(두 옵션 순서 무관), `manual.py preview --reuse-key`는
명령마다 일회용 코드로 읽기를 승인하면 도구가 저장된 R2 네 필드를 읽는다. upload 외에는
FAL_KEY도 함께 읽는다. /dev/tty에 표시된 계정/버킷 SHA-256을 3절과 같은 방법으로
독립 확인한 지문과 전부 대조한 뒤 새 코드로 승인한다. 해시 입력, 학습·생성 총액 확인과
실행 승인은 그대로 필요하다. 읽기 승인을 거절하면 키를 읽지 않고 작업자도 시작하지 않는다.
`manual.py archive --rescue --reuse-key`(두 옵션 순서 무관)는 R2 네 필드만 읽고 FAL_KEY는 읽지 않는다.

설치·두 점검 PASS,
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
비용 미확정·충전·추가 비용·자동 재시도는 허용하지 않는다. 입력부터 전송 허가까지 120초를 넘기면
차단한다. [서명 GET](https://developers.cloudflare.com/r2/api/s3/presigned-urls/)은
900초 동안 소지자가 사용할 수 있으므로 fal에만 전달한다. [큐](https://fal.ai/docs/model-apis/model-endpoints/queue)
시작 제한은 600초이며 자동 재시도와 입출력 장기 저장을 끈다. PASS는 제출 ID 기록 완료다.

첫 제출 실패 원인을 해결하고 별도 승인을 받은 경우에만 `manual.py train --second-attempt`를
한 번 사용할 수 있다. 저장 키는 `--reuse-key`를 함께 지정하고 읽기를 다시 승인한다.
같은 fal 계정의 제공자 화면에서 **요청 0건·청구 0**을 확인하고 전용 일회용 코드를 입력한다.
조회가 제한되거나 반영 지연 등으로 불확실하면 중단한다. 대상 지문, 요금 상한, 120초 제한,
유료 실행 승인을 다시 확인한다. 첫 train.intent를 보존하고 그 SHA-256을 담은
train.second.intent를 전송 허가 전에 배타 생성한다. train.accepted(2xx 관측), train.receipt
또는 두 번째 의도가 있으면 차단한다. 성공 시 기존 train.receipt로 보관을 진행한다.

**최종 예외**인 `manual.py train --third-attempt`는 첫 두 intent만 있고 접수·영수증이
없을 때만 가능하다. 같은 팀에서 두 시도 합계 요청 0건·청구 0, 거절 원인 해결, 별도 유료
승인을 각각 일회용 코드로 확인한다. 대상 지문과 총 USD 6.40 이하 요금, 120초 내 전송 허가,
재사용 시 별도 읽기 승인도 동일하다. 두 원장의 연결과 대상을 검증하고 두 파일의 SHA-256을
담은 train.third.intent를 배타 생성한다. 이후 전송 실패·시간 초과를 포함해 네 번째는 없다.

#### fal 큐 거절 확인

[제출 규격](https://fal.ai/docs/api-reference/inference-api/queue/submit.md)은 401을 인증 필요·잘못된 자격 증명,
403을 권한 부족·키의 모델 제한·계정 잠금·지출 한도 등으로 설명한다. 두 응답은 JSON
`detail` 문자열과 선택적 `type`을 사용한다. [일반 오류 문서](https://fal.ai/docs/model-apis/errors.md)의
검증 오류는 `detail` 배열에 `type`, `msg` 등을 담는다. 일부 플랫폼 오류의 `error_type`과
`X-Fal-Error-Type`은 모든 제출 거절에 보장되지 않는다. 큐 4xx 본문은 최대 4,096바이트만
읽으며 관리자 TTY에는 고정 분류 또는 미상 표식만 남긴다. 문구 매칭은 추정이며 이전 POST의
원인을 상태 GET 404나 이력 GET 403으로 확정할 수 없다.

- [키 설정](https://fal.ai/docs/documentation/model-apis/authentication/key-based.md)에서 팀과 키 활성 상태,
  `Authorization: Key …` 형식, 모델 제출·조회 가능한 API 프리셋 또는 동등 권한을 확인한다.
  READONLY는 제출할 수 없다. [학습 모델](https://fal.ai/models/fal-ai/flux-2-trainer/api)에
  ADMIN이 필요하다는 근거는 없다.
- Allowed models 제한이 있으면 `fal-ai/flux-2-trainer` 포함 여부와
  [조직 모델 제어](https://fal.ai/docs/platform-apis/v1/account/model-access-controls.md)의 API 허용 상태를 확인한다.
- Billing 잔액과 계정 잠금, [지출 제어](https://fal.ai/docs/documentation/organizations/spending-controls.md)의
  키·멤버·팀별 한도 및 자동 잠금을 확인한다. 잔액 소진은 잠금의 가능한 원인이다.
  미상 또는 청구 불확실 시 제출하지 않는다.

#### 기존 세 시도 소진 후 별도 승인하는 train-v2

[기존 모델](https://fal.ai/api/openapi/queue/openapi.json?endpoint_id=fal-ai/flux-2-trainer)의 POST에는
폐기 표시가 없다. 403만으로 폐기나 대체를 확정할 수 없다. 키의 Allowed models와 별도로
[조직 모델 접근 보고서](https://fal.ai/docs/platform-apis/v1/account/model-access-controls.md)의
API 허용 상태도 확인한다. UI와 API 상태는 별개다.

[v2 입력·출력](https://fal.ai/models/fal-ai/flux-2-trainer-v2/api)의 주요 필드와 기본값은
기존과 같다. image_data_url에 동일한 24쌍 ZIP(권장 10장 이상, 같은 이름의 PNG와 TXT)을
제공한다. 캡션 누락 시 default_caption이 필요하다. steps는 100~20,000, 기본 1,000이며
학습률 기본값은 0.00005다. 안전 검사를 켜고 output_lora_format은 fal로 고정한다(comfy도 지원).
config_file과 diffusers_lora_file 중 후자의 가중치를 기존 safetensors 검사 후 저장한다.
[FLUX.2 LoRA](https://fal.ai/models/fal-ai/flux-2/lora/api)의 loras[].path로 전달하는 규격과
맞는다. 실제 가중치 로딩은 검증하지 않았다.

기존 승인은 승계하지 않는다. 세 건 합계 요청 0건·청구 0과 v2 접근, 별도 유료 승인을
각각 확인한 뒤에만 관리자가 `manual.py train-v2`를 사용한다. 저장 키는 `--reuse-key`로
별도 확인한다. [공식 요금](https://fal.ai/models/fal-ai/flux-2-trainer-v2)은 1,000스텝에
USD 0.0064 × 1,000 = 6.40이다. 같은 상한과 120초 제한을 적용한다. 기존 세 intent의
해시를 train-v2.intent에 연결한다. 기록 후에는 실패·시간 초과에도 재시도하지 않는다.
archive는 train-v2.receipt가 있으면 v2에서 조회하며 두 학습 receipt가 공존하면 중단한다.

### 3. 학습 완료 직후 결과 보관

```bash
sudo /usr/bin/python3 -IB manual.py archive
```

[큐 결과 보관 시간](https://fal.ai/docs/api-reference/inference-api)이 짧다. 관리자 화면에서 완료를
확인하면 즉시 실행한다. 기존 ID만 조회하고 fal.media에서 최대 1 GB의 가중치를 받아
safetensors 헤더, F16·BF16·F32 텐서의 형상과 실제 바이트 수 및 범위를 확인한다. 다른 자료형은 거부한다. adapter/model.safetensors와 manifest/result.json을
동일 버전 아래 조건부 저장하고 다시 읽어 대조한다. 형식 검사로 모델 호환성을 보증하지 않는다.

상태 GET의 202는 요청 번호가 일치하고 오류 없이 IN_QUEUE 또는 IN_PROGRESS인 경우에만
PENDING(2)으로 종료한다. 자동 재시도는 없다. 200 COMPLETED에서만 결과 GET을 진행하며
실패·취소도 COMPLETED일 수 있어 결과 오류를 확인한다. 결과 GET의 202는 거부한다.
현재 X-Fal-Store-IO: 0은 요청 이력에 입출력을 보관하지 않는다. 완료 후 큐에서
결과를 받을 수 있는 시간은 1시간(10 KB 이상은 6분)이다. 만료 시 404가 될 수 있다.
향후 제출 전 즉시 수집할 운영자와 시간을 확보한다. 장기 보존은 별도 개인정보 검토가 필요하다.

#### 이미 확보한 v2 결과 보관

별도 R2 쓰기 승인 후에만 `sudo /usr/bin/python3 -IB manual.py archive --rescue`를 사용한다.
root 소유 /var/lib/ggyaal-illustrator/rescue 및 상위 ggyaal-illustrator는 0700,
파일은 root 소유 0600 단일 링크여야 한다. verified.json에는 train-v2.receipt 원본 바이트의
SHA-256인 receipt_sha256과 model.safetensors, config.json 각 이름을 키로 한
{"size": 바이트수, "sha256": 소문자 SHA-256}을 기록한다. 확보 시 검증한 기록을 사용한다.
가중치는 기존 1 GB, 설정 JSON은 10 MB 이하만 허용한다. 설정 원본의 해시를 검증한 뒤 URL이나 X-Amz-가 포함된 문자열 값을
[redacted]로 바꾼 사본만 전송한다. 원본은 변경하지 않고 manifest에는 전송 사본의 해시를
기록한다. 그 밖의 민감 정보는 사전 검토한다. 결과 원문과 fal 키는 사용하지 않는다.
기본값은 R2 네 필드를 숨김 입력한다. 저장 키는
`sudo /usr/bin/python3 -IB manual.py archive --rescue --reuse-key`(`--reuse-key --rescue`도 동일)로
읽는다. 일회용 코드로 읽기를 승인하면 저장된 R2 네 필드만 읽고 FAL_KEY는 읽지 않는다.
/dev/tty의 계정/버킷 SHA-256을 독립 확인한 지문과 대조한 뒤 새 코드로 승인한다.
`--rescue`는 archive 뒤에만 쓰며 `--reuse-key` 외 다른 명령·옵션과 함께 쓰면 거부한다.
작업자가 해시와 형식을 확인한 후 adapter/model.safetensors, adapter/config.json,
manifest/result.json 순서로 조건부 저장하고 각 객체를 다시 읽어 대조한다.
일반 archive와 같은 archive.intent를 첫 PUT 전에 기록하므로 중간 실패 시 두 경로 모두
차단된다. 원장을 지우거나 학습을 다시 제출하지 않는다.

### 4. 별도 유료 생성 승인 후에만

[첫 생성](https://fal.ai/models/fal-ai/flux-2/lora/api)은 학습과 별개로 승인한다. 사용자는
샘플 1장을 **총 USD 0.03 이하**로 승인했다. [공식 요금](https://fal.ai/models/fal-ai/flux-2/lora)은
메가픽셀당 0.021이며 1024×1024(약 1.05 MP) 1장은 약 0.022다. 저장된 가중치를 서명해
PNG 한 장만 요청한다. 일반 archive와 `archive --rescue` 결과 모두 같은 archive.receipt에서 이어진다.

```bash
sudo /usr/bin/python3 -IB manual.py generate --generation-approved
```

저장 키는 `--reuse-key`를 덧붙인다. 키 입력 방식과 무관하게 매번 계정/버킷 지문을
확인한다. 별도 유료 승인 코드 뒤 관리자가 **실행 직전** 공식 요금 화면을 다시 보고 1장
총 USD를 입력한다. `0.xxxxxx` 형식의 0 초과 0.03 이하만 받는다. 입력부터 전송 허가까지
120초를 넘기면 POST 전에 차단한다. 마지막 코드로 1회 제출을 승인한다.

요청은 num_inference_steps=28과 고정 seed 560056을 명시한다. generate.intent에 USD 요금,
steps, seed, 엔드포인트, attempts=1, 업로드 해시, 대상 지문, 가중치 해시를 남겨 같은 입력으로
재현할 수 있다. 관리자 프로세스는 작업자가 만든 의도를 이 값과 정확히 대조한 뒤에만 기록한다.
intent는 POST 허가 전에 배타 생성한다. 이후 실패·시간 초과·응답 유실이 있어도 다시 제출하지
않는다. 1회 제한과 재시도 금지는 유지된다.

생성 완료 직후 별도로 실행한다. 저장 키는 `--reuse-key`를 덧붙인다.

```bash
sudo /usr/bin/python3 -IB manual.py preview
```

X-Fal-Store-IO: 0이므로 완료 후 큐 결과는 3절과 같이 1시간(10 KB 이상은 6분)이 지나면
다시 받을 수 없다. 완료를 확인하면 바로 실행한다. 상태 GET 202(IN_QUEUE·IN_PROGRESS)는
PENDING(2)으로 끝나며 원본을 받지 않는다. 같은 명령만 다시 실행한다.

안전 판정 후 받은 원본(최대 12 MB)은 **형식 검사 전에** root 전용 로컬 파일로 먼저 보관한다.
ggill 작업자는 root 파일에 쓸 수 없으므로 원본을 쓰기·크기 변경을 봉인한 memfd로 관리자
프로세스에 넘긴다. 관리자는 봉인, 크기, SHA-256을 확인하고
/var/lib/ggyaal-illustrator/preview/first.raw(root:root 0600, 단일 링크)를 배타 생성해
파일·디렉터리를 fsync한 뒤 원장 preview.raw에 {"sha256", "size"}를 기록한다.
상위 /var/lib/ggyaal-illustrator는 rescue와 같이 관리자가 준비한 root:root 0700이어야 하며
preview 디렉터리는 없으면 0700으로 만든다. generate와 preview는 이 경로가 안전하지 않거나
원본·preview.raw가 이미 있으면 키를 읽기 전에 중단한다. 즉 결과를 보관할 수 없으면 생성 요금을 쓰지 않는다.
이후 형식 검사가 실패해도 원본과 기록은 남고 preview는 다시 실행되지 않는다. 관리자가 원본을 직접
확인한다. 파일 생성 후 기록 전에 중단되면 원본 파일만 남고 역시 재실행이 차단된다. 지우거나 덮어쓰지 않는다.

형식은 1024×1024, 8비트 RGB, 비인터레이스 PNG만 받는다. 기존 IHDR·IDAT·IEND만 허용하던
기준을 [PNG 명세](https://www.w3.org/TR/png-3/) 5.4·5.6절에 따라 일부 완화했다. 보조 청크
(첫 글자 소문자)는 복원 화소를 바꾸지 않아 디코더가 무시해도 된다. 그중 아래 알려진 청크만 받는다.

- 고정 길이 색 공간·밀도 sRGB(1, 0~3), gAMA(4), cHRM(32), pHYs(9, 단위 0·1)는 첫 IDAT 앞에서
  각 1회만 허용하고 저장 사본에 유지한다.
- tEXt·zTXt·iTXt·tIME(7바이트, 1회)·iCCP(IDAT 앞 1회, sRGB와 공존 불가)는 허용하되 저장 사본에서 뺀다.
  생성 메타데이터에 프롬프트나 서명 URL이 들어갈 수 있기 때문이다. 원본은 로컬에만 남는다.
- PLTE와 그 밖의 핵심 청크, 모르는 보조 청크, 순서·중복·CRC 오류, IDAT 분리, IEND 뒤 데이터는 거부한다. 반복 가능한 텍스트를 포함해 청크는 모두 4,096개까지다.
  관리자는 봉인 여부를 먼저 확인한 뒤 크기를 본다. intent는 raw·stored 두 SHA-256만 받는다.

- caBX(C2PA 출처 정보)는 첫 IDAT 앞에서 1회만 허용하고 비공개 저장 사본에 바이트 그대로 유지한다.
  내용은 해석·출력하지 않으며 CRC·위치·횟수만 검사한다. 공개 사본 처리는 별도 범위다.

통과하면 정리한 사본을 preview/first.png에 조건부 저장하고 다시 읽어 대조한다.
preview.intent와 preview.receipt에는 원본과 저장 사본의 SHA-256을 함께 기록한다.
관리자가 결과의 스타일과 품질을 직접 비교한다.

#### 이미 보관한 원본으로 R2 사본만 저장

형식 검사 실패 등으로 원본과 preview.raw만 남고 preview.intent가 없을 때, 수정본 병합과
별도 R2 쓰기 승인 후에만 사용한다. fal에 요청하지 않으며 유료 재생성·재제출이 아니다.

```bash
sudo /usr/bin/python3 -IB manual.py preview --local
```

저장 키는 `--reuse-key`를 덧붙인다(순서 무관). R2 네 필드만 읽고 FAL_KEY는 읽지 않는다.
키를 읽기 전에 preview 디렉터리(root:root 0700)와 원본 존재, preview.raw 기록 형식을 확인한다.
매번 계정/버킷 지문을 확인하고 새 코드로 승인한다. 관리자는 first.raw(root:root 0600, 단일
링크)를 링크를 따라가지 않고 열어 크기와 SHA-256을 preview.raw와 대조하며, 다르면 작업자를
시작하지 않는다. 작업자도 같은 값을 다시 대조한 뒤 위 형식 검사를 거쳐 preview/first.png에
조건부 저장하고 다시 읽어 대조한다. preview.intent 이후 중단되면 두 preview 경로 모두 차단된다.
원본과 preview.raw는 변경하지 않는다.

### 5. 고정 시드 시험 세트(sample-set)

같은 LoRA의 그림체를 나중 학습본과 같은 조건으로 비교하기 위한 여러 장 생성이다. 세트마다
별도 유료 승인이 필요하다. 세트 정의(트리거, 프롬프트 원문, 장별 고정 시드, 생성 조건, 요금
상한)는 저장소의 `sample_sets.json`에만 두며 실행 중 입력받지 않는다. 첫 세트
`v0001-people-1`은 인물 5장(시드 560101~560105), LoRA scale 1.0, 1024×1024 PNG, num_images 1,
steps 28, guidance 2.5, acceleration regular, enable_prompt_expansion false, safety checker on이다.
프롬프트는 `트리거, 원문` 형태로 보내며 트리거는 archive.receipt의 트리거와 같아야 한다.

```bash
sudo /usr/bin/python3 -IB manual.py sample-set --set v0001-people-1
```

저장 키는 `--reuse-key`를 덧붙인다. 계정/버킷 지문과 별도 유료 승인 코드 뒤 관리자가
**실행 직전** 공식 요금 화면을 다시 보고 1장 USD와 세트 합계 USD를 입력한다. 1장이 정의와 코드의
상한(0.03) 이하, 합계가 상한(0.15) 이하이고 `1장 × 장수`와 정확히 같아야 시작한다. 입력부터 첫 POST
허가까지 120초, 마지막 POST 허가까지 300초를 넘기면 그 POST 전에 차단한다.

- 첫 장 의도 기록 시 세트 의도(sample-SET.intent: 정의·가중치·데이터셋 해시, 대상, 단가·합계)를
  남긴다. 이후 같은 세트는 결과와 무관하게 다시 제출하지 않는다.
- 장마다 관리자가 의도(시드, 프롬프트 해시, 정의 해시, 가중치, 요금, attempts=1)를 직접 다시 만들어
  작업자 값과 정확히 대조한 뒤 기록하고 POST를 허가한다. 접수 번호는 receipt로 남긴다.
- fal 큐의 4xx 확정 거절은 그 장만 rejected(사유, HTTP)로 기록하고 재시도 없이 다음 장으로 간다.
  시간 초과, 통신 실패, 2xx 뒤 접수 번호 없음 등 결과를 알 수 없으면 의도만 남기고 남은 장을 모두
  제출하지 않는다. 이미 접수된 장은 같은 실행에서 결과를 받아 저장한 뒤 FAIL(1)로 끝난다.
- 제출 뒤 같은 작업자에서 상태를 5초 간격으로 확인한다(최대 420초). 결과 원본은 **형식 검사 전에**
  memfd로 넘겨 /var/lib/ggyaal-illustrator/samples/SET/NN.raw(root:root 0600, 디렉터리 0700)에 보관하고
  원장 NN.raw(SHA-256, 크기, NSFW 표시)를 남긴다. 4절 형식 검사를 통과한 비공개 사본(caBX는
  바이트 그대로, 텍스트·시간·ICC는 제외)을 조건부 저장하고 다시 읽어 대조한다.
- 형식 검사에 실패한 장은 원본을 그대로 둔 채 invalid로 기록하고 다음 장을 계속 처리한다.
  작업자는 시작 후 420초가 지나면 새 결과를 받지 않고, 480초가 지나면 저장 의도를 시작하지 않고
  PENDING(2)으로 끝낸다(systemd 600초 제한 안에서 PUT·GET 완료). 이미 보관한 원본은 --collect가 이어 저장한다.
- R2 비공개 경로: `ggyaal-illustrator/styles/first/v0001/samples/SET/01.png`~`05.png`와 `manifest.json`.
  매니페스트에는 조건 전체, 장별 시드·전체 프롬프트·상태(stored·invalid·rejected·failed·unknown·not_submitted)·
  접수 번호·원본/사본 해시, 가중치·데이터셋·정의 해시, 단가·합계를 관리자 원장에서 만들어 기록한다.
- LoRA는 기존처럼 R2 adapter를 장마다 새 15분 서명 URL로 fal-ai/flux-2/lora POST 본문에만 넣는다.
  키와 서명 URL은 원장·로컬 원본 기록·R2 사본·매니페스트·출력 어디에도 남기지 않는다. MN56은 추론하지 않는다.

상태가 끝나지 않아 PENDING(2)이거나 결과 단계에서 FAIL(1)이면 POST 없이 결과 수집만 다시 한다.

```bash
sudo /usr/bin/python3 -IB manual.py sample-set --set v0001-people-1 --collect
```

`--collect`는 접수됐지만 저장되지 않은 장만 처리한다. 이미 보관한 원본은 크기·SHA-256을 대조한 뒤
fal 요청 없이 그 원본으로 저장한다(형식 검사 수정본 병합 후 등). 저장 의도 뒤 receipt가 없으면
(사본 PUT 유실) 세트 전체를 차단한다. 매니페스트가 기록되면 두 명령 모두 더 실행되지 않는다.
X-Fal-Store-IO: 0이므로 결과는 완료 후 수 분 안에 받아야 한다.

### 중단과 보안 경계

- PASS(0)만 다음 단계로 진행한다. archive 또는 preview의 PENDING(2)은 아직 처리 중이다.
  완료 후 동일 조회 명령만 실행한다. FAIL(1)·강제 종료·응답 유실은 즉시 중단하고
  관리자 화면과 원장을 대조한다. 관리자 TTY에만 실패 단계, 해당 요청 전송 여부,
  HTTP 상태(-는 미확인), 고정 원인을 표시한다. 제출 2xx 뒤 실패는 ‘접수됐을 수 있음’으로
  표시한다. 응답 유실이나 프로세스 중단 시 이 표시가 없어도 미접수를 뜻하지 않는다. 로그·키·URL·응답·예외를 전달하지 않는다.
- 기존 /opt 잠금 아래 root만 state/ledger/starlit-v0001-* 기록을 배타 생성하고 동기화한다.
  위 학습 예외 외에는 intent 이후 같은 변경을 다시 허가하지 않는다. 원장 삭제·초기화·재설치·버전 변경·자동
  삭제·덮어쓰기로 우회하지 않는다. 일부 저장되거나 요청이 실제 처리됐을 수 있다.
- systemd-run으로 최대 600초간 ggill 작업자를 실행한다. 관리자와 작업자는 추상 Unix 소켓의
  상대 자격과 서비스 MainPID를 확인한다. 키는 명령행·파일에 넣지 않고 소켓으로만 전달한다.
  관리자 프로세스가 요청 순서별로 허가하며 중단 시 이미 허가한 요청은 완료될 수 있다.
  강제 중단 시 작업자 종료와 설치 경로 내 manual-* 임시 코드의 출처를 관리자가 확인한다.
- 모의 검사는 일반 사용자 테스트 환경에서 `timeout 60 python3 -B -m unittest discover`로
  실행한다. 실제 소켓과 파일 디스크립터를 쓰되 관리자 권한·systemd·HTTPS는 대역이다.

## 별빛 서고 v0002 (33장, `--style-version v0002`)

v0002는 같은 트리거(`ggyaal_starlit`)로 학습하는 다음 LoRA 버전이다. 버전은 LoRA 버전으로만
구분한다. `manual.py`의 모든 명령은 `--style-version v0001|v0002`를 받고 **기본값은 v0001**이다.
옵션이 없으면 v0001의 이름·경로·원장·확인 문구가 이전과 같다. 작업자는 관리자가 넘긴 버전만 쓴다.

| 항목 | v0001 (기본) | v0002 |
| --- | --- | --- |
| R2 경로 | `ggyaal-illustrator/styles/first/v0001/` | `ggyaal-illustrator/styles/first/v0002/` |
| 데이터 | `dataset/24.zip` | `dataset/33.zip` |
| 원장 | `state/ledger/starlit-v0001-*` | `state/ledger/starlit-v0002-*` |
| 미리보기 원본 | `/var/lib/ggyaal-illustrator/preview` | `/var/lib/ggyaal-illustrator/preview-v0002` |
| 복구 입력 | `/var/lib/ggyaal-illustrator/rescue` | `/var/lib/ggyaal-illustrator/rescue-v0002` |
| 시험 세트 | `v0001-people-1` | `v0002-people-1` (같은 프롬프트·시드 560101~560105·조건) |
| 학습 | train(최대 3회) 이력 뒤 train-v2 | **train-v2 1회만**. train과 재시도 옵션은 거부 |

데이터 묶음 정의는 `datasets.json`에 버전별로 둔다. 저장소에는 원본 ZIP SHA-256, 장별 원본 PNG
SHA-256, 제외 장과 사유, RGBA 변환 허용 장 같은 해시와 형식 규칙만 있다. 이미지, 캡션, 33장 ZIP,
manifest는 저장소와 git worktree에 두지 않는다(공개 저장소).

- 원본: `~/ggyaal-illustrator/incoming/main.zip`(sha256 `9abf5883…f5a2`)의 34장 중 04번(v0001 017과 같은
  그림)을 뺀 33장. 원래 순서대로 01~33으로 다시 매기고 대응을 manifest에 남긴다(05→04 …).
- PNG: IHDR, caBX(선택), 연속 IDAT 여러 개, IEND만 받는다. 8비트 비인터레이스 RGB만 받고 RGBA는
  `flatten_alpha`에 적힌 장(07)만 흰 배경에 합쳐 단일 IDAT RGB로 다시 쓴다. 변환한 장은
  manifest `converted`와 장별 `converted: "rgba-on-white"`로 남는다. 설정에 없는 RGBA, 설정에 있는
  RGB는 모두 FAIL이다.
- 메타데이터: v0001과 같이 C2PA(caBX)를 지운다. 다른 보조 청크(텍스트·ICC·시간 등)가 있으면 FAIL이다.
  나머지 RGB 장의 IDAT 바이트는 그대로 둔다.
- 캡션: 준비 작업 초안 `~/.local/share/ggyaal-illustrator/v0002-prep/captions/NN.txt`(원래 번호)를 그대로
  쓴다. 줄바꿈 하나로 끝나는 한 줄 ASCII, `ggyaal_starlit, `로 시작, 트리거 1회, 중복 없음.
- 중복 검사는 v0001처럼 필터 적용 스캔라인 기준이다. 재인코딩·유사 구도는 육안 검수로 본다.

### 1. 일반 사용자: 33장 ZIP과 manifest 만들기

```bash
timeout 300 python3 -IB dataset.py build
```

v0002-prep 폴더 기준으로 동작한다. 네트워크와 관리자 권한을 쓰지 않는다. 고정 해시와 대조한 원본과
캡션 초안으로 `~/.local/share/ggyaal-illustrator/v0002-prep/dataset/`(0700)에 `33.zip`과
`manifest.json`(0600)을 만든다. 기존 파일은 덮어쓰지 않는다. 다시 만들려면 사용자가 직접 옮긴 뒤 실행한다.
ZIP 생성은 결정적이며 같은 입력이면 같은 바이트다. 07 변환본은 시스템 zlib 출력에 의존하므로 빌드와
업로드 사이에 zlib이 바뀌면 업로드가 안전하게 FAIL한다. 이때는 다시 빌드해 새 해시로 검수한다. 출력되는 세 SHA-256(main.zip, manifest.json, 33.zip)을
검수 기록으로 남긴다. manifest에는 장별 새 번호, 원래 번호, 원본·학습 PNG·TXT SHA-256, 크기, 변환 여부,
캡션 원문이 있다. 33장 육안 검수와 캡션 확인은 이 manifest와 ZIP으로 한다.

### 2. 관리자: 업로드, 학습, 보관

v0001 절차와 같이 리뷰한 HEAD의 깨끗한 체크아웃에서 각 명령을 따로 실행한다. `--reuse-key`도 같다.

```bash
sudo /usr/bin/python3 -IB manual.py upload --style-version v0002
sudo /usr/bin/python3 -IB manual.py train-v2 --style-version v0002
sudo /usr/bin/python3 -IB manual.py archive --style-version v0002
sudo /usr/bin/python3 -IB manual.py sample-set --set v0002-people-1 --style-version v0002
```

- upload: main.zip은 incoming에서, manifest.json과 33.zip은 prep의 dataset 폴더에서 링크 없이 연다
  (ggyaal 소유 일반 파일, 링크 수 1). 세 SHA-256을 main.zip, manifest.json, 33.zip 순으로 숨김 입력한다.
  확인 문구는 `33 pairs visually reviewed…`다. ggill 작업자가 원본과 manifest 캡션으로 ZIP과 manifest를
  메모리에서 다시 만들고 두 파일이 바이트 단위로 같을 때만 33.zip을 `styles/first/v0002/dataset/33.zip`에
  조건부 PUT한다. 원본과 manifest는 전송하지 않는다.
- train-v2: fal-ai/flux-2-trainer-v2 1,000스텝, 총 USD 6.40 이하, **1회만**. v0002 원장에 학습 기록이
  하나라도 있으면 차단한다. 제공자 화면의 v0002 학습 요청 0건, v2 접근, 별도 유료 승인을 각각 확인하고
  **제출 직전 사용자 재승인**을 따로 받는다.
- archive, generate, preview, sample-set은 v0001과 같은 절차를 v0002 이름으로 수행한다.
  v0002 세트는 `--style-version v0002`에서만, v0001 세트는 기본값에서만 실행된다.

## LoRA 조합 시험 세트(blend-a, blend-b, blend-c)

재학습 없이 저장된 v0001과 v0002 LoRA를 추론할 때 함께 적용해 비교한다. 학습, 업로드, 보관은 없고
5절 sample-set과 같은 절차로 fal 요청만 보낸다. **세트마다 병합 후 별도 유료 승인**이 필요하다.

- 근거: [fal-ai/flux-2/lora 스키마](https://fal.ai/api/openapi/queue/openapi.json?endpoint_id=fal-ai/flux-2/lora)의
  `loras`는 `{path, scale}` 배열(최대 3개, scale 0~4)이다. [요금](https://fal.ai/models/fal-ai/flux-2/lora)은
  메가픽셀당 0.021달러이며 LoRA **합계** 크기가 2 GB를 넘을 때만 할증(2~3 GB 1.5배 …)한다.
  가중치는 버전당 1 GB 이하만 보관하므로 두 개를 합쳐도 2 GB 이하이고 할증 대상이 아니다.
- 정의는 `sample_sets.json`의 `blend-*`이다. 프롬프트, 시드 560101~560105, 1024×1024 PNG와 생성 조건은
  `v0001-people-1`과 같고, `conditions.lora_scale` 대신 `loras`에 버전별 scale을 둔다.

| 세트 | 조합 | 원장 이름 접두어 |
| --- | --- | --- |
| blend-a | v0001 0.8 + v0002 0.4 | `starlit-blend-v0001s080-v0002s040-` |
| blend-b | v0001 0.7 + v0002 0.7 | `starlit-blend-v0001s070-v0002s070-` |
| blend-c | v0001 1.0 + v0002 0.3 | `starlit-blend-v0001s100-v0002s030-` |

- scale은 0 초과 2 이하, 0.01 단위 실수만 받는다. 버전은 서로 다른 2~3개다. 하나라도 어기면 키를 읽기 전에 거부한다.
- 단일 LoRA 세트(`v0001-people-1`, `v0002-people-1`)의 정의, 요청 본문(`loras` 1개, `lora_scale`), 원장 이름, R2 경로는 그대로다.

```bash
sudo /usr/bin/python3 -IB manual.py sample-set --set blend-a
```

- `--style-version`은 받지 않는다(조합할 버전은 정의에 있다). `--reuse-key`, `--collect`는 5절과 같다.
- 관리자는 각 버전 원장의 `upload.receipt`와 `archive.receipt`를 **읽기만** 한다. 둘 다 있어야 하며 트리거가 정의와
  같고, 업로드 대상이 같은 계정·버킷의 해당 버전 경로여야 한다. v0001·v0002 원장과 R2 객체는 바뀌지 않는다.
- 요청마다 두 가중치(`styles/first/v0001/adapter/model.safetensors`, `styles/first/v0002/...`)에 새 15분 서명 URL을
  만들어 정의 순서대로 `loras: [{path, scale}, {path, scale}]`에만 넣는다. 키와 URL은 어디에도 남기지 않는다.
- 원장은 `starlit-blend-<조합>-sample-blend-a.*`로 조합과 scale이 이름에 남는다. 의도의 `weights`와 `dataset`은
  버전별 가중치·데이터셋 SHA-256과 scale을 묶은 조합 해시다(원장 기록 512바이트 제한).
- 1장 상한 0.03, 세트 합계 상한 0.15, 재시도 없음은 5절과 같다. 예상 비용은 1장 약 0.022(1.048576 MP × 0.021),
  세트 5장 약 0.110, 세 세트 약 0.330달러다. 실행 직전 공식 요금을 다시 보고 입력한다.
- 결과: R2 `ggyaal-illustrator/styles/first/blend/<세트>/01.png`~`05.png`와 `manifest.json`, 로컬 원본은
  `/var/lib/ggyaal-illustrator/samples/<세트>/`. 매니페스트에는 5절 항목에 더해 `combination`과
  `loras`(버전, scale, 가중치·데이터셋 SHA-256)가 있다.

## 선택 기능 · 브라우저에서 fal 무료 확인 1회 승인

기존 TTY 명령과 설치기는 그대로 유지한다. 이 경로는 설치·권한 부여·자동 실행을 하지 않는다.
사용자는 별도 장치의 브라우저만 사용한다. 관리자는 MN56에서 요청을 열고 응답 한 줄을
전달한다. Cezar 서명, 커넥터, 채팅 발신자, 승인 파일 또는 에이전트의 관리자 권한에 의존하지 않는다.

### 신뢰 경계와 선행 조건

- 사용자만 통제하는 **별도 장치**와 프로필에 검토한 approve.html 하나만 제공하는 고정
  정적 서버가 필요하다. 주소는 정확히 http://localhost:8765 이다. 브라우저의 localhost
  보안 컨텍스트와 WebAuthn JSON API가 필요하다. 해당 장치에 에이전트, 원격 제어,
  다른 localhost 서비스, 개발용 가상 인증기, 신뢰하지 않는 확장·서비스 워커가 없어야 한다.
  RP ID는 localhost 전체에 걸친다. 다른 포트도 격리 경계가 아니다. 전용 장치와
  포트 소유권을 보장할 수 없으면 사용하지 않는다. 데모와 실사용 장치를 분리한다.
- 승인자 mn56-fal-owner 한 명이 단독 보유한 PIN 또는 생체 확인 가능한 인증기를 쓴다.
  등록과 기존 등록분을 포함한 매 승인에서 검증 결과가 단일 장치(BE=0), 미백업(BS=0)으로
  명확한 경우만 허용한다. 백업 가능·백업됨·판정 불가는 거부한다.
  동기화 계정 공유 금지. UV는 인증기 사용자 확인이며 실명이나 하드웨어 출처 증명은 아니다.
  최초 신원과 공개키의 결합은 관리자가 대면 확인한다. 서버는 발급 origin, RP ID 해시,
  등록된 credential ID와 공개키 서명, UP·UV, 요청 전체를 webauthn으로 검증한다.
  서명 카운터는 등록 시점의 값과만 비교한다. 이후 카운터 역행에 따른 복제 탐지는 제공하지 않는다.
- MN56 관리자 전용 검토본과 별도 관리자 Python 3.14 환경이 필요하다.
  requirements-approval.txt는 해당 환경만을 위한 해시 잠금이다. 기존 서비스 환경과
  분리하고 --require-hashes --only-binary=:all: 로 검증한다. root 전용 영속 로컬
  /var/lib/ggill-fal-approval 디렉터리( root:root 0700 )와 owner.json( root:root 0600,
  단일 링크, 최대 512바이트 )은 별도 승인 후 관리자가 준비한다. 상위 경로, 시스템 시계,
  검토본, Python 환경 및 기존 설치는 신뢰된 관리자만 변경할 수 있어야 한다.
  에이전트에 sudo, 쓰기 권한, 관리 장치 접근을 주지 않는다. 원장을 삭제·복원하지 않는다.

### 관리자와 사용자 절차

1. 최초 한 번 관리자가 위 환경에서 `python -IB admin.py fal-register`를 실행한다.
   관리자가 출력한 한 줄을 사용자에게 전달한다. 사용자는 전용 페이지에 붙여넣고 요청 ID와
   등록 목적을 확인한 뒤 등록 버튼을 눌러 인증기에서 본인을 확인한다. 응답 한 줄만
   관리자 입력으로 전달한다. 응답은 변환하거나 기록하지 않는다. 관리자는 **사용자 화면에서 직접**
   SHA-256과 관리자 출력의 첫 해시가 같은지 확인한다. 불일치하면 폐기한다.
   일치할 때만 다음 줄 공개 JSON을 위 owner.json으로 별도 등록한다. PASS는 등록 후보
   검증 결과다. 자동 등록·교체는 없다. 키 분실 시 기존 신뢰를 폐기하고 대면 재등록한다.
2. 관리자가 `python -IB admin.py fal-once`를 실행한다. 사용자는 페이지를 새로 열고
   출력 한 줄을 붙여넣는다. 관리자와 요청 ID, MN56, 발급자, 승인자, 만료, 작업을 확인하고
   **fal 무료 인증 1회 승인**을 눌러 인증기에서 본인을 확인한다. 응답을 같은 프로세스에
   한 줄로 전달한다. 서명 응답도 유효 시간 중에는 민감하므로 채팅·원장·로그에 남기지 않는다.
3. 요청은 프로세스 메모리에만 존재한다. 무작위 256비트 ID, 발급·만료 초와 고정 대상을
   서명에 묶고 실시간과 부팅 경과 시간으로 300초 미만만 허용한다. 입력은 한 번만 받는다.
   배타적 생성과 파일·디렉터리 fsync 후 기존 fal 키를 읽어 기존 fal 유닛만 한 번 시작한다.
   익명 GET 401/403 이후 인증 GET 200만 성공이다. 오류·취소·중단 시 종료한다.
   실패한 요청을 재시도하지 않는다. 상태가 불명확하면 관리자 확인 후 새 승인부터 시작한다.
   R2, 학습, 생성, 업로드, 임의 URL 또는 추가 인수를 지원하지 않는다.

### 오프라인 재현

실사용 장치와 분리된 테스트 장치에서 테스트용 패스키만 사용한다. 위 의존성과
Playwright 1.58.0 및 대응 Chromium이 미리 준비된 환경에서 이 디렉터리 기준으로 실행한다.

- `timeout 60 python -B check_offline.py`로 가상 CTAP2 등록·승인부터 모의 GET까지
  확인한다. CI는 필수 승인 테스트 누락 또는 테스트 건너뛰기가 있으면 실패한다.
- 사람이 직접 확인할 때는 테스트 관리자가 일반 계정으로 `timeout 600 python -B demo_approval.py`를
  실행한다. 사용자는 위 localhost 주소에서 모의 등록 → 모의 검증기로 전달 → 1회 승인으로 이동
  → 승인 → 모의 검증기로 전달 순으로 진행한다. 결과는 ‘모의 fal PASS · 소진 완료’다.
  데모는 임시 디렉터리에만 자동 등록하며 가짜 키와 모의 GET을 쓴다. 테스트용 패스키는
  인증기에 남을 수 있다. 데모를 운영에 사용하거나 외부에 노출하지 않는다.

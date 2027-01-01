# 공개용 PostgreSQL 일일 백업

서울 03시 1회, 목표 RPO 24시간, RTO 4시간. auth_db, user_db, notification_db만 포함한다.
Kafka, Redis, 이미지와 서버 설정은 별도다. 기존 6 DB용 스크립트와 같은 Compose peer 접속,
custom dump, 오류 즉시 중단 방식을 쓴다. DB별 스냅샷은 서로 다른 시점이다.
pg_dumpall --roles-only --no-role-passwords로 역할과 멤버십을 저장한다.
비밀번호 해시는 제외하고 대상 postgres 관리자는 유지한다. 앱 암호는 복구 후 별도 재설정한다.

## 최초 준비 (승인 후)

- 이미지와 분리된 비공개 R2 버킷에 먼저 잠금을 걸고, 잠금 기간보다 긴 수명 주기 만료를 설정한다.
  잠금과 만료는 암호문과 receipts/ 모두에 적용한다. 잠금 만료 뒤에는 덮어쓰기와 삭제가 가능하다.
  [전용 버킷의 Object Read & Write 키](https://developers.cloudflare.com/r2/api/tokens/)를 쓰고 Admin 키는 PC에 두지 않는다.
  백업은 PutObject와 GetObject만 호출한다. 쓰기 키 자체는 삭제 권한도 가질 수 있어 잠금을 검증한다.
  복구용 목록 조회와 읽기 전용 키는 별도 보관한다.
- Python 3.12 가상환경에서
  `/opt/offsite/bin/pip install --require-hashes -r scripts/postgres-offsite-requirements.txt`로 설치한다.
  공개키 파일과 인증된 스트림 암호화를 지원해 무인 실행에 적합한 age를 사용한다.
  Linux amd64·arm64에서 `bash scripts/age-archive.sh`가 출력한 파일만 [공식 고정 릴리스](https://github.com/FiloSottile/age/releases/tag/v1.2.1)에서 새 임시 폴더에 받는다.
  `bash scripts/age-archive.sh "$work"`로 해당 아키텍처의 SHA-256 한 건을 검증한 뒤에만
  압축을 풀고 age와 age-keygen을 /usr/local/bin에 설치한다.
  격리된 복구 기기에서 umask 077 후 `age-keygen -o identity`, `age-keygen -y identity >recipient`.
  개인키는 암호화된 오프라인 매체 두 곳에 보관하고 이전 키도 보존 만료까지 유지한다.
  운영 PC에는 지문을 대조한 공개키 recipient만 복사한다.
- 저장소 밖 /etc/offsite/storage.json은 0600, 상위 폴더는 0700으로 둔다.
  JSON 문자열 필드는 endpoint(HTTPS S3 기본 URL), bucket, access, secret이다.
  키 값은 파일로만 전달한다. 자격 증명 환경 변수, 디버그 로깅, 셸 추적을 사용하지 않는다.
  평문은 이름 없는 tmpfs 파일로 처리한다. 복구 시 /proc/swaps에 활성 항목이 있으면 거부한다.
  호스트 스왑을 끄고 코어 덤프를 차단한다. 서비스의 MemorySwapMax=0은 해당 cgroup만 제한한다.
  [Docker 컨테이너](https://docs.docker.com/engine/containers/runmetrics/)의 postgres와 exec 프로세스는
  별도 cgroup에서 실행되므로 이 제한을 상속하지 않는다.
  /dev/shm 여유 공간은 덤프 총량의 3배 이상 확보한다. 단일 업로드 한도 약 5GiB 전에 용량을 재검토한다.

## 실행과 감시

[systemd 254 이상](https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html)과 cgroup v2를 사용한다.
docs/systemd 예시의 경로와 Compose 프로젝트를 맞춘다. oneshot은 실패 시 5분 뒤 재시도하고
2시간에 최초 시도 포함 3회로 제한한다. 실행 제한 30분 × 3회 + 대기 5분 × 2회 = 100분이다.
종료 처리 시간을 제외하면 다음 재시도가 제한되는 시점도 105분으로 120분 안에 들어온다.
03시 직전 보충 실행은 다음 정기 실행과 겹칠 수 있다. 실제 데이터로 업로드와 재검증까지
30분 안에 끝나는지 확인한다. 수동 실행 전 `systemctl reset-failed postgres-offsite.service`로
시작 제한 카운터를 초기화한다. RestartMode=direct로 재시도 중에는 OnFailure를 건너뛴다.
한도 도달 시 postgres-offsite-alert.service가 실행된다. 예시는 메시지만 출력하므로 운영 전
ExecStart를 팀 알림에 연결해 실패 수신까지 시험한다. 타이머 활성화는 별도 승인 대상이다.

덤프는 암호화 전 pg_restore로 끝까지 읽는다. 암호문을 재다운로드해 검증한 뒤 같은 버킷의
`receipts/YYYYMMDD/<객체 키>.json`에 조건부 생성하고 원문과 다시 대조한다. 두 검사가 성공해야
`/var/lib/postgres-offsite/last.json`을 교체한다. verified는 암호문 검증 UTC, key 앞부분은 시작 UTC다.
실패한 시도의 객체가 남을 수 있다. 시작 시각 기준 24시간 초과도 감시한다. 하루 한 번은 지연이나 실패 시 목표를 초과할 수 있다.

## PC 유실과 분기별 복구 훈련

1. 시간을 재기 시작한다. 격리 기기에 읽기 설정과 개인키(각 0600)를 준비한다.
   **PC 도난·분실 또는 침해 의심 시 먼저 해당 PC의 쓰기 키를 폐기하고 `latest`를 사용하지 않는다.**
   공격자는 공개키로 가짜 백업을 만들어 잠긴 버킷에도 새 기록을 추가할 수 있다.
   아래 명령의 `latest`를 사고 전 UTC 날짜(YYYYMMDD)로 바꾼다. 파일명은 조작 가능하므로
   기록과 암호문의 서버 생성 시각이 모두 사고 전이고 계속 잠겨 있었는지 확인한다.
   과거 날짜에 새 기록이 섞였다면 목록에서 검증한 원래 JSON만 직접 내려받는다.
   신뢰를 확인할 수 없으면 SQL을 실행하지 않는다.

   사고가 없는 정기 훈련에서만 다음 명령으로 서버 수정 시각 기준 최신 기록을 받는다.

   ```sh
   /opt/offsite/bin/python scripts/postgres-offsite.py receipt /secure/read.json latest /secure/last.json
   ```

2. #93의 비밀 디렉터리에 새 postgres.password와 서비스별 한 줄 암호 파일을 준비한다.
   `LAUNCH_SECRET_DIR`에는 비밀 디렉터리의 절대 경로를 지정한다. 아래 drill은 사용 이력이 없는 프로젝트명으로 바꾼다.
   앱 초기화 없이 새 볼륨에 peer 인증으로 시작한다. 기존 앱 DB는 비어 있어도 거부한다.

   ```sh
   docker compose -p drill -f docs/recovery.yaml up -d --wait
   /opt/offsite/bin/python scripts/postgres-offsite.py restore /secure/read.json /secure/identity /secure/last.json -p drill -f docs/recovery.yaml
   docker compose -p drill -f docs/recovery.yaml exec --user postgres postgres psql -X -U postgres
   ```

3. 크기, SHA-256, age 인증, 역할, 테이블별 행 수 확인이 실패하면 부분 복구 볼륨을 격리하고 새 대상으로 다시 시작한다.
   성공 후 psql의 `\password auth_service`, `\password user_service`, `\password notification_service`에
   각각 auth.password, user.password, notification.password와 동일한 새 값을 숨김 입력한다.
   앱에도 같은 파일을 연결한다. postgres는 초기화 때 postgres.password를 사용한다.
   권한과 데이터 검증을 마치고 psql을 종료한 뒤에만 표식을 만든다.
   전환 명령을 실행하기 전에 [첫 공개 데이터 구성](launch-data.md)에 따라 TLS 인증서와 개인키,
   CA 인증서 등 비밀 파일을 준비하고 권한을 확인한다. 볼륨을 보존하려면 down에 -v를 붙이지 않는다.

   ```sh
   docker compose -p drill -f docs/recovery.yaml exec -T --user postgres postgres sh -ec 'touch "$PGDATA/.launch-initialized"'
   docker compose -p drill -f docs/recovery.yaml down
   docker compose -p drill -f compose.launch-data.yaml up -d --wait postgres
   ```

4. 같은 프로젝트의 launch-pg 볼륨이
   다시 연결되는지 확인한다. 새 볼륨이면 중단한다. healthy 확인 뒤 각 앱의 실제 TLS 로그인과
   DB 격리, 알림을 점검한다. 전체 소요 시간과 복구 지점, 4시간 초과 원인을 기록한다. 실제 전환은 별도 승인 대상이다.

## 기존 디렉터리 형식과 호환성

기존 postgres-backup.sh와 postgres-restore.sh에서 첫 인자 `--launch-3db`를 양쪽에 지정하면
세 DB만 포함한 형식 2를 사용한다. 이 경로는 평문이므로 격리 시험용으로만 사용한다.
대상은 새 볼륨에 역할과 빈 DB 세 개를 먼저 준비한다. 기본 목록과 복구 전용
`--legacy-6db`는 그대로이며 3개 목록과 혼용할 수 없다. 일일 운영은 위 암호화 경로를 사용한다.

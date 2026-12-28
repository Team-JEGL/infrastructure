# 공개용 PostgreSQL 일일 백업

서울 03시 1회, 목표 RPO 24시간, RTO 4시간. auth_db, user_db, notification_db만 포함한다.
Kafka, Redis, 이미지와 서버 설정은 별도다. 기존 6 DB용 스크립트와 같은 Compose peer 접속,
custom dump, 오류 즉시 중단 방식을 쓴다. DB별 스냅샷은 서로 다른 시점이다.
pg_dumpall --roles-only --no-role-passwords로 역할과 멤버십을 저장한다.
비밀번호 해시는 제외하고 대상 postgres 관리자는 유지한다. 앱 암호는 복구 후 별도 재설정한다.

## 최초 준비 (승인 후)

- 이미지와 분리된 비공개 R2 버킷에 먼저 잠금을 걸고, 잠금 기간보다 긴 수명 주기 만료를 설정한다.
  보존 기간과 비용은 운영 전에 확정한다. 전용 버킷에 한정한 전용 키를 사용한다.
  스크립트에는 PutObject와 GetObject만 필요하다. [R2 기본 쓰기 권한](https://developers.cloudflare.com/r2/api/tokens/)은
  삭제까지 허용할 수 있으므로 잠금을 검증하고 삭제가 금지된 자격 증명이 필요하면 권한 제한 게이트웨이를 사용한다.
  복구용 읽기 전용 키는 별도 보관한다.
- Python 3.12 가상환경 /opt/offsite에 boto3==1.38.46 설치.
  공개키 파일과 인증된 스트림 암호화를 지원해 무인 실행에 적합한 age를 사용한다.
  검토한 버전에 고정해 `GOBIN=/usr/local/bin go install filippo.io/age/cmd/...@v1.2.1`로 설치한다.
  격리된 복구 기기에서 umask 077 후 `age-keygen -o identity`, `age-keygen -y identity >recipient`.
  개인키는 암호화된 오프라인 매체 두 곳에 보관하고 이전 키도 보존 만료까지 유지한다.
  운영 PC에는 지문을 대조한 공개키 recipient만 복사한다.
- 저장소 밖 /etc/offsite/storage.json은 0600, 상위 폴더는 0700으로 둔다.
  JSON 문자열 필드는 endpoint(HTTPS S3 기본 URL), bucket, access, secret이다.
  키 값은 파일로만 전달한다. 자격 증명 환경 변수, 디버그 로깅, 셸 추적을 사용하지 않는다.
  평문은 이름 없는 tmpfs 파일로 처리한다. 스왑을 끄거나 암호화하고 코어 덤프를 차단한다.
  /dev/shm 여유 공간은 덤프 총량의 3배 이상을 확보하고 단일 PUT 한도 전에 용량을 재검토한다.

## 실행과 감시

공개용 Compose 구성이 준비된 후 docs/systemd 예시의 경로와 Compose 프로젝트를 맞춘다.
타이머 활성화 전 승인된 수동 실행으로 서비스와 복구를 검증한다.
`/var/lib/postgres-offsite/last.json`의 verified는 재다운로드 검증 완료 UTC,
key 앞부분은 백업 시작 UTC다. 성공마다 이 작은 파일을 별도 신뢰 저장소에 날짜별로 복사한다.
PC 유실 시에도 필요하다. 공개키만으로 누구나 암호문을 만들 수 있어 신뢰된 기록 없이 SQL을 실행하지 않는다.
서비스 실패나 시작 시각 기준 24시간 초과를 외부에서 경보하고 즉시 재시도한다.
하루 한 번은 지연이나 실패 시 목표를 초과할 수 있다.

## 분기별 복구 훈련

1. 시간을 재기 시작한다. 네트워크가 격리된 동일 버전의 새 클러스터를 준비한다.
   서비스명 postgres, 로컬 postgres peer 접속, 기본 DB와 기본 역할만 필요하다.
   앱 초기화 스크립트를 실행하지 않는다. 기존 앱 DB가 비어 있어도 거부한다.
2. 복구 기기에서 읽기 전용 설정과 개인키(각 0600), 신뢰된 last.json으로 실행한다.

   ```sh
   /opt/offsite/bin/python scripts/postgres-offsite.py restore /secure/read.json /secure/identity /secure/last.json -f recovery.yaml
   ```

3. 크기와 SHA-256, age 인증, 아카이브 검사 후 역할과 DB를 생성하고 일반 테이블별 행 수를 대조한다.
   실패하면 부분 복구된 클러스터를 격리하고 새 대상으로 다시 시작한다.
   암호는 psql의 대화형 `\password`로 재설정한다. 앱별 접속 권한, 로그인과 알림을 확인하고
   전체 소요 시간과 복구 지점, 4시간 초과 원인을 기록한다. 실제 전환은 별도 승인 대상이다.

## 기존 디렉터리 형식과 호환성

기존 postgres-backup.sh와 postgres-restore.sh에서 첫 인자 `--launch-3db`를 양쪽에 지정하면
세 DB만 포함한 형식 2를 사용한다. 이 경로는 평문이므로 격리 시험용으로만 사용한다.
대상은 새 볼륨에 역할과 빈 DB 세 개를 먼저 준비한다. 기본 목록과 복구 전용
`--legacy-6db`는 그대로이며 3개 목록과 혼용할 수 없다. 일일 운영은 위 암호화 경로를 사용한다.

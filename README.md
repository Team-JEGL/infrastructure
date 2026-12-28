# 공통 플랫폼 인프라

## Phase 01 Kafka

Kafka 4.3.1 KRaft 단일 브로커와 읽기 전용 Kafbat UI 구성입니다. Kafka 데이터와 KRaft 메타데이터는 Compose 프로젝트별 `kafka-data` 볼륨에 저장됩니다. 단일 브로커의 복제 계수는 1이며 브로커 장애 중에는 서비스를 이용할 수 없습니다.

| 환경 | Compose 파일 | 접근 |
| --- | --- | --- |
| Local | `compose.yaml` + `compose.local.yaml` | 앱 컨테이너 `kafka:29092`, 호스트 `127.0.0.1:9092`, UI `http://127.0.0.1:19080` |
| Development | `compose.yaml` | 동일 Compose 네트워크에서 `kafka:29092`, UI `kafka-ui:8080`. 기본 구성은 격리된 개발 환경의 테스트 데이터용 |
| Production | `compose.production.yaml` 단독 | 내부 `kafka:29092` SASL_SSL 및 ACL. 운영용 보안 파일과 승인 필요 |

Kafka와 UI의 버전 태그 및 이미지 인덱스 digest를 고정했습니다. 두 이미지의 공개 레지스트리 인덱스에 Linux AMD64와 ARM64가 있습니다. 아키텍처별 기동과 OCI 자원 수용량은 별도 검증이 필요합니다. CI용 kcat 이미지는 Linux AMD64에서 사용합니다.

### Kafka 4.3.1 업그레이드와 롤백

KRaft의 `metadata.version`을 4.3으로 확정한 볼륨은 4.1.2에서 재사용할 수 없습니다. 새 4.3.1 브로커에서 초기화한 볼륨에도 같은 제한이 적용됩니다. [Apache Kafka 4.3 업그레이드 가이드](https://kafka.apache.org/43/getting-started/upgrade/)

- 로컬 데이터를 보존해야 하면 브로커를 중지하고 업그레이드 전에 `kafka-data` 볼륨을 백업합니다. 4.1.2로 복귀할 때는 4.1.2 이미지와 업그레이드 전 백업을 함께 복원합니다. 복원 시점 이후에 생성된 데이터는 백업에 포함되지 않습니다.
- 재생성 가능한 로컬 테스트 데이터는 미사용 Compose 프로젝트 이름과 별도 Kafka 네트워크를 지정해 새 볼륨에서 시작하고 토픽과 테스트 데이터를 다시 만듭니다.
- CI의 `scripts/smoke.sh`는 실행마다 새 UUID 프로젝트와 볼륨을 만들고 종료 시 해당 실행의 볼륨을 정리합니다. 재실행 또는 이전 이미지 검증에도 새 볼륨을 사용합니다.

[PR #82 대비 Kafka 4.4.0 전환·복구 계획](docs/kafka-4.4-transition.md)은 향후 검토용입니다. 현재 기준은 4.3.1입니다.

## Windows Local 기동

Linux 컨테이너 모드의 Docker Engine과 Docker Compose v2가 필요합니다. PowerShell에서 실행합니다. 이미 `.env`가 있으면 기존 파일을 사용합니다. 포트 사용 여부는 `docker ps`와 `Get-NetTCPConnection -State Listen`으로 확인하고, UI는 19080 고정이며 충돌하면 기동을 보류합니다. 브로커는 `KAFKA_HOST_PORT`로 조정하고 터널 전용 8080과 BFF 전용 29081은 사용하지 않습니다.

```powershell
if (-not (Test-Path -LiteralPath '.env')) { Copy-Item -LiteralPath '.env.example' -Destination '.env' -ErrorAction Stop }
$phaseProject = 'phase01-local'
$phaseCompose = @('--env-file', '.env', '-p', $phaseProject, '-f', 'compose.yaml', '-f', 'compose.local.yaml')
docker compose @phaseCompose config --quiet
docker compose @phaseCompose up -d --wait --wait-timeout 150 kafka kafka-ui
docker compose @phaseCompose ps
Invoke-WebRequest -Uri http://127.0.0.1:19080/ -TimeoutSec 10
Invoke-RestMethod -Uri http://127.0.0.1:19080/actuator/health -TimeoutSec 10
```

아래 일회성 검증은 별도 PowerShell 세션에서 실행합니다. 진행 전에 19080이 비어 있는지 확인하고 미사용 브로커 포트를 지정합니다. 호스트 클라이언트는 Apache Kafka 4.3.1 배포판과 Java로 실행합니다.

```powershell
$phaseProject = "phase01-$([guid]::NewGuid().ToString('N'))"
$env:KAFKA_NETWORK_NAME = "$phaseProject-kafka"
$env:KAFKA_HOST_PORT = '19092'
$phaseCompose = @('--env-file', '.env.example', '-p', $phaseProject, '-f', 'compose.yaml', '-f', 'compose.local.yaml')
docker compose @phaseCompose up -d --wait --wait-timeout 150 kafka kafka-ui
$phaseUi = "http://127.0.0.1:19080"
Invoke-WebRequest -Uri "$phaseUi/" -TimeoutSec 10
$phaseOnline = $false
for ($phaseAttempt = 0; $phaseAttempt -lt 12; $phaseAttempt++) {
  $phaseOnline = [bool]((Invoke-RestMethod -Uri "$phaseUi/api/clusters" -TimeoutSec 5) |
    Where-Object { $_.name -eq 'phase01' -and $_.status -eq 'ONLINE' })
  if ($phaseOnline) { break }
  Start-Sleep -Seconds 5
}
if (-not $phaseOnline) { throw 'Kafka UI에서 phase01이 ONLINE이 아닙니다.' }
$phaseTopic = 'phase01.smoke.events'
$phaseImage = (docker compose @phaseCompose config --format json | ConvertFrom-Json).services.kafka.image
$phaseKafkaBin = 'C:/path/to/kafka_2.13-4.3.1/bin/windows'
$phaseBootstrap = "127.0.0.1:${env:KAFKA_HOST_PORT}"
docker compose @phaseCompose exec -T kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:29092 --create --topic $phaseTopic --partitions 3 --replication-factor 1
'internal' | docker run --rm -i --network $env:KAFKA_NETWORK_NAME --entrypoint /opt/kafka/bin/kafka-console-producer.sh $phaseImage --bootstrap-server kafka:29092 --topic $phaseTopic
docker run --rm --network $env:KAFKA_NETWORK_NAME --entrypoint /opt/kafka/bin/kafka-console-consumer.sh $phaseImage --bootstrap-server kafka:29092 --topic $phaseTopic --from-beginning --max-messages 1 --timeout-ms 15000
'external' | & "$phaseKafkaBin/kafka-console-producer.bat" --bootstrap-server $phaseBootstrap --topic $phaseTopic
& "$phaseKafkaBin/kafka-console-consumer.bat" --bootstrap-server $phaseBootstrap --topic $phaseTopic --from-beginning --max-messages 2 --timeout-ms 15000
$phaseBefore = docker compose @phaseCompose ps -q kafka
docker compose @phaseCompose up -d --force-recreate --wait --wait-timeout 150 kafka
$phaseAfter = docker compose @phaseCompose ps -q kafka
if (-not $phaseBefore -or -not $phaseAfter -or $phaseBefore -eq $phaseAfter) {
  throw 'Kafka 컨테이너 재생성이 확인되지 않았습니다.'
}
docker compose @phaseCompose exec -T kafka /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server kafka:29092 --topic $phaseTopic --from-beginning --max-messages 2 --timeout-ms 15000
```

호스트 소비와 재생성 후 소비에서 `internal`, `external` 두 메시지가 모두 표시되는지 확인합니다. `down`은 데이터를 보존합니다. 일회성 검증에서 만든 프로젝트의 데이터를 폐기할 때만 동일한 `$phaseCompose`로 `docker compose @phaseCompose down --volumes`를 실행합니다. 데이터가 있는 볼륨에 기존과 다른 클러스터 ID를 적용하지 않습니다.

## Development

`docker compose -p phase01-dev -f compose.yaml up -d --wait --wait-timeout 150 kafka kafka-ui`로 전용 프로젝트를 사용합니다. 다른 저장소의 Compose 서비스는 아래와 같이 공유 네트워크를 외부 네트워크로 참조합니다. 브로커 프로젝트를 먼저 기동하고 클라이언트는 `kafka:29092`로 접속합니다. Local은 `phase01-kafka-local`, Development는 `phase01-kafka-dev`, Production은 `phase01-kafka-prod`를 사용합니다. 환경별 네트워크는 분리하고, 클라이언트를 종료한 뒤 인프라 프로젝트를 내립니다.

공유 네트워크 이름은 Docker 호스트 전체에서 사용되므로, 같은 호스트에서 여러 브로커 프로젝트를 실행할 때는 프로젝트마다 다른 이름을 지정하고 클라이언트의 외부 네트워크 이름을 맞춥니다. Windows 일회성 검증을 중간에 종료한 경우 PowerShell 세션에 `KAFKA_NETWORK_NAME`이 남아 이후 Compose 실행의 기본 이름을 덮어쓸 수 있습니다. 임시 프로젝트 정리가 끝난 뒤에는 이전 값을 복원하거나 `Remove-Item Env:KAFKA_NETWORK_NAME -ErrorAction SilentlyContinue`로 임시 값을 지웁니다.

```yaml
services:
  app:
    networks: [kafka-shared]
networks:
  kafka-shared:
    external: true
    name: phase01-kafka-dev
```

 같은 Windows 호스트에서 직접 개발할 때는 Local 구성을 사용합니다. 공유 Development에 인증이나 외부 접근이 필요한 경우, 인증·방화벽 정책을 확정하고 접근 제한 파일을 사용합니다.

## Production 인계

운영 Compose는 별도 프로젝트에서 사용하고 호스트 포트를 발행하지 않습니다. Docker `local` 로그 드라이버는 파일당 10 MB, 최대 5개로 회전합니다. 힙과 메모리 제한은 OCI 실측 후 결정합니다. 운영 Kafka UI 노출 여부와 인증 경로는 운영 보안 검토에서 결정합니다. 다음 항목을 승인·검증한 뒤 운영 Compose의 기동 여부를 결정합니다.

- 접근이 제한된 환경 파일에 `KAFKA_CLUSTER_ID`, `KAFKA_CONFIG_DIR`, `KAFKA_SECRET_DIR`를 지정합니다. KRaft ID는 초기화 시 발급하고 볼륨과 함께 관리합니다.
- 구성 디렉터리의 `server.properties`에 BROKER SASL 메커니즘, 브로커 인증 구성, TLS 키스토어·트러스트스토어 설정, CONTROLLER 상호 TLS 및 내부 principal 설정을 제공합니다. 인증서의 SAN에 브로커 DNS 이름 `kafka`를 포함합니다. 설정이 참조하는 개인키·인증서·자격 증명 파일은 `/etc/kafka/secrets`에 읽기 전용으로 마운트되며 컨테이너 실행 사용자에게 필요한 읽기 권한을 부여합니다.
- 별도 헬스체크 principal의 SASL_SSL 클라이언트 속성을 `health.properties`로 비밀 디렉터리에 제공합니다. 서비스별 principal과 토픽·그룹 ACL, 초기 관리 principal, 허용·거부 테스트를 정의합니다. SASL 메커니즘이 초기 KRaft 자격 증명 주입을 요구한다면 초기화 절차도 검증합니다.
- `docker compose --env-file <운영-환경-파일> -p phase01-prod -f compose.production.yaml config --quiet`로 렌더링을 확인합니다. OCI ARM64 기동, 디스크·메모리, 인증/ACL 및 복구를 별도로 검증합니다.
- 변경 전 현재 digest와 볼륨 복구 지점을 기록합니다. 장애 시 포맷 호환성을 확인한 뒤 이전 환경 파일·digest로 컨테이너를 재생성합니다. 데이터 포맷이 비호환이면 승인된 백업 복구 절차를 적용합니다.

## CI와 보안 검사

`.github/workflows/phase01.yaml`은 GitHub Actions에서 Compose 정적 검사, ShellCheck, Linux 통합 테스트, Git 이력 Gitleaks 검사를 수행하도록 정의합니다. PR과 `main` push에서 워크플로를 실행합니다. Dependabot은 GitHub Actions와 Compose 이미지 업데이트를 확인합니다. 통합 테스트는 UUID 프로젝트와 전용 네트워크를 사용하고 자신이 만든 볼륨만 정리합니다. Linux 로컬 검증에는 `jq`, Python 3 및 PyYAML이 필요합니다. `bash scripts/smoke.sh`로 실행하며 필요하면 `KAFKA_HOST_PORT`에 미사용 포트를 지정합니다. 명령 성공 여부와 종료 코드를 확인합니다.

Git으로 이관한 뒤 로컬 Gitleaks가 있다면 `gitleaks git --redact .`로 이력을 검사하고, 커밋 전 산출물은 `gitleaks dir --redact .`로 검사합니다. 실제 환경 파일과 키는 Git 밖에 보관합니다.

참고 자료 [Apache Kafka 4.3 Docker](https://kafka.apache.org/43/getting-started/docker/) · [Apache Kafka 이미지 설정](https://github.com/apache/kafka/tree/4.3.1/docker/examples) · [Kafbat UI v1.5.1](https://github.com/kafbat/kafka-ui/releases/tag/v1.5.1).

## Phase 02 PostgreSQL 및 Redis

### T-D 신규 서비스 DB 프로비저닝

[DB 선언 목록](config/postgres/provision-databases.txt)의 각 서비스에 `<service>_db`와 `<service>_service`를 추가합니다. 기존 PostgreSQL 볼륨을 사용하는 Compose 프로젝트에서 PostgreSQL이 healthy 상태일 때 실행합니다.

선언 목록의 각 서비스에 대해 접근이 제한된 디렉터리에 `<service>.password` 파일을 준비합니다. 각 파일은 비어 있지 않은 UTF-8 한 줄이며 마지막 LF는 선택입니다.

```bash
bash scripts/postgres-provision.sh /path/to/protected/secrets \
  --env-file .env -p EXISTING_PROJECT -f compose.data.yaml
```

현재 프로젝트가 운영 Compose 조합을 사용한다면 동일한 파일 조합과 프로젝트 이름을 지정합니다. 스크립트는 모든 비밀번호 파일을 확인한 뒤 컨테이너의 Unix 소켓으로 접속합니다. 재실행 시 기존 계정의 비밀번호가 유지됩니다. `badge_db`를 포함한 초기 DB 6개는 그대로 유지되며, `scripts/postgres-backup.sh`와 `scripts/postgres-restore.sh`는 초기 DB 6개와 `config/postgres/provision-databases.txt`에 선언된 모든 프로비저닝 DB를 함께 다룹니다. `user_db`의 `pg_trgm` 활성화는 E1에서 해당 기능이 필요할 때 별도로 적용합니다.

Kafka 서비스 계약 인계는 [Topic·DLT 선언 문서](docs/topic-contracts.md)를 참고합니다.

칭호 지급·회수 이벤트(`title.award.events`)의 소비 그룹, DLT, ACL과 재처리 절차는 [칭호 이벤트 런북](docs/title-award-events.md)에 있습니다. Reward의 칭호 릴레이는 런북의 권한 확인과 DLT 재처리 확인이 끝난 뒤에만 켭니다.

Local과 Development는 `compose.data.yaml`을 사용하고, Production은 `compose.data.production.yaml`을 추가합니다. 데이터 스택에는 `platform-data-local`처럼 Kafka와 별도의 프로젝트 이름을 사용합니다. Kafka는 기존 Compose 파일과 기동 명령을 사용하며 PostgreSQL·Redis 비밀 파일 없이 시작할 수 있습니다.

데이터 서비스에는 호스트 포트 매핑이 없습니다. 같은 Docker 호스트의 승인된 서비스는 `<데이터 프로젝트 이름>_data`를 외부 네트워크로 선언해 `postgres:5432`, `redis:6379`에 연결합니다. 데이터 네트워크는 `internal: true`입니다.

**데이터 삭제 주의.** 데이터 Compose 파일로 `down --volumes`를 실행하면 해당 프로젝트의 PostgreSQL·Redis 볼륨이 영구 삭제됩니다. 일반 종료에는 `down`을 사용합니다. 이전 통합 구성을 실행한 경우 기존 볼륨을 이어 쓰려면 데이터 Compose에 기존 프로젝트 이름을 전달합니다.

| PostgreSQL DB | 접속 계정 |
| --- | --- |
| `auth_db` | `auth_service` |
| `user_db` | `user_service` |
| `reward_db` | `reward_service` |
| `challenge_db` | `challenge_service` |
| `badge_db` | `badge_service` |
| `notification_db` | `notification_service` |

초기 DB 6개 외에 [DB 선언 목록](config/postgres/provision-databases.txt)에 등록된 서비스(`social`, `content`, `recommendation`, `activity`, `schedule`, `deliberation`, `moderation`, `asset`, `community`, `commerce`)는 `scripts/postgres-provision.sh`로 `<service>_db`와 `<service>_service`를 생성합니다.

서비스 계정은 자신의 DB에만 접속할 수 있고, 해당 DB의 `public` 스키마에서 Flyway 마이그레이션을 실행할 수 있습니다. 내부 네트워크의 서비스 계정은 SCRAM으로 인증합니다. DB 소유자와 백업·복구 관리자인 `postgres`의 TCP 접속은 `config/postgres/pg_hba.conf`가 거부합니다. 관리 스크립트는 컨테이너 안에서 PostgreSQL OS 사용자로 실행하고 Unix 소켓의 peer 인증을 사용합니다.

### 비밀 파일과 실행

접근이 제한된 디렉터리에 `postgres.password`, `auth.password`, `user.password`, `reward.password`, `challenge.password`, `badge.password`, `notification.password`, `redis.acl`을 준비합니다. PostgreSQL 파일마다 별도의 고엔트로피 비밀번호 한 줄을 넣습니다. Redis는 고엔트로피 비밀번호의 SHA-256 해시를 사용해 ACL에 `user default on #<64자리 SHA-256 해시> ~* &* +@all -@dangerous`를 지정할 수 있습니다. 해시 입력에는 줄바꿈을 넣지 않습니다. Redis 헬스체크는 익명 `PING`이 `NOAUTH`로 거부되는지 검사하고, 애플리케이션에는 ACL 사용자에 대응하는 원본 비밀번호를 별도로 전달합니다.

Local 기본 경로는 Git에서 제외한 `./secrets/data`입니다. Production 오버라이드에는 `DATA_SECRET_DIR`이 필수입니다. 운영 환경 파일에 접근이 제한된 절대 경로를 지정하고 아래 두 번째 명령으로 구성을 확인합니다. Compose는 파일을 읽기 전용으로 마운트하므로 PostgreSQL·Redis 컨테이너 실행 사용자가 읽을 수 있게 권한을 부여합니다. Linux에서는 호스트 디렉터리를 `0700`으로 제한하고 DAC 권한과 컨테이너 UID 매핑을 확인합니다. Windows에서는 디렉터리에 제한된 NTFS 권한을 적용합니다. 비밀 값은 환경 파일과 Git에 넣지 않습니다.

```sh
docker compose --env-file .env.example -p platform-data-local -f compose.data.yaml up -d --wait --wait-timeout 150
docker compose --env-file /secure/path/platform.env -p platform-data-prod -f compose.data.yaml -f compose.data.production.yaml config --quiet
```

PostgreSQL 19.0 볼륨은 `/var/lib/postgresql`에 마운트하고, 데이터는 `/var/lib/postgresql/19/docker`에 생성됩니다. 같은 볼륨에 이전 메이저 버전 데이터(`18/docker`)가 있으면 컨테이너가 기동을 거부하므로 기존 18.7 볼륨은 [19.0 전환 런북](docs/postgres-19-cutover.md)을 따라 덤프·복원으로 옮깁니다. 초기화 스크립트는 신규 볼륨에서 한 번 실행되며 설치 완료 표식은 헬스체크에 사용됩니다. 기존 역할의 비밀번호를 변경할 때는 DB에서 역할 비밀번호를 변경하고 앱 설정을 함께 갱신합니다. 초기화가 실패해 표식이 없는 경우 로그를 조사하고, 새 테스트 볼륨 또는 검증된 백업에서 진행합니다. Redis 8.10.3은 `/data`의 AOF로 영속성을 유지합니다. Redis 8 서버는 AGPLv3, RSALv2, SSPLv1 중 선택할 수 있으며, 이 구성에서는 AGPLv3 조건을 기준으로 사용합니다. [Redis 라이선스](https://redis.io/legal/licenses/)

두 이미지 모두 Docker Hub의 멀티아키텍처 인덱스 digest로 고정했습니다. 레지스트리 응답의 Linux ARM64 매니페스트는 PostgreSQL `sha256:7a2d71c02bf63a2296900a86e9a2c889a3eea22f9004e1ea343ceb4586aa57e6`, Redis `sha256:c68595dba5e802f8fbbbf5c4e96188c614be2773f0edb70df140e34fad84f5ff`입니다.

### PostgreSQL 백업과 복구

**첫 공개용 3개 DB**(`auth_db`, `user_db`, `notification_db`)는 [암호화 백업·복구 절차](docs/postgres-offsite.md)를 따릅니다. 매일 서울 시각 03시에 한 번 백업하며 목표는 RPO 24시간, RTO 4시간입니다. systemd 예시는 자동으로 활성화되지 않습니다. 실제 R2 검증과 복구 훈련은 [공개 전 필수 작업](docs/launch-data.md)입니다.

**기본 16개 DB 디렉터리 백업**은 저장소 루트에서 Bash로 실행합니다. 백업과 복구 스크립트는 `scripts/postgres-databases.sh`를 공유해 초기 DB 6개와 [DB 선언 목록](config/postgres/provision-databases.txt)의 모든 프로비저닝 DB(총 16개)를 단일 기준으로 다룹니다.

신규 백업(`format_version=2`)은 접근 제한된 새 디렉터리에 각 DB의 custom archive(`<db>.dump`), 백업 버전과 백업 당시 전체 DB 목록을 담은 `BACKUP_MANIFEST`, 그리고 `BACKUP_MANIFEST`와 모든 `.dump` 파일을 함께 검증하는 `SHA256SUMS`를 작성합니다. 선언된 DB 중 프로비저닝되지 않은 DB가 있으면 백업 스크립트는 조용히 건너뛰지 않고 디렉터리를 생성하기 전에 누락된 DB 목록을 출력한 뒤 실패합니다(`scripts/postgres-provision.sh`를 먼저 실행). 각 DB는 독립 스냅샷이므로 여러 DB의 동일 시점이 필요할 때는 쓰기를 먼저 중지합니다. 글로벌 역할과 비밀번호는 신규 인스턴스에서 비밀 파일과 초기화·프로비저닝 스크립트로 제공하고, Redis AOF는 이 PostgreSQL 백업에 포함되지 않습니다.

```sh
scripts/postgres-backup.sh /secure/path/new-backup -p platform-data-local -f compose.data.yaml
docker compose -p platform-data-restore -f compose.data.yaml up -d --wait postgres
bash scripts/postgres-provision.sh /path/to/protected/secrets -p platform-data-restore -f compose.data.yaml
scripts/postgres-restore.sh /secure/path/new-backup -p platform-data-restore -f compose.data.yaml
```

**복구 사전 검증과 기존 데이터 보호.** 복구는 별도 프로젝트의 새 PostgreSQL 볼륨에만 수행합니다. `scripts/postgres-restore.sh`는 어떤 DB도 변경하기 전에 다음을 모두 검증하고, 하나라도 어긋나면 즉시 실패합니다.

- `BACKUP_MANIFEST`(`format_version=2`), `SHA256SUMS`, 디렉터리의 `*_db.dump` 파일이 정확히 일치하는지(덤프와 체크섬 행 동시 누락, 메타데이터 누락·변조, 미검증 덤프 파일 포함).
- 백업에 포함된 모든 DB가 대상 PostgreSQL에 프로비저닝되어 있는지.
- 대상 DB에 기존 사용자 스키마·테이블·시퀀스·함수·타입 객체가 없는지(이미 데이터가 있는 DB에는 복구를 거부해 운영·기존 데이터 오염 방지).

**구형 6-DB 백업 호환.** `BACKUP_MANIFEST` 도입 이전에 생성된 초기 DB 6개(`auth_db`, `user_db`, `reward_db`, `challenge_db`, `badge_db`, `notification_db`) 백업은 기본 경로에서는 메타데이터 누락으로 거부되며, `--legacy-6db` 옵션을 명시한 호환 경로에서만 복구할 수 있습니다. `--legacy-6db`는 `BACKUP_MANIFEST`가 없고 `SHA256SUMS`와 디렉터리에 정확히 초기 6개 DB만 존재할 때만 허용하며, 누락된 선언 프로비저닝 DB 목록을 안내합니다.

```sh
scripts/postgres-restore.sh --legacy-6db /secure/path/old-6db-backup -p platform-data-restore -f compose.data.yaml
```

**부분 실패 처리.**

- **백업 중 실패**: 일부 DB 덤프 중 실패하면 실패한 DB 이름을 stderr에 출력하고 `BACKUP_MANIFEST`·`SHA256SUMS` 없이 종료합니다. `SHA256SUMS`가 없는 디렉터리는 불완전한 백업이므로 체크섬을 수동 편집하지 말고 원인을 조치한 뒤 새 디렉터리에 다시 백업합니다.
- **복구 중 실패**: 각 DB는 단일 트랜잭션(`--single-transaction`)으로 복구되지만 앞선 DB 복구가 끝난 뒤 후속 DB에서 실패할 수 있습니다. 스크립트는 실패한 DB와 이미 복구된 DB 목록을 stderr에 출력합니다. 부분 복구된 볼륨에는 다시 복구를 실행하지 말고(기존 데이터 보호 검사도 재실행을 거부함) 원인을 조사한 뒤 새 빈 볼륨에서 처음부터 복구합니다.

**기존·예약 백업 전환 절차.** 이 저장소는 예약 작업을 자동 생성하지 않습니다. 외부 예약 백업이나 기존 6-DB 백업 절차를 사용하는 환경에서 신규 백업으로 전환할 때는 다음 순서를 따릅니다.

1. `config/postgres/provision-databases.txt`의 모든 서비스 비밀번호 파일(`<service>.password`)을 보호된 디렉터리에 준비합니다.
2. 스크립트 갱신 전 구형 절차로 최종 6-DB 백업을 1회 확보하고 `SHA256SUMS`를 확인합니다.
3. 외부 예약 백업이 있다면 전환 창 동안 일시 중지합니다(프로비저닝 전에 새 스크립트가 실행되면 미프로비저닝 DB 오류로 실패함).
4. 대상 PostgreSQL이 healthy 상태일 때 `bash scripts/postgres-provision.sh <비밀 디렉터리> ...`를 실행해 선언된 DB와 역할을 생성합니다.
5. 신규 `scripts/postgres-backup.sh`로 16개 DB 백업을 1회 실행해 `BACKUP_MANIFEST`와 `SHA256SUMS`를 확인하고, 별도 임시 볼륨에서 `postgres-provision.sh` → `postgres-restore.sh` 복구 리허설로 검증합니다.
6. 검증이 끝나면 예약 백업을 재개합니다. 전환 전 6-DB 백업은 보존 기간 동안 유지하며 필요 시 `--legacy-6db`로 복구합니다. 향후 `config/postgres/provision-databases.txt`에 새 DB를 추가할 때도 예약 백업 실행 전에 `postgres-provision.sh`를 먼저 적용합니다.

기본 16개 DB의 예약 작업과 보존 기간은 환경별로 설정합니다.

로컬에서 `bash scripts/postgres-backup-check.sh`는 Docker 없이 DB 목록 단일 기준 일치, 미프로비저닝 DB 실패, 덤프·체크섬 행 동시 누락 및 메타데이터 누락 회귀, 비어 있지 않은 대상 보호, 부분 실패 보고, `--legacy-6db` 호환 경로를 오프라인으로 검증합니다. GitHub Actions에서는 같은 스크립트가 Docker의 PostgreSQL과 모의 S3를 사용해 첫 공개용 3개 DB의 암호화 백업, 빈 환경 복구와 실패 처리도 검사합니다.

`bash scripts/data-smoke.sh`는 Linux Docker 호스트에서 각 PostgreSQL 서비스 계정의 접속 허용·거부, Redis 인증, 컨테이너 재생성 후 데이터, 미프로비저닝·비어 있지 않은 대상 복구 거부, 전체 16개 DB 백업·복구 후 내용·DB/스키마/테이블/시퀀스 소유자·ACL·시퀀스 `last_value`·후속 `INSERT` 비교 및 `--legacy-6db` 복구 호환성을 일회용 격리 프로젝트에서 검증합니다. CI는 추가로 Compose 환경별 포트·볼륨·이미지 설정과 ShellCheck를 검사합니다.

## 기존 백엔드 통합 스모크

[격리 실행 절차와 검증 범위](docs/backend-smoke.md)에서 고정된 서비스 리비전 빌드, Compose 설정 검사 및 사용자 흐름 실행 명령을 확인할 수 있습니다.

## MN56 격리 통합 테스트 스택

[MN56 스택 절차, 테스트 OAuth 클라이언트와 가입 E2E 결과](docs/mn56-stack.md)를 참고합니다.

## MN56 이미지 생성 API

[MN56 이미지 생성 API 호출 계약, 사용 가이드, 오류 코드, 한도·예산 확인 방법](config/mn56/image-api/README.md)을 참고합니다.
그림을 AI가 검수하고 어긋난 손·얼굴만 다시 그리는 도구는 [art-review](config/mn56/art-review/README.md)를 참고합니다.

## 웹 공개 사전 검토

[ggyaal.com 동일 출처 구성 및 롤백](docs/web-edge.md)

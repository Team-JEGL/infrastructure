# 공통 플랫폼 Phase 01 Kafka

Kafka KRaft 단일 브로커와 읽기 전용 Kafbat UI 구성입니다. Kafka 데이터와 KRaft 메타데이터는 Compose 프로젝트별 `kafka-data` 볼륨에 저장됩니다. 단일 브로커의 복제 계수는 1이며 브로커 장애 중에는 서비스를 이용할 수 없습니다.

| 환경 | Compose 파일 | 접근 |
| --- | --- | --- |
| Local | `compose.yaml` + `compose.local.yaml` | 앱 컨테이너 `kafka:29092`, 호스트 `127.0.0.1:9092`, UI `http://127.0.0.1:8080` |
| Development | `compose.yaml` | 동일 Compose 네트워크에서 `kafka:29092`, UI `kafka-ui:8080`. 기본 구성은 격리된 개발 환경의 테스트 데이터용 |
| Production | `compose.production.yaml` 단독 | 내부 `kafka:29092` SASL_SSL 및 ACL. 운영용 보안 파일과 승인 필요 |

Kafka와 UI의 버전 태그 및 이미지 인덱스 digest를 고정했습니다. 두 이미지의 공개 레지스트리 인덱스에 Linux AMD64와 ARM64가 있습니다. 아키텍처별 기동과 OCI 자원 수용량은 별도 검증이 필요합니다. CI용 kcat 이미지는 Linux AMD64에서 사용합니다.

## Windows Local 기동

Linux 컨테이너 모드의 Docker Engine과 Docker Compose v2가 필요합니다. PowerShell에서 실행합니다. 이미 `.env`가 있으면 기존 파일을 사용합니다. 포트 사용 여부는 `docker ps`와 `Get-NetTCPConnection -State Listen`으로 확인하고, 포트가 겹치면 `.env`의 두 포트에 미사용 포트 번호를 지정합니다.

```powershell
if (-not (Test-Path -LiteralPath '.env')) { Copy-Item -LiteralPath '.env.example' -Destination '.env' -ErrorAction Stop }
$phaseProject = 'phase01-local'
$phaseCompose = @('--env-file', '.env', '-p', $phaseProject, '-f', 'compose.yaml', '-f', 'compose.local.yaml')
docker compose @phaseCompose config --quiet
docker compose @phaseCompose up -d --wait --wait-timeout 150
docker compose @phaseCompose ps
Invoke-WebRequest -Uri http://127.0.0.1:8080/ -TimeoutSec 10
Invoke-RestMethod -Uri http://127.0.0.1:8080/actuator/health -TimeoutSec 10
```

아래 일회성 검증은 별도 PowerShell 세션에서 실행합니다. 진행 전에 미사용 호스트 포트를 골라 지정합니다. 호스트 클라이언트는 Apache Kafka 4.1.2 배포판과 Java로 실행합니다.

```powershell
$phaseProject = "phase01-$([guid]::NewGuid().ToString('N'))"
$env:KAFKA_NETWORK_NAME = "$phaseProject-kafka"
$env:KAFKA_HOST_PORT = '19092'
$env:KAFKA_UI_PORT = '18080'
$phaseCompose = @('--env-file', '.env.example', '-p', $phaseProject, '-f', 'compose.yaml', '-f', 'compose.local.yaml')
docker compose @phaseCompose up -d --wait --wait-timeout 150
$phaseUi = "http://127.0.0.1:${env:KAFKA_UI_PORT}"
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
$phaseKafkaBin = 'C:/path/to/kafka_2.13-4.1.2/bin/windows'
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

`docker compose -p phase01-dev -f compose.yaml up -d --wait --wait-timeout 150`로 전용 프로젝트를 사용합니다. 다른 저장소의 Compose 서비스는 아래와 같이 공유 네트워크를 외부 네트워크로 참조합니다. 브로커 프로젝트를 먼저 기동하고 클라이언트는 `kafka:29092`로 접속합니다. Local은 `phase01-kafka-local`, Development는 `phase01-kafka-dev`, Production은 `phase01-kafka-prod`를 사용합니다. 환경별 네트워크는 분리하고, 클라이언트를 종료한 뒤 인프라 프로젝트를 내립니다.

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

`.github/workflows/phase01.yaml`은 GitHub Actions에서 Compose 정적 검사, ShellCheck, Linux 통합 테스트, Git 이력 Gitleaks 검사를 수행하도록 정의합니다. PR과 `main` push에서 워크플로를 실행합니다. Dependabot은 GitHub Actions와 Compose 이미지 업데이트를 확인합니다. 통합 테스트는 UUID 프로젝트와 전용 네트워크를 사용하고 자신이 만든 볼륨만 정리합니다. Linux 로컬 검증에는 `jq`가 필요합니다. `bash scripts/smoke.sh`로 실행하며 필요하면 `KAFKA_HOST_PORT` 및 `KAFKA_UI_PORT`에 미사용 포트를 지정합니다. 명령 성공 여부와 종료 코드를 확인합니다.

Git으로 이관한 뒤 로컬 Gitleaks가 있다면 `gitleaks git --redact .`로 이력을 검사하고, 커밋 전 산출물은 `gitleaks dir --redact .`로 검사합니다. 실제 환경 파일과 키는 Git 밖에 보관합니다.

참고 자료 [Apache Kafka 4.1 Docker](https://kafka.apache.org/41/getting-started/docker/) · [Apache Kafka 이미지 설정](https://github.com/apache/kafka/tree/4.1.2/docker/examples) · [Kafbat UI v1.5.1](https://github.com/kafbat/kafka-ui/releases/tag/v1.5.1).

# MN56 통합 테스트 환경: 동시 실행, 정리, 방치 감지, 모니터링

MN56에서는 운영 서비스와 에이전트가 테스트 스택과 메모리를 함께 씁니다. 2026-12-09에 통합 테스트 세트 2개(컨테이너 28개)가 남은 채 swap 4.0Gi를 모두 사용하는 일이 있었습니다. 이를 막기 위해 아래 규칙을 [`scripts/mn56-test-guard.sh`](../scripts/mn56-test-guard.sh) 한 곳에서 적용합니다. 이 규칙은 `mn56-stack.sh start|interface`, 그리고 `resource-stack.sh`의 `start_infra`를 쓰는 `backend-smoke.sh`와 `resource-measure.sh`에 적용됩니다.

## 동시 실행 정책: 1세트

- 기동 단계는 사용자별 고정 lock `~/.local/state/mn56-test/lock`(`flock`, 디렉터리 0700, 파일 0600) 하나로 직렬화합니다. 로그인 세션, cezar 에이전트, systemd user unit이 모두 같은 경로를 씁니다. 보유자 정보는 `lock.owner`에 기록됩니다(project, mode, cezar run, pid, 시작 시각). `MN56_TEST_LOCK`은 오프라인 검사 모드(`MN56_TEST_OFFLINE=1`)에서만 적용되고, 실제 실행과 설정 파일에서는 무시됩니다.
- lock이 이미 잡혀 있으면 즉시 종료 코드 3으로 실패하고 보유자를 출력합니다. 기다리려면 `MN56_TEST_LOCK_WAIT=<초>`를 지정합니다.
- lock을 얻은 뒤에도, 다른 테스트 project의 컨테이너가 실행 중이면 기동을 거부하고(종료 코드 3) project, 소유 run, 작업 디렉터리를 출력합니다. 테스트 project는 `jegl.test=true` label이 있거나 이름이 `mn56-test-<uuid>`, `backend-smoke-<uuid>`, `ops01a-<uuid>`인 것입니다.
- **fail-closed:** `docker ps`가 실패하거나 시간 초과되면 실행 중인 세트를 확인할 수 없으므로 기동을 거부합니다.
- PR #16의 `MN56_PORT_OFFSET`으로 포트가 겹치지 않게 하더라도, 이 정책 때문에 동시에 실행할 수 있는 세트는 하나입니다.

## 모드와 자동 정리

| 모드 | 진입점 | 종료 시 동작 |
| --- | --- | --- |
| 장기(long) | `bash scripts/mn56-stack.sh start STATE` | 성공하면 실행 상태를 유지하고, 중단된 E2E가 남긴 Kafka 중지와 `reward_db` 차단을 원복합니다. 기동이 실패하거나 INT/TERM/HUP으로 중단되면 컨테이너와 네트워크를 `down`하고 볼륨은 보존합니다. 기본 TTL은 12시간입니다. |
| 장기(interface) | `bash scripts/mn56-stack.sh interface STATE REV` | 실패하거나 중단됐을 때, 기존 스택이 없었으면 부분 기동분을 `down`합니다. 이미 실행 중인 스택이 있었으면 `integration-interface`를 제거하고 Kafka UI를 이전 상태로 되돌린 뒤 결과를 확인합니다. Kafka UI가 경로 없이 돌고 있었으면 interface overlay 없이 재생성하고, 이번 작업이 새로 띄운 것이면 제거합니다. interface가 이미 돌고 있었으면(재시도) 아무것도 제거하지 않습니다. Kafka UI 상태를 읽지 못하면(inspect 실패) `plain`으로 가정하지 않습니다. 진입 시점이면 pull이나 up 없이 interface를 실패로 끝내고, 복원 시점이면 아무것도 건드리지 않은 채 복원 실패로 보고합니다. |
| 일회성(oneshot) | `bash scripts/mn56-test-run.sh [--keep\|--reset] STATE -- COMMAND…` | 아래를 참고하세요. 기본 TTL은 2시간입니다. |
| 일회성(CI) | `backend-smoke.sh`, `resource-measure.sh` | 기존 EXIT trap이 `down --volumes`합니다. HUP 처리를 추가했습니다. |

일회성 래퍼의 동작은 다음과 같습니다.

- 전역 lock을 잡고, state에 기록된 Docker 소켓으로 `DOCKER_HOST`를 고정한 뒤(`DOCKER_CONTEXT`는 해제) `mn56-stack.sh start`를 실행하고 COMMAND를 실행합니다. 자식과 부모의 정리 단계가 같은 엔진을 사용합니다.
- COMMAND는 전역 lock fd 없이, 고유한 systemd user scope(`systemd-run --user --scope`) 안에서 실행합니다. 환경변수 `JEGL_RUN_TOKEN`에는 실행마다 새 토큰을 넣습니다.
- 종료 대상은 scope cgroup의 `cgroup.procs`에 있는 프로세스와 환경에 이 토큰이 있는 프로세스입니다. 부모나 프로세스 그룹은 보지 않습니다. 그래서 중첩 `timeout`처럼 새 그룹을 만든 프로세스나 `setsid`로 분리된 뒤 부모가 끝난 자식도 찾습니다. 재사용된 pid나 무관한 프로세스(토큰이 없거나 다른 실행의 토큰)에는 신호를 보내지 않습니다.
- 정리할 때는 이 프로세스들에 TERM을 보내고 30초 뒤 KILL합니다. 모두 끝난 것을 확인한 다음에만 원복과 `down`을 진행합니다.
- 남은 프로세스가 있거나, scope가 아직 활성인데 프로세스 목록을 읽을 수 없으면(ControlGroup 경로가 없거나 `cgroup.procs`가 없거나 읽을 수 없음) 스택을 내리지 않고 실패로 끝냅니다(fail-closed).
- user systemd가 없으면 기동 전에 거부합니다. `MN56_TEST_SCOPE=0`을 주면 토큰만으로 추적합니다. 이때 환경을 비우는 프로세스(`env -i` 등)는 놓칠 수 있습니다.
- 컨테이너를 바꾸는 시점에 기동 표시(`STATE/jegl-started`)가 남습니다. 이 표시가 있을 때만, 정상 종료·실패·Ctrl-C·TERM·HUP 어느 경우든 Kafka와 `reward_db`를 원복하고 `down`합니다. 원복 오류(PostgreSQL 조회 실패 포함)는 출력하고 종료 코드에 반영합니다.
- lock, state lock, Docker 소켓 검증, 실행 중 세트 확인 등으로 거부된 기동에서는 표시가 없으므로 아무것도 원복하거나 내리지 않습니다.
- 볼륨은 보존합니다. `--reset`을 주면 볼륨도 삭제합니다.
- `--keep`을 주면 장기 모드(장기 TTL, 에이전트 owner)로 label을 붙이고 스택을 남깁니다. 그래서 래퍼가 종료돼도 janitor가 방치로 보지 않습니다.

예: PR #16의 핵심 E2E를 일회성으로 실행하면 중단되더라도 Kafka와 `reward_db`가 원복되고 세트가 정리됩니다.

```bash
bash scripts/mn56-test-run.sh "$state" -- bash scripts/mn56-auth-e2e.sh "$state" --core
```

PR #18 실행기(`mn56-auth-e2e.sh --core|--backchannel`, `mn56-challenge-e2e.sh`, `mn56-backchannel-e2e.sh`)도 같은 방식으로 감쌀 수 있습니다.

- 래퍼는 스택 기동이 끝나면 `$state/.lock`을 놓습니다. 그래서 실행기의 `flock -n`이 성공합니다.
- 실행기는 `scripts/mn56-e2e-compose.sh`의 `mn56_e2e_compose`로 `mn56-stack.sh start`와 같은 Compose 파일 목록을 만들고, 마지막에 `$state/jegl-guard.yaml`(Guard override)을 붙입니다. override가 없으면 실행을 거부합니다(종료 코드 2).
- Kafka 복구 시나리오의 `start kafka`는 `compose up -d --no-deps kafka`이므로 Kafka 컨테이너를 다시 만들 수 있습니다. override가 같은 목록에 있어 재생성된 Kafka에도 `jegl.*` label과 `memswap_limit`이 유지되고, janitor가 이 세트를 정리할 수 있습니다. #18~#21의 실행기는 override 없이 이 명령을 호출해 label 없는 Kafka를 만들었고, janitor가 세트를 `skip`했습니다.
- `scripts/mn56-e2e-compose-check.sh`가 이 동작을 오프라인으로 검사합니다(`compose config`만 사용, CI 실행). 기본·Social/Content·인터페이스 조합마다 override 없는 state를 거부하는지, override 없는 모델이 실제로 label과 `memswap_limit`이 없는지, 실행기의 모델과 `compose config kafka`가 모든 `jegl.*` label과 `memswap_limit = mem_limit + MN56_TEST_SWAP_MIB`를 갖는지 확인합니다.
- `backend-smoke-e2e.sh`의 중첩 `timeout`이 새 프로세스 그룹을 만들어도 scope와 실행 토큰으로 함께 종료합니다.

SIGKILL을 받거나 에이전트 프로세스 트리가 강제로 종료되면 trap이 실행되지 않습니다. 이런 세트는 아래의 방치 감지로 찾습니다.

## 소유 정보 label

기동 시 `compose config`를 바탕으로 override(`$state/jegl-guard.yaml` 0600, CI에서는 fixture 디렉터리)를 생성하여 모든 서비스에 다음 label을 붙입니다. 운영 Compose 파일에는 적용하지 않으므로 운영 컨테이너에는 이 label이 없습니다.

| label | 값 |
| --- | --- |
| `jegl.test` | `true` |
| `jegl.owner.run` | `JEGL_OWNER_RUN`, `CEZ_RUN_ID`, `CEZ_TASK_ID` 중 먼저 있는 값. 모두 없으면 `manual` |
| `jegl.owner.pid` / `jegl.owner.pidstart` / `jegl.boot` | 일회성 모드에서는 래퍼 또는 스크립트의 pid입니다. 장기 모드에서는 가장 가까운 에이전트 프로세스(claude, codex 등)이고, 없으면 세션 리더입니다. 커널 시작 시각과 boot id를 함께 기록해 pid 재사용과 재부팅을 구분합니다. |
| `jegl.created` / `jegl.ttl` | UTC 생성 시각과 TTL(초) |
| `jegl.mode` / `jegl.state` | `long` 또는 `oneshot`, 그리고 state 디렉터리 |

같은 override가 서비스마다 `memswap_limit = mem_limit + MN56_TEST_SWAP_MIB`(기본 0)를 설정하므로, 테스트 컨테이너는 호스트 swap을 쓰지 않습니다. 메모리가 부족하면 컨테이너 안에서 OOM이 발생할 뿐 호스트 전체로 번지지 않습니다. 단, Kafka는 힙 1GiB 외에 512MiB만 남고, PostgreSQL은 2GiB 상한 안에서 여유가 줄어듭니다. OOM이 생기면 `MN56_TEST_SWAP_MIB`를 늘리세요. `mem_limit`이 없는 서비스가 있으면 기동을 거부합니다.

## 방치 환경 감지·정리

```bash
bash scripts/mn56-test-janitor.sh                         # dry-run 보고(기본)
bash scripts/mn56-test-janitor.sh --apply                 # 방치 세트 down(볼륨 보존) + 오래된 임시 디렉터리 삭제
bash scripts/mn56-test-janitor.sh --apply --volumes       # 볼륨까지 삭제
bash scripts/mn56-test-janitor.sh --apply --repair-core   # 살아 있는 세트의 Kafka/reward_db 원복
bash scripts/mn56-test-janitor.sh --apply --no-tmp        # 임시 디렉터리는 건드리지 않음
bash scripts/mn56-test-janitor.sh --record                # 보고를 상태 파일에도 기록
```

- **lock이 필요합니다.** 전역 lock을 얻지 못하면 `--apply`나 `--repair-core`를 줘도 보고만 하고 아무것도 바꾸지 않습니다. lock을 얻으면 정리가 끝날 때까지 쥐고 있어 그동안 새 기동이 시작되지 않습니다.
- 대상은 **모든 컨테이너에 `jegl.test=true`가 붙어 있고 owner label(run, pid, pidstart, boot, created, ttl, state)이 모두 일치하는** project뿐입니다. label이 없는 project는 `unmanaged`, 일부만 붙은 project는 `skip`으로 표시하며, 어느 쪽도 절대 건드리지 않습니다.
- 판정 기준은 다음과 같습니다.

  | 판정 | 조건 |
  | --- | --- |
  | `stale`(방치) | owner pid가 없음(같은 boot에서 시작 시각까지 대조), cezar run 기록의 마지막 상태가 finished·failed·stopped·closed, 또는 owner를 확인할 수 있는 상태에서 TTL 초과 |
  | `hold`(보류) | `pidstart`가 비어 있거나 boot id가 달라 owner를 판단할 수 없음(TTL을 넘겨도 보류), 또는 cezar run 기록이 비어 있거나 없음. 삭제하지 않음 |
  | `live` | 그 밖의 경우 |

- **삭제 순서:** project lock 획득 → 재평가 → 삭제입니다. project lock은 그 project의 state lock(`STATE/.lock`, #16의 lifecycle과 E2E가 쓰는 lock)이고, state 디렉터리나 `.lock`이 없으면 `~/.local/state/mn56-test/projects/<project>.lock`입니다. lock을 얻지 못하면 건너뛰고 보고합니다. lock을 쥔 상태에서 다시 평가해, 여전히 모든 컨테이너의 label이 일치하고 `stale`이며 처음 판정한 대상(state 경로, owner run)과 실제로 잡은 lock의 대상이 같을 때만 `docker compose -p <project> down`을 실행합니다. 그사이 state가 바뀌었으면(A→B) 삭제하지 않고 hold로 보고합니다.
- **`--repair-core`:** 같은 순서(project lock → 재평가에서 `live` 확인)를 거친 세트에서만 Kafka를 다시 시작하고 `reward_db`를 다시 엽니다. 진행 중인 #16 E2E가 의도적으로 Kafka를 멈추거나 `reward_db`를 막은 상태는 건드리지 않습니다.
- **에이전트 임시 디렉터리:** `/tmp`와 `MN56_TEST_AGENT_TMP`(기본 `~/.cache/agent-tmp`)에서 내 소유이고 `MN56_TEST_AGENT_TMP_AGE`(기본 24시간) 동안 변경이 없으며 어떤 프로세스의 cwd·열린 파일·매핑·컨테이너 마운트로도 쓰이지 않는 항목을 보고합니다. `--apply`일 때만, 삭제 직전에 다시 판정한 뒤 지웁니다.

## 메모리·스왑 모니터링

```bash
bash scripts/mn56-test-usage.sh           # 1회 측정
bash scripts/mn56-test-usage.sh --check   # 기준 초과 시 종료 코드 1
```

테스트 세트별 RAM과 swap 합계(cgroup `memory.current`, `memory.swap.current`)를 출력합니다. 호스트의 가용 메모리, swap, tmpfs `/tmp`, 에이전트 임시 경로 용량, 최고 온도, load도 함께 출력합니다. 상주 프로세스는 만들지 않습니다. 기동 사전 점검은 같은 `--check`를 사용하며, GitHub Actions에서는 건너뜁니다(`MN56_TEST_PREFLIGHT=1`이면 강제로 실행하고 `0`이면 끕니다). 온도 센서가 없으면 `--quiet`에서도 "온도 검사 생략" 한 줄을 stderr로 출력합니다.

### Social/Content 세트 메모리 산정

`scripts/mn56-stack.sh`와 같은 순서로 `compose.yaml`, `compose.data.yaml`, `compose.mail-storage.yaml`, `compose.resources.measure.yaml`, `compose.resources.yaml`, `compose.backend-smoke.yaml`, `compose.mn56.yaml`을 합칩니다. Social/Content 세트에는 `compose.mn56-social-content.yaml`을 추가하고, 인터페이스를 쓰는 경우 마지막에 `compose.mn56-interface.yaml`을 추가합니다. 아래 값은 Compose v5.8.1의 `config --format json` 출력으로 확인했습니다. `--env-file /dev/null`, 임시 fixture 경로와 Social/Content 포트 18087·18088을 지정하고 각 `.services[].mem_limit` 바이트 값을 1,048,576으로 나눴습니다.

| 서비스 | 개수 | 컨테이너당 상한 (MiB) | 컨테이너당 최대 JVM 힙 (MiB) |
| --- | ---: | ---: | ---: |
| Auth | 1 | 768 | 384 |
| Notification | 1 | 640 | 320 |
| User, Challenge, Reward, Web BFF, Kafka UI | 5 | 512 | 256 |
| Kafka | 1 | 1,536 | 1,024 |
| PostgreSQL | 1 | 2,048 | — |
| Redis | 1 | 256 | — |
| SeaweedFS | 1 | 512 | — |
| Mailpit | 1 | 64 | — |
| OAuth Client JWKS | 1 | 32 | — |
| Backchannel Relay | 1 | 96 | 32 |
| Social, Content | 2 | 512 | 256 |
| Integration Interface (선택) | 1 | 64 | — |

- 기본 14개 상한 합계는 8,512 MiB(8.31 GiB)입니다. Social/Content 16개는 `8,512 + 2 × 512 = 9,536 MiB`(9.31 GiB), 인터페이스 포함 17개는 9,600 MiB(9.38 GiB)입니다. `scripts/mn56-social-content-fixtures.sh`가 만드는 `social_db`와 `content_db`는 기존 PostgreSQL 컨테이너의 논리 DB입니다. 두 DB의 연결, 쿼리, 캐시는 기존 2,048 MiB 한도 안에서 메모리를 함께 사용합니다.
- 일반 JVM은 `InitialRAMPercentage=10`과 `MaxRAMPercentage=50`을 적용합니다. Social/Content 각각의 초기 힙은 설정상 약 51 MiB, 최대 힙은 약 256 MiB이며, 최대 힙에 도달하면 각 컨테이너 한도에서 약 256 MiB가 네이티브 메모리, 스레드 스택, 페이지 캐시 등에 남습니다. Kafka는 `-Xms256m -Xmx1g`, Backchannel Relay는 `-Xmx32m`을 사용합니다. 최대 힙 설정의 합은 기본 세트 `384 + 320 + 5 × 256 + 1,024 + 32 = 3,040 MiB`, Social/Content 세트 `3,040 + 2 × 256 = 3,552 MiB`입니다. 힙은 컨테이너 상한 안에 포함되며 실제 사용량은 워크로드에 따라 달라집니다.
- 기존 약 2.8 GiB 추정에 새 앱의 최대 힙 설정 512 MiB만 더한 비교값은 약 3.3 GiB입니다. 새 앱이 각각 컨테이너 상한까지 쓰고 기존 서비스의 사용량이 그대로라고 가정하면 약 3.8 GiB로, 4 GiB 사전 점검 기준과의 차이는 약 0.2 GiB입니다. PostgreSQL·Kafka 등 공유 서비스의 부하 증가와 호스트 프로세스 사용량은 두 비교값에 반영되지 않습니다. 4,096 MiB는 기동 전 호스트 `MemAvailable` 하한이며, 상한 합계는 각 컨테이너가 사용할 수 있는 최대치의 합입니다. 이 추정치를 2차 실행에서 실측했습니다. 결과와 기준 변경은 아래 "실측"에 정리했습니다.

2026-12-12에 로컬 Docker 캐시에서 유효 Compose의 고유 이미지 8개를 모두 digest로 찾았습니다. Compose 출력의 `.services[].image`를 중복 제거하고 각 참조에 `docker image inspect --format '{{.Os}}/{{.Architecture}} {{.Size}}' "$image"`를 실행한 결과입니다(Docker 보조 그룹 사용, 모두 `linux/amd64`).

| 이미지 | Digest 접두사 | 로컬 이미지 크기 (bytes) |
| --- | --- | ---: |
| Eclipse Temurin | `04c0a4b8142d` | 438,990,168 |
| PostgreSQL | `4ea94de574c1` | 674,354,440 |
| Kafka | `77e3df905404` | 685,875,752 |
| Kafka UI | `c0585fdfed6a` | 617,216,718 |
| Redis | `91cc9227bca4` | 210,767,450 |
| Mailpit | `23a2ef85bc50` | 53,284,758 |
| SeaweedFS | `7ca46aeae2f2` | 1,105,940,279 |
| Nginx | `7fc0fb4af7bf` | 102,203,117 |

PostgreSQL 행은 19.0 digest로 바꾼 뒤 2026-12-23에 같은 명령으로 다시 측정한 값입니다(이전 18.7 `64c8b0d31e4a`, 669,597,069 bytes). `.Size`는 로컬 이미지 레이어의 크기 메타데이터입니다. Social/Content는 기존 Eclipse Temurin digest를 공유하고 앱 JAR는 bind mount로 제공하므로 Compose에 새 이미지가 추가되지 않습니다. 두 논리 DB도 기존 PostgreSQL 이미지를 공유합니다. 이미지 레이어 크기, fixture JAR와 DB의 디스크 사용량, 실행 중 cgroup 메모리는 각각 별도 지표입니다.

#### 실측 (Social/Content E2E 2차 실행, 2026-12-12)

2차 실행은 Social 관계 이벤트 버전 불일치(v1 대기, 실제 v2 발행)로 통과하지 못했습니다. 아래 값은 그 실행에서 기동부터 Social 관계 시나리오까지 측정한 값입니다. **Content 등록·승인 구간과 logout 구간은 실행되지 않아 미측정**이므로, 아래 값은 Social/Content 세트 전체 부하의 하한 추정입니다.

| 항목 | 1차 실행 | 2차 실행 |
| --- | ---: | ---: |
| 기동 직전 호스트 `MemAvailable` (MiB) | — | 9,925 |
| 최저 호스트 `MemAvailable` (MiB) | — | 6,249 |
| 호스트 `MemAvailable` 최대 감소 (MiB) | 2,840 | **3,676** |
| 테스트 세트 컨테이너 최대값 합계 (MiB) | — | 3,852 |
| 테스트 컨테이너 swap 사용 / OOM kill (컨테이너 cgroup 기준) | — | 0 / 0 |
| 호스트 swap 사용 (MiB, 테스트 전부터 사용 중) | — | 696 (실행 내내 변화 없음) |

—: 이 문서에 옮긴 기록이 없는 값입니다. swap·OOM 0은 테스트 컨테이너의 cgroup(`memory.swap.current`, `memory.events`) 값입니다. 호스트 swap 696 MiB는 테스트 시작 전(사전 점검 16:01:28)부터 쓰이던 값이며, 30초 간격 22회 측정에서 변하지 않았습니다. 따라서 테스트 세트가 호스트 swap을 늘리지 않았다는 뜻이지, 호스트 swap이 0이라는 뜻은 아닙니다.

2차 실행의 컨테이너별 최대 메모리(MiB)입니다. 복구 시나리오에서 label 없이 재생성된 Kafka는 `docker stats` 값으로 보충했습니다.

| 서비스 | 최대 (MiB) | 서비스 | 최대 (MiB) |
| --- | ---: | --- | ---: |
| kafka | 621 | reward | 290 |
| auth | 467 | web-bff | 263 |
| postgres | 343 | challenge | 244 |
| social | 327 | content | 210 |
| kafka-ui | 319 | seaweedfs | 82 |
| notification | 294 | relay | 48 |
| user | 292 | mailpit 22 · jwks 16 · redis 14 | — |

| 측정 구간 | 상태 |
| --- | --- |
| 기동, 준비 완료 후 유휴 | 측정 |
| 가입·프로필 이벤트·Social 관계(팔로우·차단) | 측정 |
| Content 등록·관리자 승인·검색, logout | **미측정** (실행되지 않음) |

**판단:** 감소 3,676 MiB만으로도 4,096 MiB에서 기동하면 여유가 약 0.4 GiB만 남고, 함께 도는 Gradle/Kotlin daemon(0.5~1.2 GiB)을 감당할 수 없습니다. 그래서 Social/Content 세트(`mn56-stack.sh init-social-content`로 만든 state)의 `MN56_TEST_MIN_AVAILABLE_MIB` 기본값을 **6,144 MiB**로 올렸습니다(최소 5,120 권고). 기본 14개 세트는 4,096 MiB를 유지합니다. Content 구간까지 통과하는 실행에서 다시 측정해 확정해야 합니다.

## 주기 실행: systemd user timer (dry-run)

[`config/mn56/systemd`](../config/mn56/systemd)의 `mn56-test-janitor.service`/`.timer`는 20분마다 janitor dry-run(`--record`)과 usage 측정을 실행합니다. `--apply`는 사용하지 않습니다. 저장소는 이 timer를 설치하거나 활성화하지 않으며, 활성화는 PR 병합 뒤 별도 작업에서 합니다.

```bash
# 1. user manager가 Docker 소켓에 접근할 수 있는지 확인(docker 그룹은 로그인 시 반영됨)
systemd-run --user --wait --pipe docker ps >/dev/null && echo ok
# 2. 설치·활성화
mkdir -p ~/.config/systemd/user
cp config/mn56/systemd/mn56-test-janitor.{service,timer} ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now mn56-test-janitor.timer
# 3. 확인
systemctl --user list-timers mn56-test-janitor.timer
journalctl --user -u mn56-test-janitor -n 50
```

탐지 결과는 다음 위치에 남습니다. 알림 방식은 나중에 정합니다.

| 위치 | 내용 |
| --- | --- |
| journal | 매 실행 출력 |
| `~/.local/state/mn56-test/janitor-last.log` | 마지막 보고 |
| `janitor-history.log` | 실행마다 한 줄 요약, 최근 2000줄 |
| `usage-last.log` | 마지막 측정 |

해제는 `systemctl --user disable --now mn56-test-janitor.timer`입니다.

## 에이전트 임시 경로를 디스크로 옮기기 (권장)

`/tmp`는 RAM 기반 tmpfs라서 쌓인 임시 파일이 swap으로 밀려납니다. cezar 실행 환경에서 다음과 같이 설정하세요. 이 저장소는 설정을 바꾸지 않습니다.

```bash
mkdir -p -m 700 ~/.cache/agent-tmp
# cezar를 systemd user 서비스로 실행하는 경우(서비스 이름은 환경에 맞게)
systemctl --user edit <cezar-service>     # [Service] 아래에 Environment=TMPDIR=%h/.cache/agent-tmp
systemctl --user restart <cezar-service>
# 셸에서 직접 실행하는 경우: cezar를 띄우는 셸에서
export TMPDIR="$HOME/.cache/agent-tmp"
```

적용 뒤 새 에이전트 세션에서 `mktemp -d`의 경로가 `~/.cache/agent-tmp/…`인지 확인하세요. `mn56-test-usage.sh`가 이 경로의 용량을 보여 주고, janitor가 오래된 항목을 찾아 줍니다.

## 설정

환경 변수가 우선하고, 다음으로 `${XDG_CONFIG_HOME:-~/.config}/jegl/mn56-test.env`의 `KEY=VALUE` 줄을 읽습니다. 이 파일은 셸로 실행하지 않고 파싱만 하며, 아래 표의 키만 받아들입니다.

| 키 | 기본값 | 의미 |
| --- | --- | --- |
| `MN56_TEST_LOCK_WAIT` | `0` | lock 대기 시간(초) |
| `MN56_TEST_TTL` / `MN56_TEST_ONESHOT_TTL` | `12h` / `2h` | 장기/일회성 TTL(`h`, `m`, `s` 또는 초) |
| `MN56_TEST_MIN_AVAILABLE_MIB` | `4096` (Social/Content 세트 `6144`) | 기동에 필요한 최소 MemAvailable. 기본 14개 세트는 4 GiB, Social/Content 세트는 2차 실행 실측(최대 감소 3,676 MiB, Content 구간 미측정)에 따라 6 GiB입니다. 환경 변수나 설정 파일 값이 있으면 세트와 관계없이 그 값을 씁니다. |
| `MN56_TEST_MAX_SWAP_PCT` | `50` | 기동을 거부하는 swap 사용률 |
| `MN56_TEST_MAX_TEMP_C` | `90` | 기동을 거부하는 최고 온도. MN56의 k10temp는 유휴 시 약 70~80°C이고 기동 중에는 약 87°C입니다. |
| `MN56_TEST_SWAP_MIB` | `0` | 컨테이너별로 허용할 swap |
| `MN56_TEST_AGENT_TMP` / `MN56_TEST_AGENT_TMP_AGE` | `~/.cache/agent-tmp` / `24h` | 에이전트 임시 경로와 방치 기준 |
| `MN56_TEST_CEZAR_RUNS`, `MN56_TEST_PREFLIGHT` | | run 기록 경로(`:` 구분), 사전 점검 강제·해제 |

## Docker 접근

에이전트 셸에 `docker` 보조 그룹이 없으면 `permission denied … docker.sock`이 발생합니다. 그때는 `sg docker -c "bash scripts/mn56-test-janitor.sh"`처럼 실행합니다.

# MN56 통합 테스트 환경: 동시 실행, 정리, 방치 감지, 모니터링

MN56에서는 운영 서비스와 에이전트가 테스트 스택과 메모리를 함께 씁니다. 2026-12-09에 통합 테스트 세트 2개(컨테이너 28개)가 남은 채 swap 4.0Gi를 모두 사용하는 일이 있었습니다. 이를 막기 위해 아래 규칙을 [`scripts/mn56-test-guard.sh`](../scripts/mn56-test-guard.sh) 한 곳에서 적용합니다. 이 규칙은 `mn56-stack.sh start|interface`, 그리고 `resource-stack.sh`의 `start_infra`를 쓰는 `backend-smoke.sh`와 `resource-measure.sh`에 적용됩니다.

## 동시 실행 정책: 1세트

- 기동 단계는 호스트 전역 lock `${XDG_RUNTIME_DIR:-/run/user/<uid>}/mn56-test.lock`(`flock`) 하나로 직렬화합니다. 보유자 정보는 같은 경로의 `.owner` 파일에 기록됩니다(project, mode, cezar run, pid, 시작 시각).
- lock이 이미 잡혀 있으면 즉시 종료 코드 3으로 실패하고 보유자를 출력합니다. 기다리려면 `MN56_TEST_LOCK_WAIT=<초>`를 지정합니다.
- lock을 얻은 뒤에도, 다른 테스트 project의 컨테이너가 실행 중이면 기동을 거부하고 project, 소유 run, 작업 디렉터리를 출력합니다. 테스트 project는 `jegl.test=true` label이 있거나 이름이 `mn56-test-<uuid>`, `backend-smoke-<uuid>`, `ops01a-<uuid>`인 것입니다. 이 확인은 label이 없는 기존 장기 스택에도 적용됩니다.
- PR #16의 `MN56_PORT_OFFSET`으로 포트가 겹치지 않게 하더라도, 이 정책 때문에 동시에 실행할 수 있는 세트는 하나입니다. 새로 기동하기 전에 기존 세트를 `stop`하세요.

## 모드와 자동 정리

| 모드 | 진입점 | 종료 시 동작 |
| --- | --- | --- |
| 장기(long) | `bash scripts/mn56-stack.sh start STATE` | 성공하면 실행 상태를 유지하고, 중단된 E2E가 남긴 Kafka 중지와 `reward_db` 차단을 원복합니다. 기동이 실패하거나 INT/TERM/HUP으로 중단되면 컨테이너와 네트워크를 `down`하고 볼륨은 보존합니다. 기본 TTL은 12시간입니다. |
| 일회성(oneshot) | `bash scripts/mn56-test-run.sh [--keep\|--reset] STATE -- COMMAND…` | lock을 잡은 채 기동하고 COMMAND를 실행합니다. 정상 종료, 실패, Ctrl-C, TERM, HUP 모두에서 Kafka와 `reward_db`를 원복한 다음 `down`합니다. 볼륨은 보존하며, `--reset`을 주면 볼륨도 삭제하고 `--keep`을 주면 유지합니다. 기본 TTL은 2시간입니다. |
| 일회성(CI) | `backend-smoke.sh`, `resource-measure.sh` | 기존 EXIT trap이 `down --volumes`합니다. HUP 처리를 추가했습니다. |

예: PR #16의 핵심 E2E를 일회성으로 실행하면 중단되더라도 Kafka와 `reward_db`가 원복되고 세트가 정리됩니다.

```bash
bash scripts/mn56-test-run.sh "$state" -- bash scripts/mn56-auth-e2e.sh "$state" --core
```

SIGKILL을 받거나 에이전트 프로세스 트리가 강제로 종료되면 trap이 실행되지 않습니다. 이런 세트는 아래의 방치 감지로 찾습니다.

## 소유 정보 label

기동 시 `compose config`를 바탕으로 override(`$state/jegl-guard.yaml`, CI에서는 fixture 디렉터리)를 생성하여 모든 서비스에 다음 label을 붙입니다. 운영 Compose 파일에는 적용하지 않으므로 운영 컨테이너에는 이 label이 없습니다.

| label | 값 |
| --- | --- |
| `jegl.test` | `true` |
| `jegl.owner.run` | `JEGL_OWNER_RUN`, `CEZ_RUN_ID`, `CEZ_TASK_ID` 중 먼저 있는 값. 모두 없으면 `manual` |
| `jegl.owner.pid` / `jegl.owner.pidstart` | 일회성 모드에서는 스크립트 pid입니다. 장기 모드에서는 가장 가까운 에이전트 프로세스(claude, codex 등)이고, 없으면 세션 리더입니다. pid 재사용을 구분하도록 커널 시작 시각을 함께 기록합니다. `JEGL_OWNER_PID`로 지정할 수 있습니다. |
| `jegl.created` / `jegl.ttl` | UTC 생성 시각과 TTL(초) |
| `jegl.mode` / `jegl.state` | `long` 또는 `oneshot`, 그리고 state 디렉터리 |

같은 override가 서비스마다 `memswap_limit = mem_limit + MN56_TEST_SWAP_MIB`(기본 0)를 설정하므로, 테스트 컨테이너는 호스트 swap을 쓰지 않습니다. 메모리가 부족하면 컨테이너 안에서 OOM이 발생할 뿐 호스트 전체로 번지지 않습니다. `mem_limit`이 없는 서비스가 있으면 기동을 거부합니다. 현재 13개(인터페이스 포함 14개) 서비스에는 모두 `mem_limit`이 있습니다.

## 방치 환경 감지·정리

```bash
bash scripts/mn56-test-janitor.sh                         # dry-run 보고(기본)
bash scripts/mn56-test-janitor.sh --apply                 # 방치 세트 down(볼륨 보존)
bash scripts/mn56-test-janitor.sh --apply --volumes       # 볼륨까지 삭제
bash scripts/mn56-test-janitor.sh --apply --repair-core   # 살아 있는 세트의 Kafka/reward_db 원복
```

- 모든 컨테이너에 `jegl.test=true`가 붙은 project만 대상입니다. label이 하나도 없는 project는 `unmanaged`로 표시만 하고, 일부 컨테이너에만 label이 있는 project는 `skip`으로 표시하며, 어느 쪽도 절대 건드리지 않습니다.
- 다음 중 하나에 해당하면 방치로 판정합니다: owner pid가 없음(시작 시각 불일치 포함), cezar run 기록(`~/AI/projects/*/.ai/cezar/runs/<run>.ndjson`, 경로는 `MN56_TEST_CEZAR_RUNS`)상 마지막 상태가 finished, failed, stopped 또는 closed, TTL 초과.
- 전역 lock을 보유한 실행 중 테스트의 project는 `protected`로 보호합니다. 보유자를 알 수 없으면 모든 project를 보호합니다. `--apply`는 lock을 잡은 상태에서 정리하므로 정리 중에는 새 기동이 시작되지 않습니다.

## 메모리·스왑 모니터링

```bash
bash scripts/mn56-test-usage.sh           # 1회 측정
bash scripts/mn56-test-usage.sh --check   # 기준 초과 시 종료 코드 1
```

테스트 세트별 RAM과 swap 합계(cgroup `memory.current`, `memory.swap.current`)를 출력하고, 호스트의 가용 메모리, swap, tmpfs `/tmp` 사용량, 최고 온도, load를 함께 출력합니다. 상주 프로세스는 만들지 않습니다. 기동 사전 점검은 같은 `--check`를 사용하며, GitHub Actions에서는 건너뜁니다(`MN56_TEST_PREFLIGHT=1`이면 강제로 실행하고 `0`이면 끕니다).

## 설정

환경 변수가 우선하고, 다음으로 `${XDG_CONFIG_HOME:-~/.config}/jegl/mn56-test.env`의 `KEY=VALUE` 줄을 읽습니다. 이 파일은 셸로 실행하지 않고 파싱만 하며, 아래 표의 키만 받아들입니다.

| 키 | 기본값 | 의미 |
| --- | --- | --- |
| `MN56_TEST_LOCK_WAIT` | `0` | lock 대기 시간(초) |
| `MN56_TEST_TTL` / `MN56_TEST_ONESHOT_TTL` | `12h` / `2h` | 장기/일회성 TTL(`h`, `m`, `s` 또는 초) |
| `MN56_TEST_MIN_AVAILABLE_MIB` | `4096` | 기동에 필요한 최소 MemAvailable. 세트 하나가 약 2.8GiB를 씁니다. |
| `MN56_TEST_MAX_SWAP_PCT` | `50` | 기동을 거부하는 swap 사용률 |
| `MN56_TEST_MAX_TEMP_C` | `90` | 기동을 거부하는 최고 온도. MN56의 k10temp는 유휴 시 약 70~80°C이고 기동 중에는 약 87°C입니다. |
| `MN56_TEST_SWAP_MIB` | `0` | 컨테이너별로 허용할 swap |
| `MN56_TEST_LOCK`, `MN56_TEST_CEZAR_RUNS`, `MN56_TEST_PREFLIGHT` | | lock 경로, run 기록 경로(`:` 구분), 사전 점검 강제·해제 |

## 주기 실행(예시만, 비활성)

[`config/mn56/systemd`](../config/mn56/systemd)에 janitor dry-run과 usage를 매시간 실행하는 user timer 예시가 있습니다. 저장소는 이 timer를 설치하거나 활성화하지 않습니다. 주기 실행과 `--apply` 자동화는 사용자 승인이 필요합니다.

## Docker 접근

에이전트 셸에 `docker` 보조 그룹이 없으면 `permission denied … docker.sock`이 발생합니다. 그때는 `sg docker -c "bash scripts/mn56-test-janitor.sh"`처럼 실행합니다.

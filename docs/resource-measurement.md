# OPS-01a D1 자원 측정

`D1 resource measurements` 워크플로는 PR 또는 수동 실행으로 동작한다. GitHub-hosted
표준 Ubuntu 24.04 x86-64 runner에서 약 12–20분이 소요될 것으로 예상한다. 작업 제한
시간은 40분이다. 공개 서비스 소스를 고정 커밋에서 내려받아 bootJar를 빌드한다.
저장소 비밀값 없이 일회용 데이터 접근 설정과 키를 생성한다. 아티팩트
`d1-resources-linux-x86-64`에는 측정 표와 서비스 소스 커밋을 남긴다.

Linux x86-64와 cgroup v2, Docker Compose, JDK 25가 있는 개발 환경에서도 실행할 수 있다.

```sh
work=$(mktemp -d)
bash scripts/resource-build.sh "$work/jars"
bash scripts/resource-measure.sh "$work/jars" "$work/report"
cat "$work/report/results.md"
```

`compose.resources.yaml`은 개발 Compose와 D1 서비스 정의 뒤에 추가한다.
상한을 해제하려면 개발 Compose 명령에서 이 파일을 빼고 개발 컨테이너를 다시 만든다.
`compose.resources.measure.yaml`은 일회용 측정 스택의 서비스 정의다.
측정 스택은 독립된 Compose 프로젝트에서 시작하며 종료 시 해당 프로젝트의 볼륨을 제거한다.

기동 시간은 이미지·JAR 준비를 제외하고 컨테이너 시작부터 첫 성공 응답까지 잰다.
RSS는 cgroup의 익명 상주 메모리여서 파일 캐시를 제외한다. 전 서비스 기동 후
20초 대기한 값을 idle로 쓰고, 서비스마다 순차 스모크 요청 5회 직후에 다시 잰다.
인증이 필요한 일부 엔드포인트의 스모크는 HTTP 401을 확인한다. 단일 실행의 관측값이며
운영 동시 부하나 피크 메모리는 별도 측정이 필요하다. ARM(OCI) 실측은 미실행이다.

## 12 GB 기준 D2 예산

`INFRASTRUCTURE.md` 자원 예산과 `ARCHITECTURE_GAP_ANALYSIS.md` C-03 단계표의 상한을
MiB로 환산했다. 인프라 기본 합계에는 Kafka 1,536, PostgreSQL 2,048, Redis 256,
Nginx 64, Prometheus 단독 512 MiB가 들어간다. 개발용 Kafka UI와 Mailpit은 운영 합계에서
제외한다. Nginx와 Prometheus는 현 개발 Compose의 측정 대상에 포함되지 않는다.

| 단계 | 애플리케이션 | 인프라 (SeaweedFS 제외 / 포함) | OS | 합계 (제외 / 포함) | 12 GB 여유 (제외 / 포함) |
| --- | ---: | ---: | ---: | ---: | ---: |
| D1 | 3,456 | 4,416 / 4,928 | 1,024 | 8,896 / 9,408 | +2,548.09 / +2,036.09 |
| D2 | 6,144 | 4,416 / 4,928 | 1,024 | 11,584 / 12,096 | −139.91 / −651.91 |

십진 12 GB는 11,444.09 MiB다. 현 상한 합계 기준으로 D2는 두 경우 모두 적재 불가다.
D2 추가 서비스 5개의 동시 부하를 포함한 ARM 실측으로 운영 적합성을 확인해야 한다.

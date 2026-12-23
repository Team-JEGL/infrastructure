# PostgreSQL 18.7 → 19.0 전환 런북 (덤프·복원)

> **경고: `pg_upgrade`, 특히 `--jobs` 2 이상은 사용하지 않는다.**
> 19.0 `pg_upgrade --link --jobs 4`를 격리 환경에서 돌렸을 때 종료 코드 0과 "Upgrade Complete"가
> 출력됐는데도 데이터 손실을 재현했다(소형 데이터 5/5회: 링크 단계에서 자식 프로세스가 실패한 뒤
> 일부 DB 테이블이 0행). 전환은 아래의 기존 백업·복구 도구를 이용한 덤프·복원으로만 진행한다.

운영 적용은 별도 승인 사항이다. 이 문서에는 운영 주소·비밀값·호스트 정보를 넣지 않는다.
명령의 값은 운영 비밀 관리 경로에서 환경변수로 주입한다.

## 배경

- 공식 이미지 18+는 데이터를 `/var/lib/postgresql/<메이저>/docker`에 둔다. 19.0 이미지를 기존 볼륨에
  그대로 올리면 `18/docker`를 감지하고 기동을 거부한다. `restart: unless-stopped` 때문에 재시작이
  반복되어 DB가 중단되지만 18 데이터는 변경되지 않는다.
- 이 런북은 같은 Compose 프로젝트와 볼륨을 유지한다. `18/docker`를 보존용 이름으로 바꾸고
  19를 새로 초기화한 뒤 기존 `scripts/postgres-backup.sh`/`scripts/postgres-restore.sh`로 옮긴다.
  Redis 볼륨, 데이터 네트워크와 프로젝트 이름은 바뀌지 않는다.
- 19 초기화 스크립트는 같은 `DATA_SECRET_DIR` 비밀 파일로 서비스 역할을 다시 만든다.
  SCRAM 비밀번호를 재설정할 필요가 없다.

격리 환경 실측(x86_64 NVMe, 실제 서비스 마이그레이션과 합성 데이터, DB 6개 합계 3.43 GB):
덤프 59초(1.40 GB), 복원 35초, analyze 6초. 행 수·해시, 시퀀스, 소유자·ACL, 확장 버전과
6개 서비스 SCRAM 로그인 및 교차 DB 거부가 원본과 일치했다. 두 이미지 모두 Debian 13, glibc 2.41,
ICU 76, `en_US.utf8`(libc)이며 콜레이션 버전이 같아 재색인은 필요하지 않다.
운영 아키텍처에서의 소요 시간은 아래 리허설로 측정한다.

## 공통 변수

```bash
export PROD_ENV_FILE=...      # 운영 env 파일
export DATA_SECRET_DIR=...    # 데이터 비밀 디렉터리
export BACKUP_ROOT=...        # 접근 제한된 백업 루트(데이터 볼륨과 다른 디스크 권장)
export PG_PROJECT=...         # 데이터 Compose 프로젝트 이름(docker compose ls로 확인)
compose_args=(--env-file "$PROD_ENV_FILE" -p "$PG_PROJECT" -f compose.data.yaml -f compose.data.production.yaml)
DC=(docker compose "${compose_args[@]}")
PGVOL=${PG_PROJECT}_postgres-data
I18=postgres:18.7@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328
I19=postgres:19.0@sha256:4ea94de574c17f0372722806c949757050fbb1cd7648410fe45d6bba275cc00e
pg() { "${DC[@]}" exec -T --user postgres postgres psql -X -v ON_ERROR_STOP=1 -U postgres "$@"; }
dbs=(auth_db user_db reward_db challenge_db badge_db notification_db)
```

## 1. 사전 점검 (무중단)

1. 실행 중인 PostgreSQL 이미지가 위 18.7 digest인지 확인하고, `docker volume inspect "$PGVOL"`로 볼륨 이름을 확인한다.
2. **provision DB 범위 확인.** 기존 백업·복구 도구는 초기 DB 6개만 다룬다.
   `scripts/postgres-provision.sh`로 만든 DB(`config/postgres/provision-databases.txt`)가 있으면
   각 DB를 같은 방식으로 덤프하고, 19에서 `postgres-provision.sh`를 실행한 다음 복원한다.
   ```sql
   SELECT datname, pg_size_pretty(pg_database_size(datname)) FROM pg_database
    WHERE datname NOT IN ('postgres', 'template0', 'template1') ORDER BY 1;
   ```
3. 확장·로케일·체크섬·역할을 기록한다. 예상값은 `plpgsql`(필요 시 `user_db`의 `pg_trgm`), libc `en_US.utf8`,
   체크섬 on, UTF8이며, LOGIN 역할은 `*_service`뿐이다. 초기화 스크립트가 만들지 않는 역할이나 전역 객체가
   있으면 전환 전에 처리 방법을 정한다.
   ```sql
   SELECT extname, extversion FROM pg_extension;   -- DB마다
   SELECT datname, datlocprovider, datcollate, datcollversion, pg_database_collation_actual_version(oid) FROM pg_database;
   SHOW data_checksums;
   SELECT rolname, rolcanlogin, rolsuper FROM pg_roles WHERE rolname !~ '^pg_' ORDER BY 1;
   ```
4. **디스크는 약 2배가 필요하다.** 보존한 18 클러스터와 19 복원본이 같은 볼륨에 함께 있으므로
   볼륨 여유가 현재 PostgreSQL 데이터 크기의 1.2배 이상이어야 한다. 백업 위치에는 덤프(DB 크기의 약 40%)를
   두 벌 둘 수 있어야 한다.
5. `docker pull "$I19"`로 이미지를 미리 받는다.
6. **리허설(병합 전 필수).** 최신 운영 백업을 별도 프로젝트의 19에 복원하고 소요 시간과 검증 결과를 기록한다.
   19 이미지 한 줄만 바꾼 오버라이드 파일을 저장소 밖에 두고(`PG19_OVERRIDE`),
   README의 "PostgreSQL 백업과 복구" 절차를 그대로 따른다. 리허설 프로젝트는 끝난 뒤 이름을 확인하고 내린다.
7. 전환 창 동안 애플리케이션 배포, 특히 Flyway 새 마이그레이션은 동결한다(7-2의 무손실 역이관 조건).

## 2. 쓰기 중지

1. web-bff, 배치·릴레이, 각 서비스(진입점부터 notification → reward → challenge → user → auth 순)와
   DB에 쓰는 Kafka 소비자를 모두 정지한다.
2. DB 쪽에서도 서비스 역할의 로그인을 막고 남은 세션을 종료한다.
   ```sql
   DO $$DECLARE r text; BEGIN
     FOR r IN SELECT rolname FROM pg_roles WHERE rolname LIKE '%\_service' LOOP
       EXECUTE format('ALTER ROLE %I NOLOGIN', r);
     END LOOP; END$$;
   SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename LIKE '%\_service';
   SELECT usename, datname, state FROM pg_stat_activity
    WHERE backend_type = 'client backend' AND pid <> pg_backend_pid();   -- 0행
   SELECT gid FROM pg_prepared_xacts;                                     -- 0행
   ```
   `NOLOGIN`은 전역 역할 속성이라 DB 덤프에 포함되지 않는다. 19에서는 초기화 스크립트가 LOGIN 역할을 새로 만든다.
   **18로 돌아갈 때는 반드시 LOGIN을 복구한다(7-1).**
3. 쓰기 중지 시각 `T_freeze`를 기록한다.

## 3. 최종 백업

```bash
BK="$BACKUP_ROOT/pg18-final-$(date -u +%Y%m%dT%H%MZ)"
scripts/postgres-backup.sh "$BK" "${compose_args[@]}"
for db in "${dbs[@]}"; do
  "${DC[@]}" exec -T --user postgres postgres pg_dump -U postgres --schema-only -Fc -d "$db" >"$BK/$db.schema.dump"
  pg -d "$db" -qAt -f - <verify-fingerprint.sql >"$BK/$db.fp18.txt"
done
(cd "$BK" && sha256sum -- *.schema.dump *.fp18.txt >SHA256SUMS.extra)
```

`SHA256SUMS`가 없으면 백업이 끝나지 않은 것이다. 스키마 덤프는 7-2 역이관에 사용한다.

## 4. 18 클러스터 보존과 19 기동

```bash
"${DC[@]}" stop postgres
docker run --rm --network none -v "$PGVOL:/var/lib/postgresql" --entrypoint bash "$I19" -ec '
  test -s /var/lib/postgresql/18/docker/PG_VERSION
  test ! -e /var/lib/postgresql/19
  mv /var/lib/postgresql/18/docker /var/lib/postgresql/18/docker.preserved'
git checkout <이 변경이 병합된 리비전>
"${DC[@]}" config --format json | jq -er '.services.postgres.image'   # $I19 인지 확인
"${DC[@]}" up -d --no-deps --wait --wait-timeout 180 postgres
```

보존 이름은 `*/docker` 패턴과 겹치지 않아야 한다. 엔트리포인트는 `/var/lib/postgresql/*/docker`를 이전 데이터로 간주한다.
19는 빈 클러스터에서 초기화 스크립트로 역할 6개, 빈 DB 6개와 설치 표식을 만든다.

## 5. 복원·analyze·검증

```bash
scripts/postgres-restore.sh "$BK" "${compose_args[@]}"
"${DC[@]}" exec -T --user postgres postgres vacuumdb -U postgres --all --analyze-only --jobs 4
for db in "${dbs[@]}"; do
  pg -d "$db" -qAt -f - <verify-fingerprint.sql | diff - "$BK/$db.fp18.txt"
done
```

`verify-fingerprint.sql`은 다음과 같다.

```sql
SELECT format('SELECT %L, count(*), coalesce(sum(hashtextextended(t::text, 0)), 0) FROM %I.%I t',
              c.relname, n.nspname, c.relname)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relkind = 'r' AND n.nspname = 'public' ORDER BY 1 \gexec
SELECT 'seq', sequencename, last_value FROM pg_sequences WHERE schemaname = 'public' ORDER BY 2;
SELECT 'own', relname, relowner::regrole, (SELECT array_agg(a::text ORDER BY a::text) FROM unnest(relacl) a)
  FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'S', 'i') ORDER BY 2;
SELECT 'ext', extname, extversion FROM pg_extension ORDER BY 2;
SELECT 'db', datname, datdba::regrole, (SELECT array_agg(a::text ORDER BY a::text) FROM unnest(datacl) a)
  FROM pg_database WHERE datname = current_database();
SELECT 'nsp', nspname, nspowner::regrole, (SELECT array_agg(a::text ORDER BY a::text) FROM unnest(nspacl) a)
  FROM pg_namespace WHERE nspname = 'public';
```

추가 확인 항목:

- `SHOW server_version`이 19.0인지 확인한다. 모든 `*_service`의 `rolcanlogin`이 `t`인지 확인한다.
- `datcollversion`과 `pg_database_collation_actual_version(oid)`가 같은지 확인한다.
- 서비스별 SCRAM 로그인과 다른 DB 접속 거부, `postgres` 슈퍼유저의 TCP 접속 거부를 확인한다.
  방법은 `scripts/data-smoke.sh`와 같고, 비밀번호는 표준 입력으로만 전달한다.

하나라도 다르면 애플리케이션을 기동하지 않고 7-1로 돌아간다.

## 6. 서비스 재기동

auth(OIDC 발급자) → user → challenge → reward → notification → web-bff·배치 순으로 기동하고 각각 헬스를 확인한다.
그다음 로그인·프로필·챌린지 목록·보상 요약·알림 목록 스모크를 실행한다. 19 쓰기 개시 시각 `T_open`을 기록한다.
관찰 기간(24–72시간)에는 오류율, Flyway validate, outbox 적체, 소비 지연을 본다.
관찰 기간이 끝나고 별도 승인을 받은 뒤 `18/docker.preserved`와 백업을 정리한다.
**`down --volumes`는 18 보존본과 19 데이터를 함께 삭제하므로 금지한다.**

## 7. 롤백

### 7-1. 19 쓰기 전(`T_open` 이전): 손실 없음

```bash
"${DC[@]}" stop postgres
git checkout <전환 전 리비전>
docker run --rm --network none -v "$PGVOL:/var/lib/postgresql" --entrypoint bash "$I18" -ec '
  mv /var/lib/postgresql/19/docker /var/lib/postgresql/19/docker.failed
  mv /var/lib/postgresql/18/docker.preserved /var/lib/postgresql/18/docker'
"${DC[@]}" up -d --no-deps --wait postgres
pg -d postgres -c "DO \$\$DECLARE r text; BEGIN FOR r IN SELECT rolname FROM pg_roles WHERE rolname LIKE '%\_service' LOOP EXECUTE format('ALTER ROLE %I LOGIN', r); END LOOP; END\$\$;"
```

**서비스 계정 LOGIN 복구를 빠뜨리면 애플리케이션이 접속하지 못한다.** 지문이 `$BK/*.fp18.txt`와
같은지 확인한 뒤 6과 같은 순서로 기동한다.

### 7-2. 19 쓰기 후(`T_open` 이후)

먼저 19에서도 2와 같은 방법으로 쓰기를 멈추고 `T_stop`을 기록한다.

**무손실 역이관(권장).** 조건은 전환 후 스키마 변경이 없었을 것. 19의 데이터를 새 18 클러스터로 옮긴다.

```bash
BK19="$BACKUP_ROOT/pg19-after-writes-$(date -u +%Y%m%dT%H%MZ)"; mkdir -m 700 "$BK19"
scripts/postgres-backup.sh "$BK19/full" "${compose_args[@]}"   # 19 전체 보존
for db in "${dbs[@]}"; do
  "${DC[@]}" exec -T --user postgres postgres pg_dump -U postgres --data-only --disable-triggers -d "$db" >"$BK19/$db.data.sql"
  pg -d "$db" -qAt -f - <verify-fingerprint.sql >"$BK19/$db.fp19.txt"
done
"${DC[@]}" stop postgres
git checkout <전환 전 리비전>
docker run --rm --network none -v "$PGVOL:/var/lib/postgresql" --entrypoint bash "$I18" -ec '
  mv /var/lib/postgresql/19/docker /var/lib/postgresql/19/docker.after-writes'
"${DC[@]}" up -d --no-deps --wait postgres     # 18 새 클러스터 초기화(LOGIN 역할, 빈 DB)
for db in "${dbs[@]}"; do
  "${DC[@]}" exec -T --user postgres postgres pg_restore -U postgres --exit-on-error --single-transaction -d "$db" <"$BK/$db.schema.dump"
  { echo 'BEGIN;'; cat "$BK19/$db.data.sql"; echo 'COMMIT;'; } | pg -q -d "$db" >/dev/null
  pg -d "$db" -qAt -f - <verify-fingerprint.sql | diff - "$BK19/$db.fp19.txt"
done
```

격리 환경에서 19의 삽입·수정·삭제가 새 18에 그대로 옮겨지고 SCRAM 로그인이 유지되는 것을 확인했다(소형 데이터).
`18/docker.preserved`는 그대로 둔다.

**단순 복귀(18 보존본 또는 18 최종 덤프 사용).** 역이관이 불가능하고 손실을 명시적으로 승인한 경우에만 한다.

- 손실 범위: 19에서 `T_open`부터 `T_stop`까지 커밋된 모든 삽입·수정·삭제. 가입, 세션·OP 로그인, 프로필,
  보상 원장, 챌린지 완료, 배지·칭호 지급, 알림·이메일 요청, outbox/inbox 기록이 모두 해당한다.
- Kafka 소비 오프셋은 PostgreSQL 밖에 있다. 따라서 다음 불일치도 생긴다.
  - 19에서 소비하고 오프셋을 커밋한 이벤트는 다시 전달되지 않는다.
  - 19에서 발행된 이벤트를 이미 반영한 다른 서비스와 데이터가 어긋난다.
  - identity·시퀀스 값이 18에서 다시 발급된다.
- 소비 그룹 오프셋 재설정 범위와 원장 재대사 계획 없이 단순 복귀하지 않는다.

19 자체의 결함이 아니라면 19에서 수정하는 전진 복구가 손실 위험이 가장 낮다.

## 예상 중단 시간

데이터가 수십 MB 규모라면 15–20분이고, 대부분 정지·기동·검증 시간이다.
격리 환경 기준으로 데이터 1 GB마다 덤프·복원·검증에 약 40초가 더 든다.
운영 아키텍처의 값은 리허설 측정으로 대체한다.

관련 문서: [백업과 복구](../README.md#postgresql-백업과-복구), [18.7 → 19.0 사전 검증](postgres-upgrade-test.md)

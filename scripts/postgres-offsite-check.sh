#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
work=$(mktemp -d)
export LAUNCH_SECRET_DIR="$work"
project="offsite-${GITHUB_RUN_ID}-$$"
compose=(-p "$project" -f docs/recovery.yaml)
server=
cleanup() {
  if [[ -n $server ]]; then kill "$server" || true; fi
  for suffix in '' -plain -restore -mismatch; do
    timeout 30 docker compose -p "$project$suffix" -f docs/recovery.yaml down -v || true
  done
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' TERM INT
# Disposable hosted runner only. The restore CLI must see an empty swap list.
if [[ $(wc -l </proc/swaps) -gt 1 ]]; then sudo -n swapoff -a; fi
systemd-analyze verify docs/systemd/postgres-offsite*
echo 'PASS systemd-verify'
openssl rand -hex 32 >"$work/postgres.password"
chmod 444 "$work/postgres.password"
dc() { docker compose "${compose[@]}" "$@"; }
query() { dc exec -T --user postgres postgres psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d "$1" -c "$2"; }
dc up -d --wait &
db_pid=$!
(
  python3 -m venv "$work/moto"
  "$work/moto/bin/pip" install -q 'moto[server]==5.1.11'
) &
moto_pid=$!
python3 -m venv "$work/venv"
export PATH="$work/venv/bin:$work:$PATH"
pip install -q --require-hashes -r scripts/postgres-offsite-requirements.txt
archive=age-v1.2.1-linux-amd64.tar.gz
curl -fsSL --retry 3 "https://github.com/FiloSottile/age/releases/download/v1.2.1/$archive" -o "$work/$archive"
(cd "$work" && sha256sum -c "$OLDPWD/scripts/age.sha256" && tar -xzf "$archive" --strip-components=1 age/age age/age-keygen)
wait "$db_pid"
wait "$moto_pid"
age-keygen -o "$work/id" 2>/dev/null
age-keygen -y "$work/id" >"$work/pub"
age-keygen -o "$work/wrong" 2>/dev/null
"$work/moto/bin/moto_server" -H 127.0.0.1 -p 5017 >/dev/null 2>&1 &
server=$!
curl -fsS --retry 10 --retry-connrefused http://127.0.0.1:5017/ >/dev/null
cat >"$work/store.py" <<'PY'
import boto3, json, secrets, sys
from pathlib import Path
root = Path(__file__).parent
config = root / 'config'
if not config.exists():
    config.write_text(json.dumps(dict(endpoint='http://127.0.0.1:5017',
        bucket=secrets.token_hex(12), access=secrets.token_hex(), secret=secrets.token_hex())))
cfg = json.loads(config.read_text())
s = boto3.client('s3', endpoint_url=cfg['endpoint'], region_name='us-east-1',
                 aws_access_key_id=cfg['access'], aws_secret_access_key=cfg['secret'])
if sys.argv[1] == 'init':
    s.create_bucket(Bucket=cfg['bucket'])
    (root / 'missing').write_text(json.dumps(dict(cfg, bucket=secrets.token_hex(12))))
else:
    obj = dict(Bucket=cfg['bucket'], Key=json.loads((root / 'last').read_text())['key'])
    data = s.get_object(**obj)['Body'].read()
    assert data.startswith(b'age-encryption.org/v1')
    if sys.argv[1] == "inspect":
        import subprocess, io, zipfile
        plain = subprocess.check_output(["age","-d","-i",root / "id"], input=data)
        assert b"PASSWORD" not in zipfile.ZipFile(io.BytesIO(plain)).read("roles.sql").upper()
        sys.exit(0)
    s.put_object(**obj, Body=data[:-1]+bytes([data[-1]^1]))
PY
python "$work/store.py" init
offsite() {
  python scripts/postgres-offsite.py "$1" "$work/$2" "$work/$3" "$work/last" "${compose[@]}"
}
reject() {
  local name=$1 expected=$2 action=$3 config=$4 key=$5 rc=0
  local receipt="$work/last-$name" log="$work/error-$name"
  cp "$work/original" "$receipt"
  python scripts/postgres-offsite-faults.py "$name" "$action" "$work/$config" "$work/$key" \
    "$receipt" "${compose[@]}" >"$log" 2>&1 || rc=$?
  if [[ $name == term ]]; then
    [[ $rc == 143 ]]
  else
    [[ $rc == 1 ]]
    grep -Fx "PostgreSQL offsite failed at $expected" "$log"
  fi
  case $name in
    empty-recipient|invalid-recipient|wrong-key) grep -Fx 'age exit=1' "$log" ;;
    missing-db) grep -Ex 'psql exit=[1-9][0-9]*' "$log" ;;
  esac
  cmp "$work/original" "$receipt"
  echo "PASS $name"
}
[[ $(query postgres "SELECT count(*) FROM pg_hba_file_rules WHERE type='local' AND auth_method='peer'") -gt 0 ]]
for app in auth user notification; do
  query postgres "CREATE ROLE ${app}_service LOGIN"
  if [[ $app == notification ]]; then
    echo sentinel >"$work/original"
    reject missing-db dump backup config pub
  fi
  query postgres "CREATE DATABASE ${app}_db"
  query "${app}_db" "CREATE TABLE sample(id int); INSERT INTO sample VALUES (17),(29); ALTER TABLE sample OWNER TO ${app}_service"
done
query postgres "DO \$\$ BEGIN EXECUTE format('ALTER ROLE auth_service PASSWORD %L',gen_random_uuid()::text); END \$\$"
[[ $(query postgres "SELECT rolpassword IS NOT NULL FROM pg_authid WHERE rolname='auth_service'") == t ]]
bash scripts/postgres-backup.sh --launch-3db "$work/plain" "${compose[@]}"
offsite backup config pub
mv "$work/last" "$work/original"
python scripts/postgres-offsite.py receipt "$work/config" latest "$work/last"
cmp "$work/original" "$work/last"
day=$(python -c 'import json,sys;print(json.load(open(sys.argv[1]))["key"][:8])' "$work/last")
python scripts/postgres-offsite.py receipt "$work/config" "$day" "$work/dated"
cmp "$work/last" "$work/dated"
echo 'PASS lost-pc-receipt'
python "$work/store.py" inspect
echo 'PASS no-password'
: >"$work/empty"
echo invalid >"$work/invalid"
pids=()
plain_restore() {
  compose=(-p "$project-plain" -f docs/recovery.yaml)
  dc up -d --wait
  for app in auth user notification; do
    query postgres "CREATE ROLE ${app}_service LOGIN"
    query postgres "CREATE DATABASE ${app}_db"
  done
  bash scripts/postgres-restore.sh --launch-3db "$work/plain" "${compose[@]}"
  for app in auth user notification; do
    [[ $(query "${app}_db" "SELECT sum(id) FROM sample") == 46 ]]
  done
  echo 'PASS plain-restore'
}
encrypted_restore() {
  compose=(-p "$project-restore" -f docs/recovery.yaml)
  dc up -d --wait
  reject wrong-key decrypt restore config wrong
  offsite restore config id
  for app in auth user notification; do
    [[ $(query "${app}_db" "SET ROLE ${app}_service; SELECT sum(id) FROM sample") == 46 ]]
  done
  # shellcheck disable=SC2016 # Expand PGDATA inside PostgreSQL.
  dc exec -T --user postgres postgres sh -ec 'touch "$PGDATA/.launch-initialized"'
  echo 'PASS encrypted-restore'
}
mismatch() {
  compose=(-p "$project-mismatch" -f docs/recovery.yaml)
  dc up -d --wait
  reject row-count 'row counts auth_db' restore config id
}
plain_restore & pids+=("$!")
encrypted_restore & pids+=("$!")
mismatch & pids+=("$!")
(
  reject existing-db 'target preflight' restore config id
  [[ $(query auth_db 'SELECT sum(id) FROM sample') == 46 ]]
  reject swap 'swap check' restore config id
  reject mid-dump dump backup config pub
  grep -Fx 'pg_dump exit=42' "$work/error-mid-dump"
  reject bad-dump dump backup config pub
  grep -E '^pg_restore exit=[1-9]' "$work/error-bad-dump"
  reject term dump backup config pub
) & pids+=("$!")
(
  reject empty-recipient dump backup config empty
  reject invalid-recipient dump backup config invalid
  reject upload upload backup missing pub
) & pids+=("$!")
(
  reject readback readback backup config pub
  reject receipt-upload 'receipt upload' backup config pub
  reject receipt-readback 'receipt readback' backup config pub
) & pids+=("$!")
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
(( failed == 0 ))
python "$work/store.py" corrupt
reject corrupt download restore config id
echo 'Offsite round trip and rejection checks passed.'

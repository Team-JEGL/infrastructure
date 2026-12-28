#!/usr/bin/env bash
set -euo pipefail
umask 077
work=$(mktemp -d)
compose=(-p "offsite-${GITHUB_RUN_ID}-$$" -f "$work/test.yaml")
server=
cleanup() {
  if [[ -n $server ]]; then kill "$server" || true; fi
  timeout 45 docker compose "${compose[@]}" down -v
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' TERM INT
cat >"$work/test.yaml" <<'YAML'
services:
  postgres:
    image: postgres:19.0@sha256:4ea94de574c17f0372722806c949757050fbb1cd7648410fe45d6bba275cc00e
    network_mode: none
    environment:
      POSTGRES_HOST_AUTH_METHOD: trust
    healthcheck:
      test: ["CMD", "pg_isready", "-h", "127.0.0.1", "-U", "postgres"]
      interval: 2s
      retries: 30
YAML
python3 -m venv "$work/venv"
export PATH="$work/venv/bin:$work:$PATH"
pip install -q 'moto[server]==5.1.11' 'boto3==1.38.46'
GOBIN="$work" go install filippo.io/age/cmd/...@v1.2.1
age-keygen -o "$work/id" 2>/dev/null
age-keygen -y "$work/id" >"$work/pub"
age-keygen -o "$work/wrong" 2>/dev/null
moto_server -H 127.0.0.1 -p 5017 >/dev/null 2>&1 &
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
    s.put_object(**obj, Body=data[:-1]+bytes([data[-1]^1]))
PY
python "$work/store.py" init
dc() { docker compose "${compose[@]}" "$@"; }
query() { dc exec -T --user postgres postgres psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d "$1" -c "$2"; }
offsite() { python scripts/postgres-offsite.py "$1" "$work/$2" "$work/$3" "$work/last" "${compose[@]}"; }
reject() {
  local expected=$1
  shift
  if offsite "$@" >"$work/error" 2>&1; then exit 1; fi
  grep -Fx "PostgreSQL offsite failed at $expected" "$work/error"
}
dc up -d --wait
for app in auth user notification; do
  query postgres "CREATE ROLE ${app}_service LOGIN"
  query postgres "CREATE DATABASE ${app}_db"
  query "${app}_db" "CREATE TABLE sample(id int); INSERT INTO sample VALUES (17),(29); ALTER TABLE sample OWNER TO ${app}_service"
done
bash scripts/postgres-backup.sh --launch-3db "$work/plain" "${compose[@]}"
offsite backup config pub
cp "$work/last" "$work/original"
reject upload backup missing pub
cmp "$work/original" "$work/last"
reject 'target preflight' restore config id
[[ $(query auth_db 'SELECT sum(id) FROM sample') == 46 ]]
dc down -v
dc up -d --wait
for app in auth user notification; do
  query postgres "CREATE ROLE ${app}_service LOGIN"
  query postgres "CREATE DATABASE ${app}_db"
done
bash scripts/postgres-restore.sh --launch-3db "$work/plain" "${compose[@]}"
for app in auth user notification; do
  [[ $(query "${app}_db" "SELECT sum(id) FROM sample") == 46 ]]
done
dc down -v
dc up -d --wait
reject decrypt restore config wrong
offsite restore config id
for app in auth user notification; do
  [[ $(query "${app}_db" "SET ROLE ${app}_service; SELECT sum(id) FROM sample") == 46 ]]
done
python "$work/store.py" corrupt
reject download restore config id
echo 'Offsite round trip and rejection checks passed.'

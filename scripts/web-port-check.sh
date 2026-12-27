#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Render only. A stale .env must not put the UI on the public tunnel.
KAFKA_UI_PORT=8080 KAFKA_HOST_PORT=9092 timeout 15 docker compose --env-file .env.example \
  -f compose.yaml -f compose.local.yaml config --format json |
  jq -e '(.services["kafka-ui"].ports | length == 1 and
    .[0].host_ip == "127.0.0.1" and .[0].published == "19080" and .[0].target == 8080)
    and all(.services[].ports[]?; .published != "8080")' >/dev/null
# All current development port declarations use loopback short syntax.
python3 - <<'PY'
from pathlib import Path
import re
for path in Path(".").glob("compose*.yaml"):
    ports = False
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if len(line) - len(line.lstrip()) <= 4:
            ports = line.startswith("    ports:")
        if not ports or line.strip() in ("ports:", "ports: !reset []"):
            continue
        match = re.fullmatch(r'\s*(?:- |ports: \[)"127\.0\.0\.1:(\d+|\$\{\w+:(?:-\d+|\?[^}]+)\}):\d+"\]?', line)
        if not match or re.search(r'(?:^|-)0*8080\}?$', match[1]):
            raise SystemExit(f"{path}: reserved or unreviewed host port: {line}")
print("web port defaults OK")
PY

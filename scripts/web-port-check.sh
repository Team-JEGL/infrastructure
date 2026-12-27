#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/resource-stack.sh
source scripts/resource-stack.sh
(mn56_ports "${MN56_PORT_OFFSET:-0}")
# Render only. A stale .env must not put the UI on the public tunnel.
KAFKA_UI_PORT=8080 KAFKA_HOST_PORT=9092 timeout 15 docker compose --env-file .env.example \
  -f compose.yaml -f compose.local.yaml config --format json |
  jq -e '(.services["kafka-ui"].ports | length == 1 and
    .[0].host_ip == "127.0.0.1" and .[0].published == "19080" and .[0].target == 8080)
    and all(.services[].ports[]?; .published != "8080" and .published != "29081")' >/dev/null
# Read YAML without instantiating custom Compose tags. Reject unfamiliar mappings.
python3 - <<'PY'
from pathlib import Path
import os
import re
import yaml

for path in Path(".").glob("compose*.yaml"):
    config = yaml.load(path.read_text(), Loader=yaml.BaseLoader)
    for service, spec in config.get("services", {}).items():
        for mapping in spec.get("ports", []):
            match = re.fullmatch(r"127\.0\.0\.1:(\d+|\$\{(\w+):(?:-(\d+)|\?[^}]+)\}):\d+", str(mapping))
            if not match:
                raise SystemExit(f"{path}: {service}: unreviewed host port syntax")
            raw, name, default = match.groups()
            for port in ([default, os.getenv(name)] if name else [raw]):
                if port and (not port.isdecimal() or not 1 <= int(port) <= 65535 or int(port) in (8080, 29081)):
                    raise SystemExit(f"{path}: {service}: reserved or invalid host port")
print("web port defaults OK")
PY

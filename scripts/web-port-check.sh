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
    and (if any(.services[]; .network_mode == "host") then error("rendered host network") else true end)
    and all(.services[].ports[]?; .published != "8080" and .published != "29081")' >/dev/null
# Read YAML without instantiating custom Compose tags. Reject unfamiliar mappings.
python3 - <<'PY'
from pathlib import Path
import os
import re
import yaml

class ComposeLoader(yaml.SafeLoader):
    pass

ComposeLoader.add_constructor("!reset", ComposeLoader.construct_sequence)

def scan_error(error):
    raise SystemExit(f"cannot inspect {error.filename}: {error.strerror}")

# Inspect every service, including inactive profiles and standalone overrides.
def compose_candidates():
    for root, dirs, files in os.walk(".", onerror=scan_error):
        dirs[:] = [name for name in dirs if name not in (".git", ".ai")]
        for name in files:
            yield Path(root, name)

checked = 0
for path in compose_candidates():
    if not re.fullmatch(r"(?:docker-)?compose.*[.]ya?ml", path.name, re.I) or not path.is_file():
        continue
    checked += 1
    config = yaml.load(path.read_text(), Loader=ComposeLoader)
    if "include" in config:
        raise SystemExit(f"{path}: include is unsupported")
    for service, spec in config.get("services", {}).items():
        if "extends" in spec:
            raise SystemExit(f"{path}: {service}: extends is unsupported")
        # The tunnel joins the nginx namespace. No other service may join one.
        tunnel = str(path) == "compose.launch.yaml" and service == "cloudflared"
        allowed = ("service:nginx",) if tunnel else ("none", "bridge")
        if "network_mode" in spec and spec["network_mode"] not in allowed:
            raise SystemExit(f"{path}: {service}: host or unreviewed network mode")
        for mapping in spec.get("ports", []):
            match = re.fullmatch(r"127\.0\.0\.1:(\d+|\$\{(\w+):(?:-(\d+)|\?[^}]+)\}):\d+", str(mapping))
            if not match:
                raise SystemExit(f"{path}: {service}: unreviewed host port syntax")
            raw, name, default = match.groups()
            for port in ([default, os.getenv(name)] if name else [raw]):
                if port and (not port.isdecimal() or not 1 <= int(port) <= 65535 or int(port) in (8080, 29081)):
                    raise SystemExit(f"{path}: {service}: reserved or invalid host port")
if not checked:
    raise SystemExit("no Compose files inspected")
print("web port defaults OK")
PY

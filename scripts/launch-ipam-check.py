"""Validate every static IPv4 address against the rendered Compose allocation pools."""
import ipaddress
import json
import sys

config = json.load(sys.stdin)
for service, definition in config["services"].items():
    for name, endpoint in (definition.get("networks") or {}).items():
        address = (endpoint or {}).get("ipv4_address")
        if not address:
            continue
        ip = ipaddress.ip_address(address)
        pools = config["networks"][name]["ipam"]["config"]
        matching = [pool for pool in pools if ip in ipaddress.ip_network(pool["subnet"])]
        if len(matching) != 1 or ip in ipaddress.ip_network(matching[0].get("ip_range", matching[0]["subnet"])):
            sys.exit(f"{service} fixed address overlaps dynamic pool or is outside {name}")

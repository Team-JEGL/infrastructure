"""Read-only trainer aggregates. Never emit response bodies, cursors or identifiers."""

import http.client
import json
import os
import resource
from datetime import UTC, datetime
from decimal import Decimal
from urllib.parse import urlencode

from fal_once import read_key

ENDPOINT = "fal-ai/flux-2-trainer"


def page(key, path, query):
    conn = http.client.HTTPSConnection("api.fal.ai", timeout=8)
    try:
        conn.request(
            "GET",
            "/v1/models/" + path + "?" + urlencode(query),
            headers={"Authorization": "Key " + key},
        )
        response = conn.getresponse()
        if response.status != 200:
            raise PermissionError(response.status)
        data = response.read(1048577)
        if len(data) > 1048576:
            raise ValueError
        return json.loads(data, parse_float=Decimal)
    finally:
        conn.close()


def total(key, end, billing):
    query = {
        "endpoint_id": ENDPOINT,
        "start": "2026-12-16T15:00:00Z",
        "end": end,
        "limit": 100,
    }
    seen = set()
    ids = set()
    cost = Decimal(0)
    while True:
        data = page(
            key, "billing-events" if billing else "requests/by-endpoint", query.copy()
        )
        rows = data["billing_events" if billing else "items"]
        if not isinstance(rows, list):
            raise TypeError
        for row in rows:
            if row["endpoint_id"] != ENDPOINT:
                raise ValueError
            if billing:
                amount = (
                    Decimal(row["cost_total"])
                    if "cost_total" in row
                    else Decimal(row["cost_estimate_nano_usd"]) / 1000000000
                )
                if not amount.is_finite():
                    raise ValueError
                cost += amount
            else:
                rid = row["request_id"]
                if not rid or rid in ids:
                    raise ValueError
                ids.add(rid)
        cursor = data["next_cursor"]
        if data["has_more"] is not bool(cursor):
            raise ValueError
        if cursor is None:
            return cost if billing else len(ids)
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            raise ValueError
        seen.add(cursor)
        query["cursor"] = cursor


def report():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.environ.pop("SSLKEYLOGFILE", None)
    key = read_key()
    end = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(end, flush=True)
    for billing in (False, True):
        try:
            value = total(key, end, billing)
        except PermissionError as error:
            value = (
                "unconfirmed (permission)"
                if error.args[0] in (401, 403)
                else "unconfirmed"
            )
        except Exception:  # noqa: BLE001 - only complete aggregates may leave this process
            value = "unconfirmed"
        print("USD" if billing else "requests", value, flush=True)

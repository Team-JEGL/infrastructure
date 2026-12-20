"""Operator-only, read-only checks. Never imported by the HTTP service."""

import http.client
import json
import logging
import os
import re
import sys
from urllib.parse import quote

from botocore.exceptions import ClientError

from providers import MODEL, R2


def status(headers):
    conn = http.client.HTTPSConnection("api.fal.ai", timeout=5)
    try:
        path = (
            "/v1/models/requests/by-endpoint?endpoint_id="
            + quote(MODEL, safe="")
            + "&limit=1"
        )
        conn.request("GET", path, headers=headers)
        return conn.getresponse().status
    finally:
        conn.close()


def fal_auth(key):
    if not key:
        return "not_configured"
    try:
        if status({}) not in (401, 403):
            return "unknown"
        code = status({"Authorization": "Key " + key})
        return {200: "authenticated", 401: "rejected", 403: "forbidden"}.get(
            code, "unknown"
        )
    except (OSError, http.client.HTTPException, ValueError):
        return "unknown"


def head(operation, **params):
    try:
        result = operation(**params)
        return result["ResponseMetadata"]["HTTPStatusCode"]
    except ClientError as error:
        return error.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
    except Exception:  # noqa: BLE001 - redact SDK errors
        return None


def check(env):
    key = env.get("IMAGE_LORA_R2_KEY")
    result = {
        "fal_auth": fal_auth(env.get("FAL_KEY")),
        "r2_bucket": "not_configured",
        "lora_object": "unknown" if key else "not_configured",
    }
    if not all(
        env.get(k)
        for k in (
            "R2_ACCOUNT_ID",
            "R2_ACCESS_KEY_ID",
            "R2_SECRET_ACCESS_KEY",
            "R2_BUCKET",
        )
    ):
        return result
    try:
        r2 = R2(env)
    except Exception:  # noqa: BLE001 - never print credentials
        result["r2_bucket"] = "unknown"
        return result
    code = head(r2.client.head_bucket, Bucket=r2.bucket)
    result["r2_bucket"] = {200: "reachable", 403: "forbidden", 404: "not_found"}.get(
        code, "unknown"
    )
    if key:
        if not re.fullmatch(r"[A-Za-z0-9_./-]{1,1024}", key) or set(key.split("/")) & {
            "",
            ".",
            "..",
        }:
            result["lora_object"] = "invalid_key"
        else:
            obj = head(r2.client.head_object, Bucket=r2.bucket, Key=key)
            result["lora_object"] = {200: "present", 403: "forbidden"}.get(
                obj, "unknown"
            )
            if obj == 404 and code == 200:
                result["lora_object"] = "not_found"
    return result


def main(args):
    if args != ["--read-only"]:
        return 2
    logging.disable(logging.CRITICAL)
    try:
        result = check(os.environ)
    except Exception:  # noqa: BLE001 - local operator output is allowlisted
        return 2
    print(json.dumps(result))
    return (
        0
        if result
        == {
            "fal_auth": "authenticated",
            "r2_bucket": "reachable",
            "lora_object": "present",
        }
        else 1
    )


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

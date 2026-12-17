"""Manual connectivity checks only. Never log request data."""
import http.client
import logging
import os
import re
import secrets
import sys
from urllib.parse import urlsplit


def get_status(host, path, headers):
    conn = http.client.HTTPSConnection(host, timeout=5)
    try:
        conn.request("GET", path, headers=headers)
        return conn.getresponse().status
    finally:
        conn.close()


def fal():
    host = "api.fal.ai"
    path = "/v1/models/requests/by-endpoint?endpoint_id=fal-ai%2Fflux%2Fdev&limit=1"
    key = os.environ["FAL_KEY"]
    if not key or get_status(host, path, {}) not in (401, 403):
        return False
    return get_status(host, path, {"Authorization": "Key " + key}) == 200


def r2():
    from botocore.auth import S3SigV4Auth, S3SigV4QueryAuth
    from botocore.awsrequest import AWSRequest
    from botocore.credentials import Credentials

    account = os.environ["R2_ACCOUNT_ID"]
    bucket = os.environ["R2_BUCKET"]
    if not re.fullmatch("[a-f0-9]{32}", account) or not re.fullmatch(
        "[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", bucket
    ):
        return False
    creds = Credentials(os.environ["R2_ACCESS_KEY_ID"], os.environ["R2_SECRET_ACCESS_KEY"])
    host = account + ".r2.cloudflarestorage.com"
    path = f"/{bucket}/ggyaal-illustrator/probes/{secrets.token_hex(24)}"
    payload = secrets.token_bytes(32)

    def request(method, mode="signed"):
        put = method == "PUT"
        req = AWSRequest(method=method, url="https://" + host + path,
                         data=payload if put else None,
                         headers={"If-None-Match": "*"} if put else {})
        if mode == "signed":
            S3SigV4Auth(creds, "s3", "auto").add_auth(req)
        elif mode == "query":
            S3SigV4QueryAuth(creds, "s3", "auto", expires=30).add_auth(req)
        query = urlsplit(req.url).query
        conn = http.client.HTTPSConnection(host, timeout=5)
        try:
            conn.request(method, path + ("?" + query if query else ""),
                         body=req.body, headers=dict(req.headers))
            resp = conn.getresponse()
            matches = method == "GET" and resp.status == 200 and resp.read(33) == payload
            return resp.status, matches
        finally:
            conn.close()

    if request("PUT")[0] != 200:
        return False
    try:
        read = request("GET")
        signed = request("GET", "query")
        denied = request("GET", "anonymous")[0] in (401, 403)
    finally:
        # Never delete an object whose current bytes cannot be confirmed.
        if request("GET") != (200, True) or request("DELETE")[0] != 204:
            raise RuntimeError
    return read == signed == (200, True) and denied


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        ok = {"fal": fal, "r2": r2}[sys.argv[1]]()
    except BaseException:
        ok = False
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)

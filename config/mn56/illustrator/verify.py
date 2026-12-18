"""Manual connectivity checks only. Never log request data."""
import fcntl
import hashlib
import json
from pathlib import Path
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


def sync_directory(directory):
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def r2(recover=False):
    from botocore.credentials import Credentials

    account = os.environ["R2_ACCOUNT_ID"]
    bucket = os.environ["R2_BUCKET"]
    if not re.fullmatch("[a-f0-9]{32}", account) or not re.fullmatch(
        "[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", bucket
    ):
        return False
    if not all(os.environ[k].strip() for k in ("R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY")):
        return False
    creds = Credentials(os.environ["R2_ACCESS_KEY_ID"], os.environ["R2_SECRET_ACCESS_KEY"])
    host = account + ".r2.cloudflarestorage.com"
    # The R2 units share a private, persistent working directory.
    lock = os.open(".", os.O_DIRECTORY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return probe(recover, account, bucket, creds, host)
    finally:
        os.close(lock)


def probe(recover, account, bucket, creds, host):
    from botocore.auth import S3SigV4Auth, S3SigV4QueryAuth
    from botocore.awsrequest import AWSRequest

    record = Path("pending.json")
    scope = hashlib.sha256(f"{account}/{bucket}".encode()).hexdigest()
    if recover:
        if record.is_symlink() or not record.is_file():
            return False
        saved = json.loads(record.read_bytes())
        token, digest = saved["id"], saved["sha256"]
        if (saved["scope"] != scope or not re.fullmatch("[0-9a-f]{48}", token)
                or not re.fullmatch("[0-9a-f]{64}", digest)):
            return False
    else:
        token = secrets.token_hex(24)
        payload = secrets.token_bytes(32)
        digest = hashlib.sha256(payload).hexdigest()
        with record.open("x") as out:
            json.dump(dict(scope=scope, id=token, sha256=digest), out)
            out.flush()
            os.fsync(out.fileno())
        sync_directory(record.parent)
    path = f"/{bucket}/ggyaal-illustrator/probes/{token}"

    def clear():
        record.unlink()
        sync_directory(record.parent)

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
            matches = False
            if method == "GET" and resp.status == 200:
                data = resp.read(33)
                matches = len(data) == 32 and hashlib.sha256(data).hexdigest() == digest
            return resp.status, matches
        finally:
            conn.close()

    def cleanup():
        if request("GET") != (200, True) or request("DELETE")[0] != 204:
            raise RuntimeError
        clear()

    if recover:
        cleanup()
        return True
    status = request("PUT")[0]
    if status == 412:
        clear()
        return False
    if status != 200:
        return False
    try:
        read = request("GET")
        signed = request("GET", "query")
        denied = request("GET", "anonymous")[0] in (401, 403)
    finally:
        # Never delete an object whose current bytes cannot be confirmed.
        cleanup()
    return read == signed == (200, True) and denied


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        ok = {"fal": fal, "r2": r2, "recover": lambda: r2(True)}[sys.argv[1]]()
    except BaseException:
        ok = False
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)

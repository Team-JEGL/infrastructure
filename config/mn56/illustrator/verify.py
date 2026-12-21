"""Manual connectivity checks only. Never log request data."""
import xml.etree.ElementTree as ET
import socket
import struct
import hashlib
import json
import http.client
import logging
import os
import re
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
    nonce = os.environ["GGILL_SESSION"]
    if not re.fullmatch("[0-9a-f]{64}", nonce):
        return False
    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as gate:
        gate.settimeout(10)
        gate.connect("\0ggill-" + nonce)
        peer = struct.unpack("3i", gate.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if peer[1] != 0:
            return False
        scope = hashlib.sha256(f"{account}/{bucket}".encode()).hexdigest()
        mode = "recover" if recover else "r2"
        gate.sendall(f"{mode} {scope}".encode())
        ticket = json.loads(gate.recv(1024))
        return probe(gate, ticket, recover, bucket, creds, host)


def anonymous_denied(response):
    if response.status != 400:
        return response.status in (401, 403)
    body = response.read(4097)
    if len(body) > 4096 or b"\x00" in body or b"<!" in body:
        return False
    try:
        error = ET.fromstring(body.decode("utf-8"))
    except (ET.ParseError, ValueError):
        return False
    return (error.tag == "Error" and not any(len(child) for child in error)
            and all(len(error.findall(tag)) <= 1 for tag in ("Code", "ArgumentName", "Message"))
            and error.findtext("Code") == "InvalidArgument"
            and error.findtext("ArgumentName", error.findtext("Message")) == "Authorization")


def probe(gate, ticket, recover, bucket, creds, host):
    from botocore.auth import S3SigV4Auth, S3SigV4QueryAuth
    from botocore.awsrequest import AWSRequest

    token, digest = ticket["id"], ticket["sha256"]
    if not re.fullmatch("[0-9a-f]{48}", token) or not re.fullmatch("[0-9a-f]{64}", digest):
        return False
    if not recover:
        payload = bytes.fromhex(ticket["payload"])
        if len(payload) != 32 or hashlib.sha256(payload).hexdigest() != digest:
            return False
    path = f"/{bucket}/ggyaal-illustrator/probes/{token}"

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
            # A fresh response from the live administrator is required for every send.
            step = f"{method} {mode}".encode()
            gate.sendall(step)
            if gate.recv(64) != b"allow " + step:
                raise RuntimeError
            conn.request(method, path + ("?" + query if query else ""),
                         body=req.body, headers=dict(req.headers))
            resp = conn.getresponse()
            if mode == "anonymous":
                return resp.status, anonymous_denied(resp)
            matches = False
            if method == "GET" and resp.status == 200:
                data = resp.read(33)
                matches = len(data) == 32 and hashlib.sha256(data).hexdigest() == digest
            return resp.status, matches
        finally:
            conn.close()

    if recover:
        return request("GET") == (200, True)
    if request("PUT")[0] != 200:
        return False
    return (request("GET") == (200, True)
            and request("GET", "query") == (200, True)
            and request("GET", "anonymous")[1])


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        ok = {"fal": fal, "r2": r2, "recover": lambda: r2(True)}[sys.argv[1]]()
    except BaseException:
        ok = False
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)

"""Single-host consumption and a socket-free HTTP test harness."""

import hashlib
import http.client
import io
import sqlite3
from contextlib import closing


def consume(path, digest, nonce):
    # Never create or initialize a missing ledger during a request.
    with closing(sqlite3.connect(path.as_uri() + "?mode=rw", uri=True,
                                 timeout=1, isolation_level=None)) as db:
        db.execute("PRAGMA synchronous=EXTRA")
        db.execute("BEGIN IMMEDIATE")
        changed = db.execute(
            "UPDATE probe SET consumed=? WHERE id=1 AND target=? AND consumed IS NULL",
            (hashlib.sha256(nonce.encode("ascii")).hexdigest(), digest),
        ).rowcount
        if changed != 1:
            return False
        db.commit()
        return True


class MockWire:
    def __init__(self, status=200):
        self.status = status
        self.requests = []

    def sendall(self, data):
        self.requests.append(bytes(data))
        if self.status is None:
            raise TimeoutError

    def makefile(self, *args):
        return io.BytesIO(
            f"HTTP/1.1 {self.status} Mock\r\nLocation: https://invalid.example/\r\n"
            "Retry-After: 0\r\nContent-Length: 0\r\n\r\n".encode("ascii")
        )

    def close(self):
        pass


class _OfflineConnection(http.client.HTTPConnection):
    auto_open = 0

    def connect(self):
        raise RuntimeError


def mock_head(wire, account, bucket):
    if not isinstance(wire, MockWire):
        raise TypeError
    with closing(_OfflineConnection(account + ".r2.cloudflarestorage.com")) as conn:
        conn.sock = wire
        conn.request("HEAD", "/" + bucket)
        with conn.getresponse() as response:
            return response.status

"""In-process approval contract only. No HTTP route, key loader or live transport."""

import hashlib
import re
import secrets
import threading
import time
from dataclasses import dataclass

from offline import consume, mock_head


@dataclass(frozen=True, slots=True, repr=False)
class Snapshot:
    account: str
    bucket: str
    access: str
    secret: str

    def fingerprint(self):
        if not (re.fullmatch("[a-f0-9]{32}", self.account)
                and re.fullmatch("[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", self.bucket)
                and self.access and self.secret):
            raise ValueError
        return hashlib.sha256(f"{self.account}/{self.bucket}".encode()).hexdigest()


@dataclass(frozen=True, slots=True)
class Challenge:
    action: str
    nonce: str
    transaction: str
    fingerprint: str
    expires_at: int


@dataclass(frozen=True, slots=True, repr=False)
class Verified:
    admin: str
    challenge: Challenge


class Gate:
    """One transaction per instance. Dependencies belong to the trusted host."""

    def __init__(self, expected, verify, read, ledger, wire, clock=time.monotonic, wall=time.time):
        if not re.fullmatch("[0-9a-f]{64}", expected):
            raise ValueError
        self._expected = expected
        self._verify = verify
        self._read = read
        self._ledger = ledger
        self._wire = wire
        self._wall = wall
        self._admin = None
        self._clock = clock
        self._lock = threading.Lock()
        self._snapshot = None
        self._deadline = clock() + 60
        self._pending = Challenge("MN56/R2/read-credentials", secrets.token_hex(32),
                                  secrets.token_hex(32), expected, int(wall()) + 60)

    def _expired(self, pending):
        return self._clock() >= self._deadline or self._wall() >= pending.expires_at

    def challenge(self):
        with self._lock:
            if self._pending and self._expired(self._pending):
                self._pending = self._snapshot = None
            return self._pending

    def approve(self, proof):
        if not self._lock.acquire(blocking=False):
            return "denied"
        try:
            pending, snapshot = self._pending, self._snapshot
            self._pending = self._snapshot = None
            if pending is None or self._expired(pending):
                return "denied"
            verified = self._verify(pending, proof)
            if (type(verified) is not Verified or verified.challenge != pending
                    or type(verified.admin) is not str or not verified.admin.strip()
                    or self._expired(pending)):
                return "denied"
            if snapshot is None:
                target = self._read()
                digest = target.fingerprint()
                if digest != self._expected or self._expired(pending):
                    return "denied"
                self._pending = Challenge("MN56/R2/HeadBucket-once/free-confirmed",
                                          secrets.token_hex(32), pending.transaction,
                                          digest, pending.expires_at)
                self._admin = verified.admin
                self._snapshot = target
                return "confirm_target"
            if (verified.admin != self._admin or snapshot.fingerprint() != pending.fingerprint
                    or not consume(self._ledger, pending.fingerprint, pending.nonce)
                    or self._expired(pending)):
                return "denied"
            code = mock_head(self._wire, snapshot.account, snapshot.bucket)
            return {200: "reachable", 403: "forbidden", 404: "not_found"}.get(code, "unknown")
        except Exception:
            return "unknown"
        finally:
            self._lock.release()

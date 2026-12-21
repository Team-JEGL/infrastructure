"""Offline adapter. Only the trusted host constructs a transaction."""
import hashlib
import json
import secrets
import threading
import time

import webauthn
from webauthn.helpers.structs import (
    CredentialDeviceType, PublicKeyCredentialDescriptor, UserVerificationRequirement,
)

from gate import Gate, Verified

RP = "mn56-r2.test"
ORIGIN = "https://" + RP
ADMIN = "mn56-r2-admin"
READ = "MN56/R2/read-credentials"
HEAD = "MN56/R2/HeadBucket-once/free-confirmed"


def _require(condition):
    if not condition:
        raise ValueError


def _credential(raw):
    _require(type(raw) is bytes and 0 < len(raw) <= 16384)
    credential = json.loads(raw)
    response = credential["response"]
    client = json.loads(webauthn.base64url_to_bytes(response["clientDataJSON"]))
    _require(client.get("crossOrigin") is False and "topOrigin" not in client)
    handle = response.get("userHandle")
    if handle is not None:
        _require(webauthn.base64url_to_bytes(handle) == ADMIN.encode())
    return credential


def _verified(result):
    _require(result.user_verified is True
             and result.credential_device_type is CredentialDeviceType.SINGLE_DEVICE
             and result.credential_backed_up is False)


def registration_challenge(nonce):
    _require(type(nonce) is bytes and len(nonce) == 32)
    return json.dumps([ORIGIN, ADMIN, "MN56", "R2/register", nonce.hex()],
                      separators=(",", ":")).encode()


class Transaction:
    """One Gate, one pinned administrator. No registration or transport endpoint."""

    def __init__(self, expected, registration_nonce, registration_raw, trusted_digest,
                 read, ledger, wire):
        self._trusted_digest = trusted_digest
        self._digest = hashlib.sha256(registration_raw).digest()
        self._check_pin()
        record = webauthn.verify_registration_response(
            credential=_credential(registration_raw),
            expected_challenge=registration_challenge(registration_nonce),
            expected_rp_id=RP, expected_origin=ORIGIN, require_user_verification=True)
        _verified(record)
        self._record = record
        self._count = record.sign_count
        self._expected = expected
        self._issued = int(time.time())
        self._start = self._clock()
        self._lock = threading.Lock()
        self._outstanding = None
        self._gate = Gate(expected, self._verify, read, ledger, wire, clock=self._clock)
        first = self._gate.challenge()
        self._transaction = first.transaction
        self._expires = first.expires_at
        self._first_nonce = first.nonce

    @staticmethod
    def _clock():
        return time.clock_gettime(time.CLOCK_BOOTTIME)

    def _check_pin(self):
        pin = self._trusted_digest(ADMIN)
        _require(type(pin) is bytes and secrets.compare_digest(pin, self._digest))

    def _fresh(self):
        _require(self._issued <= time.time() < self._expires
                 and 0 <= self._clock() - self._start < 60)

    def _challenge(self, pending):
        _require(pending.transaction == self._transaction
                 and pending.expires_at == self._expires
                 and pending.fingerprint == self._expected
                 and ((pending.action == READ and pending.nonce == self._first_nonce)
                      or (pending.action == HEAD and pending.nonce != self._first_nonce)))
        return json.dumps([
            ORIGIN, ADMIN, "MN56", pending.action, pending.nonce, pending.transaction,
            pending.fingerprint, pending.expires_at,
        ], separators=(",", ":")).encode()

    def options(self):
        with self._lock:
            return self._options()

    def _options(self):
        pending = self._gate.challenge()
        if pending is None:
            return None
        self._fresh()
        options = webauthn.generate_authentication_options(
            rp_id=RP, challenge=self._challenge(pending),
            allow_credentials=[PublicKeyCredentialDescriptor(id=self._record.credential_id)],
            user_verification=UserVerificationRequirement.REQUIRED,
            timeout=max(1, int((self._expires - time.time()) * 1000)))
        self._outstanding = pending
        return webauthn.options_to_json(options)

    def _verify(self, pending, proof):
        try:
            issued, self._outstanding = self._outstanding, None
            _require(issued is not None and issued == pending)
            self._fresh()
            result = webauthn.verify_authentication_response(
                credential=_credential(proof), expected_challenge=self._challenge(pending),
                expected_rp_id=RP, expected_origin=ORIGIN, require_user_verification=True,
                credential_public_key=self._record.credential_public_key,
                credential_current_sign_count=self._count)
            _verified(result)
            _require(result.credential_id == self._record.credential_id)
            self._check_pin()
            self._fresh()
            self._count = result.new_sign_count
            return Verified(ADMIN, issued)
        except Exception:
            return None

    def approve(self, proof):
        if not self._lock.acquire(blocking=False):
            return "denied"
        try:
            return self._gate.approve(proof)
        finally:
            self._lock.release()

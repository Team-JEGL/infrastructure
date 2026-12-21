"""One live MN56 request. No API key, transport credentials or signing key here."""
import hashlib
import json
from pathlib import Path
import secrets
import stat
import sys
import time

import webauthn
from webauthn.helpers.structs import (
    AuthenticatorSelectionCriteria, CredentialDeviceType, PublicKeyCredentialDescriptor, UserVerificationRequirement,
)

import admin

RP = "localhost"
ORIGIN = "http://localhost:8765"
USER = "mn56-fal-owner"
ACTION = "fal-free-read-once"
STORE = Path("/var/lib/ggill-fal-approval")
LIFETIME = 300
LIFETIME_NS = LIFETIME * 1_000_000_000
UV = UserVerificationRequirement.REQUIRED


def require_single_device(result):
    admin.require(getattr(result, "credential_device_type", None) is CredentialDeviceType.SINGLE_DEVICE)
    admin.require(getattr(result, "credential_backed_up", None) is False)


def trust():
    admin.trusted(STORE.lstat(), stat.S_IFDIR | 0o700)
    pin = json.loads(admin.read_record(STORE / "owner.json"))
    admin.require(pin.keys() == {"issuer", "owner", "id", "key", "count"})
    admin.require(pin["issuer"] == ORIGIN and pin["owner"] == USER)
    admin.require(type(pin["count"]) is int and pin["count"] >= 0)
    admin.require(bytes.fromhex(pin["id"]) and bytes.fromhex(pin["key"]))
    return pin


def now():
    return int(time.time())


class Request:
    def __init__(self, enroll=False):
        self.pin = None if enroll else trust()
        self.started_ns = time.clock_gettime_ns(time.CLOCK_BOOTTIME)
        self.issued = now()
        self.number = secrets.token_hex(32)
        self.challenge = json.dumps([
            ORIGIN, USER, "MN56", "register" if enroll else ACTION,
            self.number, self.issued, self.issued + LIFETIME,
        ], separators=(",", ":")).encode()

    def options(self):
        if self.pin is None:
            options = webauthn.generate_registration_options(
                rp_id=RP, rp_name="MN56 fal", user_name=USER, user_id=USER.encode(),
                challenge=self.challenge, timeout=300000,
                authenticator_selection=AuthenticatorSelectionCriteria(user_verification=UV))
        else:
            options = webauthn.generate_authentication_options(
                rp_id=RP, challenge=self.challenge, timeout=300000, user_verification=UV,
                allow_credentials=[PublicKeyCredentialDescriptor(id=bytes.fromhex(self.pin["id"]))])
        return webauthn.options_to_json(options)

    def fresh(self):
        admin.require(self.issued <= now() < self.issued + LIFETIME)
        elapsed_ns = time.clock_gettime_ns(time.CLOCK_BOOTTIME) - self.started_ns
        admin.require(0 <= elapsed_ns < LIFETIME_NS)

    def accept(self, raw):
        self.fresh()
        credential = json.loads(raw)
        client = json.loads(webauthn.base64url_to_bytes(credential["response"]["clientDataJSON"]))
        admin.require(client.get("crossOrigin", False) is False and "topOrigin" not in client)
        expected = dict(credential=credential, expected_challenge=self.challenge,
                        expected_rp_id=RP, expected_origin=ORIGIN, require_user_verification=True)
        if self.pin is None:
            result = webauthn.verify_registration_response(**expected)
            require_single_device(result)
            self.fresh()
            # Candidate only. Never trust the enrollment channel automatically.
            print(hashlib.sha256(raw).hexdigest())
            print(json.dumps(dict(issuer=ORIGIN, owner=USER, id=result.credential_id.hex(),
                                  key=result.credential_public_key.hex(), count=result.sign_count)))
            return
        admin.require(self.pin == trust())
        result = webauthn.verify_authentication_response(
            **expected, credential_public_key=bytes.fromhex(self.pin["key"]),
            credential_current_sign_count=self.pin["count"])
        require_single_device(result)
        admin.require(result.credential_id == bytes.fromhex(self.pin["id"]))
        self.fresh()
        admin.save(STORE / (self.number + ".used"), b"used")
        self.fresh()


def exchange(enroll):
    request = Request(enroll)
    print(request.options(), flush=True)
    raw = sys.stdin.buffer.readline(16385)
    admin.require(len(raw) <= 16384 and raw.endswith(b"\n"))
    request.accept(raw[:-1])

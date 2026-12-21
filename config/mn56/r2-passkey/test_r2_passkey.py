"""Real WebAuthn verification with virtual CTAP2 and the unmodified offline Gate."""
import hashlib
import json
import secrets
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from playwright.sync_api import sync_playwright
from webauthn import base64url_to_bytes
from webauthn.helpers import bytes_to_base64url

from offline import MockWire
from test_once import TARGET, provision
import r2_passkey as r2


class Integration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        driver = cls.enterClassContext(sync_playwright())
        browser = driver.chromium.launch()
        cls.addClassCleanup(browser.close)
        cls.page = browser.new_page()
        cls.page.route("**/*", lambda route: route.fulfill(body="<title>Offline</title>",
                                                          content_type="text/html"))
        cls.page.goto(r2.ORIGIN)
        cls.cdp = cls.page.context.new_cdp_session(cls.page)
        cls.cdp.send("WebAuthn.enable")

    def setUp(self):
        self.auth = self.cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {
            "protocol": "ctap2", "transport": "internal", "hasUserVerification": True,
            "isUserVerified": True, "automaticPresenceSimulation": True}})
        self.addCleanup(self.cdp.send, "WebAuthn.removeVirtualAuthenticator", self.auth)
        self.nonce = secrets.token_bytes(32)
        self.raw = self.register()
        self.pin = Mock(return_value=hashlib.sha256(self.raw).digest())
        self.target = TARGET
        self.ledger = Path(self.enterContext(tempfile.TemporaryDirectory())) / "probe.db"
        provision(self.ledger)
        self.read = Mock(return_value=self.target)
        self.wire = MockWire()

    def register(self):
        return self.page.evaluate("""async options => JSON.stringify((await navigator.credentials.create({
            publicKey: PublicKeyCredential.parseCreationOptionsFromJSON(options)
        })).toJSON())""", {
            "challenge": bytes_to_base64url(r2.registration_challenge(self.nonce)),
            "rp": {"id": r2.RP, "name": "Offline"},
            "user": {"id": bytes_to_base64url(r2.ADMIN.encode()), "name": r2.ADMIN,
                     "displayName": r2.ADMIN},
            "pubKeyCredParams": [{"type": "public-key", "alg": -7}],
            "authenticatorSelection": {"userVerification": "required"}, "timeout": 3000,
        }).encode()

    def transaction(self):
        return r2.Transaction(self.target.fingerprint(), self.nonce, self.raw,
                              self.pin, self.read, self.ledger, self.wire)

    def sign(self, options, change=None, uv="required"):
        options = json.loads(options)
        self.assertEqual(options["userVerification"], "required")
        options["userVerification"] = uv
        if change:
            fields = self.fields(options)
            fields[change[0]] = change[1]
            options["challenge"] = bytes_to_base64url(json.dumps(fields, separators=(",", ":")).encode())
        options["timeout"] = 3000
        return self.page.evaluate("""async options => JSON.stringify((await navigator.credentials.get({
            publicKey: PublicKeyCredential.parseRequestOptionsFromJSON(options)
        })).toJSON())""", options).encode()

    @staticmethod
    def fields(options):
        return json.loads(base64url_to_bytes(options["challenge"]))

    def stage(self):
        tx = self.transaction()
        first = tx.options()
        proof = self.sign(first)
        self.assertEqual(tx.approve(proof), "confirm_target")
        self.assertFalse(self.wire.requests)
        return tx, first, proof

    def test_once(self):
        tx, first, _ = self.stage()
        second = tx.options()
        a, b = (self.fields(json.loads(options)) for options in (first, second))
        self.assertEqual(a[:3], [r2.ORIGIN, r2.ADMIN, "MN56"])
        self.assertEqual(a[:3], b[:3])
        self.assertNotEqual(a[4], b[4])
        self.assertEqual((a[3], b[3]), (r2.READ, r2.HEAD))
        self.assertEqual(a[5:], b[5:])
        self.assertEqual(b[6], self.target.fingerprint())
        self.assertEqual(b[7], tx._expires)
        proof = self.sign(second)
        self.assertEqual(tx.approve(proof), "reachable")
        self.assertEqual(tx.approve(proof), "denied")
        self.assertIsNone(tx.options())
        self.read.assert_called_once_with()
        self.assertEqual(len(self.wire.requests), 1)
        self.assertTrue(self.wire.requests[0].startswith(b"HEAD /private-bucket HTTP/1.1"))
        retry = self.transaction()
        self.assertEqual(retry.approve(self.sign(retry.options())), "confirm_target")
        self.assertEqual(retry.approve(self.sign(retry.options())), "denied")
        self.assertEqual(len(self.wire.requests), 1)

    def test_untrusted_registration(self):
        for pin in (None, True, b"x"*32):
            self.pin.return_value = pin
            with self.assertRaises(ValueError):
                self.transaction()
        self.pin.return_value = hashlib.sha256(self.raw).digest()
        self.nonce = secrets.token_bytes(32)
        with self.assertRaises(Exception):
            self.transaction()
        self.read.assert_not_called()

    def test_revoked(self):
        tx, _, _ = self.stage()
        proof = self.sign(tx.options())
        self.pin.return_value = None
        self.assertEqual(tx.approve(proof), "denied")
        self.assertFalse(self.wire.requests)

    def test_wrong_transaction_and_malformed(self):
        for proof in (self.sign(self.transaction().options()), b"{}", b"service-token"):
            tx = self.transaction()
            self.assertEqual(tx.approve(proof), "denied")
            self.assertIsNone(tx.options())
        self.read.assert_not_called()

    def test_replay(self):
        tx, _, first = self.stage()
        self.assertEqual(tx.approve(first), "denied")
        self.assertFalse(self.wire.requests)

    def test_signed_changes(self):
        for change in enumerate(["https://other.test", "other", "MN57", r2.READ, "0"*64,
                                 "0"*64, "0"*64, 0]):
            with self.subTest(field=change[0]):
                tx, _, _ = self.stage()
                self.assertEqual(tx.approve(self.sign(tx.options(), change)), "denied")
        self.assertFalse(self.wire.requests)

    def test_expired(self):
        tx, _, _ = self.stage()
        proof = self.sign(tx.options())
        with patch.object(r2.time, "time", return_value=tx._expires):
            self.assertEqual(tx.approve(proof), "denied")
        self.assertFalse(self.wire.requests)

    def test_uv_and_backup_policy(self):
        for stage in (1, 2):
            for field, value in (("user_verified", False), ("credential_backed_up", True),
                                 ("credential_device_type", None)):
                tx = self.transaction() if stage == 1 else self.stage()[0]
                proof = self.sign(tx.options())
                verify = r2.webauthn.verify_authentication_response

                def altered(**kwargs):
                    self.assertIs(kwargs["require_user_verification"], True)
                    result = verify(**kwargs)
                    setattr(result, field, value)
                    return result

                with patch.object(r2.webauthn, "verify_authentication_response", altered):
                    self.assertEqual(tx.approve(proof), "denied")
                if stage == 1:
                    self.read.assert_not_called()
        self.assertFalse(self.wire.requests)

    def test_no_user_verification(self):
        for stage in (1, 2):
            tx = self.transaction() if stage == 1 else self.stage()[0]
            self.cdp.send("WebAuthn.setUserVerified", dict(self.auth, isUserVerified=False))
            try:
                proof = self.sign(tx.options(), uv="discouraged")
            finally:
                self.cdp.send("WebAuthn.setUserVerified", dict(self.auth, isUserVerified=True))
            flags = base64url_to_bytes(json.loads(proof)["response"]["authenticatorData"])[32]
            self.assertFalse(flags & 4)
            self.assertEqual(tx.approve(proof), "denied")
            if stage == 1:
                self.read.assert_not_called()
        self.assertFalse(self.wire.requests)

    def test_different_key(self):
        tx, _, _ = self.stage()
        other = json.loads(self.register())
        options = json.loads(tx.options())
        options["allowCredentials"][0]["id"] = other["id"]
        self.assertEqual(tx.approve(self.sign(json.dumps(options))), "denied")
        self.assertFalse(self.wire.requests)

    def test_backup_registration(self):
        self.cdp.send("WebAuthn.removeVirtualAuthenticator", self.auth)
        self.auth.update(self.cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {
            "protocol": "ctap2", "transport": "internal", "hasUserVerification": True,
            "isUserVerified": True, "automaticPresenceSimulation": True,
            "defaultBackupEligibility": True}}))
        self.raw = self.register()
        self.pin.return_value = hashlib.sha256(self.raw).digest()
        with self.assertRaises(ValueError):
            self.transaction()
        self.read.assert_not_called()

    def test_snapshot_mismatch(self):
        from dataclasses import replace
        self.read.return_value = replace(self.target, bucket="different-bucket")
        tx = self.transaction()
        self.assertEqual(tx.approve(self.sign(tx.options())), "denied")
        self.assertIsNone(tx.options())
        self.assertFalse(self.wire.requests)

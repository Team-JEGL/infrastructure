"""Synthetic credentials only. No connection to MN56, fal or a real authenticator."""
import concurrent.futures
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import admin
import verify

try:
    import approval
except ModuleNotFoundError as error:
    if error.name != "webauthn":
        raise
    approval = None


@unittest.skipUnless(approval, "requires administrator WebAuthn dependencies")
class Approval(unittest.TestCase):
    def setUp(self):
        self.store = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(approval, "STORE", self.store))
        self.enterContext(patch.object(admin, "ROOT", (os.getuid(), os.getgid())))
        self.pin = self.store / "owner.json"

    def test_untrusted(self):
        with self.assertRaises(FileNotFoundError):
            approval.Request()
        admin.save(self.pin, b"{}")
        with self.assertRaises(RuntimeError):
            approval.Request()

    def test_unknown_flags(self):
        from types import SimpleNamespace
        single = approval.CredentialDeviceType.SINGLE_DEVICE
        for fields in ({}, {"credential_device_type": single},
                       {"credential_backed_up": False},
                       {"credential_device_type": "single_device", "credential_backed_up": False},
                       *({"credential_device_type": single, "credential_backed_up": value}
                         for value in (True, None, 0))):
            with self.subTest(fields=fields), self.assertRaises(RuntimeError):
                approval.require_single_device(SimpleNamespace(**fields))

    def browser(self, **flags):
        from playwright.sync_api import expect, sync_playwright
        driver = self.enterContext(sync_playwright())
        browser = driver.chromium.launch(executable_path=os.getenv("TEST_CHROMIUM"))
        self.addCleanup(browser.close)
        page = browser.new_page()
        page.route("**/*", lambda route: route.fulfill(
            path=Path(__file__).with_name("approve.html"), content_type="text/html"))
        cdp = page.context.new_cdp_session(page)
        cdp.send("WebAuthn.enable")
        authenticator = cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {
            "protocol": "ctap2", "transport": "internal", "hasUserVerification": True,
            "isUserVerified": True, "automaticPresenceSimulation": True, **flags}})
        page.set_default_timeout(4000)

        def click(request):
            page.goto(approval.ORIGIN)
            page.fill("#input", request.options())
            page.click("button")
            expect(page.locator('#answer')).not_to_have_value('')
            raw = page.input_value("#answer").encode()
            self.assertIn(hashlib.sha256(raw).hexdigest(), page.inner_text("#digest"))
            return raw

        self.addCleanup(cdp.send, "WebAuthn.removeVirtualAuthenticator", authenticator)
        return click

    def test_backup_eligible(self):
        self.reject_backup(False)

    def test_backed_up(self):
        self.reject_backup(True)

    def reject_backup(self, backed_up):
        click = self.browser(defaultBackupEligibility=True, defaultBackupState=backed_up)
        enroll = approval.Request(True)
        raw = click(enroll)
        output = io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaises(RuntimeError):
            enroll.accept(raw)
        self.assertEqual(output.getvalue(), "")
        self.assertFalse(self.pin.exists())

        # Recreate a pre-policy owner record from this valid registration.
        result = approval.webauthn.verify_registration_response(
            credential=json.loads(raw), expected_challenge=enroll.challenge,
            expected_rp_id=approval.RP, expected_origin=approval.ORIGIN,
            require_user_verification=True)
        self.assertIs(result.credential_device_type, approval.CredentialDeviceType.MULTI_DEVICE)
        self.assertIs(result.credential_backed_up, backed_up)
        admin.save(self.pin, json.dumps(dict(
            issuer=approval.ORIGIN, owner=approval.USER, id=result.credential_id.hex(),
            key=result.credential_public_key.hex(), count=result.sign_count)).encode())
        request = approval.Request()
        response = click(request)
        with self.assertRaises(RuntimeError):
            request.accept(response)
        self.assertFalse(list(self.store.glob("*.used")))

    def test_fresh_boundaries(self):
        # In float seconds, 600.000000003 - 300.000000003 rounds below 300.
        start_ns = 300_000_000_003
        with patch.object(approval, "now", return_value=1000) as wall, \
                patch.object(approval.time, "clock_gettime_ns", return_value=start_ns) as boot:
            request = approval.Request(enroll=True)
            boot.assert_called_once_with(approval.time.CLOCK_BOOTTIME)
            wall.return_value = 1299
            boot.return_value = start_ns + 299_999_999_999
            request.fresh()
            for elapsed_ns in (300_000_000_000, 300_000_000_001, -1):
                boot.return_value = start_ns + elapsed_ns
                with self.subTest(elapsed_ns=elapsed_ns), self.assertRaises(RuntimeError):
                    request.fresh()
                boot.assert_called_with(approval.time.CLOCK_BOOTTIME)

            boot.return_value = start_ns + 299_999_999_999
            for wall_time in (1300, 999):
                wall.return_value = wall_time
                with self.subTest(wall_time=wall_time), self.assertRaises(RuntimeError):
                    request.fresh()

    def test_browser(self):
        click = self.browser()
        enroll = approval.Request(True)
        raw = click(enroll)
        with contextlib.redirect_stdout(io.StringIO()) as out:
            enroll.accept(raw)
        digest, pin = out.getvalue().splitlines()
        self.assertEqual(digest, hashlib.sha256(raw).hexdigest())
        self.assertFalse(self.pin.exists())
        admin.save(self.pin, pin.encode())
        request = approval.Request()
        raw = click(request)
        for field, wrong in enumerate(["https://invalid.test", "other", "MN57", "r2",
                                       "0" * 64, request.issued - 1, request.issued + 301]):
            fields = json.loads(request.challenge)
            fields[field] = wrong
            with patch.object(request, "challenge", json.dumps(fields, separators=(",", ":")).encode()):
                with self.assertRaises(Exception):
                    request.accept(raw)
        with patch.object(approval, "now", return_value=request.issued + 300):
            with self.assertRaises(RuntimeError):
                request.accept(raw)
        with patch.object(approval.time, "clock_gettime_ns", return_value=request.started_ns + 300_000_000_000):
            with self.assertRaises(RuntimeError):
                request.accept(raw)
        forged = json.loads(raw)
        forged["response"]["signature"] = "AAAA"
        with self.assertRaises(Exception):
            request.accept(json.dumps(forged).encode())
        with self.assertRaises(Exception):
            approval.Request().accept(raw)
        self.assertFalse(list(self.store.glob("*.used")))

        def compete(_):
            try:
                request.accept(raw)
                return True
            except FileExistsError:
                return False

        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            self.assertEqual(sum(pool.map(compete, range(4))), 1)
        with self.assertRaises(FileExistsError):
            request.accept(raw)

        failure = approval.Request()
        response = click(failure)
        with patch("os.fsync", side_effect=OSError), self.assertRaises(OSError):
            failure.accept(response)
        with self.assertRaises(FileExistsError):
            failure.accept(response)

        self.drive_admin(click)

    def drive_admin(self, click):
        run = self.store / "run"
        self.enterContext(patch.multiple(admin, RUN=run, BASE=self.store))
        for name in ("identity", "state_directory", "validate"):
            self.enterContext(patch.object(admin, name))
        self.enterContext(patch.object(admin, "prop", return_value="inactive"))
        self.enterContext(patch("signal.alarm"))
        self.enterContext(patch("sys.argv", ["admin.py", "fal-once"]))
        self.enterContext(patch.dict(os.environ, {}, clear=True))
        output = io.StringIO()
        self.enterContext(contextlib.redirect_stdout(output))
        original = approval.Request
        for fault in ("invalid", "key", "unit", None):
            req = original()
            raw = click(req) if fault != "invalid" else b"{}"
            used = self.store / (req.number + ".used")

            def read(kind):
                self.assertEqual(kind, "fal")
                self.assertEqual(used.read_bytes(), b"used")
                if fault == "key":
                    raise OSError
                return {"FAL_KEY": "fake-secret"}

            def start(*args):
                self.assertEqual(args, ("systemctl", "start", "ggill-check-fal.service"))
                if fault == "unit":
                    raise OSError
                data = (run / "fal.env").read_text()
                self.assertEqual(data, "FAL_KEY=fake-secret\n")
                with patch.dict(os.environ, FAL_KEY="fake-secret"), \
                        patch("verify.get_status", side_effect=[401, 200]) as get:
                    self.assertTrue(verify.fal())
                    self.assertEqual(get.call_count, 2)
                    self.assertEqual(get.call_args.args[2], {"Authorization": "Key fake-secret"})

            with patch("approval.Request", return_value=req), patch("sys.stdin") as stdin, \
                    patch("admin.existing", side_effect=read) as existing, patch("admin.run", side_effect=start):
                stdin.buffer.readline.return_value = raw + b"\n"
                with self.assertRaises(KeyError if fault == "invalid" else OSError) if fault else contextlib.nullcontext():
                    admin.browser("fal-once")
                if fault == "invalid":
                    existing.assert_not_called()
                else:
                    with self.assertRaises(FileExistsError):
                        admin.browser("fal-once")
                    existing.assert_called_once_with("fal")
                self.assertFalse(run.exists())
                self.assertNotIn("fake-secret", output.getvalue())

"""Linux test only. Ephemeral Chromium credential and in-memory MN56 state."""
from contextlib import redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import sys
from unittest.mock import patch

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import approval


def respond(request):
    page.goto(approval.ORIGIN)
    page.fill("#input", request.options())
    assert request.number in page.inner_text("#details")
    assert not page.input_value("#answer")
    page.click("button")
    page.wait_for_function("document.querySelector('#answer').value.length > 0")
    raw = page.input_value("#answer").encode()
    assert b"\n" not in raw and len(raw) < 16384
    digest = page.inner_text("#digest").splitlines()[-1]
    assert digest == hashlib.sha256(raw).hexdigest()
    return raw, digest


with sync_playwright() as pw:
    browser = pw.chromium.launch()
    page = browser.new_page()
    page.set_default_timeout(5000)
    session = page.context.new_cdp_session(page)
    session.send("WebAuthn.enable")
    session.send("WebAuthn.addVirtualAuthenticator", {"options": {
        "protocol": "ctap2", "transport": "usb", "hasUserVerification": True,
        "isUserVerified": True, "automaticPresenceSimulation": True,
    }})
    request = approval.Request(enroll=True)
    raw, digest = respond(request)
    output = io.StringIO()
    with redirect_stdout(output):
        request.accept(raw)
    expected, candidate = output.getvalue().splitlines()
    assert digest == expected and hashlib.sha256(raw + b" ").hexdigest() != expected
    with patch.object(approval, "trust", return_value=json.loads(candidate)), \
            patch.object(approval.admin, "save") as save:
        request = approval.Request()
        raw, _ = respond(request)
        request.accept(raw)
        save.assert_called_once()
    browser.close()
    print("Virtual registration, digest comparison and assertion passed")

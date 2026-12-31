import base64
import hashlib
import io
import json
import shutil
import struct
import subprocess
import sys
import re
import tempfile
import threading
import unittest
import zlib
from contextlib import redirect_stdout
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest.mock import Mock, patch

import urllib3

import images
import references
from service import build_app
from providers import Fal, MODEL, lora_label, parse_loras
from test_queue import response, r2
from test_service import ENV, PNG, TOKENS, request, service, ticket


def square():
    header = struct.pack(">IIBBBBB", 1024, 1024, 8, 2, 0, 0, 0)
    white = b"\0" + b"\xff" * 3072
    middle = b"\0" + b"\xff" * 768 + b"\0" * 1536 + b"\xff" * 768
    pixels = white * 256 + middle * 512 + white * 256
    return (images.PNG_SIGNATURE + images._chunk(b"IHDR", header)
            + images._chunk(b"IDAT", zlib.compress(pixels)) + images._chunk(b"IEND", b""))


def price(unit=0.021, name="processed megapixels"):
    return response(json.dumps({"prices": [{
        "endpoint_id": MODEL + "/edit", "currency": "USD",
        "unit": name, "unit_price": unit,
    }]}).encode())


class ReferenceTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(redirect_stdout(io.StringIO()))
        blend = "first:1:a.safetensors,second:0.3:b.safetensors"
        fal = Fal(dict(ENV, IMAGE_LORA="", IMAGE_LORAS=blend), lambda _: "temporary")
        fal.http = Mock()
        self.http = fal.http.request
        self.app = service(root, fal, r2(), 21, 6, lora_version=lora_label(parse_loras(blend)))
        self.path = root / "references" / "sample.png"
        self.path.parent.mkdir(mode=0o700)
        self.register(square())

    def register(self, data):
        self.path.write_bytes(data)
        self.path.chmod(0o600)
        self.app.registry = {"sample": hashlib.sha256(data).hexdigest()}

    def test_documented_install(self):
        source = Path(__file__).resolve().parent
        lines = (source / "README.md").read_text().splitlines()
        target = self.app.root / "release"
        target.mkdir()
        for label, check in (
            ("필수 Python 파일", "import service"),
            ("참조 활성화 시 추가", "import references; references.edit_helpers()"),
        ):
            line, = [line for line in lines if line.startswith(f"- **{label}**")]
            files = re.findall(r"`([a-z_]+[.]py)`", line)
            self.assertTrue(files)
            for name in files:
                origin = source.parent / "hand-edit" if name == "fal_edit.py" else source
                shutil.copyfile(origin / name, target / name)
            subprocess.run([sys.executable, "-EsB", "-c", check], cwd=target,
                           timeout=10, check=True)

    def test_flag(self):
        env = dict(ENV, STATE_DIRECTORY=str(self.app.root), IMAGE_CALLERS=json.dumps(TOKENS),
                   IMAGE_BLOCKLIST=str(Path(__file__).with_name("blocklist.example.json")),
                   IMAGE_REFERENCES=json.dumps(self.app.registry))
        for flag in (None, "false", "1", "true"):
            if flag is not None:
                env["IMAGE_REFERENCE_ENABLED"] = flag
            app = build_app(env)
            self.assertEqual(app.registry, self.app.registry if flag == "true" else {})
            if flag != "true":
                self.assertEqual(request(app, reference_id="sample"),
                                 (400, {"error": "unknown_reference"}))
        del env["IMAGE_REFERENCES"]
        with self.assertRaises(SystemExit):
            build_app(env)

    def assert_private_rejection(self):
        self.assertEqual(request(self.app, reference_id="sample"),
                         (503, {"error": "reference_unavailable"}))
        self.http.assert_not_called()

    def test_file_symlink(self):
        original = self.path.rename(self.path.with_suffix(".original"))
        self.path.symlink_to(original)
        self.assert_private_rejection()

    def test_hardlink(self):
        self.path.with_suffix(".link").hardlink_to(self.path)
        self.assert_private_rejection()

    def test_file_mode(self):
        self.path.chmod(0o640)
        self.assert_private_rejection()

    def test_directory_symlink(self):
        directory = self.path.parent
        original = directory.rename(directory.with_name("original"))
        directory.symlink_to(original, target_is_directory=True)
        self.assert_private_rejection()

    def test_directory_mode(self):
        self.path.parent.chmod(0o701)
        self.assert_private_rejection()

    def test_blend(self):
        for scales in ("first:1+second:0.4", "first:0.9+second:0.3", "first"):
            self.app.policy.lora_version = scales
            self.assertEqual(request(self.app, reference_id="sample"),
                             (503, {"error": "blend_unavailable"}))
        self.http.assert_not_called()

    def test_size_cap_before_decode(self):
        self.register(b"x" * (5 * 1024**2 + 1))
        with patch.object(references, "validate_png") as decode:
            self.assert_private_rejection()
            decode.assert_not_called()

    def test_exact_price_unit(self):
        # The shared parser accepts substring matches. Require the exact unit here.
        self.http.side_effect = [price(name="per thousand megapixels")]
        self.assertEqual(request(self.app, reference_id="sample"),
                         (503, {"error": "price_unavailable"}))
        self.assertEqual(self.http.call_count, 1)

    def test_reference_output_size(self):
        self.assertEqual(request(self.app, reference_id="sample", image_size="square")[0], 400)
        self.http.assert_not_called()

    def test_loopback(self):
        received = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(price().read())

            def do_POST(self):
                received.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
                self.send_response(503)
                self.end_headers()

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with urllib3.PoolManager() as pool:
                    def local(method, url, **kwargs):
                        return pool.request(method, f"http://127.0.0.1:{server.server_port}", **kwargs)

                    self.http.side_effect = local
                    for _ in range(2):
                        self.assertEqual(request(self.app, reference_id="sample")[0], 409)
            finally:
                server.shutdown()
                thread.join(2)
        self.assertEqual(len(received), 1)
        self.assertEqual(received[0]["num_images"], 1)

    def test_blocked(self):
        self.app.policy.blocklist = images.Blocklist(("triangle",), ())
        self.assertEqual(request(self.app, prompt="triangle", reference_id="sample")[0], 400)
        self.http.assert_not_called()

    def test_edit(self):
        self.http.side_effect = [
            price(), response(json.dumps(ticket("edit")).encode(), 202),
            response(b'{"status":"COMPLETED"}'),
            response(b'{"images":[{"url":"https://v3.fal.media/o"}],"has_nsfw_concepts":[false]}'),
            response(PNG),
        ]
        code, body = request(self.app, reference_id="sample")
        self.assertEqual(code, 200)
        post = self.http.call_args_list[1]
        self.assertTrue(post.args[1].endswith(MODEL + "/edit"))
        self.assertFalse(post.kwargs["retries"])
        self.assertEqual(post.kwargs["headers"]["X-Fal-No-Retry"], "1")
        self.assertEqual(post.kwargs["headers"]["X-Fal-Store-IO"], "0")
        header = "X-Fal-Object-Lifecycle-Preference"
        self.assertEqual(post.kwargs["headers"][header], '{"expiration_duration_seconds":3600}')
        for call in self.http.call_args_list[2:]:
            self.assertNotIn(header, call.kwargs["headers"])
        sent = post.kwargs["json"]
        self.assertEqual(base64.b64decode(sent["image_urls"][0].split(",")[1]), square())
        self.assertEqual([x["scale"] for x in sent["loras"]], [1, 0.3])
        meta = body["metadata"]
        self.assertEqual([x["version"] for x in meta["loras"]], ["first", "second"])
        self.assertEqual((meta["seed"], meta["reference_id"]), (sent["seed"], "sample"))
        self.assertEqual((meta["estimated_usd"], meta["reserved_cents"]), (0.042, 21))
        self.app.registry = {}
        self.assertEqual(request(self.app, reference_id="sample")[0], 200)
        self.assertEqual(request(self.app)[0], 409)
        self.assertEqual(request(self.app, key="next")[0], 403)
        self.assertEqual(self.http.call_count, 5)

    @staticmethod
    def completed_output(status):
        return [
            response(b'{"status":"COMPLETED"}'),
            response(b'{"images":[{"url":"https://v3.fal.media/o"}],"has_nsfw_concepts":[false]}'),
            response(PNG if status == 200 else b"", status),
        ]

    def test_transient_reference_errors(self):
        self.http.side_effect = [
            price(), response(json.dumps(ticket("edit")).encode(), 202),
            *self.completed_output(403), *self.completed_output(410),
            *self.completed_output(404), *self.completed_output(200),
        ]
        with patch("service.time.time", return_value=10000) as clock:
            for elapsed in (0, 1801, 3599):
                clock.return_value = 10000 + elapsed
                code, body = request(self.app, reference_id="sample")
                self.assertEqual((code, body["state"]), (503, "queued"))
            self.assertEqual(request(self.app, reference_id="sample")[0], 200)
        self.assertEqual(sum(c.args[0] == "POST" for c in self.http.call_args_list), 1)

    def test_uncollected_reference(self):
        self.app.budget = 63
        for status in (403, 404, 410):
            key = str(status)
            self.http.side_effect = [
                price(), response(json.dumps(ticket(key)).encode(), 202),
                response(b'{"status":"IN_QUEUE"}'), *self.completed_output(status),
            ]
            with patch("service.time.time", return_value=10000) as clock:
                self.assertEqual(request(self.app, key=key, reference_id="sample")[0], 202)
                with redirect_stdout(io.StringIO()) as log:
                    self.app.warn_uncollected()
                    clock.return_value += 1801
                    self.app.warn_uncollected()
                    self.assertEqual(log.getvalue(), "warning reference_uncollected 1\n")
                clock.return_value = 13600
                for _ in range(2):
                    code, body = request(self.app, key=key, reference_id="sample")
                    self.assertEqual((code, body["state"]), (410, "reference_output_gone"))
                with redirect_stdout(io.StringIO()) as log:
                    self.app.warn_uncollected()
                    self.assertEqual(log.getvalue(), "")
        self.assertEqual(request(self.app, key="next")[0], 403)
        self.assertEqual(self.http.call_count, 18)

    def test_invalid_inputs(self):
        for value in ("missing", "../sample", "https://example.invalid", None, {}):
            self.assertEqual(request(self.app, reference_id=value)[0], 400)
        for field in ("image_urls", "file", "look"):
            self.assertEqual(request(self.app, reference_id="sample", **{field: "x"})[0], 400)
        self.app.registry = {}
        self.assertEqual(request(self.app, reference_id="sample")[0], 400)
        self.http.assert_not_called()

    def test_file(self):
        self.app.registry["sample"] = "0" * 64
        self.assertEqual(request(self.app, reference_id="sample")[0], 503)
        for data in (PNG, square()[:-1], b"x" * (5 * 1024**2 + 1)):
            self.register(data)
            self.assertEqual(request(self.app, reference_id="sample")[0], 503)
        self.http.assert_not_called()

    def test_limits(self):
        self.http.side_effect = [price(), price()]
        self.app.budget = 20
        self.assertEqual(request(self.app, reference_id="sample")[0], 403)
        self.app.budget = 50
        self.app.policy.daily_total = 1
        self.app.fal.submit = Mock(side_effect=TimeoutError)
        self.assertEqual(request(self.app, key="text")[0], 409)
        self.assertEqual(request(self.app, reference_id="sample")[0], 429)
        self.app.fal.submit.assert_called_once()

    def test_unknown_price(self):
        self.http.side_effect = [price(None), price(0.022), TimeoutError()]
        for _ in range(3):
            self.assertEqual(request(self.app, reference_id="sample")[1]["error"], "price_unavailable")
        self.assertEqual([call.args[0] for call in self.http.call_args_list], ["GET"] * 3)

    def test_timeout(self):
        self.http.side_effect = [price(), TimeoutError("temporary")]
        with redirect_stdout(io.StringIO()) as log:
            for _ in range(2):
                self.assertEqual(request(self.app, reference_id="sample")[0], 409)
        self.assertNotIn("temporary", log.getvalue())
        self.assertEqual(self.http.call_count, 2)

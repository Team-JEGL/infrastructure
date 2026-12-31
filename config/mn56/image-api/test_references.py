import base64
import contextlib
import hashlib
import io
import json
import os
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
from service import build_app, reference_expired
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
        self.env = dict(ENV, FAL_KEY="text-key", FAL_EDIT_KEY="edit-key", IMAGE_LORA="", IMAGE_LORAS=blend)
        self.http = Mock()
        fal = self.fal()
        self.app = service(root, fal, r2(), 21, 6, lora_version=lora_label(parse_loras(blend)))
        self.path = root / "references" / "sample.png"
        self.path.parent.mkdir(mode=0o700)
        self.register(square())

    def fal(self, **env):
        fal = Fal({k: v for k, v in dict(self.env, **env).items() if v is not None},
                  lambda _: "temporary")
        fal.http = Mock(request=self.http)
        return fal

    def restart(self, **env):
        """A new process: same ledger, reference feature off."""
        return service(self.app.root, self.fal(**env), r2(), 21, 6,
                       lora_version=self.app.policy.lora_version)

    def rows(self):
        with contextlib.closing(self.app.connect()) as db:
            return [dict(row) for row in db.execute("SELECT * FROM jobs")]

    def assert_auth(self, *expected):
        """The Authorization header of every call so far, in order."""
        self.assertEqual(
            [c.kwargs["headers"].get("Authorization") for c in self.http.call_args_list],
            [key and "Key " + key for key in expected])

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
            self.assertEqual(app.fal.edit_key, "")  # optional: the service still starts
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

    def submitted(self, rid="edit"):
        return response(json.dumps(ticket(rid)).encode(), 202)

    def test_keys_never_mixed(self):
        self.app.budget = 27
        self.http.side_effect = [price(), self.submitted(), *self.completed_output(200),
                                 self.submitted("text"), *self.completed_output(200)]
        self.assertEqual(request(self.app, reference_id="sample")[0], 200)
        self.assertEqual(request(self.app, key="text")[0], 200)
        self.assert_auth(*["edit-key"] * 4, None, *["text-key"] * 3, None)

    def test_missing_edit_key(self):
        for value in (None, "", "  "):
            self.app.fal = self.fal(FAL_EDIT_KEY=value)
            self.assertEqual(request(self.app, reference_id="sample"),
                             (503, {"error": "edit_key_unavailable"}))
            for call in (lambda: self.app.fal.read("https://queue.fal.run/x", edit=True),
                         lambda: references.quote(self.app.fal, references.edit_helpers())):
                with self.assertRaises(ValueError):
                    call()
        self.http.assert_not_called()
        self.assertEqual(self.rows(), [])
        self.http.side_effect = [self.submitted("text"), *self.completed_output(200)]
        self.assertEqual(request(self.app)[0], 200)
        self.assert_auth(*["text-key"] * 3, None)

    def test_missing_text_key(self):
        self.app.fal = self.fal(FAL_KEY=None)
        self.assertEqual(request(self.app), (503, {"error": "model_unavailable"}))
        with self.assertRaises(ValueError):
            self.app.fal.read("https://queue.fal.run/x")
        self.http.assert_not_called()
        self.assertEqual(self.rows(), [])

    def test_restart_keeps_edit_key(self):
        self.http.side_effect = [price(), self.submitted(), response(b'{"status":"IN_QUEUE"}')]
        self.assertEqual(request(self.app, reference_id="sample")[0], 202)
        code, body = request(self.restart(FAL_EDIT_KEY=None), reference_id="sample")
        self.assertEqual((code, body), (503, {
            "id": self.rows()[0]["id"], "state": "queued", "error": "edit_key_unavailable"}))
        self.assertEqual(self.http.call_count, 3)
        self.http.side_effect = self.completed_output(200)
        self.assertEqual(request(self.restart(), reference_id="sample")[0], 200)
        self.assert_auth(*["edit-key"] * 5, None)
        # A stored result needs no fal key at all.
        self.assertEqual(request(self.restart(FAL_EDIT_KEY=None), reference_id="sample")[0], 200)
        self.assertEqual(self.http.call_count, 6)

    def test_restart_keeps_text_key(self):
        self.http.side_effect = [self.submitted("text"), response(b'{"status":"IN_QUEUE"}'),
                                 *self.completed_output(200)]
        self.assertEqual(request(self.app)[0], 202)
        self.assertEqual(request(self.restart(FAL_EDIT_KEY=None))[0], 200)
        self.assert_auth(*["text-key"] * 4, None)

    def test_queue_404_is_not_expiry(self):
        completed, *_ = self.completed_output(200)
        self.http.side_effect = [price(), self.submitted(), response(b'{"status":"IN_QUEUE"}'), response(b"", 404),
                                 completed, response(b"", 404)]
        with (patch("service.time.time", return_value=10000) as clock,
              redirect_stdout(io.StringIO()) as log):
            self.assertEqual(request(self.app, reference_id="sample")[0], 202)
            for elapsed in (7200, 7201):
                clock.return_value = 10000 + elapsed
                code, body = request(self.app, reference_id="sample")
                self.assertEqual((code, body["state"]), (503, "queued"))
        self.assertEqual(self.http.call_count, 6)
        self.assertNotIn("download_failed", log.getvalue())

    def test_text_errors(self):
        self.assertFalse(reference_expired(None, 10000))
        self.app.budget = 18
        for status in (403, 404, 410):
            key = f"text-{status}"
            self.http.side_effect = [self.submitted(key), *self.completed_output(status),
                                     *self.completed_output(status), *self.completed_output(200)]
            with patch("service.time.time", return_value=10000) as clock:
                for expected in ((503, "queued"), (503, "queued"), (200, "stored")):
                    code, body = request(self.app, key=key)
                    self.assertEqual((code, body["state"]), expected)
                    clock.return_value += 7200
        self.assertEqual({row["reference_queued_at"] for row in self.rows()}, {None})
        for index, (reply, state) in enumerate((
            ([response(b'{"status":"FAILED"}')], "failed"),
            ([response(b'{"status":"COMPLETED"}'),
              response(b'{"images":[],"has_nsfw_concepts":[true]}')], "unsafe"),
        )):
            self.app.budget += 6
            self.http.side_effect = [self.submitted(state), *reply]
            for _ in range(2):
                code, body = request(self.app, key=str(index))
                self.assertEqual((code, body["state"]), (422, state))

    def test_registration_time(self):
        # The clock starts once fal has accepted the job, not when it was requested.
        with patch("service.time.time", return_value=10000) as clock:
            def reply(method, url, **kwargs):
                if method == "POST":
                    clock.return_value = 10020
                    return self.submitted()
                return response(b'{"status":"IN_QUEUE"}') if url.endswith("/status") else price()

            self.http.side_effect = reply
            for _ in range(2):  # polling again must not move it
                self.assertEqual(request(self.app, reference_id="sample")[0], 202)
                self.assertEqual(self.rows()[0]["reference_queued_at"], 10020)
                clock.return_value = 12000

    def test_download_log(self):
        secret = b"private-body"
        # Only 403, 404 and 410 may ever mean expiry, so the others come after an hour.
        for status, now in ((403, 10000), (404, 10000), (410, 10000),
                            (302, 17200), (500, 17200), (502, 17200)):
            with (self.subTest(status=status), redirect_stdout(io.StringIO()) as log,
                  patch("service.time.time", return_value=now)):
                self.http.side_effect = [
                    *([price(), self.submitted()] if status == 403 else []),
                    response(b'{"status":"COMPLETED"}'),
                    response(b'{"images":[{"url":"https://v3.fal.media/o?token=signed"}],'
                             b'"has_nsfw_concepts":[false]}'),
                    response(secret, status),
                ]
                code, body = request(self.app, reference_id="sample")
                self.assertEqual((code, body["state"]), (503, "queued"))
                job = body["id"]
                self.assertEqual(log.getvalue().splitlines(), [
                    f"download_failed {job} {status}",
                    f"operation_failed {job} queued",
                    f"503 {job} queued",
                ])
                for hidden in ("http", "token", "signed", "private", "edit-key", "text-key"):
                    self.assertNotIn(hidden, log.getvalue() + json.dumps(body))

    def readme(self, start, end, marker):
        text = Path(__file__).with_name("README.md").read_text()
        code, = [part.split(end)[0] for part in text.split(start)[1:]
                 if marker in part.split(end)[0]]
        return code

    def run_snippet(self, code, **modules):
        with (patch.dict(sys.modules, modules), redirect_stdout(io.StringIO()) as log):
            try:
                exec(compile(code, "README.md", "exec"), {"__name__": "snippet"})
            except SystemExit as exc:
                print("exit", exc.code)
        return log.getvalue()

    def test_documented_price_check(self):
        code = self.readme(" -c '\n", "\n'", "references.quote(")
        for reply, expected in (
            (price(), "price_ok 0.021 21\n"),
            (price(0.022), "price_unavailable -\nexit 1\n"),
            (response(b"private-body", 403), "price_unavailable 403\nexit 1\n"),
            (TimeoutError("private-body"), "price_unavailable -\nexit 1\n"),
        ):
            self.http.reset_mock()
            self.http.side_effect = [reply]
            with (patch.dict(os.environ, self.env, clear=True), patch("logging.disable"),
                  patch("providers.urllib3.PoolManager", return_value=Mock(request=self.http))):
                self.assertEqual(self.run_snippet(code), expected)
            self.assert_auth("edit-key")
            self.assertEqual(self.http.call_args.args[0], "GET")

    def test_documented_key_copy(self):
        code = self.readme("<<'PY'\n", "\nPY\n", "FAL_EDIT_KEY")
        helpers = references.edit_helpers()
        source, target = self.app.root / "edit.env", self.app.root / "service.env"
        self.enterContext(patch.object(sys, "argv", ["-", str(target)]))
        read = helpers.edit_key
        helpers.edit_key = lambda: read(str(source))
        source.write_text("FAL_KEY=other-key\nFAL_EDIT_KEY=new-key\n")
        source.chmod(0o600)
        before = b'FAL_KEY=text-key\nFAL_EDIT_KEY=old-key\nIMAGE_CALLERS={"a":"b"}\n'
        target.write_bytes(before)
        target.chmod(0o640)
        failed = "exit edit_key_not_installed\n"
        self.assertEqual(self.run_snippet(code, fal_edit=helpers), failed)
        target.chmod(0o600)
        source.chmod(0o640)
        self.assertEqual(self.run_snippet(code, fal_edit=helpers), failed)
        self.assertEqual(target.read_bytes(), before)
        source.chmod(0o600)
        self.assertEqual(self.run_snippet(code, fal_edit=helpers), "edit_key_installed\n")
        self.assertEqual(target.read_bytes(),
                         b'FAL_KEY=text-key\nIMAGE_CALLERS={"a":"b"}\nFAL_EDIT_KEY=new-key\n')
        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        self.assertFalse(target.with_name("service.env.new").exists())

    def test_documented_open_references(self):
        code = self.readme(" -c '\n", "\n'", "open_references")
        self.enterContext(patch.object(sys, "argv", ["-c", str(self.app.root)]))
        self.app.budget = 27
        queued = response(b'{"status":"IN_QUEUE"}')
        self.http.side_effect = [price(), self.submitted(), queued, self.submitted("text"), queued]
        self.assertEqual(request(self.app, reference_id="sample")[0], 202)
        self.assertEqual(request(self.app, key="text")[0], 202)
        self.assertEqual(self.run_snippet(code), "open_references: [('queued', 1)]\n")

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
                    clock.return_value += 1800
                    self.app.warn_uncollected()
                    self.assertEqual(log.getvalue(), "")
                    clock.return_value += 1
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

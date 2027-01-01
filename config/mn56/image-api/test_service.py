import base64
import dataclasses
import io
import json
import multiprocessing
import sqlite3
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, redirect_stdout
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest.mock import Mock
from urllib.parse import parse_qs, urlsplit

import images
from providers import MODEL, R2, Fal
from service import Service

PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
)
TOKENS = {"backend": "a" * 32, "system": "b" * 32}
ENV = {
    "IMAGE_MODEL": MODEL,
    "IMAGE_LORA": "https://v3.fal.media/files/test/style.safetensors",
    "FAL_KEY": "fake",
    "R2_ACCOUNT_ID": "0" * 32,
    "R2_BUCKET": "private",
    "R2_ACCESS_KEY_ID": "test",
    "R2_SECRET_ACCESS_KEY": "dummy",
}


def ticket(rid, app="fal-ai/flux-2/lora"):
    """What fal's queue submit returns: id plus its own status/result URLs."""
    response = f"https://queue.fal.run/{app}/requests/{rid}"
    return {
        "request_id": rid,
        "status_url": response + "/status",
        "response_url": response,
    }


class LegacyFixturePolicy(images.Policy):
    """Exercise historical transport and policy fixtures independently of the artwork gate."""
    def permits_artwork(self, request):
        return True


def policy(**overrides):
    templates = {
        "T1": images.Template(
            "portrait_4_3",
            ("face clearly visible",),
            {axis: (axis + "-a", axis + "-b") for axis in images.AXES},
        )
    }
    defaults = LegacyFixturePolicy(
        images.Blocklist(("forbidden",), (("child", "nude"),)),
        "starlit",
        "v2-test",
        "ggyaal_starlit",
        templates,
        "test-1",
        50,
        100,
    )
    return dataclasses.replace(defaults, **overrides)


def service(root, fal, storage, budget=0, cost=0, **overrides):
    return Service(root, fal, storage, TOKENS, budget, cost, policy(**overrides))


def request(app, key="one", prompt="secret prompt", token=TOKENS["backend"], **extra):
    body = json.dumps(dict(prompt=prompt, **extra) if prompt is not None else extra)
    body = body.encode()
    env = {
        "PATH_INFO": "/v1/images",
        "REQUEST_METHOD": "POST",
        "CONTENT_LENGTH": str(len(body)),
        "CONTENT_TYPE": "application/json",
        "HTTP_AUTHORIZATION": "Bearer " + token,
        "HTTP_IDEMPOTENCY_KEY": key,
    }
    env["wsgi.input"] = io.BytesIO(body)
    start = Mock()
    result = json.loads(app(env, start)[0])
    return int(start.call_args.args[0][:3]), result


class Bucket(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.send_response(200 if self.path in self.server.objects else 404)
        if self.path in self.server.objects:
            data, digest = self.server.objects[self.path]
            self.send_header("Content-Length", str(len(data)))
            self.send_header("x-amz-meta-sha256", digest)
        self.end_headers()

    def do_PUT(self):
        self.server.puts.append((self.path, self.headers.get("If-None-Match")))
        self.server.objects[self.path] = (
            self.rfile.read(int(self.headers["Content-Length"])),
            self.headers["x-amz-meta-sha256"],
        )
        self.close_connection = True  # commit, then lose the response

    def do_GET(self):
        target = urlsplit(self.path)
        params = parse_qs(target.query)
        if params.get("X-Amz-Expires") != ["300"] or "X-Amz-Signature" not in params:
            self.send_error(403)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(self.server.objects[target.path][0])


def worker(root, endpoint, pipe):
    class FakeFal:
        def ready(self):
            return True

        def submit(self, plan):
            with open(Path(root) / "submissions", "a") as f:
                f.write("submit\n")
            return ticket("fal-123")

        def result(self, queued):
            assert queued == ticket("fal-123")
            return PNG

    from unittest.mock import patch

    import botocore.session

    create = botocore.session.Session.create_client

    def local(session, *args, **kwargs):
        kwargs["endpoint_url"] = endpoint
        return create(session, *args, **kwargs)

    with patch.object(botocore.session.Session, "create_client", local):
        app = service(root, FakeFal(), R2(ENV), 6, 6)
        pipe.send(request(app))


class Tests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name
        self.fal, self.r2 = Mock(), Mock()
        self.fal.submit.side_effect = [ticket("id1"), ticket("id2")]
        self.fal.result.return_value = PNG
        self.r2.sign.return_value = "private-url"
        self.app = service(self.root, self.fal, self.r2, 12, 6)

    def rows(self):
        db = sqlite3.connect(Path(self.root) / "jobs.db")
        try:
            return db.execute("SELECT cost,fal_id,state,image FROM jobs").fetchall()
        finally:
            db.close()

    def test_ledger_sync_on_each_connection(self):
        for attempt in range(2):
            with self.subTest(attempt=attempt), closing(self.app.connect()) as db:
                self.assertEqual(db.execute("PRAGMA synchronous").fetchone()[0], 3)

    def test_lost_put_restart(self):
        server = HTTPServer(("127.0.0.1", 0), Bucket)
        server.objects, server.puts = {}, []
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        endpoint = "http://127.0.0.1:" + str(server.server_port)
        ctx = multiprocessing.get_context("spawn")

        def run():
            rx, tx = ctx.Pipe(False)
            with rx, tx:
                p = ctx.Process(target=worker, args=(self.root, endpoint, tx))
                p.start()
                p.join(10)
                if p.is_alive():
                    p.kill()
                    p.join()
                self.assertEqual(p.exitcode, 0)
                return rx.recv()

        code, first = run()
        self.assertEqual((code, first["state"]), (503, "storage_pending"))
        [(cost, rid, state, tagged)] = self.rows()
        self.assertEqual((cost, rid, state), (6, "fal-123", "storage_pending"))
        self.assertEqual((tagged[:33], tagged[-len(PNG) + 33 :]), (PNG[:33], PNG[33:]))
        self.assertIn(b"trainedAlgorithmicMedia", tagged)
        code, second = run()
        self.assertEqual(code, 200)
        self.assertEqual(second["path"], "illustrations/" + first["id"] + ".png")
        self.assertEqual(server.puts, [("/private/" + second["path"], "*")])
        self.assertEqual(self.rows(), [(6, "fal-123", "stored", None)])
        self.assertEqual((Path(self.root) / "submissions").read_text(), "submit\n")
        self.assertTrue(
            second["url"].startswith(endpoint + "/private/" + second["path"] + "?")
        )
        self.assertEqual(second["expires_in"], 300)
        with self.assertRaises(urllib.error.HTTPError) as denied:
            urllib.request.urlopen(second["url"].split("?")[0], timeout=3)
        self.assertEqual(denied.exception.code, 403)
        denied.exception.close()
        with urllib.request.urlopen(second["url"], timeout=3) as response:
            self.assertEqual(response.read(), tagged)
        print(
            "restart: submits=1 reservations=1 cents=6 PUT=1 same_path=true unsigned_GET=403 TTL=300 signed_GET=200 PNG=identical(tagged)"
        )

    def test_concurrent(self):
        self.app.budget = 6
        with ThreadPoolExecutor(8) as pool:
            results = list(
                pool.map(lambda i: request(self.app, str(i % 3))[0], range(24))
            )
        self.assertIn(200, results)
        self.assertIn(403, results)
        self.assertEqual(len(self.rows()), 1)
        self.fal.submit.assert_called_once()
        self.r2.store.assert_called_once()

    def test_access(self):
        for args, code in [
            ({"token": "bad"}, 401),
            ({"key": ""}, 400),
            ({"prompt": " "}, 400),
            ({"model": "x"}, 400),
        ]:
            self.assertEqual(request(self.app, **args)[0], code)
        self.fal.submit.assert_not_called()
        with redirect_stdout(io.StringIO()) as out:
            a = request(self.app)[1]
            self.assertEqual(request(self.app, prompt="other")[0], 409)
            b = request(self.app, token=TOKENS["system"])[1]
        self.assertNotEqual(a["path"], b["path"])
        for value in ("secret prompt", "private-url", TOKENS["backend"]):
            self.assertNotIn(value, out.getvalue())

    def test_unknown(self):
        self.fal.submit.side_effect = TimeoutError("sensitive")
        for app in (self.app, service(self.root, self.fal, self.r2)):
            self.assertEqual(request(app)[1]["state"], "submission_unknown")
        self.fal.submit.assert_called_once()
        self.assertEqual(len(self.rows()), 1)

    def test_closed(self):
        app = service(self.root, self.fal, self.r2, cost=6)
        self.assertEqual(request(app)[0], 403)
        for app in (
            Service(self.root, self.fal, self.r2, TOKENS, 12, 6),
            service(self.root, self.fal, self.r2, 12, 6, style_id=""),
            service(self.root, self.fal, self.r2, 12, 6, lora_version=""),
            service(self.root, self.fal, self.r2, 12, 6, trigger="Bad Trigger"),
        ):
            self.assertEqual(request(app)[1], {"error": "model_unavailable"})
        self.fal.submit.assert_not_called()
        for field in ("IMAGE_MODEL", "IMAGE_LORA", "FAL_KEY"):
            fal = Fal({**ENV, field: ""})
            fal.http = Mock()
            self.app.fal = fal
            self.assertEqual(request(self.app)[0], 503)
            fal.http.request.assert_not_called()
        self.assertFalse(self.rows())

    def test_resume(self):
        self.fal.result.side_effect = [None, PNG]
        self.r2.store.side_effect = [TimeoutError, None]
        self.assertEqual(request(self.app)[0], 202)
        app = service(self.root, self.fal, self.r2)
        self.assertEqual(request(app)[0], 503)
        self.assertEqual(request(app)[0], 200)
        self.assertEqual(request(app)[0], 200)
        self.fal.submit.assert_called_once()
        self.assertEqual(self.fal.result.call_count, 2)
        self.assertEqual(self.r2.store.call_count, 2)
        self.assertEqual(self.r2.sign.call_count, 2)

    def test_contract(self):
        fal = Fal(ENV)
        fal.http = Mock()

        def response(data, status=200):
            r = Mock(status=status)
            r.__enter__ = Mock()
            r.__exit__ = Mock(return_value=False)
            r.read.return_value = data
            return r

        fal.http.request.side_effect = [
            response(json.dumps(ticket("abc")).encode(), 202),
            response(b'{"status":"COMPLETED"}'),
            response(
                b'{"images":[{"url":"https://v3.fal.media/file"}],'
                b'"has_nsfw_concepts":[false]}'
            ),
            response(PNG),
        ]
        plan = dataclasses.replace(policy().plan(images.FreeRequest("draw")), seed=7)
        self.assertEqual(fal.result(fal.submit(plan)), PNG)
        post, status, _result, media = fal.http.request.call_args_list
        self.assertEqual(
            post.args, ("POST", "https://queue.fal.run/fal-ai/flux-2/lora")
        )
        self.assertEqual(
            post.kwargs["json"]["loras"], [{"path": ENV["IMAGE_LORA"], "scale": 1}]
        )
        self.assertEqual(post.kwargs["json"]["seed"], 7)
        self.assertIs(post.kwargs["json"]["enable_safety_checker"], True)
        self.assertFalse(post.kwargs["retries"])
        self.assertEqual(
            status.args[1],
            "https://queue.fal.run/fal-ai/flux-2/lora/requests/abc/status",
        )
        self.assertEqual(
            _result.args[1], "https://queue.fal.run/fal-ai/flux-2/lora/requests/abc"
        )
        self.assertEqual(media.kwargs["headers"], {})
        self.assertFalse(media.kwargs["redirect"])

    def test_duplicate_while_submitting(self):
        started, resume = threading.Event(), threading.Event()

        def submit(prompt):
            started.set()
            if not resume.wait(4):
                raise RuntimeError
            return ticket("unique")

        self.fal.submit.side_effect = submit
        with ThreadPoolExecutor(1) as pool:
            first = pool.submit(request, self.app)
            self.assertTrue(started.wait(2))
            try:
                self.assertEqual(request(self.app)[0], 202)
            finally:
                resume.set()
            self.assertEqual(first.result()[0], 200)
        self.fal.submit.assert_called_once()

    def test_collision(self):
        r2 = R2(ENV)
        r2.client = Mock()
        r2.client.head_object.return_value = {
            "Metadata": {"sha256": "wrong"},
            "ContentLength": len(PNG),
        }
        with self.assertRaises(ValueError):
            r2.store("same.png", PNG)
        r2.client.put_object.assert_not_called()

    def test_http(self):
        from waitress import create_server

        server = create_server(
            self.app, host="127.0.0.1", port=0, asyncore_loop_timeout=0.1
        )
        thread = threading.Thread(target=server.run, daemon=True)
        thread.start()
        try:
            req = urllib.request.Request(
                f"http://127.0.0.1:{server.effective_port}/v1/images",
                data=b'{"prompt":"demo"}',
                headers={
                    "Content-Type": "application/json",
                    "Authorization": "Bearer " + TOKENS["backend"],
                    "Idempotency-Key": "http",
                },
            )
            with urllib.request.urlopen(req, timeout=3) as res:
                self.assertEqual(res.headers["Cache-Control"], "no-store")
                self.assertEqual(json.load(res)["state"], "stored")
        finally:
            server.task_dispatcher.shutdown()
            server.close()
            thread.join(2)

    def test_no_public_diagnostics(self):
        for path in ("/health", "/status", "/preflight", "/v1/status"):
            start = Mock()
            self.assertEqual(
                self.app({"PATH_INFO": path, "REQUEST_METHOD": "GET"}, start), [b"{}"]
            )
            self.assertEqual(start.call_args.args[0], "404 Not Found")
        self.assertFalse(self.fal.method_calls)
        self.assertFalse(self.r2.method_calls)

    def test_failed_queue_is_terminal(self):
        fal = Fal(ENV)
        fal._request = Mock(
            side_effect=[
                ticket("fake"),
                {"status": "COMPLETED", "error": "private"},
            ]
        )
        self.app.fal = fal
        for app in (self.app, service(self.root, fal, self.r2, 12, 6)):
            code, body = request(app)
            self.assertEqual((code, body["state"]), (422, "failed"))
        self.assertEqual(fal._request.call_count, 2)
        self.assertEqual(self.rows(), [(6, "fake", "failed", None)])
        self.r2.store.assert_not_called()

    def test_restart_budget_and_url_refresh(self):
        self.r2.sign.side_effect = ["initial", "renewed"]
        first = request(self.app)[1]
        app = service(self.root, self.fal, self.r2, 6, 6)
        self.assertEqual(request(app, key="another")[0], 403)
        replay = request(app)[1]
        self.assertEqual(first["path"], replay["path"])
        self.assertEqual(replay["url"], "renewed")
        self.fal.submit.assert_called_once()
        self.r2.store.assert_called_once()
        self.assertEqual(len(self.rows()), 1)

    def test_failed_status(self):
        from providers import GenerationFailed

        fal = Fal(ENV)
        fal.read = Mock(return_value={"status": "FAILED"})
        with self.assertRaises(GenerationFailed):
            fal.result(ticket("fake"))
        fal.read.assert_called_once()

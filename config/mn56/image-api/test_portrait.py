import json
import multiprocessing
import sqlite3
import struct
import tempfile
import unittest
import zlib
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

import images
from portrait import CHECKS, MockProvider, PortraitV1, QUEUE
from portrait_ledger import KST, Ledger, MODELS
from service import build_app
from test_service import ENV, TOKENS, request

NOW = int(datetime(2027, 2, 1, tzinfo=KST).timestamp())
PARTS = ("synthetic", "pose", "expression", "background")
GOOD = dict.fromkeys(CHECKS, True)


def synthetic(width):
    header = struct.pack(">IIBBBBB", width, 1024, 8, 2, 0, 0, 0)
    pixels = zlib.compress(bytes((1 + width * 3) * 1024))
    return (images.PNG_SIGNATURE + images._chunk(b"IHDR", header)
            + images._chunk(b"IDAT", pixels) + images._chunk(b"IEND", b""))


REF, OUTPUT = synthetic(2048), synthetic(1024)


def job(i=0, **changes):
    return {**dict(persona_id=f"p{i}", appearance_version=1, attempt=1,
                   approval_id="g", input_ref="r"), **changes}


def fixture(model=MODELS[0], **changes):
    url = QUEUE + model + "/requests/id"
    return {**dict(status="completed", request_id="id", status_url=url + "/status",
                   response_url=url, images=[OUTPUT]), **changes}


def worker(args):
    path, i = args
    provider = MockProvider(fixture())
    port = PortraitV1(Ledger(path), {"r": PARTS}, REF, provider, simulate=True, clock=lambda: NOW)
    return port.generate(job(i)), provider.submissions


class PortraitTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = self.root / "ledger.db"
        self.db = Ledger(self.path)
        self.provider = MockProvider(fixture())
        self.now = NOW
        self.port = PortraitV1(self.db, {"r": PARTS}, REF, self.provider,
                               simulate=True, clock=lambda: self.now)

    def grant(self, name="g", **changes):
        options = dict(starts=NOW-10, expires=NOW+10, pictures=6, amount=100, ceiling=10)
        self.db.register(name, [(f"p{i}", v, "r", 2) for i in range(45) for v in (1, 2)],
                         **{**options, **changes})

    def rows(self, query="SELECT state FROM jobs"):
        with closing(self.db.connect()) as db:
            return db.execute(query).fetchall()

    def race(self, indices, expected):
        with ProcessPoolExecutor(5, mp_context=multiprocessing.get_context("spawn")) as pool:
            results = list(pool.map(worker, [(self.path, i) for i in indices], timeout=45))
        self.assertEqual(sum(n for _, n in results), expected)
        self.assertEqual(results.count(("quarantine", 1)), expected)
        self.assertEqual(self.rows("SELECT count(*),sum(cost) FROM jobs"), [(expected, expected*10)])

    def test_six_of_forty_five_across_processes(self):
        self.db.initialize(100, 1000)
        self.grant()
        self.race(range(45), 6)
        with self.assertRaises(sqlite3.IntegrityError):
            self.grant(pictures=45)
        self.assertEqual(worker((self.path, 44))[1], 0)
        self.assertEqual(self.port.generate(job(1, appearance_version=2)), "default_notify")
        self.assertEqual(self.provider.submissions, 0)

    def test_money_first_and_duplicate_races(self):
        self.db.initialize(100, 1000)
        self.grant(amount=29)
        self.race(range(12), 2)

    def test_duplicate_processes(self):
        self.db.initialize(100, 1000)
        self.grant()
        self.race([0]*8, 1)

    def test_person_month_across_grants_versions_and_kst(self):
        self.db.initialize(10, 20)
        self.grant()
        self.now -= 1
        send = self.port.generate
        self.assertEqual(send(job()), "quarantine")
        self.assertEqual(send(job(1, approval_id="new")), "default_notify")
        self.grant("new")
        self.assertEqual(send(job(approval_id="new", appearance_version=2)), "default_notify")
        self.assertEqual(send(job(1, approval_id="new")), "quarantine")
        self.assertEqual(send(job(2)), "default_notify")
        self.now += 1
        self.assertEqual(send(job(2)), "quarantine")
        self.assertEqual(send(job(appearance_version=2)), "default_notify")
        self.assertEqual(self.provider.submissions, 3)

    def test_off_scope_expiry_and_invalid_limits(self):
        self.db.initialize(100, 100)
        self.assertEqual(PortraitV1(self.db, {}, REF, self.provider).generate(job()), "off")
        for value in (True, None, 0, -1, 1.1, 2**63):
            with self.assertRaises(ValueError):
                self.grant(ceiling=value)
        self.grant()
        for changes in (dict(attempt=True), dict(attempt=2), dict(persona_id="outside"),
                        dict(appearance_version=3), dict(input_ref="../r"), dict(amount=1000),
                        dict(model=MODELS[1]), dict(approval_id="absent"), dict(ceiling=1)):
            self.assertEqual(self.port.generate(job(**changes)), "default_notify")
        for self.now in (NOW-11, NOW+10):
            self.assertEqual(self.port.generate(job()), "default_notify")
        self.now = NOW
        self.db.revoke("g")
        self.assertEqual(self.port.generate(job()), "default_notify")
        self.assertEqual(self.rows(), [])
        self.assertEqual(self.provider.submissions, 0)

    def test_strict_envelope_and_private_review(self):
        self.db.initialize(100, 100)
        self.grant(model=MODELS[1])
        self.provider.reply = fixture(MODELS[1])
        with patch.object(self.provider, "_fixture", wraps=self.provider._fixture) as capture:
            self.assertEqual(self.port.generate(job()), "quarantine")
        url, slot, headers, body = capture.call_args.args[0]
        self.assertEqual((url, slot), (QUEUE + MODELS[1], "FAL_PORTRAIT_KEY"))
        self.assertEqual(headers, {"X-Fal-No-Retry": "1", "X-Fal-Store-IO": "0",
                                   "X-Fal-Object-Lifecycle-Preference": '{"expiration_duration_seconds":3600}'})
        self.assertEqual(len(body.pop("image_urls")), 1)
        self.assertIn(" ".join(PARTS), body.pop("prompt"))
        self.assertEqual(body, dict(image_size=dict(width=1024, height=1024), quality="high",
                                    reasoning_effort="medium", enable_safety_checker=True,
                                    background="opaque", output_format="png", num_images=1))
        self.assertEqual(self.port.review(job(), safe=1, quality=GOOD), "default_notify")
        self.assertFalse(self.rows("SELECT * FROM previews"))
        self.assertEqual(self.port.review(job(), safe=True, quality=GOOD), "private_preview")
        self.assertTrue(self.rows("SELECT avatar FROM previews")[0][0].startswith("private/"))
        self.assertNotIn(b"synthetic", self.path.read_bytes())

    def test_redraw_once(self):
        self.db.initialize(100, 100)
        self.grant()
        self.provider.reply = fixture(has_nsfw_concepts=[False])
        bad = dict(GOOD, crop=False)
        for a, status in ((1, "redraw"), (2, "default_notify")):
            j = job(attempt=a)
            with patch.object(self.provider, "_fixture", wraps=self.provider._fixture) as capture:
                self.assertEqual(self.port.generate(j), "review")
            if a == 2:
                self.assertTrue(capture.call_args.args[0][-1]["prompt"].endswith(CHECKS["crop"]))
            self.assertEqual(self.port.review(j, safe=True, quality=bad), status)
        self.assertEqual(self.port.generate(job(attempt=3)), "default_notify")
        self.assertEqual(self.rows("SELECT sum(cost) FROM jobs"), [(20,)])
        self.assertEqual(self.provider.submissions, 2)

    def test_redraw_charged_before_submit(self):
        self.db.initialize(100, 100)
        self.grant(amount=10)
        self.port.generate(job())
        self.port.review(job(), safe=True, quality=dict(GOOD, hands=False))
        self.assertEqual(self.port.generate(job(attempt=2)), "default_notify")
        self.assertEqual(self.provider.submissions, 1)

    def test_unknown_refused_fail_closed(self):
        self.db.initialize(200, 200)
        self.grant(pictures=12, amount=120)
        with patch.object(self.provider, "_fixture", side_effect=TimeoutError("private")):
            self.assertEqual(self.port.generate(job()), "default_notify")
        for i, reply in enumerate(({"status": "refused"}, fixture(has_nsfw_concepts=[True]),
                                   fixture(images=[REF]), fixture(images=[OUTPUT, OUTPUT]),
                                   fixture(status_url=fixture()["status_url"] + "?signed"),
                                   fixture(response_url=fixture()["response_url"].replace("flare", "sunburst")),
                                   fixture(images=[OUTPUT+b"x"]), fixture(error="private")), 1):
            self.provider.reply = reply
            self.assertEqual(self.port.generate(job(i)), "default_notify")
            self.assertEqual(self.port.review(job(i), safe=True, quality=GOOD), "default_notify")
            self.assertEqual(worker((self.path, i))[1], 0)
        self.assertEqual(worker((self.path, 0))[1], 0)
        self.assertEqual(self.rows("SELECT sum(cost) FROM jobs"), [(90,)])
        self.provider.reply = fixture(has_nsfw_concepts=[0])
        self.assertEqual(self.port.generate(job(9)), "quarantine")
        self.assertEqual(self.port.review(job(9), safe=False, quality=GOOD), "default_notify")
        self.assertEqual(self.port.generate(job(9, attempt=2)), "default_notify")

    def test_reference_and_legacy_gate(self):
        self.db.initialize(100, 100)
        self.grant()
        self.port.reference = OUTPUT
        self.assertEqual(self.port.generate(job()), "default_notify")
        self.assertFalse(self.rows())
        app = build_app(dict(ENV, STATE_DIRECTORY=str(self.root), IMAGE_CALLERS=json.dumps(TOKENS),
                             IMAGE_BLOCKLIST=str(Path("blocklist.example.json").resolve()),
                             IMAGE_REFERENCE_ENABLED="true", IMAGE_REFERENCES=json.dumps({"r": "a"*64})))
        with patch.object(app.fal, "read") as read, patch.object(app.fal, "submit") as submit:
            for fields in (dict(prompt="portrait"), dict(prompt="인물", look="none"),
                           dict(prompt="badge", reference_id="r"),
                           dict(prompt=None, mode="template", template="example-profile"),
                           dict(prompt=None, mode="template", template="badge", text="portrait")):
                self.assertEqual(request(app, **fields)[0], 400)
            read.assert_not_called()
            submit.assert_not_called()
        for name in ("badge", "profile-frame"):
            self.assertTrue(app.policy.permits_artwork(images.TemplateRequest(name)))

    def test_raw_lora_submission_and_both_artwork_templates(self):
        from providers import Fal, MODEL
        fal = Fal(ENV)
        with patch.object(fal, "_request") as transport:
            with self.assertRaises(ValueError):
                fal.submit(images.Plan("portrait", "square_hd", 7))
            with self.assertRaises(ValueError):
                fal.read(QUEUE + MODEL, {"prompt": "portrait"})
            transport.assert_not_called()
        specs = {name: images.Template("square_hd", (name,), {k: ("blue",) for k in images.AXES})
                 for name in ("badge", "profile-frame")}
        policy = images.Policy(images.Blocklist((), ()), templates=specs)
        with self.assertRaises(images.Rejected):
            policy.plan(images.FreeRequest("portrait"))
        for name in specs:
            plan = policy.plan(images.TemplateRequest(name))
            with patch.object(fal, "_request", return_value={
                "request_id": "id", "status_url": QUEUE + MODEL + "/requests/id/status",
                "response_url": QUEUE + MODEL + "/requests/id",
            }) as transport:
                fal.submit(plan)
                self.assertIn(name, transport.call_args.args[1]["prompt"])

    def test_one_attempt_only_and_failure_spends_last_slot(self):
        self.db.initialize(100, 100)
        self.db.register("g", [("p0", 1, "r", 1), ("p1", 1, "r", 1), ("p2", 1, "r", 1)],
                         starts=NOW, expires=NOW+5, pictures=2, amount=100, ceiling=10)
        self.port.generate(job())
        self.assertEqual(self.port.review(job(), safe=True, quality=dict(GOOD, face=False)),
                         "default_notify")
        self.assertEqual(self.port.generate(job(attempt=2)), "default_notify")
        with patch.object(self.provider, "_fixture", side_effect=RuntimeError("private")):
            self.assertEqual(self.port.generate(job(1)), "default_notify")
        self.assertEqual(worker((self.path, 2))[1], 0)
        self.assertEqual(self.provider.submissions, 2)

    def test_missing_ledger_and_changed_approval_do_not_replay(self):
        self.assertEqual(self.port.generate(job()), "default_notify")
        self.assertFalse(self.path.exists())
        self.db.initialize(100, 100)
        self.grant()
        self.grant("new")
        self.assertEqual(self.port.generate(job()), "quarantine")
        self.assertEqual(self.port.generate(job(approval_id="new")), "default_notify")
        self.assertEqual(self.provider.submissions, 1)

    def test_month_change_does_not_renew_grant_or_redraw(self):
        self.db.initialize(100, 100)
        self.grant(pictures=1)
        self.now = NOW - 1
        self.assertEqual(self.port.generate(job()), "quarantine")
        self.assertEqual(self.port.review(job(), safe=True, quality=dict(GOOD, style=False)), "redraw")
        self.now = NOW
        for j in (job(attempt=2), job(1), job(appearance_version=2)):
            self.assertEqual(self.port.generate(j), "default_notify")
        self.assertEqual(self.provider.submissions, 1)

    def test_approval_scope_and_missing_bound(self):
        self.db.initialize(100, 100)
        self.grant()
        self.port.inputs["other"] = PARTS
        self.assertEqual(self.port.generate(job(input_ref="other")), "default_notify")
        with closing(self.db.connect()) as db, db:
            db.execute("UPDATE grants SET ceiling=NULL")
        self.assertEqual(self.port.generate(job()), "default_notify")
        self.assertFalse(self.rows())
        self.assertEqual(self.provider.submissions, 0)

    def test_no_sensitive_errors_or_output(self):
        import io
        from contextlib import redirect_stderr, redirect_stdout
        self.db.initialize(100, 100)
        self.grant()
        captured = io.StringIO()
        with redirect_stdout(captured), redirect_stderr(captured), patch.object(
            self.provider, "_fixture", side_effect=TimeoutError("synthetic-private-url")
        ):
            self.assertEqual(self.port.generate(job()), "default_notify")
        self.assertEqual(captured.getvalue(), "")
        self.assertNotIn(b"synthetic", self.path.read_bytes())

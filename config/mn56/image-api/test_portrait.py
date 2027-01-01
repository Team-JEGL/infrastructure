import json
import multiprocessing
import os
import secrets
import sqlite3
import struct
import tempfile
import unittest
import zlib
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing, contextmanager
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

import images
import portrait_ledger as authority
from portrait import CHECKS, MockProvider, PortraitV1, QUEUE
from portrait_ledger import KST, Ledger, MODELS, identifier, positive, require
from service import build_app
from test_service import ENV, TOKENS, request

NOW = int(datetime(2027, 2, 1, tzinfo=KST).timestamp())
PARTS = ("synthetic", "pose", "expression", "background")
GOOD = dict.fromkeys(CHECKS, True)


def synthetic(width, pixel=0):
    header = struct.pack(">IIBBBBB", width, 1024, 8, 2, 0, 0, 0)
    pixels = zlib.compress((b"\0" + bytes([pixel]) * (width * 3)) * 1024)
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


class FixtureAuthority(Ledger):
    """Only synthetic tests can provision a new ledger or register grants."""
    def initialize(self, person_usd_micro, month_usd_micro):
        require(positive(person_usd_micro) and positive(month_usd_micro))
        require(authority.DATABASE.is_relative_to(Path(tempfile.gettempdir()).resolve())
                and authority.PIN.parent == authority.DATABASE.parent)
        require(not authority.PIN.exists())
        path = authority.DATABASE
        path.touch(mode=0o600, exist_ok=False)
        instance = secrets.token_hex(32)
        with closing(sqlite3.connect(path.as_uri() + "?mode=rw", uri=True)) as db, db:
            db.executescript("""
                CREATE TABLE authority(instance TEXT NOT NULL);
                CREATE TABLE originals(p TEXT,v INTEGER,a INTEGER,ref TEXT UNIQUE NOT NULL,
                    png BLOB NOT NULL, PRIMARY KEY(p,v,a));
                CREATE TABLE previews(p TEXT,v INTEGER,a INTEGER,cutout TEXT,avatar TEXT,
                    original_ref TEXT NOT NULL,profile_ref TEXT UNIQUE,profile_png BLOB,
                    CHECK((profile_ref IS NULL) = (profile_png IS NULL)),
                    PRIMARY KEY(p,v,a));
                CREATE TABLE limits(person INTEGER, monthly INTEGER);
                CREATE TABLE grants(id TEXT PRIMARY KEY, starts INTEGER, expires INTEGER,
                    pictures INTEGER, amount INTEGER, ceiling INTEGER, model TEXT, active INTEGER);
                CREATE TABLE scope(g TEXT, p TEXT, v INTEGER, ref TEXT, attempts INTEGER,
                    PRIMARY KEY(g,p,v));
                CREATE TABLE jobs(p TEXT, v INTEGER, a INTEGER, g TEXT, ref TEXT,
                    month TEXT, cost INTEGER, state TEXT, reason TEXT,
                    PRIMARY KEY(p,v,a));
            """)
            db.execute("INSERT INTO authority VALUES(?)", (instance,))
            db.execute("INSERT INTO limits VALUES(?,?)", (person_usd_micro, month_usd_micro))

        with authority.PIN.open("x") as target:
            target.write(authority.identity() + instance)
        authority.PIN.chmod(0o400)

    def register(self, grant, scope, *, starts, expires, pictures, amount, ceiling,
                 model=MODELS[0]):
        """Trusted fixture setup only. No replace/upsert or implicit grant creation."""
        require(identifier(grant) and model in MODELS and scope
                and all(map(positive, (starts, expires, pictures, amount, ceiling)))
                and starts < expires)
        with closing(self.connect()) as db, db:
            db.execute("INSERT INTO grants VALUES(?,?,?,?,?,?,?,1)",
                       (grant, starts, expires, pictures, amount, ceiling, model))
            for p, v, ref, attempts in scope:
                require(identifier(p) and positive(v) and identifier(ref)
                        and positive(attempts) and attempts <= 2)
                db.execute("INSERT INTO scope VALUES(?,?,?,?,?)", (grant, p, v, ref, attempts))

    def revoke(self, grant):
        with closing(self.connect()) as db, db:
            db.execute("UPDATE grants SET active=0 WHERE id=?", (grant,))


@contextmanager
def isolated(path):
    with (patch.object(authority, "DATABASE", path),
          patch.object(authority, "PIN", path.parent / "pin"),
          patch.object(authority, "PIN_OWNER", os.geteuid())):
        yield


def worker(args):
    path, i = args
    provider = MockProvider(fixture())
    port = PortraitV1({"r": PARTS}, REF, provider, simulate=True)
    with isolated(path), patch.object(authority, "time", return_value=NOW):
        return port.generate(job(i)), provider.submissions


class PortraitTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = self.root / "ledger.db"
        self.enterContext(isolated(self.path))
        self.db = FixtureAuthority()
        self.provider = MockProvider(fixture())
        self.now = NOW
        self.enterContext(patch.object(authority, "time", side_effect=lambda: self.now))
        self.port = PortraitV1({"r": PARTS}, REF, self.provider, simulate=True)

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
        self.assertEqual(PortraitV1({}, REF, self.provider).generate(job()), "off")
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
        self.assertEqual(self.port.generate(job(9)), "default_notify")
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

    def test_fixed_execution_authority(self):
        self.db.initialize(100, 100)
        self.grant(pictures=1)
        self.assertEqual(self.port.generate(job()), "quarantine")
        with self.assertRaises(TypeError):
            Ledger(self.root / "other.db")
        with self.assertRaises(TypeError):
            PortraitV1({}, REF, self.provider, ledger=self.db)
        self.assertFalse(hasattr(Ledger(), "initialize"))
        self.assertFalse(hasattr(Ledger(), "register"))
        with self.assertRaises(ValueError):
            self.db.initialize(100, 100)
        with patch.dict(os.environ, {"STATE_DIRECTORY": str(self.root / "other")}):
            self.assertEqual(worker((self.path, 1))[1], 0)
        self.assertEqual(self.port.generate(job(1, path="other")), "default_notify")
        backup = self.root / "saved"
        self.path.rename(backup)
        self.assertEqual(worker((self.path, 1))[1], 0)
        self.assertFalse(self.path.exists())
        with self.assertRaises(ValueError):
            self.db.initialize(100, 100)
        self.path.symlink_to(backup)
        self.assertEqual(worker((self.path, 1))[1], 0)
        self.path.unlink()
        backup.rename(self.path)
        authority.PIN.unlink()
        self.assertEqual(worker((self.path, 1))[1], 0)
        self.assertFalse(authority.PIN.exists())

    def test_replacement_rejected_even_after_restart(self):
        self.db.initialize(100, 100)
        self.grant(pictures=1)
        self.assertEqual(self.port.generate(job()), "quarantine")
        alternate = self.root / "other"
        alternate.mkdir(mode=0o700)
        other = alternate / self.path.name
        with isolated(other):
            self.db.initialize(100, 100)
            self.grant()
        with patch.object(authority, "DATABASE", other):
            self.assertEqual(self.port.generate(job(1)), "default_notify")
        # Same inode, different database instance.
        self.path.write_bytes(other.read_bytes())
        self.assertEqual(worker((self.path, 1))[1], 0)
        other.replace(self.path)
        self.assertEqual(worker((self.path, 1))[1], 0)
        self.assertEqual(self.provider.submissions, 1)

    def test_exact_legacy_result_lookup_never_creates_job(self):
        app = build_app(dict(ENV, STATE_DIRECTORY=str(self.root), IMAGE_CALLERS=json.dumps(TOKENS),
                             IMAGE_BLOCKLIST=str(Path(__file__).with_name("blocklist.example.json"))))
        digest = images.digest(images.FreeRequest("old portrait"))
        with closing(app.connect()) as db:
            db.execute("INSERT INTO jobs(caller,idem,digest,id,state) VALUES(?,?,?,?,?)",
                       ("backend", "one", digest, "fixture", "stored"))
        with patch.object(app.storage, "sign", return_value="private"), patch.object(
                app.fal, "submit") as submit, patch.object(app.fal, "read") as read:
            self.assertEqual(request(app, prompt="old portrait")[0], 200)
            self.assertEqual(request(app, prompt="old portrait", key="other")[0], 400)
            self.assertEqual(request(app, prompt="different")[0], 400)
            self.assertEqual(request(app, prompt="old portrait", token=TOKENS["system"])[0], 400)
            submit.assert_not_called()
            read.assert_not_called()
        with closing(app.connect()) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM jobs").fetchone()[0], 1)

    def test_pin_and_database_permissions(self):
        self.db.initialize(100, 100)
        self.grant()
        for target, mode in ((self.path, 0o640), (authority.PIN, 0o600)):
            old = target.stat().st_mode & 0o777
            target.chmod(mode)
            self.assertEqual(self.port.generate(job()), "default_notify")
            target.chmod(old)
        self.assertEqual(self.provider.submissions, 0)
        self.assertEqual(self.rows(), [])

    def test_lost_pin_after_reservation_stops_submission(self):
        self.db.initialize(100, 100)
        self.grant()
        original = Ledger.connect
        calls = 0

        def lose_pin(ledger):
            nonlocal calls
            calls += 1
            if calls == 2:
                authority.PIN.unlink()
            return original(ledger)

        with patch.object(Ledger, "connect", lose_pin):
            self.assertEqual(self.port.generate(job()), "default_notify")
        self.assertEqual(self.provider.submissions, 0)
        with closing(sqlite3.connect(self.path.as_uri() + "?mode=ro", uri=True)) as db:
            self.assertEqual(db.execute("SELECT cost,state FROM jobs").fetchall(), [(10, "unknown")])

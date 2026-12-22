import dataclasses
import io
import json
import sqlite3
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch

import images
from providers import LORA_TTL, R2, Fal, UnsafeContent
from service import Service, build_app
from test_service import ENV, PNG, TOKENS, request, service, ticket


class ModeTests(unittest.TestCase):
    def setUp(self):
        self.root = self.enterContext(tempfile.TemporaryDirectory())
        self.fal, self.r2 = Mock(), Mock()
        self.fal.submit.side_effect = (ticket(f"id{i}") for i in range(100))
        self.fal.result.return_value = PNG
        self.r2.sign.return_value = "private-url"

    def app(self, **overrides):
        return service(self.root, self.fal, self.r2, 600, 6, **overrides)

    def rows(self):
        with sqlite3.connect(Path(self.root) / "jobs.db") as db:
            return db.execute("SELECT caller,state,day,meta FROM jobs").fetchall()

    def test_template_round_trip(self):
        app = self.app()
        code, body = request(
            app, prompt=None, mode="template", template="T1", text="모자"
        )
        self.assertEqual(code, 200)
        meta = body["metadata"]
        self.assertIs(body["ai_generated"], True)
        self.assertEqual(
            (meta["template_id"], meta["style_id"], meta["lora_version"]),
            ("T1", "starlit", "v2-test"),
        )
        self.assertEqual(set(meta["composition"]), set(images.AXES))
        (plan,) = self.fal.submit.call_args.args
        self.assertEqual((plan.seed, plan.image_size), (meta["seed"], "portrait_4_3"))
        self.assertIn("ggyaal_starlit", plan.prompt)
        _path, stored, metadata = self.r2.store.call_args.args
        self.assertIn(b"MN56-Metadata", stored)
        self.assertEqual(
            (metadata["ai-generated"], metadata["seed"]), ("true", str(meta["seed"]))
        )
        self.assertEqual(json.loads(self.rows()[0][3]), meta)
        # Same key and body: same job, same seed and picks, no second submission.
        again = request(
            self.app(), prompt=None, mode="template", template="T1", text="모자"
        )[1]
        self.assertEqual(again["metadata"], meta)
        self.assertEqual(body["url_use"], "asset_ingest_only")
        code, _ = request(
            app, prompt=None, mode="template", template="T1", text="다른 모자"
        )
        self.assertEqual(code, 409)
        self.fal.submit.assert_called_once()

    def test_free_has_same_policy(self):
        code, body = request(self.app(), image_size="landscape_16_9")
        self.assertEqual(code, 200)
        self.assertEqual(
            (body["metadata"]["mode"], body["metadata"]["template_id"]), ("free", None)
        )
        (plan,) = self.fal.submit.call_args.args
        self.assertEqual(plan.prompt, "ggyaal_starlit, secret prompt")
        self.assertEqual(plan.image_size, "landscape_16_9")

    def test_blocked_before_ledger(self):
        app = self.app()
        with redirect_stdout(io.StringIO()) as out:
            for extra in (
                {"prompt": "F O R B I D D E N thing"},
                {"prompt": "a child, nude"},
                {
                    "prompt": None,
                    "mode": "template",
                    "template": "T1",
                    "text": "ｆｏｒｂｉｄｄｅｎ",
                },
            ):
                with self.subTest(extra=extra):
                    self.assertEqual(request(app, **extra), (400, {"error": "blocked"}))
        self.assertNotIn("orbid", out.getvalue())
        self.assertFalse(Path(self.root, "jobs.db").exists() and self.rows())
        self.fal.submit.assert_not_called()
        self.fal.ready.assert_not_called()

    def test_combined_template_prompt_blocked(self):
        templates = {
            "KID": images.Template(
                "square_hd",
                ("a child character portrait",),
                {axis: (axis + "-a", axis + "-b") for axis in images.AXES},
            )
        }
        app = self.app(
            blocklist=images.Blocklist(("forbidden",), (("child", "sexy"),)),
            templates=templates,
        )
        with redirect_stdout(io.StringIO()) as out:
            code, body = request(
                app, prompt=None, mode="template", template="KID", text="sexy outfit"
            )
        self.assertEqual((code, body), (400, {"error": "blocked"}))
        self.assertNotIn("sexy", out.getvalue())
        korean = self.app(
            blocklist=images.Blocklist.load(
                Path(__file__).with_name("blocklist.example.json")
            ),
            templates={
                "KR": dataclasses.replace(
                    templates["KID"], conditions=("아동 캐릭터 초상",)
                )
            },
        )
        code, body = request(
            korean, prompt=None, mode="template", template="KR", text="섹시 \u11a8"
        )
        self.assertEqual((code, body), (400, {"error": "blocked"}))
        self.assertFalse(self.rows())
        self.fal.submit.assert_not_called()

    def test_direct_generate_invariants(self):
        app = self.app()

        class Fake:
            mode = "free"
            prompt = "x"

            def __init__(self):
                self.image_size = {"width": 4096, "height": 4096}

            def user_text(self):
                return "x"

        for caller, key, req in (
            ("backend", "k", Fake()),
            ("backend", "k", "raw prompt"),
            ("backend\nforged 200", "k", images.FreeRequest("x")),
            ("nobody", "k", images.FreeRequest("x")),
            ("backend", "bad key\n", images.FreeRequest("x")),
            ("backend", None, images.FreeRequest("x")),
            (["backend"], "k", images.FreeRequest("x")),
        ):
            with self.subTest(caller=caller, key=key):
                with redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(app.generate(caller, key, req)[0], 400)
                self.assertNotIn("forged", out.getvalue())
        fal = Fal(ENV)
        fal.http = Mock()
        with self.assertRaises(ValueError):
            fal.submit(images.Plan("x", {"width": 4096, "height": 4096}, 1))
        fal.http.request.assert_not_called()
        self.assertFalse(self.rows())
        self.fal.submit.assert_not_called()

    def test_unknown_template(self):
        code, body = request(
            self.app(), prompt=None, mode="template", template="IMG-09"
        )
        self.assertEqual((code, body), (400, {"error": "unknown_template"}))
        self.assertFalse(self.rows())
        self.fal.submit.assert_not_called()

    def test_daily_limits(self):
        app = self.app(daily_caller=2, daily_total=3)
        backend, system = TOKENS["backend"], TOKENS["system"]
        with patch.object(images.Policy, "day", staticmethod(lambda: "2026-12-22")):
            self.assertEqual(request(app, key="a")[0], 200)
            self.assertEqual(request(app, key="b")[0], 200)
            self.assertEqual(request(app, key="c"), (429, {"error": "daily_limit"}))
            self.assertEqual(request(app, key="a")[0], 200)  # replay is not a new job
            self.assertEqual(request(app, key="a", token=system)[0], 200)
            self.assertEqual(request(app, key="b", token=system)[0], 429)  # total
        with patch.object(images.Policy, "day", staticmethod(lambda: "2026-12-23")):
            self.assertEqual(request(app, key="c", token=backend)[0], 200)
        self.assertEqual(self.fal.submit.call_count, 4)
        closed = self.app(daily_caller=0, daily_total=0)
        self.assertEqual(request(closed, key="z")[0], 429)

    def test_failed_and_unsafe_jobs_count(self):
        self.fal.result.side_effect = UnsafeContent
        app = self.app(daily_caller=1)
        self.assertEqual(request(app, key="a")[1]["state"], "unsafe")
        self.assertEqual(request(app, key="a")[0], 422)
        self.assertEqual(request(app, key="b")[0], 429)
        self.fal.result.assert_called_once()
        self.r2.store.assert_not_called()

    def test_fal_safety_report(self):
        fal = Fal(ENV)
        for output in (
            {
                "images": [{"url": "https://v3.fal.media/x"}],
                "has_nsfw_concepts": [True],
            },
            {"images": [{"url": "https://v3.fal.media/x"}]},
            {"images": [{"url": "https://v3.fal.media/x"}], "has_nsfw_concepts": []},
        ):
            fal.read = Mock(side_effect=[{"status": "COMPLETED"}, output])
            with self.subTest(output=output), self.assertRaises(UnsafeContent):
                fal.result(ticket("rid"))

    def test_lora_only_from_fal(self):
        for url in (
            "https://abc.r2.cloudflarestorage.com/bucket/adapter/model.safetensors",
            "http://v3.fal.media/files/x.safetensors",
            "https://user@v3.fal.media/files/x.safetensors",
            "https://v3.fal.media:8443/files/x.safetensors",
            "https://v3.fal.media/files/x.safetensors?X-Amz-Signature=1",
            "https://v3.fal.media.evil.example/x",
        ):
            with self.subTest(url=url):
                self.assertFalse(Fal({**ENV, "IMAGE_LORA": url}).ready())
        self.assertTrue(Fal(ENV).ready())

    def test_r2_lora_presigned_never_kept(self):
        r2 = R2(ENV)
        env = {
            **ENV,
            "IMAGE_LORA": "",
            "IMAGE_LORA_R2_KEY": "adapter/model.safetensors",
        }
        signed = []

        def signer(key):
            signed.append(r2.sign(key, LORA_TTL))
            return signed[-1]

        fal = Fal(env, signer)
        self.assertTrue(fal.ready())
        sent = []
        TICKET = json.dumps(ticket("rid1")).encode()

        def http(method, url, json=None, **kwargs):
            sent.append(json)
            data = {
                0: TICKET,
                1: b'{"status":"COMPLETED"}',
                2: b'{"images":[{"url":"https://v3.fal.media/o"}],"has_nsfw_concepts":[false]}',
            }.get(len(sent) - 1, PNG)
            r = Mock(status=200)
            r.__enter__ = Mock(return_value=r)
            r.__exit__ = Mock(return_value=False)
            r.read.return_value = data
            return r

        fal.http = Mock(request=Mock(side_effect=http))
        app = service(self.root, fal, self.r2, 600, 6)
        with redirect_stdout(io.StringIO()) as out:
            code, body = request(app)
            self.assertEqual(request(app)[0], 200)
        self.assertEqual(code, 200)
        (url,) = signed  # signed once, at the single submission
        lora = sent[0]["loras"][0]["path"]
        self.assertEqual(lora, url)
        self.assertIn("/private/adapter/model.safetensors?", url)
        self.assertIn("X-Amz-Expires=600", url)
        signature = url.split("X-Amz-Signature=")[1]
        with sqlite3.connect(Path(self.root) / "jobs.db") as db:
            dump = "\n".join(db.iterdump())
        db.close()
        stored = self.r2.store.call_args.args
        for where in (
            out.getvalue(),
            json.dumps(body),
            dump,
            repr(stored),
            repr(vars(fal)),
        ):
            self.assertNotIn(signature, where)
            self.assertNotIn("X-Amz", where)
        # A failed submission after signing must not leak the URL either.
        fal.http.request.side_effect = TimeoutError(url)
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(request(app, key="two")[1]["state"], "submission_unknown")
        self.assertNotIn(signature, out.getvalue())

    def test_lora_source_rules(self):
        base = {**ENV, "IMAGE_LORA": ""}
        sign = Mock(return_value="https://signed")
        for env, signer in (
            ({**ENV, "IMAGE_LORA_R2_KEY": "adapter/model.safetensors"}, sign),
            ({**base, "IMAGE_LORA_R2_KEY": "adapter/model.safetensors"}, None),
            ({**base, "IMAGE_LORA_R2_KEY": "../model.safetensors"}, sign),
            ({**base, "IMAGE_LORA_R2_KEY": "adapter/model.bin"}, sign),
            ({**base, "IMAGE_LORA_R2_KEY": "/adapter/model.safetensors"}, sign),
            (base, sign),
        ):
            with self.subTest(env=env, signer=signer):
                self.assertFalse(Fal(env, signer).ready())
        sign.assert_not_called()
        r2 = R2(ENV)
        for ttl in (0, 901, 600.0, True):
            with self.assertRaises(ValueError):
                r2.sign("adapter/model.safetensors", ttl)
        self.assertLessEqual(LORA_TTL, 900)

    def test_build_app_wires_r2_signer(self):
        env = {
            **ENV,
            "IMAGE_LORA": "",
            "IMAGE_LORA_R2_KEY": "adapter/model.safetensors",
            "STATE_DIRECTORY": self.root,
            "IMAGE_CALLERS": json.dumps(TOKENS),
            "IMAGE_BLOCKLIST": str(Path(__file__).with_name("blocklist.example.json")),
        }
        app = build_app(env)
        self.assertTrue(app.fal.ready())
        url = app.fal.signer("adapter/model.safetensors")
        self.assertIn("X-Amz-Expires=600", url)

    def test_old_schema_migrates(self):
        with sqlite3.connect(Path(self.root) / "jobs.db") as db:
            db.execute("""CREATE TABLE jobs(
                caller TEXT, idem TEXT, digest TEXT, id TEXT UNIQUE, cost INTEGER,
                state TEXT, fal_id TEXT UNIQUE, image BLOB,
                PRIMARY KEY(caller, idem))""")
            digest = images.digest(images.FreeRequest("secret prompt"))
            db.execute(
                "INSERT INTO jobs VALUES('backend','one',?,'old',6,'stored',NULL,NULL)",
                (digest,),
            )
        db.close()
        code, body = request(self.app())
        self.assertEqual((code, body["id"]), (200, "old"))
        self.assertNotIn("metadata", body)
        self.fal.submit.assert_not_called()


class StartupPolicyTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        here = Path(__file__).parent.resolve()
        self.env = {
            **ENV,
            "STATE_DIRECTORY": str(self.root),
            "IMAGE_CALLERS": json.dumps(TOKENS),
            "IMAGE_BLOCKLIST": str(here / "blocklist.example.json"),
            "IMAGE_TEMPLATES": str(here / "templates.example.json"),
            "IMAGE_STYLE_ID": "ggyaal-starlit",
            "IMAGE_LORA_VERSION": "v2",
            "IMAGE_LORA_TRIGGER": "ggyaal_starlit",
        }

    def test_defaults_closed(self):
        app = build_app(self.env)
        self.assertIsInstance(app, Service)
        self.assertEqual((app.budget, app.cost), (0, 0))
        self.assertEqual(app.policy.limits(), (0, 0))
        self.assertTrue(app.policy.ready())
        self.assertIn("EXAMPLE-PROFILE", app.policy.templates)

    def test_bad_policy_config_stops(self):
        bad = self.root / "bad.json"
        bad.write_text("{")
        for key, value in (
            ("IMAGE_BLOCKLIST", str(bad)),
            ("IMAGE_BLOCKLIST", str(self.root / "missing.json")),
            ("IMAGE_TEMPLATES", str(bad)),
            ("IMAGE_DAILY_TOTAL", "-1"),
            ("IMAGE_DAILY_PER_CALLER", "many"),
        ):
            with (
                self.subTest(key=key, value=value),
                self.assertRaisesRegex(SystemExit, "^Invalid service configuration$"),
            ):
                build_app({**self.env, key: value})

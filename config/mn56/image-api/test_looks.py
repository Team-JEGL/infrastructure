import hashlib
import json
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import Mock

import images
from service import build_app
from test_loras import BLEND_ENV, V2, http_replies
from test_service import ENV, TOKENS, request


class Looks(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.env = dict(BLEND_ENV, STATE_DIRECTORY=str(self.root), IMAGE_CALLERS=json.dumps(TOKENS),
                        IMAGE_BLOCKLIST=str(Path(__file__).with_name("blocklist.example.json")),
                        IMAGE_ARTWORK_SHA256=json.dumps({hashlib.sha256(b"secret prompt").hexdigest(): "badge"}),
                        IMAGE_STYLE_ID="example", IMAGE_LORA_TRIGGER="trigger",
                        IMAGE_DAILY_PER_CALLER="5", IMAGE_DAILY_TOTAL="5",
                        IMAGE_COST_CENTS="6", IMAGE_BUDGET_CENTS="6",
                        IMAGE_LOOKS='{"sample":{"v0002":0.65}}')

    def app(self):
        app = build_app(self.env)
        self.sent = []
        app.fal.http = Mock(request=Mock(side_effect=http_replies(self.sent)))
        app.storage.sign = Mock(return_value="temporary")
        app.storage.store = Mock()
        return app

    def test_chronicle_registration_and_style(self):
        prompt = "synthetic landscape"
        self.env.update(IMAGE_ARTWORK_SHA256=json.dumps({
            hashlib.sha256(prompt.encode()).hexdigest(): "chronicle-illustration"}),
            IMAGE_LOOKS='{"weak":{"v0001":0.5,"v0002":0.15},"other":{"v0001":0.5}}')
        app = self.app()
        approved = dict(prompt=prompt, look="weak", image_size="landscape_16_9")
        for override in (dict(prompt="profile"), dict(look="none"), dict(look="other"),
                         dict(image_size="square_hd"), dict(purpose="chronicle-illustration")):
            self.assertEqual(request(app, **{**approved, **override})[0], 400)
        self.assertEqual(request(app, prompt=prompt, image_size="landscape_16_9")[0], 400)
        self.assertEqual(request(app, prompt=None, mode="template", template="chronicle-illustration",
                                 look="weak")[0], 400)
        self.assertFalse(self.sent)
        self.assertEqual(request(app, **approved)[0], 200)
        self.assertEqual([entry["scale"] for entry in self.sent[0]["loras"]], [0.5, 0.15])
        self.assertEqual(self.sent[0]["image_size"], "landscape_16_9")

    def test_chronicle_weak_alias_is_not_enough(self):
        self.env["IMAGE_ARTWORK_SHA256"] = json.dumps({
            hashlib.sha256(b"synthetic").hexdigest(): "chronicle-illustration"})
        for looks in ("{}", '{"weak":{"v0001":0.5}}', '{"weak":{"v0001":0.5,"v0002":0.3}}'):
            self.env["IMAGE_LOOKS"] = looks
            app = self.app()
            self.assertEqual(request(app, prompt="synthetic", look="weak", image_size="landscape_16_9")[0], 400)
            self.assertFalse(self.sent)
        self.env["IMAGE_ARTWORK_SHA256"] = json.dumps({"a" * 64: "profile"})
        with self.assertRaises(SystemExit):
            self.app()

    def test_selection(self):
        app = self.app()
        code, result = request(app, look="sample")
        self.assertEqual(code, 200)
        self.assertEqual(self.sent[0]["loras"], [{"path": "temporary", "scale": 0.65}])
        self.assertEqual(app.storage.sign.call_args_list[0].args[0], V2)
        meta = result["metadata"]
        self.assertEqual(meta["look"], "sample")
        self.assertEqual(meta["loras"], [{"version": "v0002", "scale": 0.65}])
        self.assertNotIn("temporary", json.dumps(meta))
        _, png, obj = app.storage.store.call_args.args
        self.assertIn(json.dumps(meta, ensure_ascii=False, sort_keys=True).encode(), png)
        self.assertEqual(obj["look"], "sample")
        self.assertEqual(json.loads(obj["loras"]), meta["loras"])
        with closing(sqlite3.connect(self.root / "jobs.db")) as db:
            self.assertEqual(json.loads(db.execute("SELECT meta FROM jobs").fetchone()[0]), meta)
        self.assertEqual(request(app, look="sample")[1]["metadata"], meta)
        for kwargs in ({}, {"look": "none"}):
            self.assertEqual(request(app, **kwargs)[0], 409)
        self.assertEqual(request(app, key="two", look="none")[0], 403)
        self.assertEqual(len(self.sent), 4)

    def test_none(self):
        app = self.app()
        code, result = request(app, look="none")
        self.assertEqual(code, 200)
        self.assertEqual(self.sent[0]["loras"], [])
        self.assertEqual(self.sent[0]["prompt"], "secret prompt")
        self.assertEqual(result["metadata"]["look"], "none")
        self.assertEqual(result["metadata"]["loras"], [])
        self.assertEqual(app.storage.sign.call_count, 1)  # result only

    def test_legacy(self):
        for body in (dict(prompt="x", image_size="square_hd", mode="free"),
                     dict(template="T1", text="", mode="template")):
            old = hashlib.sha256(json.dumps(body, sort_keys=True).encode()).hexdigest()
            self.assertEqual(images.digest(images.parse(body)), old)
            self.assertNotEqual(images.digest(images.parse(dict(body, look="none"))), old)
        app = self.app()
        meta = request(app)[1]["metadata"]
        self.assertEqual(meta["look"], "default")
        self.assertEqual([item["scale"] for item in meta["loras"]], [0.8, 0.4])

        legacy = {k: v for k, v in meta.items() if k not in ("loras", "look")}
        with closing(sqlite3.connect(self.root / "jobs.db")) as db:
            db.execute("UPDATE jobs SET meta=?", (json.dumps(legacy),))
            db.commit()
        self.assertEqual(request(app)[1]["metadata"], legacy)
        self.assertEqual(len(self.sent), 4)

    def test_template(self):
        self.env["IMAGE_TEMPLATES"] = str(Path(__file__).with_name("templates.example.json"))
        path = self.root / "badge.json"
        spec = json.loads(Path(self.env["IMAGE_TEMPLATES"]).read_text())
        template = spec["templates"]["example-wide"]
        template["conditions"] = ["small badge"]
        spec["templates"] = {"badge": template}
        path.write_text(json.dumps(spec))
        self.env["IMAGE_TEMPLATES"] = str(path)
        app = self.app()
        fields = dict(prompt=None, mode="template", template="badge")
        self.assertEqual(request(app, look="missing", **fields)[0], 400)
        self.assertEqual(request(app, look="sample", **fields)[0], 200)
        self.assertTrue(self.sent[0]["prompt"].startswith("trigger, small badge"))
        self.assertEqual(self.sent[0]["loras"][0]["scale"], 0.65)
        self.assertEqual(request(app, look="none", **fields)[0], 409)

    def test_single(self):
        self.env.update(ENV, IMAGE_LORAS="", IMAGE_LORA_VERSION="v0002")
        app = self.app()
        self.assertEqual(request(app, look="sample")[0], 200)
        self.assertEqual(self.sent[0]["loras"], [{"path": ENV["IMAGE_LORA"], "scale": 0.65}])

    def test_rejections(self):
        app = self.app()
        for fields in ({"look": "missing"}, {"look": None}, {"look": {}}, {"look": ""},
                       {"loras": []}, {"scale": 1}, {"version": "v0001"}, {"path": "x"}):
            self.assertEqual(request(app, **fields)[0], 400)
        self.assertFalse(self.sent)
        self.assertEqual(request(app, look="none")[0], 200)

    def test_config(self):
        for value in ('{"x":{"new":1}}', '{"x":{"v0001":1,"v0001":2}}',
                      '{"none":{"v0001":1}}', '{"default":{"v0001":1}}', '{"x":{}}',
                      '{"x":{"v0001":true}}', '{"x":{"v0001":0}}', '{"x":{"v0001":2.1}}',
                      '{"x":{"v0001":0.123}}', '{"x":{"v0001":1,"path":1}}'):
            with self.subTest(value=value), self.assertRaises(SystemExit):
                build_app(dict(self.env, IMAGE_LOOKS=value))

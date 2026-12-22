"""IMAGE_LORAS: one style blending several R2 LoRAs, each with its own scale."""

import io
import json
import sqlite3
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch

import images
import preflight
from providers import LORA_TTL, R2, Fal, lora_label, parse_loras
from service import build_app
from test_preflight import response
from test_service import ENV, PNG, TOKENS, request, service, ticket

V1 = "ggyaal-illustrator/styles/first/v0001/adapter/model.safetensors"
V2 = "ggyaal-illustrator/styles/first/v0002/adapter/model.safetensors"
BLEND = f"v0001:0.8:{V1},v0002:0.4:{V2}"
BLEND_ENV = {**ENV, "IMAGE_LORA": "", "IMAGE_LORAS": BLEND}


def http_replies(sent):
    replies = [
        json.dumps(ticket("rid1")).encode(),
        b'{"status":"COMPLETED"}',
        b'{"images":[{"url":"https://v3.fal.media/o"}],"has_nsfw_concepts":[false]}',
    ]

    def http(method, url, json=None, **kwargs):
        sent.append(json)
        r = Mock(status=200)
        r.__enter__ = Mock(return_value=r)
        r.__exit__ = Mock(return_value=False)
        r.read.return_value = replies[len(sent) - 1] if len(sent) <= len(replies) else PNG
        return r

    return http


class ParseTests(unittest.TestCase):
    def test_valid(self):
        self.assertEqual(parse_loras(BLEND), [("v0001", 0.8, V1), ("v0002", 0.4, V2)])
        self.assertEqual(lora_label(parse_loras(BLEND)), "v0001:0.8+v0002:0.4")
        three = BLEND + ",v0003:2:other/model.safetensors"
        self.assertEqual(lora_label(parse_loras(three)), "v0001:0.8+v0002:0.4+v0003:2")
        self.assertEqual(lora_label(parse_loras(f"a:1.0:{V1},b:0.75:{V2}")), "a:1+b:0.75")

    def test_rejects(self):
        for text in (
            "",
            f"v0001:0.8:{V1}",  # one LoRA: use IMAGE_LORA_R2_KEY
            f"v0001:0:{V1},v0002:0.4:{V2}",  # scale must be > 0
            f"v0001:0.0:{V1},v0002:0.4:{V2}",
            f"v0001:-0.1:{V1},v0002:0.4:{V2}",
            f"v0001:2.01:{V1},v0002:0.4:{V2}",  # scale must be <= 2
            f"v0001:3:{V1},v0002:0.4:{V2}",
            f"v0001:0.805:{V1},v0002:0.4:{V2}",
            f"v0001:1e0:{V1},v0002:0.4:{V2}",
            f"v0001:nan:{V1},v0002:0.4:{V2}",
            f"v0001: 0.8:{V1},v0002:0.4:{V2}",
            f"v0001:0.8:{V1},v0001:0.4:{V2}",  # duplicate version
            f"v0001:0.8:{V1},v0002:0.4:{V1}",  # duplicate key
            f"v0001:0.8:{V1},v0002:0.4:{V2},c:1:c/m.safetensors,d:1:d/m.safetensors",
            f"v0001:0.8:{V1},v0002:0.4:../{V2}",
            f"v0001:0.8:{V1},v0002:0.4:/{V2}",
            f"v0001:0.8:{V1},v0002:0.4:model.bin",
            f"v0001:0.8:https://v3.fal.media/x.safetensors,v0002:0.4:{V2}",
            f"v0001:0.8:{V1},,v0002:0.4:{V2}",
            f"v0001:0.8:{V1};v0002:0.4:{V2}",
            f"v+1:0.8:{V1},v0002:0.4:{V2}",
            f"v0001:0.8:{V1}:x,v0002:0.4:{V2}",
        ):
            with self.subTest(text=text), self.assertRaises(ValueError):
                parse_loras(text)


class FalTests(unittest.TestCase):
    def setUp(self):
        self.root = self.enterContext(tempfile.TemporaryDirectory())
        self.storage = Mock()
        self.storage.sign.return_value = "private-url"

    def test_ready_rules(self):
        sign = Mock(return_value="https://signed")
        self.assertTrue(Fal(BLEND_ENV, sign).ready())
        for env, signer in (
            (BLEND_ENV, None),
            ({**BLEND_ENV, "IMAGE_LORA": ENV["IMAGE_LORA"]}, sign),
            ({**BLEND_ENV, "IMAGE_LORA_R2_KEY": V1}, sign),
            ({**BLEND_ENV, "IMAGE_LORAS": f"v0001:0:{V1},v0002:0.4:{V2}"}, sign),
            ({**BLEND_ENV, "IMAGE_LORAS": f"v0001:2.5:{V1},v0002:0.4:{V2}"}, sign),
            ({**BLEND_ENV, "IMAGE_LORAS": f"v0001:0.8:{V1}"}, sign),
            ({**BLEND_ENV, "IMAGE_MODEL": "fal-ai/flux-2"}, sign),
        ):
            with self.subTest(env=env, signer=signer):
                self.assertFalse(Fal(env, signer).ready())
        sign.assert_not_called()

    def test_payload_and_presigned_urls_never_kept(self):
        r2 = R2(ENV)
        signed = []

        def signer(key):
            signed.append(r2.sign(key, LORA_TTL))
            return signed[-1]

        fal = Fal(BLEND_ENV, signer)
        sent = []
        fal.http = Mock(request=Mock(side_effect=http_replies(sent)))
        app = service(self.root, fal, self.storage, 600, 6, lora_version="v0001:0.8+v0002:0.4")
        with redirect_stdout(io.StringIO()) as out:
            code, body = request(app)
        self.assertEqual(code, 200)
        self.assertEqual(len(signed), 2)  # one fresh URL per LoRA at the single submission
        loras = sent[0]["loras"]
        self.assertEqual(loras, [{"path": signed[0], "scale": 0.8}, {"path": signed[1], "scale": 0.4}])
        self.assertIn("/private/" + V1 + "?", signed[0])
        self.assertIn("/private/" + V2 + "?", signed[1])
        self.assertTrue(all("X-Amz-Expires=600" in url for url in signed))
        self.assertEqual(body["metadata"]["lora_version"], "v0001:0.8+v0002:0.4")
        with sqlite3.connect(Path(self.root) / "jobs.db") as db:
            dump = "\n".join(db.iterdump())
        db.close()
        for url in signed:
            signature = url.split("X-Amz-Signature=")[1]
            for where in (out.getvalue(), json.dumps(body), dump, repr(vars(fal))):
                self.assertNotIn(signature, where)

    def test_single_lora_unchanged(self):
        sent = []
        fal = Fal(ENV)
        fal.http = Mock(request=Mock(side_effect=http_replies(sent)))
        app = service(self.root, fal, self.storage, 600, 6)
        with redirect_stdout(io.StringIO()):
            self.assertEqual(request(app)[0], 200)
        self.assertEqual(sent[0]["loras"], [{"path": ENV["IMAGE_LORA"], "scale": 1}])
        sign = Mock(return_value="https://signed")
        fal = Fal({**ENV, "IMAGE_LORA": "", "IMAGE_LORA_R2_KEY": V1}, sign)
        self.assertEqual(fal.lora_list(), [{"path": "https://signed", "scale": 1}])
        sign.assert_called_once_with(V1)


class PolicyTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        here = Path(__file__).parent.resolve()
        self.env = {
            **ENV,
            "STATE_DIRECTORY": str(self.root),
            "IMAGE_CALLERS": json.dumps(TOKENS),
            "IMAGE_BLOCKLIST": str(here / "blocklist.example.json"),
            "IMAGE_STYLE_ID": "ggyaal-starlit",
            "IMAGE_LORA_TRIGGER": "ggyaal_starlit",
        }

    def test_lora_version_shows_combination(self):
        for configured in ("", "v0001:0.8+v0002:0.4"):
            env = {**self.env, "IMAGE_LORA": "", "IMAGE_LORAS": BLEND, "IMAGE_LORA_VERSION": configured}
            policy = images.Policy.from_env(env)
            self.assertEqual(policy.lora_version, "v0001:0.8+v0002:0.4")
            self.assertTrue(policy.ready())
        meta = {"mode": "free", "style_id": "s", "lora_version": "v0001:0.8+v0002:0.4", "seed": 1,
                "template_id": None}
        metadata = images.Policy.object_metadata(meta)
        self.assertEqual(metadata["lora-version"], "v0001:0.8+v0002:0.4")
        self.assertTrue(metadata["lora-version"].isascii())

    def test_conflicting_or_invalid_blend_not_ready(self):
        for loras, configured in ((BLEND, "v0001"), (f"v0001:0:{V1},v0002:0.4:{V2}", ""),
                                  (f"v0001:0.8:{V1}", "")):
            with self.subTest(loras=loras, configured=configured):
                env = {**self.env, "IMAGE_LORA": "", "IMAGE_LORAS": loras, "IMAGE_LORA_VERSION": configured}
                policy = images.Policy.from_env(env)
                self.assertEqual(policy.lora_version, "")
                self.assertFalse(policy.ready())

    def test_single_version_unchanged(self):
        policy = images.Policy.from_env({**self.env, "IMAGE_LORA_VERSION": "v0001"})
        self.assertEqual(policy.lora_version, "v0001")
        self.assertTrue(policy.ready())
        # A combination label never passes as a single configured version without IMAGE_LORAS.
        policy = images.Policy.from_env({**self.env, "IMAGE_LORA_VERSION": "v0001:0.8+v0002:0.4"})
        self.assertEqual(policy.lora_version, "")
        self.assertFalse(policy.ready())

    def test_build_app_wires_signer_for_blend(self):
        env = {**self.env, "IMAGE_LORA": "", "IMAGE_LORAS": BLEND}
        with patch("service.R2") as storage:
            storage.return_value.sign.return_value = "https://signed"
            app = build_app(env)
        self.assertTrue(app.fal.ready())
        self.assertEqual(app.policy.lora_version, "v0001:0.8+v0002:0.4")
        self.assertEqual([item["scale"] for item in app.fal.lora_list()], [0.8, 0.4])
        self.assertEqual([c.args for c in storage.return_value.sign.call_args_list], [(V1, LORA_TTL), (V2, LORA_TTL)])


class PreflightTests(unittest.TestCase):
    def setUp(self):
        self.conn = self.enterContext(patch("preflight.http.client.HTTPSConnection")).return_value
        self.conn.getresponse.side_effect = lambda: Mock(status=401)
        self.r2 = self.enterContext(patch("preflight.R2")).return_value.client
        preflight.R2.return_value.bucket = ENV["R2_BUCKET"]
        self.r2.head_bucket.return_value = response(200)

    def test_every_key_checked(self):
        self.r2.head_object.return_value = response(200)
        self.assertEqual(preflight.check(BLEND_ENV)["lora_object"], "present")
        self.assertEqual([c.kwargs["Key"] for c in self.r2.head_object.call_args_list], [V1, V2])

    def test_any_missing_key(self):
        self.r2.head_object.side_effect = [response(200), response(404)]
        self.assertEqual(preflight.check(BLEND_ENV)["lora_object"], "not_found")

    def test_invalid_blend(self):
        for env in ({**BLEND_ENV, "IMAGE_LORA_R2_KEY": V1},
                    {**BLEND_ENV, "IMAGE_LORAS": f"v0001:9:{V1},v0002:0.4:{V2}"}):
            with self.subTest(env=env):
                self.assertEqual(preflight.check(env)["lora_object"], "invalid_key")
        self.r2.head_object.assert_not_called()


if __name__ == "__main__":
    unittest.main()

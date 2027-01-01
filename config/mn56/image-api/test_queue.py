"""Explicit FLUX.2 generation settings and fal-issued queue URLs."""

import hashlib
import io
import json
import sqlite3
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import Mock

import images
from providers import GENERATION, Fal, generation, queue_ticket
from service import build_app
from test_service import ENV, PNG, request, service, ticket


def response(data, status=200):
    r = Mock(status=status)
    r.__enter__ = Mock(return_value=r)
    r.__exit__ = Mock(return_value=False)
    r.read.return_value = data
    return r


def r2():
    return Mock(sign=Mock(return_value="private-url"))


class GenerationTests(unittest.TestCase):
    def test_defaults_sent_and_recorded(self):
        self.assertEqual(
            generation({}),
            {
                "num_inference_steps": 28,
                "guidance_scale": 2.5,
                "acceleration": "regular",
                "enable_prompt_expansion": False,
            },
        )
        root = self.enterContext(tempfile.TemporaryDirectory())
        fal = Fal(ENV)
        fal.http = Mock()
        fal.http.request.side_effect = [
            response(json.dumps(ticket("g1")).encode(), 202),
            response(b'{"status":"COMPLETED"}'),
            response(
                b'{"images":[{"url":"https://v3.fal.media/o"}],'
                b'"has_nsfw_concepts":[false]}'
            ),
            response(PNG),
        ]
        code, body = request(service(root, fal, r2(), 600, 6))
        self.assertEqual(code, 200)
        self.assertNotIn("X-Fal-Object-Lifecycle-Preference",
                         fal.http.request.call_args_list[0].kwargs["headers"])
        sent = fal.http.request.call_args_list[0].kwargs["json"]
        for name, value in GENERATION.items():
            self.assertIs(type(sent[name]), type(value))
            self.assertEqual(sent[name], value)
        self.assertEqual(body["metadata"]["generation"], GENERATION)

    def test_env_overrides(self):
        params = generation(
            {
                "IMAGE_STEPS": "40",
                "IMAGE_GUIDANCE": "3.5",
                "IMAGE_ACCELERATION": "none",
                "IMAGE_PROMPT_EXPANSION": "true",
            }
        )
        self.assertEqual(
            params,
            {
                "num_inference_steps": 40,
                "guidance_scale": 3.5,
                "acceleration": "none",
                "enable_prompt_expansion": True,
            },
        )
        plan = images.Policy(
            images.Blocklist((), ()), "s", "v", "t", generation=params,
            artwork={hashlib.sha256(b"x").hexdigest(): "badge"}
        ).plan(images.FreeRequest("x"))
        self.assertEqual((plan.params, plan.meta["generation"]), (params, params))
        # The stored copy must not alias the policy's dict.
        self.assertIsNot(plan.params, params)

    def test_invalid_settings(self):
        for key, value in (
            ("IMAGE_STEPS", "3"),
            ("IMAGE_STEPS", "51"),
            ("IMAGE_STEPS", "28.0"),
            ("IMAGE_STEPS", "-1"),
            ("IMAGE_GUIDANCE", "20.5"),
            ("IMAGE_GUIDANCE", "nan"),
            ("IMAGE_GUIDANCE", "1e1"),
            ("IMAGE_ACCELERATION", "fast"),
            ("IMAGE_PROMPT_EXPANSION", "yes"),
            ("IMAGE_PROMPT_EXPANSION", "True"),
        ):
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                generation({key: value})

    def test_bad_settings_stop_startup(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        env = {
            **ENV,
            "STATE_DIRECTORY": str(root),
            "IMAGE_CALLERS": json.dumps({"backend": "a" * 32}),
            "IMAGE_BLOCKLIST": str(
                Path(__file__).parent.resolve() / "blocklist.example.json"
            ),
        }
        self.assertEqual(build_app(env).policy.generation, GENERATION)
        for key, value in (("IMAGE_STEPS", "0"), ("IMAGE_ACCELERATION", "turbo")):
            with (
                self.subTest(key=key),
                self.assertRaisesRegex(SystemExit, "^Invalid service configuration$"),
            ):
                build_app({**env, key: value})

    def test_submit_rejects_bad_params(self):
        fal = Fal(ENV)
        fal.http = Mock()
        for params in (
            {},
            {**GENERATION, "num_inference_steps": 100},
            {**GENERATION, "guidance_scale": "2.5"},
            {**GENERATION, "enable_prompt_expansion": 0},
            {**GENERATION, "extra": 1},
        ):
            with self.subTest(params=params), self.assertRaises(ValueError):
                fal.submit(images.Plan("x", "square_hd", 1, {}, params))
        fal.http.request.assert_not_called()


class QueueUrlTests(unittest.TestCase):
    def test_accepts_fal_urls(self):
        for app in ("fal-ai/flux-2", "fal-ai/flux-2/lora"):
            self.assertEqual(queue_ticket(ticket("r-1", app)), ticket("r-1", app))
        # Extra keys fal adds (queue_position, logs...) are dropped.
        self.assertEqual(
            queue_ticket({**ticket("r"), "queue_position": 0}), ticket("r")
        )

    def test_rejects_other_urls(self):
        good = ticket("rid")
        base = good["response_url"]
        bad_responses = (
            "http://queue.fal.run/fal-ai/flux-2/lora/requests/rid",
            "https://queue.fal.run.evil.example/fal-ai/flux-2/lora/requests/rid",
            "https://evil.example/fal-ai/flux-2/lora/requests/rid",
            "https://user@queue.fal.run/fal-ai/flux-2/lora/requests/rid",
            "https://queue.fal.run:8443/fal-ai/flux-2/lora/requests/rid",
            "https://QUEUE.fal.run/fal-ai/flux-2/lora/requests/rid",
            "https://fal.run/fal-ai/flux-2/lora/requests/rid",
            base + "?x=1",
            base + "#f",
            "https://queue.fal.run/fal-ai/other/requests/rid",
            "https://queue.fal.run/fal-ai/flux-2/../x/requests/rid",
            "https://queue.fal.run/fal-ai/flux-2/%2e%2e/requests/rid",
            "https://queue.fal.run/fal-ai/flux-2/lora/requests/other",
            "https://queue.fal.run/fal-ai/flux-2/lora/requests/rid/extra",
            base + "?",
            base + "#",
            "https://queue.fal.run/fal-ai/flux-2/lora/requests/r\tid",
            "https://queue.fal.run/fal-ai/flux-2/lora/requests/rid\n",
            " " + base,
        )
        cases = [
            None,
            "rid",
            {"request_id": "rid"},
            {**good, "request_id": "../x"},
            {**good, "request_id": ".."},
            {**good, "request_id": 5},
            {**good, "status_url": base},
            {**good, "status_url": base + "/status?x"},
            {**good, "status_url": None},
            *(
                {**good, "response_url": r, "status_url": r + "/status"}
                for r in bad_responses
            ),
        ]
        for case in cases:
            with self.subTest(case=case), self.assertRaises(ValueError):
                queue_ticket(case)

    def test_submit_validates_before_storing(self):
        root = self.enterContext(tempfile.TemporaryDirectory())
        fal = Fal(ENV)
        evil = {
            "request_id": "rid",
            "status_url": "https://evil.example/fal-ai/flux-2/requests/rid/status",
            "response_url": "https://evil.example/fal-ai/flux-2/requests/rid",
        }
        fal.http = Mock(request=Mock(return_value=response(json.dumps(evil).encode())))
        with redirect_stdout(io.StringIO()):
            code, body = request(service(root, fal, r2(), 600, 6))
        self.assertEqual((code, body["state"]), (409, "submission_unknown"))
        fal.http.request.assert_called_once()  # never polled the foreign host

    def test_result_uses_stored_urls(self):
        root = self.enterContext(tempfile.TemporaryDirectory())
        fal = Fal(ENV)
        issued = ticket("q1")
        fal.http = Mock()
        fal.http.request.side_effect = [
            response(json.dumps({**issued, "queue_position": 3}).encode(), 202),
            response(b'{"status":"IN_QUEUE"}'),
        ]
        app = service(root, fal, r2(), 600, 6)
        self.assertEqual(request(app)[0], 202)
        with sqlite3.connect(Path(root) / "jobs.db") as db:
            (stored,) = db.execute("SELECT fal_queue FROM jobs").fetchone()
        db.close()
        self.assertEqual(json.loads(stored), issued)
        fal.http.request.side_effect = [
            response(b'{"status":"COMPLETED"}'),
            response(
                b'{"images":[{"url":"https://v3.fal.media/o"}],'
                b'"has_nsfw_concepts":[false]}'
            ),
            response(PNG),
        ]
        restarted = service(root, fal, r2(), 600, 6)
        self.assertEqual(request(restarted)[0], 200)
        urls = [c.args[1] for c in fal.http.request.call_args_list]
        self.assertEqual(
            urls[1:4],
            [issued["status_url"], issued["status_url"], issued["response_url"]],
        )

    def test_row_without_urls_is_not_guessed(self):
        root = self.enterContext(tempfile.TemporaryDirectory())
        fal = Fal(ENV)
        fal.http = Mock()
        fal.http.request.side_effect = [
            response(json.dumps(ticket("old")).encode(), 202),
            response(b'{"status":"IN_QUEUE"}'),
        ]
        self.assertEqual(request(service(root, fal, r2(), 600, 6))[0], 202)
        for tampered in (None, json.dumps({**ticket("old"), "status_url": "x"})):
            with sqlite3.connect(Path(root) / "jobs.db") as db:
                db.execute("UPDATE jobs SET fal_queue=?", (tampered,))
            db.close()
            fal.http.reset_mock()
            with self.subTest(tampered=tampered), redirect_stdout(io.StringIO()):
                code, body = request(service(root, fal, r2(), 600, 6))
                self.assertEqual((code, body["state"]), (503, "queued"))
                fal.http.request.assert_not_called()

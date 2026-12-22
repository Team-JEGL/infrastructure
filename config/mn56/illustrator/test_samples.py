"""sample-set: fixed-seed LoRA samples through the real CLI, worker socket and ledger."""
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

import admin
import manual
import samples
import test_manual
import transfer
from test_starlit import chunk

SET = "v0001-people-1"
PROMPTS = [
    "head-and-shoulders portrait of a young wizard girl with wavy brown hair and big sparkling eyes, "
    "warm scarf, holding a small lantern, night library background",
    "a small green goblin with white hair running through a sunny fantasy village market, blue sky, daytime",
    "full-body tall elf scholar in layered robes standing on a spiral staircase in a starlit library",
    "a fox explorer in a travel cloak reading a map in a flower meadow, afternoon sunlight",
    "a cat-eared girl and a friendly stone golem sharing tea under festival lanterns at night",
]
IDS = ["01", "02", "03", "04", "05"]


class Definition(unittest.TestCase):
    def test_repository_set(self):
        definition = samples.load(SET)
        self.assertEqual(definition["trigger"], "ggyaal_starlit")
        self.assertEqual([i["prompt"] for i in definition["images"]], PROMPTS)
        self.assertEqual([i["seed"] for i in definition["images"]], list(range(560101, 560106)))
        self.assertEqual(definition["conditions"], dict(
            lora_scale=1.0, width=1024, height=1024, output_format="png", num_images=1,
            num_inference_steps=28, guidance_scale=2.5, acceleration="regular",
            enable_prompt_expansion=False, enable_safety_checker=True))
        self.assertEqual(definition["price_limit_usd"], {"per_image": "0.03", "total": "0.15"})
        self.assertEqual(samples.full_prompt(definition, definition["images"][0]),
                         "ggyaal_starlit, " + PROMPTS[0])

    def test_invalid_definitions(self):
        base = samples.load(SET)
        bad = [
            lambda d: d["conditions"].update(width=512),
            lambda d: d["conditions"].update(enable_safety_checker=False),
            lambda d: d["conditions"].update(num_images=2),
            lambda d: d["conditions"].update(lora_scale=1),
            lambda d: d["conditions"].update(extra=1),
            lambda d: d["price_limit_usd"].update(per_image="0.031"),
            lambda d: d["price_limit_usd"].update(total="0.16"),
            lambda d: d["images"].append(dict(id="06", seed=560106, prompt="x")),
            lambda d: d["images"][1].update(seed=560101),
            lambda d: d["images"][1].update(id="01"),
            lambda d: d["images"][0].update(prompt="ggyaal_starlit, x"),
            lambda d: d.update(endpoint="fal-ai/flux-2"),
        ]
        for change in bad:
            definition = json.loads(json.dumps(base))
            change(definition)
            with self.subTest(), self.assertRaises(ValueError):
                samples.validate(SET, definition)
        for name in ("v0002-people-1", "v0003-people-1", "people-1", "v0001-People", "v0001-a/b"):
            with self.assertRaises(ValueError):
                samples.validate(name, base)


class SampleSet(unittest.TestCase):
    setUp_manual = test_manual.Manual.setUp
    answer_manual = test_manual.Manual.answer
    for _name in ("secret", "files", "start", "stored", "rescue_fixture", "prepare", "fake"):
        locals()[_name] = getattr(test_manual.Manual, _name)

    def setUp(self):
        self.setUp_manual()
        # The synthetic dataset uses trigger "style"; everything else is the repository set.
        definitions = json.loads(samples.DEFINITIONS.read_bytes())
        definitions[SET]["trigger"] = "style"
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "sets.json"
        path.write_text(json.dumps(definitions))
        self.enterContext(patch("samples.DEFINITIONS", path))
        self.enterContext(patch("samples.sleep"))
        self.unit, self.total = "0.022", "0.11"
        self.behaviour = {}
        self.status = {}
        self.media = []
        self.images = {}
        self.clock = [0.0]
        self.prepare()
        manual.main(["archive", "--rescue"])
        self.send.reset_mock()
        self.send.side_effect = self.transport
        self.posts.clear()
        manual.subprocess.Popen.reset_mock()

    def answer(self, prompt):
        if "one image USD now" in prompt:
            return self.unit
        if "total USD for" in prompt:
            return self.total
        return self.answer_manual(prompt)

    def transport(self, method, url, headers, body, limit):
        state = transfer.progress.get()
        if url == "https://queue.fal.run/" + transfer.GENERATE:
            self.assertEqual(method, "POST")
            self.assertEqual((headers["X-Fal-No-Retry"], headers["X-Fal-Store-IO"]), ("1", "0"))
            payload = json.loads(body)
            self.posts.append((url, payload))
            nn = f"{len(self.posts):02}"
            state.sent = "전송됨"
            kind = self.behaviour.get(nn)
            if kind == "reject":
                state.set("input", "전송됨", 422)
                raise ValueError
            if kind == "timeout":
                state.set("timeout", "전송됨", 0)
                raise TimeoutError
            state.set("format", "전송됨", 200)
            if state.accepted:
                state.accepted(200)
            if kind == "no-id":
                return b"{}"
            return json.dumps({"request_id": "req-" + nn}).encode()
        prefix = "https://queue.fal.run/fal-ai/flux-2/requests/req-"
        if url.startswith(prefix):
            nn = url[len(prefix):len(prefix) + 2]
            if url.endswith("/status"):
                status = self.status.get(nn, "COMPLETED")
                reply = {"request_id": "req-" + nn, "status": status}
                if status == "ERROR":
                    reply.update(status="COMPLETED", error="failed")
                return json.dumps(reply).encode()
            return json.dumps({"images": [{"url": f"https://v3.fal.media/files/{nn}.png"}],
                               "has_nsfw_concepts": [False]}).encode()
        if "fal.media" in url:
            self.media.append(url)
            return self.images.get(url.rsplit("/", 1)[1][:2], self.image)
        return self.fake(method, url, headers, body, limit)

    def run_set(self, *extra):
        manual.main(["sample-set", "--set", SET, *extra])

    def ledger(self, nn=None, kind="intent"):
        return manual.Ledger.path(samples.name(SET, nn, kind) if nn else samples.name(SET, kind=kind))

    def object(self, name):
        found = [v for k, v in self.objects.items()
                 if k.endswith("ggyaal-illustrator/styles/first/v0001/samples/" + SET + "/" + name)]
        self.assertLessEqual(len(found), 1)
        return found[0] if found else None

    def manifest(self):
        return json.loads(self.object("manifest.json"))

    def assert_blocked(self, *args):
        posts, calls = len(self.posts), self.send.call_count
        with patch("admin.existing") as read, patch("getpass.getpass", side_effect=AssertionError):
            with self.assertRaises((ValueError, FileNotFoundError)):
                self.run_set(*args)
            read.assert_not_called()
        self.assertEqual((len(self.posts), self.send.call_count), (posts, calls))

    def test_full_set(self):
        text = chunk(b"tEXt", b"parameters\x00https://example.invalid/?X-Amz-Signature=SECRET")
        cabx = chunk(b"caBX", b"\x00\x00\x00\x10jumbopaque")
        self.image = self.image[:33] + cabx + text + self.image[33:]
        with patch("admin.existing", wraps=admin.existing) as read, \
                patch("admin.environment", side_effect=AssertionError):
            self.run_set("--reuse-key")
        read.assert_called_once_with("r2", "fal")
        self.assertEqual(len(self.posts), 5)
        definition = samples.load(SET)
        for (url, payload), image, prompt in zip(self.posts, definition["images"], PROMPTS):
            lora = payload.pop("loras")
            self.assertEqual(len(lora), 1)
            self.assertEqual(lora[0]["scale"], 1.0)
            self.assertIn("adapter/model.safetensors?", lora[0]["path"])
            self.assertIn("X-Amz-Expires=900", lora[0]["path"])
            self.assertEqual(payload, dict(
                prompt="style, " + prompt, seed=image["seed"], image_size={"width": 1024, "height": 1024},
                num_images=1, num_inference_steps=28, guidance_scale=2.5, acceleration="regular",
                enable_prompt_expansion=False, enable_safety_checker=True, output_format="png"))
            self.assertNotIn("stored-fal", json.dumps(payload))
        ledger = manual.Ledger()
        weights = ledger.read("archive.receipt")["weights"]
        started = ledger.read(samples.name(SET))
        self.assertEqual((started["unit_usd"], started["total_usd"], started["count"], started["weights"]),
                         ("0.022", "0.11", 5, weights))
        stored_copy = self.image.replace(text, b"")
        self.assertIn(cabx, stored_copy)
        folder = self.previews.parent / "samples" / SET
        self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
        for nn, seed in zip(IDS, range(560101, 560106)):
            intent = ledger.read(samples.name(SET, nn))
            self.assertEqual((intent["seed"], intent["usd"], intent["attempts"], intent["weights"]),
                             (seed, "0.022", 1, weights))
            self.assertEqual(ledger.read(samples.name(SET, nn, "receipt")), "req-" + nn)
            raw = folder / (nn + ".raw")
            self.assertEqual(raw.read_bytes(), self.image)
            self.assertEqual(raw.stat().st_mode & 0o777, 0o600)
            self.assertEqual(self.object(nn + ".png"), stored_copy)
            self.assertEqual(ledger.read(samples.name(SET, nn, "store.receipt")),
                             dict(raw=manual.digest(self.image), stored=manual.digest(stored_copy)))
        document = self.manifest()
        self.assertEqual(document["conditions"], definition["conditions"])
        self.assertEqual(document["pricing"]["total_usd"], "0.11")
        self.assertEqual(document["weights_sha256"], weights)
        self.assertEqual(document["prefix"], "ggyaal-illustrator/styles/first/v0001/samples/" + SET + "/")
        self.assertEqual([(i["id"], i["seed"], i["status"], i["request_id"]) for i in document["images"]],
                         [(nn, 560100 + n, "stored", "req-" + nn) for n, nn in enumerate(IDS, 1)])
        self.assertEqual(document["images"][2]["key"],
                         "ggyaal-illustrator/styles/first/v0001/samples/" + SET + "/03.png")
        self.assertEqual(ledger.read(samples.name(SET, kind="manifest.receipt")),
                         dict(sha256=manual.digest(self.object("manifest.json"))))
        # Provider text chunks stay only in the root-only originals.
        for nn in IDS:
            self.assertNotIn(b"X-Amz-Signature", self.object(nn + ".png"))
        # The same set is never submitted or stored again.
        self.assert_blocked()
        self.assert_blocked("--reuse-key")
        self.assert_blocked("--collect")
        self.assertFalse(list(admin.BASE.iterdir()))

    def test_signed_urls_absent_from_records(self):
        # The 15-minute signed LoRA URL may reach only the fal POST bodies.
        self.run_set("--reuse-key")
        urls = [p["loras"][0]["path"] for _, p in self.posts]
        self.assertEqual(len(urls), 5)
        stored = Path(admin.CONFIG / "env").read_bytes()
        self.assertIn(b"FAL_KEY=stored-fal", stored)
        for url in urls:
            signature = url.split("X-Amz-Signature=")[1].encode()
            self.assertGreater(len(signature), 32)
            for folder in (self.ledger().parent, self.previews.parent / "samples" / SET):
                for path in folder.iterdir():
                    self.assertNotIn(signature, path.read_bytes())
            for blob in self.objects.values():
                self.assertNotIn(signature, blob)
            self.assertNotIn(b"X-Amz-", self.object("manifest.json"))
        for folder in (self.ledger().parent, self.previews.parent / "samples" / SET):
            for path in folder.iterdir():
                self.assertNotIn(b"stored-fal", path.read_bytes())
                self.assertNotIn(b"dummy", path.read_bytes())

    def test_price_limits(self):
        for unit, total in (("0.031", "0.155"), ("0.03", "0.16"), ("0.022", "0.12"), ("0.022", "0.1"),
                            ("0", "0"), ("", ""), ("0.022 ", "0.11"), ("2.2E-2", "0.11"), ("nan", "nan")):
            self.unit, self.total = unit, total
            with self.subTest(unit=unit, total=total), self.assertRaises(ValueError):
                self.run_set()
        self.assertFalse(self.ledger().exists())
        self.assertFalse(self.posts)
        manual.subprocess.Popen.assert_not_called()
        self.unit, self.total = "0.03", "0.15"
        self.run_set()
        self.assertEqual(len(self.posts), 5)

    def test_stale_quote(self):
        with patch("manual.monotonic", side_effect=[0, 121]), self.assertRaises(ValueError):
            self.run_set()
        self.assertFalse(self.posts)
        # Refused before the first intent: nothing recorded, nothing sent.
        self.assertFalse(self.ledger().exists())
        self.assertFalse(self.ledger("01").exists())

    def test_window_for_whole_set(self):
        times = iter([0])
        with patch("manual.monotonic", side_effect=lambda: next(times, 10 if not self.posts else 301)), \
                self.assertRaises(ValueError):
            self.run_set()
        self.assertEqual(len(self.posts), 1)
        self.assert_blocked()

    def test_rejection_skips_only_that_image(self):
        self.behaviour["02"] = "reject"
        self.run_set()
        self.assertEqual(len(self.posts), 5)
        ledger = manual.Ledger()
        self.assertEqual(ledger.read(samples.name(SET, "02", "rejected")), dict(reason="input", status=422))
        self.assertFalse(self.ledger("02", "receipt").exists())
        statuses = [i["status"] for i in self.manifest()["images"]]
        self.assertEqual(statuses, ["stored", "rejected", "stored", "stored", "stored"])
        self.assertEqual(self.manifest()["images"][1]["http_status"], 422)
        self.assertIsNone(self.object("02.png"))
        self.assert_blocked()

    def test_unknown_outcome_stops_remaining(self):
        self.behaviour["03"] = "timeout"
        printed = []
        with self.assertRaises(ValueError), patch("builtins.print", side_effect=printed.append):
            try:
                self.run_set()
            except ValueError:
                with patch("os.geteuid", return_value=0):
                    manual.failure()
                raise
        self.assertEqual(len(self.posts), 3)
        self.assertIn("시간 초과", printed[0])
        self.assertTrue(self.ledger("03").exists())
        for kind in ("receipt", "rejected"):
            self.assertFalse(self.ledger("03", kind).exists())
        self.assertFalse(self.ledger("04").exists())
        # Already accepted results are still kept and stored in the same run.
        self.assertEqual([i["status"] for i in self.manifest()["images"]],
                         ["stored", "stored", "unknown", "not_submitted", "not_submitted"])
        self.assert_blocked()
        self.assert_blocked("--collect")

    def test_accepted_without_request_id_is_unknown(self):
        self.behaviour["01"] = "no-id"
        with self.assertRaises(ValueError):
            self.run_set()
        self.assertEqual(len(self.posts), 1)
        self.assertEqual([i["status"] for i in self.manifest()["images"]],
                         ["unknown"] + ["not_submitted"] * 4)

    def fake_clock(self):
        # Worker time advances only through the patched sleep.
        self.enterContext(patch("samples.monotonic", lambda: self.clock[0]))
        self.enterContext(patch("samples.sleep", lambda seconds: self.clock.__setitem__(0, self.clock[0] + seconds)))

    def test_pending_then_collect(self):
        self.fake_clock()
        self.status["02"] = "IN_QUEUE"
        with self.assertRaises(manual.Pending):
            self.run_set()
        self.assertEqual(self.clock[0], samples.POLL_BUDGET)
        self.assertEqual(len(self.posts), 5)
        self.assertTrue(self.object("01.png"))
        self.assertIsNone(self.object("02.png"))
        self.assertIsNone(self.object("manifest.json"))
        self.assert_blocked()
        del self.status["02"]
        self.clock[0] = 0.0
        self.run_set("--collect")
        self.assertEqual(len(self.posts), 5)
        self.assertEqual([i["status"] for i in self.manifest()["images"]], ["stored"] * 5)
        self.assertEqual(len(self.media), 5)
        self.assert_blocked("--collect")

    def test_no_new_fetch_after_poll_budget(self):
        self.fake_clock()
        with patch("samples.POLL_BUDGET", -1), self.assertRaises(manual.Pending):
            self.run_set()
        self.assertEqual(len(self.posts), 5)
        self.assertFalse(self.media)
        self.run_set("--collect")
        self.assertEqual([i["status"] for i in self.manifest()["images"]], ["stored"] * 5)

    def test_provider_failure_recorded(self):
        self.status["04"] = "ERROR"
        self.run_set()
        self.assertTrue(self.ledger("04", "failed").exists())
        self.assertEqual([i["status"] for i in self.manifest()["images"]],
                         ["stored", "stored", "stored", "failed", "stored"])

    def test_manifest_waits_for_next_collect_after_budget(self):
        self.fake_clock()
        real = samples.Worker.collect

        def late(worker, plan, kept):
            # Every image is stored before the clock passes the store budget.
            store = worker.storage.store

            def timed(name, data):
                result = store(name, data)
                if name.endswith("05.png"):
                    self.clock[0] = samples.STORE_BUDGET + 1
                return result
            worker.storage.store = timed
            return real(worker, plan, kept)

        with patch("samples.Worker.collect", late), self.assertRaises(manual.Pending):
            self.run_set()
        self.assertTrue(self.object("05.png"))
        self.assertIsNone(self.object("manifest.json"))
        self.assertFalse(self.ledger(kind="manifest.intent").exists())
        self.clock[0] = 0.0
        with patch("admin.existing", wraps=admin.existing) as read:
            self.run_set("--collect", "--reuse-key")
        read.assert_called_once_with("r2")
        self.assertEqual([i["status"] for i in self.manifest()["images"]], ["stored"] * 5)
        self.assertEqual(len(self.posts), 5)

    def test_invalid_image_skips_only_that_image(self):
        bad = self.image[:-12] + chunk(b"zzZz", b"unknown") + self.image[-12:]
        self.images["01"] = bad
        self.run_set()
        folder = self.previews.parent / "samples" / SET
        self.assertEqual((folder / "01.raw").read_bytes(), bad)
        self.assertTrue(self.ledger("01", "invalid").exists())
        self.assertFalse(self.ledger("01", "store.intent").exists())
        self.assertIsNone(self.object("01.png"))
        images = self.manifest()["images"]
        self.assertEqual([i["status"] for i in images], ["invalid"] + ["stored"] * 4)
        self.assertEqual(images[0]["raw_sha256"], manual.digest(bad))
        self.assertEqual(len(self.posts), 5)
        self.assert_blocked("--collect")

    def stopped_before_store(self):
        # The store budget ends right after 01's original is kept.
        cabx = chunk(b"caBX", b"\x00\x00\x00\x10jumbopaque")
        self.image = self.image[:33] + cabx + self.image[33:]
        with patch("samples.STORE_BUDGET", -1), self.assertRaises(manual.Pending):
            self.run_set()
        self.assertEqual(len(self.posts), 5)
        folder = self.previews.parent / "samples" / SET
        self.assertEqual((folder / "01.raw").read_bytes(), self.image)
        self.assertTrue(self.ledger("01", "raw").exists())
        self.assertFalse(self.ledger("01", "store.intent").exists())
        self.assertEqual(self.media, ["https://v3.fal.media/files/01.png"])
        return folder / "01.raw"

    def test_collect_from_kept_original(self):
        self.stopped_before_store()
        # Resume: 01 comes from the root-only original, the rest from fal. No POST.
        with patch("admin.existing", wraps=admin.existing) as read:
            self.run_set("--collect", "--reuse-key")
        read.assert_called_once_with("r2", "fal")
        self.assertEqual(len(self.posts), 5)
        self.assertEqual(self.media, [f"https://v3.fal.media/files/{nn}.png" for nn in IDS])
        self.assertEqual(self.object("01.png"), self.image)
        self.assertEqual([i["status"] for i in self.manifest()["images"]], ["stored"] * 5)

    def test_collect_rejects_changed_original(self):
        raw = self.stopped_before_store()
        data = raw.read_bytes()
        with open(raw, "r+b") as file:
            file.write(data[:-13] + bytes([data[-13] ^ 1]) + data[-12:])
        manual.subprocess.Popen.reset_mock()
        with self.assertRaises(ValueError):
            self.run_set("--collect")
        manual.subprocess.Popen.assert_not_called()

    def test_collection_failure_reports_own_status(self):
        def lost(method, url, headers, body, limit):
            if url.endswith("/02.png") and "fal.media" in url:
                transfer.progress.get().set("timeout", "불명", 0)
                raise TimeoutError
            return self.transport(method, url, headers, body, limit)
        self.send.side_effect = lost
        printed = []
        with self.assertRaises((ValueError, TimeoutError)), patch("builtins.print", side_effect=printed.append):
            try:
                self.run_set()
            except (ValueError, TimeoutError):
                with patch("os.geteuid", return_value=0):
                    manual.failure()
                raise
        self.assertIn("단계=sample/02/다운로드", printed[0])
        self.assertIn("원인=시간 초과", printed[0])
        self.send.side_effect = self.transport
        self.run_set("--collect")
        self.assertEqual([i["status"] for i in self.manifest()["images"]], ["stored"] * 5)

    def test_lost_store_blocks_collect(self):
        def lost(method, url, headers, body, limit):
            if method == "PUT" and url.endswith("/02.png"):
                raise TimeoutError
            return self.transport(method, url, headers, body, limit)
        self.send.side_effect = lost
        with self.assertRaises(TimeoutError):
            self.run_set()
        self.send.side_effect = self.transport
        self.assertTrue(self.ledger("02", "store.intent").exists())
        self.assert_blocked("--collect")

    def test_worker_intent_must_match(self):
        original = samples.image_intent

        def forged(*args):
            value = original(*args)
            if threading.current_thread() is not threading.main_thread():
                value = dict(value, seed=1)
            return value

        with patch("samples.image_intent", forged), self.assertRaises(ValueError):
            self.run_set()
        self.assertFalse(self.posts)
        self.assertFalse(self.ledger("01").exists())

    def test_requires_matching_trigger_and_archive(self):
        definitions = json.loads(samples.DEFINITIONS.read_bytes())
        definitions[SET]["trigger"] = "other"
        samples.DEFINITIONS.write_text(json.dumps(definitions))
        with patch("admin.existing", side_effect=AssertionError), \
                patch("getpass.getpass", side_effect=AssertionError), self.assertRaises(ValueError):
            self.run_set()
        manual.subprocess.Popen.assert_not_called()

    def test_arguments(self):
        with patch("manual.launch") as launch:
            for args in (["sample-set"], ["sample-set", SET], ["sample-set", "--set"],
                         ["sample-set", "--set", SET, "--reuse-key", "--reuse-key"],
                         ["sample-set", "--set", SET, "--local"], ["sample-set", "--set", SET, "--rescue"],
                         ["sample-set", "--reuse-key", "--set", SET], ["--set", SET, "sample-set"]):
                with self.subTest(args=args), self.assertRaises(ValueError):
                    manual.main(args)
            launch.assert_not_called()
            manual.main(["sample-set", "--set", SET, "--collect", "--reuse-key"])
            launch.assert_called_once_with("sample-set", reuse=True, sample=(SET, True))
        for name in ("v0001-unknown", "../x", "v0001-people-1/.."):
            with self.assertRaises((ValueError, KeyError)):
                manual.main(["sample-set", "--set", name])
        self.assertFalse(self.posts)

    def test_raw_location_must_be_private(self):
        self.previews.parent.chmod(0o755)
        with patch("admin.existing", side_effect=AssertionError), self.assertRaises(RuntimeError):
            self.run_set("--reuse-key")
        self.previews.parent.chmod(0o700)
        manual.subprocess.Popen.assert_not_called()
        self.assertFalse(self.posts)


if __name__ == "__main__":
    unittest.main()

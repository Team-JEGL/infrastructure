"""Key handling, presigning, pricing, caps and the full run flow against a mocked fal.

No network: every HTTP call goes to FakeFal. The run-flow tests use the real models and
image (HAND_EDIT_MODELS, HAND_EDIT_IMAGE) so detection, mask and composite run for real.
"""
import base64
import contextlib
import datetime
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

from PIL import Image, ImageOps

import fal_edit
import hand_edit
from fal_edit import Stop

SECRET = "fal-edit-SECRET-" + "x" * 24
OLD = "fal-OLD-KEY-" + "y" * 24
R2 = dict(R2_ACCOUNT_ID="0123456789abcdef0123456789abcdef", R2_ACCESS_KEY_ID="AKIDTEST",
          R2_SECRET_ACCESS_KEY="r2-SECRET-zzzz", R2_BUCKET="test-bucket")


def write(path, text, mode=0o600):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.chmod(path, mode)
    return path


class Keys(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def test_missing_file_is_an_error(self):
        with self.assertRaises(Stop) as cm:
            fal_edit.edit_key(os.path.join(self.dir, "edit.env"))
        self.assertIn("missing", str(cm.exception))

    def test_no_fallback_to_fal_key(self):
        path = write(os.path.join(self.dir, "edit.env"), f"FAL_KEY={OLD}\n")
        with self.assertRaises(Stop) as cm:
            fal_edit.edit_key(path)
        self.assertNotIn(OLD, str(cm.exception))

    def test_reads_only_edit_key(self):
        path = write(os.path.join(self.dir, "edit.env"), f"# c\nFAL_KEY={OLD}\nFAL_EDIT_KEY={SECRET}\nOTHER=1\n")
        self.assertEqual(fal_edit.edit_key(path), SECRET)

    def test_permissions_and_format(self):
        path = write(os.path.join(self.dir, "edit.env"), f"FAL_EDIT_KEY={SECRET}\n", 0o644)
        with self.assertRaises(Stop) as cm:
            fal_edit.edit_key(path)
        self.assertNotIn(SECRET, str(cm.exception))
        link = os.path.join(self.dir, "link.env")
        os.chmod(path, 0o600)
        os.symlink(path, link)
        with self.assertRaises(Stop):
            fal_edit.edit_key(link)
        for bad in (f"FAL_EDIT_KEY={SECRET}\nFAL_EDIT_KEY={SECRET}\n", f"FAL_EDIT_KEY=\"{SECRET}\"\n",
                    "export FAL_EDIT_KEY=x\n", f"FAL_EDIT_KEY={SECRET}\r\n"):
            write(path, bad)
            with self.assertRaises(Stop) as cm:
                fal_edit.edit_key(path)
            self.assertNotIn(SECRET, str(cm.exception))

    def test_r2_fields(self):
        path = write(os.path.join(self.dir, "env"), "".join(f"{k}={v}\n" for k, v in R2.items()) + f"FAL_KEY={OLD}\n")
        self.assertEqual(fal_edit.r2_credentials(path), R2)


class Presign(unittest.TestCase):
    def test_aws_reference_vector(self):
        # AWS SigV4 query-auth example (S3 docs, "Example: presigned URL").
        url = fal_edit.presign_get("examplebucket.s3.amazonaws.com", "/test.txt", "AKIAIOSFODNN7EXAMPLE",
                                   "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", 86400,
                                   now=datetime.datetime(2013, 5, 24, tzinfo=datetime.timezone.utc),
                                   region="us-east-1")
        self.assertTrue(url.endswith("X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"))

    def test_lora_urls(self):
        urls = fal_edit.lora_list([{"version": "v0001", "scale": 1.0}, {"version": "v0002", "scale": 0.3}], R2)
        self.assertEqual([u["scale"] for u in urls], [1.0, 0.3])
        for item, version in zip(urls, ("v0001", "v0002")):
            parts = urlsplit(item["path"])
            self.assertEqual(parts.netloc, R2["R2_ACCOUNT_ID"] + ".r2.cloudflarestorage.com")
            self.assertEqual(parts.path, f"/test-bucket/ggyaal-illustrator/styles/first/{version}/adapter/model.safetensors")
            self.assertEqual(parse_qs(parts.query)["X-Amz-Expires"], ["600"])
            self.assertNotIn(R2["R2_SECRET_ACCESS_KEY"], item["path"])


class Pieces(unittest.TestCase):
    def test_price(self):
        ok = json.dumps({"prices": [{"endpoint_id": fal_edit.ENDPOINT, "unit_price": 0.021,
                                     "unit": "processed megapixels", "currency": "USD"}]})
        self.assertEqual(fal_edit.parse_price(ok), 0.021)
        for bad in (ok.replace("0.021", "0.05"), ok.replace("megapixels", "images"), ok.replace("USD", "EUR"), "{}", "x"):
            with self.assertRaises(Stop):
                fal_edit.parse_price(bad)

    def test_estimate(self):
        self.assertAlmostEqual(fal_edit.estimate(0.021, (768, 768)), 0.042)
        self.assertAlmostEqual(fal_edit.estimate(0.021, (1024, 1024)), 0.084)
        self.assertLessEqual(3 * fal_edit.estimate(0.021, (768, 768)), fal_edit.MAX_USD)

    def test_input_rounded_up_like_output(self):
        self.assertEqual(fal_edit.billed_mp(768, 768), 2)
        self.assertEqual(fal_edit.billed_mp(992, 992), 2)
        self.assertEqual(fal_edit.billed_mp(1008, 1008), 4)
        self.assertEqual(fal_edit.billed_mp(1024, 1024), 4)

    def test_three_1024_edits_exceed_budget(self):
        usd = fal_edit.estimate(0.021, (1024, 1024))
        self.assertGreater(3 * usd, fal_edit.MAX_USD)
        fal_edit.guard(dict(calls=0, usd=0, unknown=[], pending=[]), 3, 0.20, usd)
        fal_edit.guard(dict(calls=1, usd=usd, unknown=[], pending=[]), 3, 0.20, usd)
        with self.assertRaises(Stop) as cm:
            fal_edit.guard(dict(calls=2, usd=2 * usd, unknown=[], pending=[]), 3, 0.20, usd)
        self.assertIn("budget cap", str(cm.exception))

    def test_ticket(self):
        good = {"request_id": "abc", "status_url": "https://queue.fal.run/fal-ai/flux-2/requests/abc/status",
                "response_url": "https://queue.fal.run/fal-ai/flux-2/requests/abc"}
        self.assertEqual(fal_edit.ticket(good)["request_id"], "abc")
        for key, value in (("status_url", "https://evil.example/fal-ai/flux-2/requests/abc/status"),
                           ("response_url", "https://queue.fal.run/fal-ai/flux-2/requests/zzz"),
                           ("status_url", "http://queue.fal.run/fal-ai/flux-2/requests/abc/status")):
            with self.assertRaises(Stop):
                fal_edit.ticket({**good, key: value})

    def test_seed_and_prompt(self):
        self.assertEqual(fal_edit.edit_seed(928370440, 1), fal_edit.edit_seed(928370440, 1))
        self.assertNotEqual(fal_edit.edit_seed(928370440, 1), fal_edit.edit_seed(928370440, 2))
        plan = dict(trigger="trig", prompt="a girl holding a compass")
        self.assertTrue(fal_edit.edit_prompt(plan).startswith("trig, a girl holding a compass, fix the hand"))

    def test_hard_ceilings(self):
        empty = dict(calls=0, usd=0, unknown=[], pending=[])
        with self.assertRaises(Stop):
            fal_edit.guard(empty, 4, 0.2, 0.04)
        with self.assertRaises(Stop):
            fal_edit.guard(empty, 3, 0.5, 0.04)
        fal_edit.guard(empty, 3, 0.2, 0.04)

    def test_guard_refuses_nan_inf_negative(self):
        empty = dict(calls=0, usd=0, unknown=[], pending=[])
        nan, inf = float("nan"), float("inf")
        for max_calls, max_usd, next_usd in ((3, nan, 0.04), (3, inf, 0.04), (3, -0.1, 0.04),
                                             (-1, 0.2, 0.04), (3, 0.2, nan), (3, 0.2, inf),
                                             (3, 0.2, -0.04), (3, nan, 999.0)):
            with self.subTest(max_calls=max_calls, max_usd=max_usd, next_usd=next_usd):
                with self.assertRaises(Stop):
                    fal_edit.guard(empty, max_calls, max_usd, next_usd)
        with self.assertRaises(Stop):
            fal_edit.guard(dict(empty, usd=nan), 3, 0.2, 0.04)


class FakeFal:
    """Transport double. mode picks the POST behaviour."""

    def __init__(self, mode="ok", price=0.021, status="COMPLETED"):
        self.mode, self.price, self.status = mode, price, status
        self.calls = []
        self.posts = []

    def __call__(self, method, url, headers, body, limit):
        self.calls.append((method, url))
        host = urlsplit(url).netloc
        if url == fal_edit.PRICING:
            assert headers["Authorization"] == "Key " + SECRET
            if self.mode == "price_down":
                raise OSError
            return 200, json.dumps({"prices": [{"endpoint_id": fal_edit.ENDPOINT, "unit_price": self.price,
                                                "unit": "processed megapixels", "currency": "USD"}]}).encode()
        if method == "POST":
            assert url == "https://queue.fal.run/" + fal_edit.ENDPOINT
            assert headers["X-Fal-No-Retry"] == "1"
            self.posts.append(json.loads(body))
            if self.mode == "unknown":
                raise TimeoutError
            if self.mode == "unsent":
                raise fal_edit.Unsent
            if self.mode == "rejected":
                return 422, b'{"detail":"bad"}'
            rid = f"req{len(self.posts)}"
            return 200, json.dumps({"request_id": rid,
                                    "status_url": f"https://queue.fal.run/fal-ai/flux-2/requests/{rid}/status",
                                    "response_url": f"https://queue.fal.run/fal-ai/flux-2/requests/{rid}"}).encode()
        if url.endswith("/status"):
            return 200, json.dumps({"status": self.status}).encode()
        if host == "queue.fal.run":
            return 200, json.dumps({"images": [{"url": "https://v3.fal.media/files/out.png"}],
                                    "seed": self.posts[-1]["seed"] if self.posts else 1,
                                    "has_nsfw_concepts": [False]}).encode()
        if host.endswith("fal.media"):
            crop = Image.open(io.BytesIO(base64.b64decode(self.posts[-1]["image_urls"][0].split(",", 1)[1])))
            buf = io.BytesIO()
            ImageOps.invert(crop.convert("RGB")).save(buf, "PNG")
            return 200, buf.getvalue()
        raise AssertionError("unexpected request " + url)


class Refusals(unittest.TestCase):
    """cmd_run refusals that need no models or sample images: nothing reaches fal."""

    def setUp(self):
        # The fake provider still exercises the legacy accounting and masks.
        self.enterContext(patch.object(fal_edit, "new_artwork_allowed", return_value=True))
        self.tmp = tempfile.TemporaryDirectory()
        d = self.tmp.name
        self.out = os.path.join(d, "run")
        self.image = os.path.join(d, "small.png")
        Image.new("RGB", (512, 512), (120, 90, 60)).save(self.image)
        with open(self.image, "rb") as f:
            sha = hashlib.sha256(f.read()).hexdigest()
        self.plan = write(os.path.join(d, "plan.json"), json.dumps(dict(
            image=self.image, image_sha256=sha, prompt="a traveler", trigger="test_trigger", seed=1,
            generation=dict(num_inference_steps=28, guidance_scale=2.5, acceleration="regular"),
            loras=[{"version": "v0001", "scale": 1.0}])))
        self.edit_env = write(os.path.join(d, "edit.env"), f"FAL_EDIT_KEY={SECRET}\n")
        self.r2_env = write(os.path.join(d, "env"), "".join(f"{k}={v}\n" for k, v in R2.items()))

    def tearDown(self):
        self.tmp.cleanup()

    def run_cmd(self, fake):
        args = type("Args", (), dict(out=self.out, models=os.path.join(self.tmp.name, "no-models"),
                                     plan=self.plan, edit_env=self.edit_env, r2_env=self.r2_env,
                                     max_calls=3, max_usd=0.20))()
        asked = []
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            try:
                code = hand_edit.cmd_run(args, confirm=lambda m: asked.append(m) or True,
                                         fal_factory=lambda k: fal_edit.Fal(k, fake))
            except Stop as exc:
                print("STOP", exc)
                code = 1
        self.assertEqual(asked, [], "never reached the confirmation")
        return code, out.getvalue()

    def test_small_image_refused_before_submit(self):
        fake = FakeFal()
        code, text = self.run_cmd(fake)
        self.assertEqual(code, 1)
        self.assertIn("smaller than the minimum crop", text)
        self.assertEqual(fake.calls, [], "no pricing GET, no POST")
        self.assertEqual(fal_edit.Ledger(self.out).records(), [])

    def test_second_process_on_same_folder_is_refused(self):
        hand_edit.private_folder(self.out)
        fd = os.open(os.path.join(self.out, ".lock"), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fake = FakeFal()
            code, text = self.run_cmd(fake)
            self.assertEqual(code, 1)
            self.assertIn("another run/collect", text)
            self.assertEqual(fake.calls, [])
        finally:
            os.close(fd)
        # Released: the next attempt gets past the lock (and stops on the small image instead).
        code, text = self.run_cmd(FakeFal())
        self.assertIn("smaller than the minimum crop", text)

    def test_prep_from_another_image_is_refused(self):
        import hands
        out = hand_edit.private_folder(self.out)
        image = Image.new("RGB", (1024, 1024), (40, 50, 60))
        hand = dict(id=1, box=[400, 400, 480, 470], score=0.9, target=True)
        alpha, mask = hands.build_mask(image.size, hand, [])
        box = hands.crop_box(image.size, alpha.getbbox())
        prep = dict(image=image, hands=[hand], hand=hand, alpha=alpha, crop=box,
                    crop_image=image.crop(box), mask=mask, arms=0)
        hand_edit.write_prep(out, prep, "a" * 64)
        self.assertEqual(hand_edit.write_prep(out, prep, "a" * 64)["image_sha256"], "a" * 64)
        with self.assertRaises(Stop):
            hand_edit.write_prep(out, prep, "b" * 64)


class RunFlow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.models = os.environ.get("HAND_EDIT_MODELS")
        cls.image = os.environ.get("HAND_EDIT_IMAGE")
        if not cls.models or not cls.image:
            raise unittest.SkipTest("HAND_EDIT_MODELS / HAND_EDIT_IMAGE not set")
        with open(cls.image, "rb") as f:
            cls.sha = hashlib.sha256(f.read()).hexdigest()

    def setUp(self):
        # The fake provider still exercises the legacy accounting and masks.
        self.enterContext(patch.object(fal_edit, "new_artwork_allowed", return_value=True))
        self.tmp = tempfile.TemporaryDirectory()
        d = self.tmp.name
        self.out = os.path.join(d, "run")
        self.plan = write(os.path.join(d, "plan.json"), json.dumps(dict(
            image=self.image, image_sha256=self.sha, prompt="a traveler holding a brass compass",
            trigger="test_trigger", seed=928370440,
            generation=dict(num_inference_steps=28, guidance_scale=2.5, acceleration="regular"),
            loras=[{"version": "v0001", "scale": 1.0}, {"version": "v0002", "scale": 0.3}])))
        self.edit_env = write(os.path.join(d, "edit.env"), f"FAL_KEY={OLD}\nFAL_EDIT_KEY={SECRET}\n")
        self.r2_env = write(os.path.join(d, "env"), "".join(f"{k}={v}\n" for k, v in R2.items()))
        self.confirmed = []

    def tearDown(self):
        self.tmp.cleanup()

    def args(self, **extra):
        values = dict(out=self.out, models=self.models, plan=self.plan, edit_env=self.edit_env,
                      r2_env=self.r2_env, max_calls=3, max_usd=0.20)
        values.update(extra)
        return type("Args", (), values)()

    def run_once(self, fake, confirm=True, **extra):
        def ask(message):
            self.confirmed.append(message)
            return confirm
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            try:
                code = hand_edit.cmd_run(self.args(**extra), confirm=ask, fal_factory=lambda k: fal_edit.Fal(k, fake))
            except Stop as exc:
                print("STOP", exc)
                code = 1
        text = out.getvalue()
        for secret in (SECRET, OLD, R2["R2_SECRET_ACCESS_KEY"]):
            self.assertNotIn(secret, text)
        return code, text

    def ledger(self):
        return fal_edit.Ledger(self.out)

    def test_success(self):
        fake = FakeFal()
        code, text = self.run_once(fake)
        self.assertEqual(code, 0, text)
        self.assertEqual(len(fake.posts), 1)
        body = fake.posts[0]
        self.assertEqual(body["image_size"], {"width": 768, "height": 768})
        self.assertTrue(body["image_urls"][0].startswith("data:image/png;base64,"))
        self.assertEqual([l["scale"] for l in body["loras"]], [1.0, 0.3])
        self.assertEqual(body["seed"], fal_edit.edit_seed(928370440, 1))
        self.assertTrue(body["prompt"].startswith("test_trigger, a traveler holding a brass compass, fix the hand"))
        self.assertTrue(body["enable_safety_checker"])
        self.assertIn("≈ $0.0420", self.confirmed[0])
        events = [r["event"] for r in self.ledger().records()]
        self.assertEqual(events, ["intent", "submitted", "result", "composite"])
        composite = [r for r in self.ledger().records() if r["event"] == "composite"][0]
        self.assertTrue(composite["outside_equal"])
        self.assertGreater(composite["changed_pixels"], 1000)
        for name in ("edit-1.png", "composite-1.png", "sheet.html", "original.png", "mask.png", "crop.png"):
            path = os.path.join(self.out, name)
            self.assertTrue(os.path.exists(path), name)
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        sheet = Path(self.out, "sheet.html").read_text(encoding="utf-8")
        for word in ("원본", "손 상자", "마스크", "편집 결과 #1", "합성 결과 #1"):
            self.assertIn(word, sheet)
        ledger_text = Path(self.out, "ledger.jsonl").read_text(encoding="utf-8")
        for secret in (SECRET, OLD, "X-Amz-Signature", "data:image", "r2.cloudflarestorage"):
            self.assertNotIn(secret, ledger_text)

    def test_call_cap(self):
        fake = FakeFal()
        for k in range(3):
            self.assertEqual(self.run_once(fake)[0], 0)
        seeds = [p["seed"] for p in fake.posts]
        self.assertEqual(len(set(seeds)), 3)
        before = len(fake.calls)
        code, text = self.run_once(fake)
        self.assertEqual(code, 1)
        self.assertIn("call cap", text)
        self.assertEqual(len(fake.calls), before, "no request after the cap")

    def test_budget_cap(self):
        fake = FakeFal()
        self.assertEqual(self.run_once(fake, max_usd=0.05)[0], 0)
        code, text = self.run_once(fake, max_usd=0.05)
        self.assertEqual(code, 1)
        self.assertIn("budget cap", text)
        self.assertEqual(len(fake.posts), 1)

    def test_unknown_submission_stops_everything(self):
        fake = FakeFal(mode="unknown")
        code, _ = self.run_once(fake)
        self.assertEqual(code, 3)
        fake.mode = "ok"
        code, text = self.run_once(fake)
        self.assertEqual(code, 1)
        self.assertIn("no known outcome", text)
        self.assertEqual(len(fake.posts), 1, "never resubmitted")

    def test_rejected_and_unsent_are_counted_not_retried(self):
        fake = FakeFal(mode="rejected")
        self.assertEqual(self.run_once(fake)[0], 1)
        fake.mode = "unsent"
        self.assertEqual(self.run_once(fake)[0], 1)
        self.assertEqual(len(fake.posts), 2)
        self.assertEqual(self.ledger().summary()["calls"], 2)
        self.assertAlmostEqual(self.ledger().summary()["usd"], 0.084)

    def test_pending_then_collect(self):
        fake = FakeFal(status="IN_PROGRESS")
        original = fal_edit.Fal.wait

        def quick(self_, ticket, **kw):
            return original(self_, ticket, poll=0, limit=0, sleep=lambda s: None)
        fal_edit.Fal.wait = quick
        try:
            self.assertEqual(self.run_once(fake)[0], 2)
            code, text = self.run_once(fake)
            self.assertEqual(code, 1)
            self.assertIn("pending", text)
            fake.status = "COMPLETED"
            with contextlib.redirect_stdout(io.StringIO()):
                code = hand_edit.cmd_collect(self.args(), fal_factory=lambda k: fal_edit.Fal(k, fake))
            self.assertEqual(code, 0)
        finally:
            fal_edit.Fal.wait = original
        self.assertEqual(len(fake.posts), 1)
        self.assertTrue(os.path.exists(os.path.join(self.out, "composite-1.png")))

    def test_price_problems_stop_before_submit(self):
        for fake in (FakeFal(mode="price_down"), FakeFal(price=0.08)):
            code, text = self.run_once(fake)
            self.assertEqual(code, 1, text)
            self.assertEqual(fake.posts, [])
        self.assertEqual(self.ledger().records(), [])

    def test_declined_confirmation_submits_nothing(self):
        fake = FakeFal()
        self.assertEqual(self.run_once(fake, confirm=False)[0], 1)
        self.assertEqual(fake.posts, [])
        self.assertEqual(self.ledger().records(), [])

    def test_missing_edit_key_file(self):
        fake = FakeFal()
        code, text = self.run_once(fake, edit_env=os.path.join(self.tmp.name, "absent.env"))
        self.assertEqual(code, 1)
        self.assertIn("key file missing", text)
        self.assertEqual(fake.calls, [])

    def test_detect_only_sheet_shows_original(self):
        args = type("Args", (), dict(out=self.out, models=self.models, plan=self.plan, image=None, hand=None))()
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(hand_edit.cmd_detect(args), 0)
        original = Image.open(os.path.join(self.out, "original.png")).convert("RGB")
        source = Image.open(self.image).convert("RGB")
        self.assertEqual(original.tobytes(), source.tobytes())
        sheet = Path(self.out, "sheet.html").read_text(encoding="utf-8")
        first = sheet.split("<figure>")[1]
        self.assertIn("원본", first)
        self.assertNotIn("아직 없음", first)
        boxes = sheet.split("<figure>")[2].split('src="')[1].split('"')[0]
        self.assertNotIn(boxes, first, "the original panel is not the boxes overlay")

    def test_wrong_image_hash(self):
        plan = json.loads(Path(self.plan).read_text())
        plan["image_sha256"] = "0" * 64
        write(self.plan, json.dumps(plan))
        code, text = self.run_once(FakeFal())
        self.assertEqual(code, 1)
        self.assertIn("sha256", text)


class SyntheticRunFlow(RunFlow):
    """Repeat the full legacy ledger/collect suite with generated pixels and detector outputs."""
    @classmethod
    def setUpClass(cls):
        folder = Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        cls.image = str(folder / "synthetic.png")
        canvas = Image.new("RGB", (1024, 1024), (30, 60, 90))
        canvas.paste((220, 190, 160), (480, 480, 544, 544))
        canvas.save(cls.image)
        cls.sha = hashlib.sha256(Path(cls.image).read_bytes()).hexdigest()
        cls.models = None

    def setUp(self):
        import numpy as np

        class Detector:
            def run(self, name, data):
                output = np.zeros((1, 5, 1), dtype=np.float32)
                if name == "hand":
                    output[0, :, 0] = [320, 320, 50, 50, 0.95]
                return [output]

        super().setUp()
        self.enterContext(patch("hands.Models", return_value=Detector()))


if __name__ == "__main__":
    unittest.main()

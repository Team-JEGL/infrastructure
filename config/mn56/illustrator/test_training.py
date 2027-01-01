import io
import zipfile
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch
import zlib

from botocore.credentials import Credentials
from test_starlit import fixture, chunk, sample
from starlit import IDS
from training import CHECKS, DATA, SEED, Decimal, Ledger, Run, digest
from transfer import Queue, Storage, TRAIN, GENERATE


def clean_zip(files):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for name, data in files.items():
            z.writestr(zipfile.ZipInfo(name), data)
    return buf.getvalue()


class Integration(unittest.TestCase):
    def setUp(self):
        # Exercise historical receipt/recovery logic with the exchange mocked.
        self.enterContext(patch("transfer.require_new_submission"))
        state = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (state / "ledger").mkdir()
        self.enterContext(patch("admin.state_directory", return_value=state))
        self.enterContext(patch("admin.ROOT", (state.stat().st_uid, state.stat().st_gid)))
        self.send = self.enterContext(patch("transfer.exchange", side_effect=self.fake))
        private = Path(self.enterContext(tempfile.TemporaryDirectory())) / "ggyaal-illustrator"
        private.mkdir(mode=0o700)
        self.previews = private / "preview"
        self.enterContext(patch("training.PREVIEWS", self.previews))
        self.image = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">II5B",1024,1024,8,2,0,0,0))
                      + chunk(b"IDAT", zlib.compress(bytes(3073*1024))) + chunk(b"IEND", b""))
        self.objects = {}
        self.grants = dict(upload=True, official_usd_now=Decimal("6.40"), admin_train_once=True)
        store = Storage("a"*32, "test", Credentials("fake", "fake"), lambda *_: True)
        self.runbook = Run(store, Queue("dummy", lambda *_: True), Ledger(),
                           lambda action, scope: self.grants.get(action))
        self.starter, self.data = fixture(metadata=True)
        self.pairs = {}
        for i in IDS:
            self.pairs[i+".png"] = sample(int(i))
            self.pairs[i+".txt"] = ("style, " + i).encode()
        self.copy = clean_zip(self.pairs)
        self.hashes = [digest(self.starter), digest(self.data), digest(self.copy)]
        self.checks = dict.fromkeys(CHECKS, True)
        self.posts = []

    def fake(self, method, url, headers, body, limit):
        if "r2.cloudflarestorage.com" in url:
            if method == "PUT":
                self.assertEqual(headers["If-None-Match"], "*")
                self.assertNotIn(url, self.objects)
                self.objects[url] = body
                return b""
            return self.objects[url]
        if method == "POST":
            self.assertEqual(headers["X-Fal-No-Retry"], "1")
            self.assertEqual(headers["X-Fal-Store-IO"], "0")
            self.posts.append((url, json.loads(body)))
            return b'{"request_id":"id-1"}'
        if url.endswith("/status"):
            return b'{"request_id":"id-1","status":"COMPLETED"}'
        if url.endswith(("trainer/requests/id-1", "trainer-v2/requests/id-1")):
            return b'{"diffusers_lora_file":{"url":"https://v3.fal.media/model"}}'
        if url.endswith("flux-2/requests/id-1"):
            return b'{"images":[{"url":"https://v3.fal.media/img"}],"has_nsfw_concepts":[false]}'
        self.assertEqual(headers, {})
        if url.endswith("/model"):
            header = b'{"lora":{"data_offsets":[0,2],"shape":[1],"dtype":"F16"}}'
            return struct.pack("<Q", len(header)) + header + b"xx"
        return self.image

    def test_only_verified_copy_sent(self):
        self.upload()
        self.assertEqual(list(self.objects.values()), [self.copy])
        self.assertEqual(self.runbook.scope()["hashes"], self.hashes)

    def test_matching_copy_hash_cannot_authorize_changes(self):
        missing = self.pairs.copy()
        del missing["024.txt"]
        for bad in (self.data, self.copy + b"hidden", clean_zip(missing),
                    clean_zip(self.pairs | {"extra": b"x"}),
                    clean_zip(self.pairs | {"024.txt": b"style, 024 "}),
                    clean_zip(self.pairs | {"024.png": sample(25)})):
            self.copy = bad
            self.hashes[2] = digest(bad)
            with self.assertRaises(ValueError):
                self.upload()
            self.send.assert_not_called()
            self.assertFalse((self.runbook.ledger.path("upload.intent")).exists())

    def upload(self):
        self.runbook.upload(self.starter, self.data, self.copy, self.hashes, self.checks)

    def test_flow(self):
        self.upload()
        self.runbook.submit()
        url, payload = self.posts[0]
        self.assertEqual(url, "https://queue.fal.run/" + TRAIN)
        self.assertEqual(payload["steps"], 1000)
        self.assertIn(DATA + "?X-Amz-", payload["image_data_url"])
        self.assertIn("X-Amz-Expires=900", payload["image_data_url"])
        self.runbook.archive()
        manifest = next(v for k, v in self.objects.items() if "manifest/result.json" in k)
        self.assertEqual(json.loads(manifest)["dataset"], digest(self.copy))
        with self.assertRaises(ValueError):
            self.runbook.submit(True)
        self.assertEqual(len(self.posts), 1)
        self.grants["separate_generation_approval"] = True
        with self.assertRaises(ValueError):
            self.runbook.submit(True)
        self.assertFalse(self.runbook.ledger.path("generate.intent").exists())
        self.grants["official_usd_now"] = Decimal("0.022")
        self.runbook.submit(True)
        self.assertEqual(self.posts[1][0], "https://queue.fal.run/" + GENERATE)
        payload = self.posts[1][1]
        self.assertIn("model.safetensors?", payload["loras"][0]["path"])
        self.assertEqual((payload["num_inference_steps"], payload["seed"]), (28, SEED))
        intent = self.runbook.ledger.read("generate.intent")
        self.assertEqual((intent["usd"], intent["steps"], intent["seed"], intent["attempts"]),
                         ("0.022", 28, SEED, 1))
        self.runbook.preview()
        self.assertEqual(len(self.objects), 4)
        raw = self.previews / "first.raw"
        self.assertEqual(raw.read_bytes(), self.image)
        self.assertEqual(raw.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.previews.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.runbook.ledger.read("preview.raw"),
                         dict(sha256=digest(self.image), size=len(self.image)))
        with self.assertRaises(FileExistsError):
            self.runbook.submit(True)

    def test_generation_price_cap(self):
        self.upload()
        self.runbook.submit()
        self.runbook.archive()
        self.grants["separate_generation_approval"] = True
        for price in (Decimal("0.0301"), Decimal("0"), Decimal("NaN"), "0.02", None):
            self.grants["official_usd_now"] = price
            with self.assertRaises(ValueError):
                self.runbook.submit(True)
        self.assertEqual(len(self.posts), 1)
        self.grants["official_usd_now"] = Decimal("0.03")
        self.runbook.submit(True)
        self.assertEqual(self.runbook.ledger.read("generate.intent")["usd"], "0.03")
        self.assertLessEqual(len(self.runbook.ledger.path("generate.intent").read_bytes()), 512)

    def test_preview_keeps_original_when_check_fails(self):
        self.upload()
        self.runbook.submit()
        self.runbook.archive()
        self.grants.update(separate_generation_approval=True, official_usd_now=Decimal("0.022"))
        self.runbook.submit(True)
        self.image = self.image[:-12] + chunk(b"zzZz", b"unknown") + self.image[-12:]
        with self.assertRaises(ValueError):
            self.runbook.preview()
        self.assertEqual((self.previews / "first.raw").read_bytes(), self.image)
        self.assertEqual(self.runbook.ledger.read("preview.raw")["sha256"], digest(self.image))
        self.assertFalse(self.runbook.ledger.path("preview.intent").exists())
        self.assertEqual(len(self.objects), 3)
        with self.assertRaises(ValueError):
            self.runbook.preview()
        self.assertEqual((self.previews / "first.raw").read_bytes(), self.image)

    def test_preview_folder_must_be_private(self):
        self.previews.parent.chmod(0o755)
        with self.assertRaises(RuntimeError):
            Ledger().keep(b"x")
        self.previews.parent.chmod(0o700)
        self.previews.mkdir(mode=0o750)
        self.previews.chmod(0o750)
        with self.assertRaises(RuntimeError):
            Ledger().keep(b"x")
        self.assertFalse(Ledger.path("preview.raw").exists())

    def test_prerequisites(self):
        for key in CHECKS:
            self.checks[key] = False
            with self.assertRaises(ValueError):
                self.upload()
            self.checks[key] = True
        self.hashes.reverse()
        with self.assertRaises(ValueError):
            self.upload()
        with self.assertRaises(FileNotFoundError):
            self.runbook.submit()
        self.send.assert_not_called()

    def test_price_and_grant(self):
        self.upload()
        for price in (None, Decimal("NaN"), Decimal("6.401"), True, Decimal("-1")):
            self.grants["official_usd_now"] = price
            with self.assertRaises(ValueError):
                self.runbook.submit()
        self.grants.update(official_usd_now=Decimal("6.40"), admin_train_once=False)
        with self.assertRaises(ValueError):
            self.runbook.submit()
        self.assertFalse(self.posts)

    def test_lost_response(self):
        self.upload()
        self.send.reset_mock()
        self.send.side_effect = TimeoutError
        with self.assertRaises(TimeoutError):
            self.runbook.submit()
        self.runbook.ledger = Ledger()
        with self.assertRaises(FileExistsError):
            self.runbook.submit()
        self.send.assert_called_once()

    def test_bad_urls_and_gate(self):
        for url in ("http://fal.media/x", "https://fal.media.evil/x", "https://user@fal.media/x"):
            with self.assertRaises(ValueError):
                self.runbook.queue.download({"url": url}, 10)
        self.runbook.storage.permit = lambda *_: False
        with self.assertRaises(ValueError):
            self.upload()
        self.send.assert_not_called()

    def test_invalid_results(self):
        from training import check_preview, check_weights
        with self.assertRaises(ValueError):
            check_weights(b"<html>error</html>")
        with self.assertRaises(ValueError):
            check_preview(b"no image")
        self.send.side_effect = None
        self.send.return_value = b'{"status":"IN_PROGRESS","request_id":"id-1"}'
        with self.assertRaises(ValueError):
            self.runbook.queue.result(TRAIN, "id-1")
        self.send.assert_called_once()

    def test_storage_mismatch(self):
        self.send.side_effect = [b"", b"other"]
        with self.assertRaises(ValueError):
            self.upload()
        with self.assertRaises(FileNotFoundError):
            self.runbook.submit()
        self.assertFalse(self.posts)


class ReviewRegressions(unittest.TestCase):
    def test_operator_checkout_stops_on_git_error(self):
        import subprocess
        readme = Path(__file__).with_name("README.md").read_text()
        script = readme.split("## 별빛 서고 v0001 관리자")[1].split("```bash")[1].split("```")[0]
        for status in ("return 1", "echo dirty", "return 0"):
            stub = """git() {
                if [[ $1 == rev-parse ]]; then echo '<REVIEWED_COPY_PR_HEAD_SHA>'
                else %s
                fi
            }
            cd() { echo entered; }
            """ % status
            result = subprocess.run(["bash", "-c", stub + script], capture_output=True, timeout=5)
            self.assertEqual(b"entered" in result.stdout, status == "return 0")

    def test_invalid_dimensions_and_types(self):
        from training import check_weights
        for dtype, shape in (("F32", [1024]), ("F16", [True]), ("BF16", [-1]),
                             ("F16", [0]), ("F16", "1"), ("unknown", [1])):
            header = json.dumps({"lora": dict(dtype=dtype, shape=shape,
                                               data_offsets=[0, 2])}).encode()
            with self.subTest(dtype=dtype, shape=shape), self.assertRaises(ValueError):
                check_weights(struct.pack("<Q", len(header)) + header + b"xx")

    def test_truncated_response_without_file_size(self):
        from io import BytesIO
        from http.client import HTTPResponse
        from unittest.mock import Mock
        sock = Mock()
        sock.makefile.return_value = BytesIO(b"HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\nxx")
        response = HTTPResponse(sock)
        response.begin()
        self.addCleanup(response.close)
        with patch("http.client.HTTPSConnection") as connection:
            connection.return_value.getresponse.return_value = response
            with self.assertRaises(ValueError):
                Queue("dummy", lambda *_: True).download({"url": "https://fal.media/x"}, 1000)


class PreviewChunks(unittest.TestCase):
    def setUp(self):
        self.ihdr = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">II5B", 1024, 1024, 8, 2, 0, 0, 0))
        data = zlib.compress(bytes(3073*1024))
        self.idat = [chunk(b"IDAT", data[:100]), chunk(b"IDAT", data[100:])]
        self.iend = chunk(b"IEND", b"")
        self.srgb, self.gama = chunk(b"sRGB", b"\x00"), chunk(b"gAMA", struct.pack(">I", 45455))
        self.phys = chunk(b"pHYs", struct.pack(">IIB", 2835, 2835, 1))
        self.text = chunk(b"tEXt", b"parameters\x00https://example.invalid/?X-Amz-Signature=SECRET")

    def png(self, *middle, idat=None):
        return self.ihdr + b"".join(middle) + b"".join(idat or self.idat) + self.iend

    def test_plain_unchanged(self):
        from training import check_preview
        plain = self.png()
        self.assertEqual(check_preview(plain), plain)

    def test_ancillary_kept_or_dropped(self):
        from training import check_preview
        cleaned = check_preview(self.ihdr + self.srgb + self.gama + self.phys + self.text
                                + b"".join(self.idat) + chunk(b"tIME", bytes(7))
                                + chunk(b"iTXt", b"k\x00\x00\x00\x00\x00SECRET") + self.iend)
        self.assertEqual(cleaned, self.png(self.srgb, self.gama, self.phys))
        self.assertNotIn(b"SECRET", cleaned)

    def test_provenance_kept_opaque(self):
        from training import check_preview
        cabx = chunk(b"caBX", b"\x00\x00\x00\x10jumbopaque-provenance")
        with patch("builtins.print", side_effect=AssertionError), \
                patch("json.loads", side_effect=AssertionError):
            kept = check_preview(self.ihdr + cabx + self.text + b"".join(self.idat) + self.iend)
        self.assertEqual(kept, self.png(cabx))
        self.assertEqual(check_preview(self.png(self.srgb, cabx)), self.png(self.srgb, cabx))

    def test_rejected(self):
        from training import check_preview
        cabx = chunk(b"caBX", b"opaque")
        cases = {
            "duplicate caBX": self.png(cabx, cabx),
            "caBX after IDAT": self.ihdr + b"".join(self.idat) + cabx + self.iend,
            "bad caBX CRC": self.png(cabx[:-1] + bytes([cabx[-1] ^ 1])),
            "unknown ancillary": self.png(chunk(b"zzZz", b"x")),
            "unknown critical": self.png(chunk(b"ABCD", b"x")),
            "palette": self.png(chunk(b"PLTE", bytes(3))),
            "duplicate sRGB": self.png(self.srgb, self.srgb),
            "sRGB and iCCP": self.png(self.srgb, chunk(b"iCCP", b"p\x00\x00" + zlib.compress(b"icc"))),
            "sRGB after IDAT": self.ihdr + b"".join(self.idat) + self.srgb + self.iend,
            "pHYs after IDAT": self.ihdr + b"".join(self.idat) + self.phys + self.iend,
            "split IDAT": self.ihdr + self.idat[0] + self.text + self.idat[1] + self.iend,
            "bad sRGB intent": self.png(chunk(b"sRGB", b"\x04")),
            "bad pHYs unit": self.png(chunk(b"pHYs", struct.pack(">IIB", 1, 1, 2))),
            "long gAMA": self.png(chunk(b"gAMA", bytes(5))),
            "bad CRC": self.png(self.srgb[:-1] + b"\x00"),
            "before IHDR": b"\x89PNG\r\n\x1a\n" + self.srgb + self.png()[8:],
            "after IEND": self.png() + self.text,
            "short tIME": self.png(chunk(b"tIME", bytes(6))),
            "too many chunks": self.png(chunk(b"tEXt", b"k\x00") * 4096),
        }
        for name, data in cases.items():
            with self.subTest(name), self.assertRaises((ValueError, struct.error)):
                check_preview(data)

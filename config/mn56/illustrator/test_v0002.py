"""starlit v0002: version selection, v0001 regression, dataset build/verify, CLI flow.

Synthetic pictures and captions only. The real source, captions and built files stay in
the private prep folder and never enter the repository.
"""
import io
import json
import os
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch
import zipfile
import zlib

import admin
import dataset
import manual
import samples
import styles
import test_manual
import training
import transfer
from starlit import digest
from test_starlit import chunk

SIG = b"\x89PNG\r\n\x1a\n"
TRIGGER = "ggyaal_starlit"


def use(version):
    """Select a version for one test and always restore the default afterwards."""
    def wrap(test):
        test.addCleanup(styles.select, styles.DEFAULT)
        styles.select(version)
    return wrap


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else b if pb <= pc else c


def forward(rows, bpp, kinds):
    """Independent PNG encoder-side filtering (PNG 3rd ed. 7.3) for decoder tests."""
    out, prior = b"", bytes(len(rows[0]))
    for row, kind in zip(rows, kinds):
        line = bytearray()
        for i, x in enumerate(row):
            a = row[i-bpp] if i >= bpp else 0
            b = prior[i]
            c = prior[i-bpp] if i >= bpp else 0
            pred = [0, a, b, (a + b) // 2, paeth(a, b, c), 0][kind]
            line.append((x - pred) & 255)
        out += bytes([kind]) + bytes(line)
        prior = row
    return out


def png(width, height, rows, *, colour=2, kinds=None, split=1, cabx=True, extra=b"", ihdr=None):
    bpp = 4 if colour == 6 else 3
    kinds = kinds or [y % 5 for y in range(height)]
    packed = zlib.compress(forward(rows, bpp, kinds))
    step = -(-len(packed) // split)
    idat = b"".join(chunk(b"IDAT", packed[i:i+step]) for i in range(0, len(packed), step))
    header = ihdr or struct.pack(">IIBBBBB", width, height, 8, colour, 0, 0, 0)
    return (SIG + chunk(b"IHDR", header) + (chunk(b"caBX", b"c2pa-claim") if cabx else b"")
            + extra + idat + chunk(b"IEND", b""))


def rgb(seed, width=7, height=6, **kw):
    rows = [bytes((seed * 31 + x * 7 + y * 13 + c * 5) & 255 for x in range(width) for c in range(3))
            for y in range(height)]
    return png(width, height, rows, **kw), rows


def rgba(width=6, height=5, **kw):
    rows = []
    for y in range(height):
        row = bytearray()
        for x in range(width):
            row += bytes(((x * 40) & 255, (y * 50) & 255, 200, (0, 128, 255, 77)[(x + y) % 4]))
        rows.append(bytes(row))
    return png(width, height, rows, colour=6, **kw), rows


def source_zip(members, folder="main/"):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(zipfile.ZipInfo(folder), b"")
        for name, data in members.items():
            z.writestr(folder + name, data)
    return out.getvalue()


class Fixture(unittest.TestCase):
    """A four-picture source: 01 RGB split IDAT, 02 RGBA, 03 excluded, 04 RGB."""

    def setUp(self):
        self.addCleanup(styles.select, styles.DEFAULT)
        self.pictures = {"01.png": rgb(1, split=4)[0], "02.png": rgba()[0],
                         "03.png": rgb(3)[0], "04.png": rgb(4, width=5)[0]}
        self.write_config()
        self.captions = {"01": TRIGGER + ", a witch reading", "02": TRIGGER + ", a fox in a cloak",
                         "04": TRIGGER + ", a lantern at night"}

    def write_config(self, **change):
        self.source = source_zip(self.pictures)
        repository = json.loads(styles.CONFIG.read_bytes())
        entry = dict(style="styles/first/v0002", trigger=TRIGGER, data="dataset/3.zip", count=3,
                     inputs=["main.zip", "manifest.json", "3.zip"], flatten_alpha=["02"],
                     source=dict(name="main.zip", sha256=digest(self.source), folder="main/", count=4),
                     excluded=change.pop("excluded") if "excluded" in change else [
                         dict(source="03", sha256=digest(self.pictures["03.png"]), reason="duplicate")],
                     images=[[n, digest(self.pictures[n + ".png"])] for n in ("01", "02", "04")])
        entry.update(change)
        repository["v0002"] = entry
        folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        path = folder / "datasets.json"
        path.write_text(json.dumps(repository))
        self.enterContext(patch("styles.CONFIG", path))
        self.enterContext(patch.dict(styles._loaded, clear=True))
        styles._loaded.clear()

    def build(self):
        return dataset.build(self.source, self.captions, "v0002")


class Regression(unittest.TestCase):
    """v0001 keeps every historical name and behaviour when no version is given."""

    def test_default_names(self):
        self.assertEqual(styles.version(), "v0001")
        self.assertEqual(styles.prefix(), transfer.PREFIX)
        self.assertEqual(transfer.PREFIX, "ggyaal-illustrator/styles/first/v0001/")
        self.assertEqual(styles.data(), training.DATA)
        self.assertEqual(training.DATA, "dataset/24.zip")
        self.assertEqual(styles.inputs(), manual.FILES)
        self.assertEqual(manual.FILES, ("Ggyaal_Illustrator_Starter.zip", "Ggyaal_Starlit_24.zip",
                                        "Ggyaal_Starlit_24_clean.zip"))
        self.assertEqual(training.previews(), training.PREVIEWS)
        self.assertEqual(training.PREVIEWS, Path("/var/lib/ggyaal-illustrator/preview"))
        self.assertEqual(manual.rescue_folder(), manual.RESCUE)
        self.assertEqual(samples.STYLE, styles.style())
        self.assertEqual(manual.input_folders(), [manual.INCOMING] * 3)
        with patch("admin.state_directory", return_value=Path("/state")):
            self.assertEqual(training.Ledger.path("upload.receipt"),
                             Path("/state/ledger/starlit-v0001-upload.receipt"))
            self.assertEqual(training.Ledger.path("sample-v0001-people-1.01.raw").name,
                             "starlit-v0001-sample-v0001-people-1.01.raw")
            with self.assertRaises(ValueError):
                training.Ledger.path("sample-v0002-people-1.01.raw")

    def test_style_option(self):
        self.addCleanup(styles.select, styles.DEFAULT)
        self.assertEqual(manual.style_option(["train", "--reuse-key"]), ["train", "--reuse-key"])
        self.assertEqual(styles.version(), "v0001")
        self.assertEqual(manual.style_option(["train-v2", "--style-version", "v0002", "--reuse-key"]),
                         ["train-v2", "--reuse-key"])
        self.assertEqual(styles.version(), "v0002")
        for bad in (["upload", "--style-version"], ["upload", "--style-version", "v0003"],
                    ["upload", "--style-version", "v0002", "--style-version", "v0002"]):
            with self.assertRaises(ValueError):
                manual.style_option(bad)

    def test_storage_names(self):
        store = transfer.Storage("a" * 32, "test", None, None)
        self.assertTrue(store.base.endswith("/test/ggyaal-illustrator/styles/first/v0001/"))
        with patch("botocore.auth.S3SigV4Auth.add_auth"):
            store.signed("dataset/24.zip")
            store.signed("samples/v0001-people-1/01.png")
            for bad in ("dataset/33.zip", "samples/v0002-people-1/01.png"):
                with self.assertRaises(ValueError):
                    store.signed(bad)

    def test_samples_stay_v0001(self):
        definition = samples.load("v0001-people-1")
        self.assertEqual(definition["style"], "styles/first/v0001")
        with self.assertRaises(ValueError):
            samples.load("v0002-people-1")
        self.assertEqual(samples.name("v0001-people-1", "01"), "sample-v0001-people-1.01.intent")

    def test_repository_configuration(self):
        v1 = styles.dataset("v0001")
        self.assertEqual(v1, dict(style="styles/first/v0001", trigger=TRIGGER, data="dataset/24.zip",
                                  count=24, inputs=list(manual.FILES), flatten_alpha=[]))
        self.assertIn("datasets.json", manual.SOURCES)
        self.assertIn("styles.py", manual.SOURCES)
        self.assertIn("dataset.py", manual.SOURCES)


class Names(unittest.TestCase):
    def setUp(self):
        use("v0002")(self)

    def test_paths(self):
        self.assertEqual(styles.prefix(), "ggyaal-illustrator/styles/first/v0002/")
        self.assertEqual(styles.data(), "dataset/33.zip")
        self.assertEqual(styles.inputs(), ("main.zip", "manifest.json", "33.zip"))
        self.assertEqual(training.previews(), Path("/var/lib/ggyaal-illustrator/preview-v0002"))
        self.assertEqual(manual.rescue_folder(), Path("/var/lib/ggyaal-illustrator/rescue-v0002"))
        self.assertEqual(manual.input_folders()[0], manual.INCOMING)
        self.assertEqual(manual.input_folders()[2], ("/home", "ggyaal", ".local", "share",
                                                     "ggyaal-illustrator", "v0002-prep", "dataset"))
        with patch("admin.state_directory", return_value=Path("/state")):
            self.assertEqual(training.Ledger.path("upload.receipt").name, "starlit-v0002-upload.receipt")
            self.assertEqual(training.Ledger.path("sample-v0002-people-1.manifest.intent").name,
                             "starlit-v0002-sample-v0002-people-1.manifest.intent")
            with self.assertRaises(ValueError):
                training.Ledger.path("sample-v0001-people-1.01.raw")

    def test_storage(self):
        store = transfer.Storage("a" * 32, "test", None, None)
        self.assertTrue(store.base.endswith("/test/ggyaal-illustrator/styles/first/v0002/"))
        with patch("botocore.auth.S3SigV4Auth.add_auth"):
            store.signed("dataset/33.zip")
            store.signed("samples/v0002-people-1/manifest.json")
            for bad in ("dataset/24.zip", "samples/v0001-people-1/01.png"):
                with self.assertRaises(ValueError):
                    store.signed(bad)
            # Storage made for one version never signs for another one.
            styles.select("v0001")
            with self.assertRaises(ValueError):
                store.signed("adapter/model.safetensors")

    def test_sample_set(self):
        definition = samples.load("v0002-people-1")
        styles.select("v0001")
        first = samples.load("v0001-people-1")
        styles.select("v0002")
        self.assertEqual(definition["style"], "styles/first/v0002")
        # Same prompts, seeds 560101-560105, conditions and limits as v0001-people-1.
        self.assertEqual({k: v for k, v in definition.items() if k != "style"},
                         {k: v for k, v in first.items() if k != "style"})
        self.assertEqual([i["seed"] for i in definition["images"]], list(range(560101, 560106)))
        with self.assertRaises(ValueError):
            samples.load("v0001-people-1")
        self.assertEqual(samples.key("v0002-people-1", "01"), "samples/v0002-people-1/01.png")
        records = {samples.name("v0002-people-1"): dict(definition="d", weights="w", dataset="x",
                                                        unit_usd="0.022", total_usd="0.11")}
        document = samples.manifest("v0002-people-1", definition, records.get)
        self.assertEqual(document["style"], "styles/first/v0002")
        self.assertEqual(document["prefix"], "ggyaal-illustrator/styles/first/v0002/samples/v0002-people-1/")

    def test_repository_dataset(self):
        config = styles.dataset("v0002")
        self.assertEqual(config["count"], 33)
        self.assertEqual(config["trigger"], TRIGGER)
        self.assertEqual(config["source"]["sha256"][:8] + config["source"]["sha256"][-4:], "9abf5883f5a2")
        self.assertEqual([i[0] for i in config["images"]],
                         [f"{n:02}" for n in range(1, 35) if n != 4])
        self.assertEqual([i["source"] for i in config["excluded"]], ["04"])
        self.assertEqual(config["flatten_alpha"], ["07"])
        # Hashes and rules only: no caption text in the repository configuration.
        self.assertNotIn("caption", styles.CONFIG.read_text())


class Build(Fixture):
    def test_build(self):
        data, manifest = self.build()
        self.assertEqual((data, manifest), self.build())
        z = zipfile.ZipFile(io.BytesIO(data))
        self.assertEqual(z.namelist(), ["01.png", "01.txt", "02.png", "02.txt", "03.png", "03.txt"])
        self.assertEqual(z.read("03.txt"), (TRIGGER + ", a lantern at night\n").encode())
        document = json.loads(manifest)
        self.assertEqual(document["dataset_sha256"], digest(data))
        self.assertEqual(document["data"], "dataset/3.zip")
        self.assertEqual([(r["id"], r["source"]) for r in document["images"]],
                         [("01", "01"), ("02", "02"), ("03", "04")])
        self.assertEqual(document["converted"], ["02"])
        self.assertEqual([r["converted"] for r in document["images"]], [None, "rgba-on-white", None])
        self.assertEqual(document["excluded"][0]["source"], "03")
        for row in document["images"]:
            self.assertEqual(row["png_sha256"], digest(z.read(row["id"] + ".png")))
            self.assertEqual(row["txt_sha256"], digest(z.read(row["id"] + ".txt")))
            self.assertEqual(row["source_sha256"], digest(self.pictures[row["source"] + ".png"]))
            self.assertEqual(row["caption"], self.captions[row["source"]])
        for name in ("01.png", "02.png", "03.png"):
            kinds = [k for k, _, _ in dataset.chunks(z.read(name))]
            self.assertNotIn(b"caBX", kinds)
            self.assertEqual(set(kinds), {b"IHDR", b"IDAT", b"IEND"})
        # 01 keeps its pixel data byte for byte, split IDAT chunks included.
        self.assertEqual(z.read("01.png"), self.pictures["01.png"].replace(chunk(b"caBX", b"c2pa-claim"), b""))
        self.assertEqual([k for k, _, _ in dataset.chunks(z.read("01.png"))].count(b"IDAT"), 4)

    def test_flatten_on_white(self):
        data, _ = self.build()
        stored = zipfile.ZipFile(io.BytesIO(data)).read("02.png")
        width, height, channels, raw, _ = dataset.decode(stored)
        self.assertEqual((width, height, channels), (6, 5, 3))
        _, rows = rgba()
        got = dataset.unfilter(raw, width, height, 3)
        for y in range(height):
            for x in range(width):
                r, g, b, a = rows[y][4*x:4*x+4]
                expected = [round((c * a + 255 * (255 - a)) / 255 + 1e-9) for c in (r, g, b)]
                self.assertEqual(list(got[y][3*x:3*x+3]), expected)
        # Opaque pixels keep their colour, transparent ones become white.
        self.assertEqual(list(got[0][0:3]), [255, 255, 255])

    def test_unfilter_every_filter(self):
        for kind in range(5):
            for channels, colour in ((3, 2), (4, 6)):
                rows = [bytes((x * 37 + y * 101 + kind) & 255 for x in range(5 * channels))
                        for y in range(4)]
                image = png(5, 4, rows, colour=colour, kinds=[kind] * 4)
                width, height, got_channels, raw, _ = dataset.decode(image, alpha=True)
                self.assertEqual(dataset.unfilter(raw, width, height, got_channels), rows)

    def test_verify(self):
        data, manifest = self.build()
        self.assertEqual(dataset.verify(self.source, data, manifest, "v0002"),
                         dict(trigger=TRIGGER, count=3, dataset_sha256=digest(data)))
        document = json.loads(manifest)
        document["images"][0]["caption"] = TRIGGER + ", something else"
        changed = dataset.encode(document)
        z = zipfile.ZipFile(io.BytesIO(data))
        repacked = io.BytesIO()
        with zipfile.ZipFile(repacked, "w") as out:
            for name in z.namelist():
                out.writestr(zipfile.ZipInfo(name), z.read(name) if name != "02.png" else rgb(9)[0])
        for args in ((self.source, data, changed), (self.source, repacked.getvalue(), manifest),
                     (self.source, data + b"x", manifest), (self.source, data, manifest + b" "),
                     (self.source + b"x", data, manifest)):
            with self.subTest(), self.assertRaises(ValueError):
                dataset.verify(*args, "v0002")

    def test_v0001_has_no_build(self):
        with self.assertRaises(ValueError):
            dataset.build(self.source, self.captions, "v0001")


class Rejected(Fixture):
    def expect(self, **pictures):
        self.pictures.update(pictures)
        self.write_config()
        with self.assertRaises(ValueError):
            self.build()

    def test_captions(self):
        for caption in ("a witch", TRIGGER + ",a witch", TRIGGER + ", " + TRIGGER, TRIGGER + ", ",
                        TRIGGER + ", café", TRIGGER + ", two\nlines", " " + TRIGGER + ", x",
                        TRIGGER + ", a fox in a cloak", TRIGGER + ", " + "x" * 2000):
            captions = dict(self.captions, **{"01": caption})
            with self.subTest(caption=caption), self.assertRaises(ValueError):
                dataset.build(self.source, captions, "v0002")
        with self.assertRaises(ValueError):
            dataset.build(self.source, {"01": self.captions["01"]}, "v0002")

    def test_unlisted_rgba(self):
        self.expect(**{"04.png": rgba()[0]})

    def test_listed_rgb(self):
        self.write_config(flatten_alpha=["01"])
        styles._loaded.clear()
        with self.assertRaises(ValueError):
            self.build()

    def test_duplicate_picture(self):
        # Same scanlines, different IDAT split and no caBX: still one picture (as in v0001,
        # compared on filtered scanlines; re-encoded or similar pictures are reviewed by eye).
        _, rows = rgb(1)
        self.expect(**{"04.png": png(7, 6, rows, split=2, cabx=False)})

    def test_png_layout(self):
        _, rows = rgb(4, width=5)
        for bad in (png(5, 6, rows, extra=chunk(b"tEXt", b"prompt\x00x")),
                    png(5, 6, rows, extra=chunk(b"iCCP", b"x")),
                    png(5, 6, rows, ihdr=struct.pack(">IIBBBBB", 5, 6, 8, 2, 0, 0, 1)),
                    png(5, 6, rows, ihdr=struct.pack(">IIBBBBB", 5, 6, 16, 2, 0, 0, 0)),
                    png(5, 6, rows, ihdr=struct.pack(">IIBBBBB", 5, 6, 8, 0, 0, 0, 0)),
                    png(5, 6, rows) + b"trailing",
                    png(5, 6, rows).replace(b"IEND", b"IENd"),
                    png(5, 6, rows, kinds=[5] * 6)):
            with self.subTest():
                self.expect(**{"04.png": bad})

    def test_source_archive(self):
        original = dict(self.pictures)
        for change in ("extra", "missing"):
            self.pictures = dict(original)
            if change == "extra":
                self.pictures["05.png"] = rgb(5)[0]
            else:
                del self.pictures["03.png"]
            self.write_config(excluded=[dict(source="03", sha256=digest(original["03.png"]), reason="x")])
            # The configuration matches this archive's hash; its member list must still be exact.
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.build()
        self.pictures = original
        self.write_config()
        config = styles.dataset("v0002")
        config["source"]["folder"] = "other/"
        with patch("styles.dataset", return_value=config), self.assertRaises(ValueError):
            self.build()

    def test_pinned_hashes(self):
        self.write_config(images=[["01", "0" * 64], ["02", digest(self.pictures["02.png"])],
                                  ["04", digest(self.pictures["04.png"])]])
        with self.assertRaises(ValueError):
            self.build()
        self.write_config(excluded=[dict(source="03", sha256="0" * 64, reason="duplicate")])
        with self.assertRaises(ValueError):
            self.build()

    def test_configuration(self):
        for change in (dict(count=2), dict(data="dataset/33.zip"), dict(flatten_alpha=["03"]),
                       dict(excluded=[]), dict(images=[["02", "a" * 64], ["01", "b" * 64], ["04", "c" * 64]]),
                       dict(inputs=["main.zip", "3.zip", "manifest.json"]), dict(style="styles/first/v0001")):
            self.write_config(**change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                styles.dataset("v0002")


class Command(Fixture):
    """dataset.py build: private prep folder in, private prep folder out, never overwrites."""

    def setUp(self):
        super().setUp()
        home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ, HOME=str(home)))
        incoming = home / "ggyaal-illustrator/incoming"
        incoming.mkdir(parents=True)
        (incoming / "main.zip").write_bytes(self.source)
        self.prep = home / ".local/share/ggyaal-illustrator/v0002-prep"
        (self.prep / "captions").mkdir(parents=True)
        for original, text in self.captions.items():
            (self.prep / "captions" / (original + ".txt")).write_text(text + "\n")
        # The excluded picture's caption draft may exist; it is never read.
        (self.prep / "captions" / "03.txt").write_text("not used\n")

    def test_build_command(self):
        with patch("builtins.print") as shown:
            dataset.main(["build"])
        folder = self.prep / "dataset"
        data, manifest = self.build()
        self.assertEqual((folder / "3.zip").read_bytes(), data)
        self.assertEqual((folder / "manifest.json").read_bytes(), manifest)
        self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
        self.assertEqual((folder / "3.zip").stat().st_mode & 0o777, 0o600)
        lines = [c.args[0] for c in shown.call_args_list]
        self.assertEqual(lines[:3], [f"main.zip {digest(self.source)}", f"manifest.json {digest(manifest)}",
                                     f"3.zip {digest(data)}"])
        with self.assertRaises(FileExistsError):
            dataset.main(["build"])
        self.assertEqual((folder / "3.zip").read_bytes(), data)

    def test_caption_file_format(self):
        (self.prep / "captions/01.txt").write_text(self.captions["01"])
        with self.assertRaises(ValueError):
            dataset.main(["build"])
        self.assertFalse((self.prep / "dataset").exists())

    def test_arguments(self):
        for bad in (["build", "--style-version", "v0001"], ["upload"], ["build", "--style-version"]):
            with self.assertRaises(ValueError):
                dataset.main(bad)


class Flow(Fixture):
    """Real CLI, worker socket and ledger with --style-version v0002."""
    for _name in ("answer", "start", "fake"):
        locals()[_name] = getattr(test_manual.Manual, _name)

    def setUp(self):
        super().setUp()
        test_manual.Manual.setUp(self)
        self.target = self.enterContext(patch("admin.confirm_target"))
        self.data, self.manifest = self.build()
        self.blobs = [self.source, self.manifest, self.data]
        self.hashes = [digest(b) for b in self.blobs]

    def secret(self, prompt):
        for name, sha in zip(styles.inputs(), self.hashes):
            if prompt.startswith(name + " "):
                return sha
        return test_manual.Manual.secret(self, prompt)

    def files(self, stack):
        result = []
        for data in self.blobs:
            file = stack.enter_context(tempfile.TemporaryFile())
            file.write(data)
            file.seek(0)
            result.append(file.fileno())
        return result

    def run_cli(self, *args):
        manual.main([*args, "--style-version", "v0002"])

    def ledger_names(self):
        return sorted(p.name for p in (admin.state_directory() / "ledger").iterdir())

    def test_upload_train_archive(self):
        # A finished v0001 history never blocks v0002 and is never touched by it.
        old = admin.state_directory() / "ledger" / "starlit-v0001-upload.receipt"
        old.write_bytes(b'{"kept": true}')
        prompts = []
        answer = self.answer
        with patch("builtins.input", side_effect=lambda p: prompts.append(p) or answer(p)):
            self.run_cli("upload")
        self.assertIn("3 pairs visually reviewed", " ".join(prompts))
        key = [k for k in self.objects if k.endswith("/test/ggyaal-illustrator/styles/first/v0002/dataset/3.zip")]
        self.assertEqual([self.objects[k] for k in key], [self.data])
        self.assertEqual(len(self.objects), 1)
        styles.select("v0002")
        receipt = manual.Ledger().read("upload.receipt")
        self.assertEqual(receipt["hashes"], self.hashes)
        self.assertEqual(receipt["trigger"], TRIGGER)
        # The v0001 trainer and its retries are refused for v0002 before any request.
        for args in (("train",), ("train", "--second-attempt")):
            with self.assertRaises(ValueError):
                self.run_cli(*args)
        self.assertEqual(self.posts, [])
        prompts.clear()
        with patch("builtins.input", side_effect=lambda p: prompts.append(p) or answer(p)):
            self.run_cli("train-v2")
        self.assertTrue(any("v0002 학습 요청 0건" in p for p in prompts))
        self.assertTrue(any("Starlit v0002 1000 steps once" in p for p in prompts))
        self.target.assert_called_once_with("train-v2", digest(b"a" * 32 + b"/test"), manual=True)
        self.assertEqual(len(self.posts), 1)
        url, payload = self.posts[0]
        self.assertEqual(url, "https://queue.fal.run/" + transfer.TRAIN_V2)
        self.assertEqual(payload["steps"], 1000)
        self.assertIn("styles/first/v0002/dataset/3.zip?X-Amz-", payload["image_data_url"])
        styles.select("v0002")
        intent = manual.Ledger().read("train-v2.intent")
        self.assertEqual((intent["attempts"], intent["steps"], intent["usd"], intent["endpoint"]),
                         (1, 1000, "6.40", transfer.TRAIN_V2))
        self.assertEqual(intent["hashes"], self.hashes)
        with self.assertRaises(ValueError):
            self.run_cli("train-v2")
        self.assertEqual(len(self.posts), 1)
        self.run_cli("archive")
        stored = [k for k in self.objects if "/styles/first/v0002/" in k]
        self.assertEqual(len(stored), len(self.objects))
        result = json.loads(next(v for k, v in self.objects.items() if k.endswith("manifest/result.json")))
        self.assertEqual(result["dataset"], digest(self.data))
        self.assertEqual(old.read_bytes(), b'{"kept": true}')
        names = self.ledger_names()
        self.assertEqual([n for n in names if n.startswith("starlit-v0001-")], ["starlit-v0001-upload.receipt"])
        self.assertTrue(all(n.startswith(("starlit-v0001-upload", "starlit-v0002-")) for n in names))
        self.assertFalse(list(admin.BASE.iterdir()))

    def test_upload_rejects_changes(self):
        document = json.loads(self.manifest)
        document["images"][1]["caption"] = TRIGGER + ", a different caption"
        for index, bad in ((1, dataset.encode(document)), (2, self.data + b"x")):
            self.blobs[index] = bad
            self.hashes[index] = digest(bad)
            with self.subTest(index=index), self.assertRaises(ValueError):
                self.run_cli("upload")
            self.blobs, self.hashes = [self.source, self.manifest, self.data], \
                [digest(b) for b in (self.source, self.manifest, self.data)]
        self.hashes.reverse()
        with self.assertRaises(ValueError):
            self.run_cli("upload")
        self.send.assert_not_called()
        self.assertEqual(self.ledger_names(), [])

    def test_sample_set_follows_version(self):
        # A v0002 set never runs under the default version, and needs the v0002 archive.
        for args in (["sample-set", "--set", "v0002-people-1"],
                     ["sample-set", "--set", "v0001-people-1", "--style-version", "v0002"],
                     ["sample-set", "--set", "v0002-people-1", "--style-version", "v0002"]):
            with self.subTest(args=args), self.assertRaises((ValueError, FileNotFoundError)):
                manual.main(args)
        self.send.assert_not_called()
        self.assertEqual(self.ledger_names(), [])

    def test_v0001_default_untouched(self):
        # Without the option the command is the v0001 one: its input names and ledger.
        with self.assertRaises(ValueError):
            manual.main(["upload"])
        self.assertEqual(styles.version(), "v0001")
        self.send.assert_not_called()
        self.assertEqual(self.ledger_names(), [])


if __name__ == "__main__":
    unittest.main()

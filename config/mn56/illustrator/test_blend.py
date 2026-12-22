"""blend-* sample sets: two stored LoRAs with per-LoRA scales in one fal request."""
import json
from pathlib import Path
from unittest.mock import patch
import unittest

import admin
import manual
import samples
import styles
import test_samples
import training
import transfer
from starlit import digest

BLENDS = {"blend-a": (0.8, 0.4), "blend-b": (0.7, 0.7), "blend-c": (1.0, 0.3)}
TAGS = {"blend-a": "v0001s080-v0002s040", "blend-b": "v0001s070-v0002s070",
        "blend-c": "v0001s100-v0002s030"}


class Definitions(unittest.TestCase):
    def setUp(self):
        self.addCleanup(styles.select, styles.DEFAULT)
        styles.select(styles.BLEND)

    def test_repository_blends(self):
        styles.select("v0001")
        people = samples.load("v0001-people-1")
        styles.select(styles.BLEND)
        for name, (first, second) in BLENDS.items():
            definition = samples.load(name)
            # Same prompts, seeds 560101..560105 and conditions as v0001-people-1, minus lora_scale.
            self.assertEqual(definition["images"], people["images"])
            self.assertEqual(definition["trigger"], people["trigger"])
            self.assertEqual(definition["conditions"],
                             {k: v for k, v in people["conditions"].items() if k != "lora_scale"})
            self.assertEqual(definition["price_limit_usd"], {"per_image": "0.03", "total": "0.15"})
            self.assertEqual(definition["style"], "styles/first/blend")
            self.assertEqual(definition["loras"], [{"version": "v0001", "scale": first},
                                                   {"version": "v0002", "scale": second}])
            self.assertEqual(samples.tag(definition), TAGS[name])

    def test_invalid_blends(self):
        base = samples.load("blend-a")
        bad = [
            lambda d: d["loras"][0].update(scale=0.0),
            lambda d: d["loras"][0].update(scale=-0.1),
            lambda d: d["loras"][1].update(scale=2.01),
            lambda d: d["loras"][1].update(scale=3.0),
            lambda d: d["loras"][1].update(scale=1),
            lambda d: d["loras"][1].update(scale=True),
            lambda d: d["loras"][1].update(scale="0.4"),
            lambda d: d["loras"][1].update(scale=0.405),
            lambda d: d["loras"][1].update(scale=float("nan")),
            lambda d: d["loras"][1].update(version="v0001"),
            lambda d: d["loras"][1].update(version="v0003"),
            lambda d: d["loras"][1].update(version="blend"),
            lambda d: d["loras"][1].update(path="https://example.invalid/x"),
            lambda d: d["loras"].pop(),
            lambda d: d["loras"].append(dict(version="v0002", scale=0.1)),
            lambda d: d.update(loras=[]),
            lambda d: d.pop("loras"),
            lambda d: d["conditions"].update(lora_scale=1.0),
            lambda d: d.update(style="styles/first/v0001"),
            lambda d: d["price_limit_usd"].update(total="0.16"),
        ]
        for change in bad:
            definition = json.loads(json.dumps(base))
            change(definition)
            with self.subTest(definition=definition), self.assertRaises(ValueError):
                samples.validate("blend-a", definition)

    def test_versions_stay_apart(self):
        # A blend never loads under a stored version, nor a version set under blend.
        for name in ("v0001-people-1", "v0002-people-1"):
            with self.assertRaises(ValueError):
                samples.load(name)
        for version in styles.VERSIONS:
            styles.select(version)
            with self.assertRaises(ValueError):
                samples.load("blend-a")
        # The single-LoRA definition stays without loras and with lora_scale in (0, 2].
        styles.select("v0001")
        people = samples.load("v0001-people-1")
        for scale in (0.0, -1.0, 2.5):
            definition = json.loads(json.dumps(people))
            definition["conditions"]["lora_scale"] = scale
            with self.assertRaises(ValueError):
                samples.validate("v0001-people-1", definition)
        definition = json.loads(json.dumps(people))
        definition["loras"] = [{"version": "v0001", "scale": 1.0}, {"version": "v0002", "scale": 0.5}]
        with self.assertRaises(ValueError):
            samples.validate("v0001-people-1", definition)

    def test_payload(self):
        definition = samples.load("blend-a")
        image = definition["images"][0]
        payload = samples.payload(definition, image, ["https://r2/v0001", "https://r2/v0002"])
        self.assertEqual(payload["loras"], [{"path": "https://r2/v0001", "scale": 0.8},
                                            {"path": "https://r2/v0002", "scale": 0.4}])
        self.assertEqual(payload["image_size"], {"width": 1024, "height": 1024})
        self.assertEqual(payload["seed"], 560101)
        self.assertNotIn("lora_scale", payload)
        for urls in (["https://r2/v0001"], ["a", "b", "c"]):
            with self.assertRaises(ValueError):
                samples.payload(definition, image, urls)

    def test_single_payload_unchanged(self):
        styles.select("v0001")
        definition = samples.load("v0001-people-1")
        image = definition["images"][1]
        self.assertEqual(samples.payload(definition, image, ["https://r2/model"]), dict(
            prompt="ggyaal_starlit, " + image["prompt"], seed=560102,
            image_size={"width": 1024, "height": 1024}, num_images=1, num_inference_steps=28,
            guidance_scale=2.5, acceleration="regular", enable_prompt_expansion=False,
            enable_safety_checker=True, output_format="png",
            loras=[{"path": "https://r2/model", "scale": 1.0}]))
        with self.assertRaises(ValueError):
            samples.payload(definition, image, ["a", "b"])

    def test_names(self):
        self.enterContext(patch("admin.state_directory", return_value=Path("/state")))
        definition = samples.load("blend-a")
        styles.select(styles.BLEND, samples.tag(definition))
        self.assertEqual(training.Ledger.path(samples.name("blend-a", "01")).name,
                         "starlit-blend-v0001s080-v0002s040-sample-blend-a.01.intent")
        self.assertEqual(training.Ledger.path("archive.receipt", "v0002").name, "starlit-v0002-archive.receipt")
        for name, version in (("archive.intent", "v0002"), ("upload.receipt", "blend"),
                              ("sample-v0001-people-1.intent", "v0001")):
            with self.assertRaises(ValueError):
                training.Ledger.path(name, version)
        self.assertEqual(samples.key("blend-a", "03"), "blend-a/03.png")
        self.assertEqual(samples.key("blend-a"), "blend-a/manifest.json")
        # Without a combination, a blend has no ledger names at all.
        styles.select(styles.BLEND)
        with self.assertRaises(ValueError):
            training.Ledger.path(samples.name("blend-a"))
        for bad in ("v0001s80-v0002s040", "v0001s080", "x"):
            with self.assertRaises(ValueError):
                styles.select(styles.BLEND, bad)
        with self.assertRaises(ValueError):
            styles.select("v0001", "v0001s080-v0002s040")
        styles.select("v0001")
        with self.assertRaises(ValueError):
            training.Ledger.path("archive.receipt", "v0002")

    def test_storage_names(self):
        store = transfer.Storage("a" * 32, "bucket", None, None)
        self.assertTrue(store.base.endswith("/bucket/ggyaal-illustrator/styles/first/blend/"))
        self.assertEqual(store.scope_of("v0002"),
                         digest(b"https://" + b"a" * 32 + b".r2.cloudflarestorage.com/bucket/"
                                b"ggyaal-illustrator/styles/first/v0002/"))
        with patch.object(transfer.Storage, "_sign", lambda self, url, data, share: url):
            self.assertTrue(store.signed("blend-a/01.png").endswith("/styles/first/blend/blend-a/01.png"))
            self.assertTrue(store.shared_adapter("v0002").endswith(
                "/styles/first/v0002/adapter/model.safetensors"))
            for bad in ("adapter/model.safetensors", "samples/blend-a/01.png", "dataset/24.zip",
                        "samples/v0001-people-1/01.png", "blend-a/../v0001/adapter/model.safetensors"):
                with self.assertRaises(ValueError):
                    store.signed(bad)
            for bad in ("blend", "v0003"):
                with self.assertRaises(ValueError):
                    store.shared_adapter(bad)
            styles.select("v0001")
            single = transfer.Storage("a" * 32, "bucket", None, None)
            with self.assertRaises(ValueError):
                single.shared_adapter("v0002")
            with self.assertRaises(ValueError):
                single.signed("blend-a/01.png")


class BlendSet(test_samples.SampleSet):
    """The real CLI, worker socket and ledger for blend-a over stored v0001 and v0002."""
    SET = "blend-a"

    def setUp(self):
        self.addCleanup(styles.select, styles.DEFAULT)
        # Inherited single-set cases run unchanged against blend-a.
        self.enterContext(patch("test_samples.SET", self.SET))
        self.prompts = []
        super().setUp()
        definitions = json.loads(samples.DEFINITIONS.read_bytes())
        for name in BLENDS:
            definitions[name]["trigger"] = "style"
        samples.DEFINITIONS.write_text(json.dumps(definitions))
        # v0002 has its own stored receipts: same synthetic run, different weights.
        ledger = admin.state_directory() / "ledger"
        self.weights = {"v0001": json.loads(admin.read_record(ledger / "starlit-v0001-archive.receipt"))["weights"],
                        "v0002": "b" * 64}
        upload = json.loads(admin.read_record(ledger / "starlit-v0001-upload.receipt"))
        archive = json.loads(admin.read_record(ledger / "starlit-v0001-archive.receipt"))
        store = transfer.Storage(self.secret("R2_ACCOUNT_ID"), self.secret("R2_BUCKET"), None, None)
        upload.update(target=store.scope_of("v0002"), hashes=upload["hashes"][:2] + ["c" * 64])
        archive.update(weights=self.weights["v0002"])
        admin.save(ledger / "starlit-v0002-upload.receipt", json.dumps(upload, sort_keys=True).encode())
        admin.save(ledger / "starlit-v0002-archive.receipt", json.dumps(archive, sort_keys=True).encode())
        self.before = {p.name: p.read_bytes() for p in ledger.iterdir()}
        self.stored_before = dict(self.objects)

    def answer(self, prompt):
        self.prompts.append(prompt)
        return super().answer(prompt)

    def run_set(self, *extra):
        manual.main(["sample-set", "--set", self.SET, *extra])

    def ledger(self, nn=None, kind="intent"):
        styles.select(styles.BLEND, TAGS[self.SET])
        return manual.Ledger.path(samples.name(self.SET, nn, kind) if nn else samples.name(self.SET, kind=kind))

    def object(self, name):
        found = [v for k, v in self.objects.items()
                 if k.endswith("ggyaal-illustrator/styles/first/blend/" + self.SET + "/" + name)]
        self.assertLessEqual(len(found), 1)
        return found[0] if found else None

    def read(self, nn=None, kind="intent"):
        return json.loads(admin.read_record(self.ledger(nn, kind)))

    def test_full_set(self):
        with patch("admin.existing", wraps=admin.existing) as read, \
                patch("admin.environment", side_effect=AssertionError):
            self.run_set("--reuse-key")
        read.assert_called_once_with("r2", "fal")
        self.assertTrue(any("LoRA v0001 0.8 + v0002 0.4, no retry" in p for p in self.prompts))
        self.assertEqual(len(self.posts), 5)
        styles.select(styles.BLEND)
        definition = samples.load(self.SET)
        for (url, payload), image, prompt in zip(self.posts, definition["images"], test_samples.PROMPTS):
            self.assertEqual(url, "https://queue.fal.run/fal-ai/flux-2/lora")
            loras = payload.pop("loras")
            self.assertEqual([item["scale"] for item in loras], [0.8, 0.4])
            self.assertEqual([set(item) for item in loras], [{"path", "scale"}] * 2)
            self.assertIn("/styles/first/v0001/adapter/model.safetensors?", loras[0]["path"])
            self.assertIn("/styles/first/v0002/adapter/model.safetensors?", loras[1]["path"])
            for item in loras:
                self.assertIn("X-Amz-Expires=900", item["path"])
            self.assertEqual(payload, dict(
                prompt="style, " + prompt, seed=image["seed"], image_size={"width": 1024, "height": 1024},
                num_images=1, num_inference_steps=28, guidance_scale=2.5, acceleration="regular",
                enable_prompt_expansion=False, enable_safety_checker=True, output_format="png"))
        components = [dict(version="v0001", scale=0.8, weights_sha256=self.weights["v0001"],
                           dataset_sha256=json.loads(self.before["starlit-v0001-upload.receipt"])["hashes"][2]),
                      dict(version="v0002", scale=0.4, weights_sha256="b" * 64, dataset_sha256="c" * 64)]
        weights = digest(json.dumps(components, sort_keys=True, separators=(",", ":")).encode())
        started = self.read()
        self.assertEqual((started["weights"], started["count"], started["total_usd"]), (weights, 5, "0.11"))
        self.assertEqual(started["dataset"], digest(json.dumps(
            [c["dataset_sha256"] for c in components], separators=(",", ":")).encode()))
        for nn in test_samples.IDS:
            self.assertEqual(self.read(nn)["weights"], weights)
            self.assertEqual(self.read(nn, "receipt"), "req-" + nn)
            self.assertTrue(self.object(nn + ".png"))
        document = json.loads(self.object("manifest.json"))
        self.assertEqual(document["loras"], components)
        self.assertEqual(document["combination"], "v0001s080-v0002s040")
        self.assertEqual(document["style"], "styles/first/blend")
        self.assertEqual(document["prefix"], "ggyaal-illustrator/styles/first/blend/blend-a/")
        self.assertEqual(document["images"][2]["key"], "ggyaal-illustrator/styles/first/blend/blend-a/03.png")
        self.assertEqual([i["status"] for i in document["images"]], ["stored"] * 5)
        # v0001 and v0002 ledgers and objects are untouched; blend names carry the scales.
        folder = admin.state_directory() / "ledger"
        after = {p.name: p.read_bytes() for p in folder.iterdir()}
        for name, data in self.before.items():
            self.assertEqual(after[name], data)
        added = set(after) - set(self.before)
        # set intent, five records per image (intent, receipt, raw, store intent and receipt), manifest pair
        self.assertEqual(len(added), 1 + 5 * 5 + 2)
        self.assertTrue(all(n.startswith("starlit-blend-v0001s080-v0002s040-sample-blend-a.") for n in added))
        new = {k for k in self.objects if k not in self.stored_before}
        self.assertEqual(len(new), 6)
        self.assertTrue(all("/ggyaal-illustrator/styles/first/blend/blend-a/" in k for k in new))
        self.assertTrue((self.previews.parent / "samples" / "blend-a" / "01.raw").exists())
        self.assert_blocked()
        self.assert_blocked("--collect")
        self.assertFalse(list(admin.BASE.iterdir()))

    def test_signed_urls_absent_from_records(self):
        self.run_set("--reuse-key")
        urls = [item["path"] for _, p in self.posts for item in p["loras"]]
        self.assertEqual(len(urls), 10)
        folders = (admin.state_directory() / "ledger", self.previews.parent / "samples" / self.SET)
        for url in urls:
            signature = url.split("X-Amz-Signature=")[1].encode()
            for folder in folders:
                for path in folder.iterdir():
                    self.assertNotIn(signature, path.read_bytes())
            for blob in self.objects.values():
                self.assertNotIn(signature, blob)
        self.assertNotIn(b"X-Amz-", self.object("manifest.json"))

    def test_other_combination_has_its_own_ledger(self):
        self.run_set()
        self.SET = "blend-c"
        self.run_set()
        names = [p.name for p in (admin.state_directory() / "ledger").iterdir()]
        self.assertTrue(any(n.startswith("starlit-blend-v0001s100-v0002s030-sample-blend-c.") for n in names))
        self.assertEqual(len(self.posts), 10)
        self.assertEqual([item["scale"] for item in self.posts[-1][1]["loras"]], [1.0, 0.3])

    def test_changed_scales_never_reopen_a_set(self):
        self.run_set()
        definitions = json.loads(samples.DEFINITIONS.read_bytes())
        definitions[self.SET]["loras"][1]["scale"] = 0.5
        samples.DEFINITIONS.write_text(json.dumps(definitions))
        self.assert_blocked()
        self.assertEqual(len(self.posts), 5)

    def test_style_version_refused(self):
        for version in ("v0001", "v0002", "blend"):
            with self.subTest(version=version), self.assertRaises(ValueError):
                manual.main(["sample-set", "--set", self.SET, "--style-version", version])
        self.assertFalse(self.posts)
        manual.subprocess.Popen.assert_not_called()

    def test_requires_both_archives(self):
        (admin.state_directory() / "ledger" / "starlit-v0002-archive.receipt").unlink()
        self.assert_blocked()
        self.assertFalse(self.ledger().exists())

    def test_requires_matching_trigger_and_archive(self):
        path = admin.state_directory() / "ledger" / "starlit-v0002-archive.receipt"
        archive = json.loads(path.read_bytes())
        path.unlink()
        admin.save(path, json.dumps(dict(archive, trigger="other")).encode())
        self.assert_blocked()

    def test_requires_matching_target(self):
        path = admin.state_directory() / "ledger" / "starlit-v0002-upload.receipt"
        upload = json.loads(path.read_bytes())
        path.unlink()
        admin.save(path, json.dumps(dict(upload, target="d" * 64)).encode())
        with self.assertRaises(ValueError):
            self.run_set("--reuse-key")
        self.assertFalse(self.posts)
        manual.subprocess.Popen.assert_not_called()

    # Single-LoRA argument and raw-location cases are covered by test_samples.
    test_arguments = None
    test_raw_location_must_be_private = None


if __name__ == "__main__":
    unittest.main()

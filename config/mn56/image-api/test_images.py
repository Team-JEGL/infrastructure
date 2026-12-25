import json
import struct
import tempfile
import unittest
import zlib
from pathlib import Path

import images
from test_service import PNG, policy

HERE = Path(__file__).parent


def chunks(png):
    pos, found = 8, []
    while pos < len(png):
        (length,) = struct.unpack(">I", png[pos : pos + 4])
        kind = png[pos + 4 : pos + 8]
        data = png[pos + 8 : pos + 8 + length]
        (crc,) = struct.unpack(">I", png[pos + 8 + length : pos + 12 + length])
        assert crc == zlib.crc32(kind + data)
        found.append((kind, data))
        pos += 12 + length
    return found


class ParseTests(unittest.TestCase):
    def test_modes(self):
        legacy = images.parse({"prompt": " 별빛 "})
        self.assertEqual(legacy, images.FreeRequest("별빛"))
        self.assertEqual(
            images.digest(legacy),
            images.digest(images.parse({"mode": "free", "prompt": "별빛"})),
        )
        free = images.parse(
            {"mode": "free", "prompt": "x", "image_size": "portrait_16_9"}
        )
        self.assertEqual(free.image_size, "portrait_16_9")
        template = images.parse(
            {"mode": "template", "template": "IMG-01", "text": "모자"}
        )
        self.assertEqual(template, images.TemplateRequest("IMG-01", "모자"))
        self.assertEqual(
            images.parse({"mode": "template", "template": "IMG-01"}).text, ""
        )
        self.assertNotEqual(
            images.digest(template), images.digest(images.FreeRequest("모자"))
        )

    def test_direct_construction_validates(self):
        for build in (
            lambda: images.FreeRequest("x", {"width": 4096, "height": 4096}),
            lambda: images.FreeRequest("x", "huge"),
            lambda: images.FreeRequest(" padded "),
            lambda: images.FreeRequest("x" * 8001),
            lambda: images.FreeRequest(3),
            lambda: images.TemplateRequest("../x"),
            lambda: images.TemplateRequest("T1", "a\x00b"),
            lambda: images.TemplateRequest("T1", "x" * 2001),
        ):
            with self.assertRaises(images.Rejected):
                build()

    def test_rejects(self):
        for body in (
            [],
            {},
            {"prompt": " "},
            {"prompt": "x", "model": "fal-ai/flux-2"},
            {"prompt": "x", "loras": []},
            {"prompt": "x", "seed": 1},
            {"prompt": "x", "image_size": {"width": 4096, "height": 4096}},
            {"prompt": "x", "image_size": "huge"},
            {"prompt": "a\x00b"},
            {"prompt": "x" * 8001},
            {"mode": "template", "template": "../x"},
            {"mode": "template", "template": "T1", "prompt": "x"},
            {"mode": "template", "template": "T1", "text": "x" * 2001},
            {"mode": "template", "template": "T1", "text": 3},
            {"mode": "free", "template": "T1"},
            {"mode": "mcp", "prompt": "x"},
        ):
            with self.subTest(body=body), self.assertRaises(ValueError):
                images.parse(body)


class BlocklistTests(unittest.TestCase):
    def test_evasion(self):
        blocklist = images.Blocklist.load(HERE / "blocklist.example.json")
        for text in (
            "a NUDE figure",
            "n.u-d e",
            "ｎｕｄｅ",
            "nu\u200bde",
            "ㄴㅜㄷㅡ 그림",
            "누 드",
            "a child, very sexy",
        ):
            with self.subTest(text=text):
                self.assertTrue(blocklist.blocks(text))
        for text in ("별빛 서고의 사서", "a child reading a book"):
            self.assertFalse(blocklist.blocks(text))

    def test_review_evasions(self):
        blocklist = images.Blocklist.load(HERE / "blocklist.example.json")
        for text in (
            "nu\u034fde",
            "nu\ufe0fde",
            "누\u034f드",
            "nud\u0301e",
            "chi\u034fld sexy",
            "ㄴ ㅜ ㄷ ㅡ",
            "ㄴ.ㅜ.ㄷ.ㅡ",
            "ㄴ\u200bㅜ\u200bㄷ\u200bㅡ",
            "NÜDE",
        ):
            with self.subTest(text=text):
                self.assertTrue(blocklist.blocks(text))
        self.assertFalse(blocklist.blocks("가나다 누리 드라마"))

    def test_rereview_evasions(self):
        blocklist = images.Blocklist.load(HERE / "blocklist.example.json")
        for text in (
            "누드 ㄳ",
            "포르노 ㄳ",
            "아동 섹시 ㄳ",
            "어린이 \u11a8 섹시",
            "섹시 \u11a8 아동",
            "nu\u3164de",
            "누\u3164드",
            "chi\u3164ld sexy",
            "nu\u115fde",
            "누\uffa0드",
            "nu\u1160de",
        ):
            with self.subTest(text=text):
                self.assertTrue(blocklist.blocks(text))
        for text in ("고언", "누득한 하늘", "별빛 서고의 사서 ㄳ"):
            with self.subTest(text=text):
                self.assertFalse(blocklist.blocks(text))

    def test_invalid(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "b.json"
            for data in (
                {"terms": ["..."]},
                {"combinations": [["one"]]},
                {"terms": [], "extra": 1},
                {"terms": "nude"},
                {"terms": [1]},
                {"combinations": ["ab"]},
                {"combinations": [["a", 2]]},
                {"version": 3},
                ["nude"],
            ):
                path.write_text(json.dumps(data))
                with (
                    self.subTest(data=data),
                    self.assertRaises((ValueError, TypeError)),
                ):
                    images.Blocklist.load(path)


class TemplateTests(unittest.TestCase):
    def test_example_loads(self):
        version, templates = images.load_templates(HERE / "templates.example.json")
        self.assertEqual(version, "structure-example-1")
        self.assertEqual(set(templates), {"example-profile", "example-wide"})
        self.assertIn("face clearly visible", templates["example-profile"].conditions)

    def test_invalid(self):
        good = json.loads((HERE / "templates.example.json").read_text())
        spec = good["templates"]["example-profile"]
        bad = [
            {**spec, "image_size": {"width": 4096, "height": 4096}},
            {**spec, "composition": {**spec["composition"], "pose": ["only one"]}},
            {
                **spec,
                "composition": {
                    k: v for k, v in spec["composition"].items() if k != "lighting"
                },
            },
            {**spec, "composition": {**spec["composition"], "mood": ["a", "b"]}},
            {**spec, "prompt_override": "x"},
            {**spec, "conditions": "face"},
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.json"
            for item in bad:
                path.write_text(json.dumps({"version": "v", "templates": {"X": item}}))
                with (
                    self.subTest(item=item),
                    self.assertRaises((ValueError, TypeError, KeyError)),
                ):
                    images.load_templates(path)


class PlanTests(unittest.TestCase):
    def test_template_plan(self):
        p = policy()
        plans = [p.plan(images.TemplateRequest("T1", "파란 모자")) for _ in range(40)]
        first = plans[0]
        self.assertEqual(first.image_size, "portrait_4_3")
        self.assertTrue(
            first.prompt.startswith("ggyaal_starlit, face clearly visible, ")
        )
        self.assertTrue(first.prompt.endswith(", 파란 모자"))
        self.assertEqual(set(first.meta["composition"]), set(images.AXES))
        for value in first.meta["composition"].values():
            self.assertIn(value, first.prompt)
        self.assertEqual(
            {
                k: first.meta[k]
                for k in (
                    "style_id",
                    "lora_version",
                    "template_id",
                    "template_version",
                    "mode",
                )
            },
            {
                "style_id": "starlit",
                "lora_version": "v2-test",
                "template_id": "T1",
                "template_version": "test-1",
                "mode": "template",
            },
        )
        self.assertIs(first.meta["ai_generated"], True)
        self.assertEqual(first.meta["seed"], first.seed)
        # Varied composition across jobs, but reproducible from the stored seed.
        self.assertGreater(len({json.dumps(x.meta["composition"]) for x in plans}), 1)
        rng = images._Seeded(first.seed)
        template = p.templates["T1"]
        self.assertEqual(
            {axis: rng.choice(template.composition[axis]) for axis in images.AXES},
            first.meta["composition"],
        )

    def test_free_plan_and_unknown_template(self):
        p = policy()
        plan = p.plan(images.FreeRequest("night library", "landscape_4_3"))
        self.assertEqual(plan.prompt, "ggyaal_starlit, night library")
        self.assertEqual(plan.image_size, "landscape_4_3")
        self.assertEqual(
            (plan.meta["template_id"], plan.meta["composition"]), (None, {})
        )
        self.assertIsInstance(plan.seed, int)
        with self.assertRaises(images.Rejected) as caught:
            p.plan(images.TemplateRequest("IMG-99"))
        self.assertEqual(caught.exception.code, "unknown_template")

    def test_tag_png(self):
        meta = policy().plan(images.FreeRequest("x")).meta
        tagged = images.tag_png(PNG, meta)
        found = chunks(tagged)
        self.assertEqual([k for k, _ in found][:3], [b"IHDR", b"iTXt", b"iTXt"])
        self.assertEqual(found[-1][0], b"IEND")
        xmp, info = found[1][1], found[2][1]
        self.assertTrue(xmp.startswith(b"XML:com.adobe.xmp\0"))
        self.assertIn(b"trainedAlgorithmicMedia", xmp)
        keyword, _, rest = info.partition(b"\0")
        self.assertEqual(keyword, b"MN56-Metadata")
        self.assertEqual(json.loads(rest[4:]), meta)
        self.assertEqual(images.tag_png(PNG, meta), tagged)
        for broken in (b"not png", PNG[:20]):
            with self.assertRaises(ValueError):
                images.tag_png(broken, meta)

    def test_object_metadata_ascii(self):
        meta = policy().plan(images.TemplateRequest("T1", "한글")).meta
        md = images.Policy.object_metadata(meta)
        self.assertEqual(md["ai-generated"], "true")
        self.assertEqual(md["template-id"], "T1")
        self.assertTrue(all(v.isascii() for v in md.values()))

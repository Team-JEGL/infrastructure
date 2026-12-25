"""Detection, mask, crop and composite on real local samples with the pinned models.

Needs HAND_EDIT_MODELS (folder with hand/person/dwpose.onnx), HAND_EDIT_SAMPLES (folder of
PNG illustrations) and HAND_EDIT_IMAGE (one PNG with a clearly visible hand). The images
stay outside the repository; check_offline.py fails instead of skipping when they are absent.
"""
import glob
import os
import unittest

import numpy as np
from PIL import Image, ImageOps

import hands


def env(name):
    value = os.environ.get(name)
    if not value:
        raise unittest.SkipTest(f"{name} not set")
    return value


class Synthetic(unittest.TestCase):
    """No models needed."""

    def test_heuristic_mask_and_crop(self):
        hand = dict(id=1, box=[400, 400, 480, 470], score=0.9, target=True)
        alpha, record = hands.build_mask((1024, 1024), hand, [])
        self.assertEqual(record["method"], "heuristic")
        a = np.asarray(alpha)
        self.assertEqual(a[435, 440], 255)
        self.assertEqual(a[0, 0], 0)
        box = hands.crop_box((1024, 1024), alpha.getbbox())
        self.assertEqual(box[2] - box[0], 768)
        self.assertEqual(box[3] - box[1], 768)
        x0, y0, x1, y1 = alpha.getbbox()
        self.assertTrue(box[0] <= x0 and box[1] <= y0 and box[2] >= x1 and box[3] >= y1)

    def test_far_wrist_is_ignored(self):
        hand = dict(id=1, box=[400, 400, 480, 470], score=0.9, target=True)
        _, record = hands.build_mask((1024, 1024), hand, [((100, 100), (150, 150))])
        self.assertEqual(record["method"], "heuristic")
        _, record = hands.build_mask((1024, 1024), hand, [((300, 600), (420, 480))])
        self.assertEqual(record["method"], "pose")

    def test_crop_clamped_to_image(self):
        box = hands.crop_box((1024, 1024), (950, 950, 1020, 1020))
        self.assertEqual(box, (256, 256, 1024, 1024))
        with self.assertRaises(ValueError):
            hands.crop_box((2048, 2048), (0, 0, 1100, 1100))

    def test_crop_always_inside_image(self):
        with self.assertRaises(ValueError) as cm:
            hands.crop_box((512, 512), (100, 100, 200, 200))
        self.assertIn("smaller than the minimum crop", str(cm.exception))
        with self.assertRaises(ValueError):
            hands.crop_box((1024, 700), (100, 100, 200, 200))
        for size, bbox in (((800, 1200), (10, 10, 100, 100)), ((1024, 800), (900, 700, 1000, 790)),
                           ((768, 768), (0, 0, 50, 50)), ((3000, 2000), (2900, 1900, 3000, 2000))):
            with self.subTest(size=size, bbox=bbox):
                box = hands.crop_box(size, bbox)
                self.assertTrue(0 <= box[0] and 0 <= box[1] and box[2] <= size[0] and box[3] <= size[1], box)
                self.assertEqual(box[2] - box[0], box[3] - box[1])
                self.assertEqual((box[2] - box[0]) % 16, 0)
                self.assertGreaterEqual(box[2] - box[0], 768)

    def test_outside_change_detected(self):
        original = Image.new("RGB", (64, 64), (10, 20, 30))
        alpha = Image.new("L", (64, 64), 0)
        alpha.paste(255, (10, 10, 20, 20))
        changed = original.copy()
        changed.putpixel((40, 40), (11, 20, 30))
        with self.assertRaises(ValueError):
            hands.verify_outside(original, changed, alpha)
        inside = original.copy()
        inside.putpixel((15, 15), (200, 0, 0))
        self.assertEqual(hands.verify_outside(original, inside, alpha)["changed_pixels"], 1)

    def test_mask_outside_crop_refused(self):
        original = Image.new("RGB", (64, 64))
        alpha = Image.new("L", (64, 64), 0)
        alpha.putpixel((60, 60), 10)
        with self.assertRaises(ValueError):
            hands.composite(original, Image.new("RGB", (32, 32)), alpha, (0, 0, 32, 32))


class RealSamples(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.models = hands.Models(env("HAND_EDIT_MODELS"))
        cls.image = Image.open(env("HAND_EDIT_IMAGE")).convert("RGB")
        cls.samples = sorted(glob.glob(os.path.join(env("HAND_EDIT_SAMPLES"), "*.png")))

    def check_edit(self, image, prep):
        """A strongly different 'edit' changes only pixels under the mask."""
        fake = ImageOps.invert(prep["crop_image"])
        result = hands.composite(image, fake, prep["alpha"], prep["crop"], match=False)
        a = np.asarray(prep["alpha"])
        o, r = np.asarray(image), np.asarray(result)
        self.assertTrue(np.array_equal(o[a == 0], r[a == 0]))
        diff = np.any(o != r, axis=2)
        self.assertFalse(np.any(diff & (a == 0)))
        self.assertTrue(np.all(diff[a == 255]))
        # Same crop back in: nothing changes, even with colour matching on.
        same = hands.composite(image, prep["crop_image"], prep["alpha"], prep["crop"])
        self.assertTrue(np.array_equal(np.asarray(same), o))

    def test_primary_image(self):
        prep = hands.prepare(self.models, self.image)
        targets = [h for h in prep["hands"] if h["target"]]
        self.assertEqual(len(targets), 1)
        hand = prep["hand"]
        self.assertGreaterEqual(hand["score"], 0.5)
        self.assertEqual(prep["mask"]["method"], "pose")
        a = np.asarray(prep["alpha"])
        x0, y0, x1, y1 = hand["box"]
        self.assertTrue(np.all(a[y0:y1, x0:x1] == 255), "whole hand box must be fully replaced")
        wrist = prep["mask"]["arm"]["wrist"]
        self.assertEqual(a[int(wrist[1]), int(wrist[0])], 255, "wrist must be inside the mask")
        c = prep["crop"]
        self.assertEqual((c[2] - c[0], c[3] - c[1]), (768, 768))
        self.check_edit(self.image, prep)

    def test_deterministic(self):
        a = hands.prepare(self.models, self.image)
        b = hands.prepare(self.models, self.image)
        self.assertEqual(a["mask"]["sha256"], b["mask"]["sha256"])
        self.assertEqual(a["crop"], b["crop"])
        self.assertEqual(a["hands"], b["hands"])

    def test_all_samples(self):
        self.assertGreaterEqual(len(self.samples), 10)
        with_target = 0
        for path in self.samples:
            with self.subTest(sample=os.path.basename(path)):
                image = Image.open(path).convert("RGB")
                found = hands.find_hands(self.models, image)
                for h in found:
                    self.assertEqual(h["target"], h["score"] >= hands.HAND_SCORE)
                    self.assertGreaterEqual(h["score"], hands.HAND_REPORT)
                centres = [(h["box"][0] + h["box"][2]) / 2 for h in found]
                self.assertEqual(centres, sorted(centres), "numbered left to right")
                arm_list = hands.arms(self.models, image)
                for h in (x for x in found if x["target"]):
                    with_target += 1
                    alpha, record = hands.build_mask(image.size, h, arm_list)
                    x0, y0, x1, y1 = h["box"]
                    self.assertTrue(np.all(np.asarray(alpha)[y0:y1, x0:x1] == 255))
                    try:
                        box = hands.crop_box(image.size, alpha.getbbox())
                    except ValueError:
                        continue    # an oversized hand is refused, never cropped wrongly
                    prep = dict(alpha=alpha, crop=box, crop_image=image.crop(box))
                    self.check_edit(image, prep)
        self.assertGreaterEqual(with_target, 10)


if __name__ == "__main__":
    unittest.main()

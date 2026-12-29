import json
import unittest
from pathlib import Path

import fal_edit


class NoLora(unittest.TestCase):
    def test_explicit_empty_only(self):
        plan = json.loads(Path(__file__).with_name("plan.example.json").read_text())
        del plan["loras"]
        with self.assertRaises(fal_edit.Stop):
            fal_edit.check_plan(plan)
        for invalid in (None, {}, "", [{"version": "v0001", "scale": 0}]):
            with self.assertRaises(fal_edit.Stop):
                fal_edit.check_plan(dict(plan, loras=invalid))
        plan = fal_edit.check_plan(dict(plan, loras=[]))
        body = fal_edit.payload(plan, b"png", (768, 768), 1, fal_edit.lora_list([], None))
        self.assertEqual(body["loras"], [])
        self.assertTrue(body["prompt"].startswith(plan["prompt"]))

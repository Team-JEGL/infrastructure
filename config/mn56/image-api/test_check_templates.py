import contextlib
import copy
import io
import json
import tempfile
import unittest
from pathlib import Path

import check_templates

HERE = Path(__file__).parent
EXAMPLE = HERE / "templates.example.json"
BLOCKLIST = HERE / "blocklist.example.json"


def run(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = check_templates.main(list(argv))
    return code, out.getvalue() + err.getvalue()


class CheckTemplatesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.good = json.loads(EXAMPLE.read_text(encoding="utf-8"))

    def write(self, data, name="t.json"):
        path = self.tmp / name
        text = data if isinstance(data, str) else json.dumps(data, ensure_ascii=False)
        path.write_text(text, encoding="utf-8")
        return str(path)

    def variant(self, change):
        data = copy.deepcopy(self.good)
        change(data["templates"]["example-profile"])
        return self.write(data)

    def test_example_passes_without_echoing_text(self):
        for argv in ((str(EXAMPLE),), (str(EXAMPLE), "--blocklist", str(BLOCKLIST))):
            with self.subTest(argv=argv):
                code, out = run(*argv)
                self.assertEqual(code, 0, out)
                self.assertIn("version=structure-example-1 templates=2", out)
                self.assertIn("example-profile(square_hd)", out)
                self.assertIn("example-wide(landscape_16_9)", out)
                self.assertNotIn("face clearly visible", out)
                self.assertNotIn("구조 예시", out)

    def test_usage(self):
        for argv in ((), (str(EXAMPLE), "--blocklist"), (str(EXAMPLE), "-x", "y")):
            with self.subTest(argv=argv):
                self.assertEqual(run(*argv)[0], 2)

    def test_unreadable_or_loader_rejected(self):
        bad_size = copy.deepcopy(self.good)
        bad_size["templates"]["example-profile"]["image_size"] = "4096x4096"
        cases = (
            str(self.tmp / "missing.json"),
            self.write("{", "broken.json"),
            self.write(bad_size, "size.json"),
            self.variant(lambda s: s["composition"].pop("lighting")),
            self.variant(lambda s: s.update(prompt_override="x")),
            self.write({"version": "v", "templates": {"../x": self.good["templates"]["example-wide"]}}),
        )
        for path in cases:
            with self.subTest(path=path):
                self.assertEqual(run(path)[0], 1)

    def test_rules_beyond_loader(self):
        profile = json.dumps(self.good["templates"]["example-profile"])
        cases = {
            "duplicate": '{"version": "v", "templates": {"a": %s, "a": %s}}' % (profile, profile),
            "empty": {"version": "v", "templates": {}},
            "title": lambda s: s.update(title=["not", "text"]),
            "title_newline": lambda s: s.update(title="two\nlines"),
            "condition_control": lambda s: s["conditions"].append("tab\there"),
            "candidate_space": lambda s: s["composition"]["pose"].append(" padded"),
            "too_long": lambda s: s["conditions"].extend(["x" * 200] * 30),
        }
        for label, case in cases.items():
            with self.subTest(case=label):
                path = self.variant(case) if callable(case) else self.write(case)
                # The service loader alone accepts every one of these files.
                if label != "duplicate":
                    check_templates.images.load_templates(path)
                code, out = run(path)
                self.assertEqual(code, 1, out)
                self.assertNotIn("padded", out)

    def test_blocklist(self):
        blocklist = self.write(
            {"version": "b", "terms": ["forbiddenword"], "combinations": [["portrait", "moonlight"]]},
            "block.json",
        )
        condition = self.variant(lambda s: s["conditions"].append("a forbiddenword here"))
        code, out = run(condition, "--blocklist", blocklist)
        self.assertEqual(code, 1)
        self.assertIn("example-profile.conditions: blocked", out)
        self.assertNotIn("forbiddenword", out)
        # Combination: a condition plus the cool moonlight lighting candidate.
        code, out = run(str(EXAMPLE), "--blocklist", blocklist)
        self.assertEqual(code, 1)
        self.assertIn("example-profile.composition.lighting[2]: blocked", out)
        self.assertNotIn("example-wide", out)
        self.assertNotIn("moonlight", out)
        self.assertEqual(run(str(EXAMPLE), "--blocklist", self.write("[]", "b2.json"))[0], 1)


if __name__ == "__main__":
    unittest.main()

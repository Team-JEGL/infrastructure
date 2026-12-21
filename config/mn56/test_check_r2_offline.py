"""Exercise the real CI entry point in disposable copies of the offline modules."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class Coverage(unittest.TestCase):
    def test_exit_status(self):
        root = Path(__file__).resolve().parent
        method = "    def test_revoked(self):"
        extra = "\n    def test_extra(self):\n        self.assertTrue(True)\n"
        duplicate = """
def load_tests(loader, tests, pattern):
    tests.addTest(Integration("test_revoked"))
    return tests
"""
        required = "test_r2_passkey.Integration.test_revoked"
        scenarios = [
            ("replacement", "    def test_replacement(self):", "", 1, required),
            ("missing", "    def omitted(self):", "", 1, required),
            ("duplicate", method, duplicate, 1, f"duplicate IDs: ['{required}']"),
            ("skip", '    @unittest.skip("control")\n' + method, "", 1, "skipped=1"),
            ("failure", method + '\n        self.fail("control")', "", 1, "failures=1"),
            ("extra", method, extra, 0, "Ran 31 tests"),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            sandbox = Path(tmp)
            runner = "check_r2_offline.py"
            shutil.copy(root / runner, sandbox)
            for folder in ("r2-check", "r2-passkey"):
                shutil.copytree(root / folder, sandbox / folder, ignore=shutil.ignore_patterns("__pycache__"))
            module = sandbox / "r2-passkey/test_r2_passkey.py"
            source = module.read_text()
            self.assertEqual(source.count(method), 1)
            for name, replacement, suffix, status, evidence in scenarios:
                with self.subTest(name=name):
                    module.write_text(source.replace(method, replacement) + suffix)
                    result = subprocess.run([sys.executable, "-IB", runner], cwd=sandbox,
                                            capture_output=True, text=True, timeout=60)
                    self.assertEqual(result.returncode, status, result.stderr)
                    self.assertIn(evidence, result.stderr)


if __name__ == "__main__":
    unittest.main()

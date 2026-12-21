"""Exercise the local Gate, durable ledger and virtual passkey together."""
from pathlib import Path
import sys
import unittest


def main():
    root = Path(__file__).resolve().parent
    gate = root / "r2-check"
    passkey = root / "r2-passkey"
    for folder, names in ((gate, ("gate", "offline", "test_gate", "test_once")),
                          (passkey, ("r2_passkey", "test_r2_passkey"))):
        for name in names:
            path = folder / f"{name}.py"
            if not path.is_file():
                raise SystemExit(f"Missing required R2 module: {path}")
    sys.path[:0] = [str(gate), str(passkey)]

    suite = unittest.TestSuite()
    for module, minimum in (("test_gate", 13), ("test_once", 5), ("test_r2_passkey", 12)):
        cases = unittest.defaultTestLoader.loadTestsFromName(module)
        if unittest.defaultTestLoader.errors:
            raise SystemExit("\n".join(unittest.defaultTestLoader.errors))
        if cases.countTestCases() < minimum:
            raise SystemExit(f"{module} requires at least {minimum} tests")
        suite.addTests(cases)

    expected = suite.countTestCases()
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if not result.wasSuccessful() or result.testsRun != expected:
        raise SystemExit("R2 offline suite failed or incomplete")
    if result.skipped or result.expectedFailures:
        raise SystemExit("R2 tests must pass without skips or expected failures")


if __name__ == "__main__":
    main()

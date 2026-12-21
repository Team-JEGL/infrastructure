"""Exercise the local Gate, durable ledger and virtual passkey together."""
from collections import Counter
from pathlib import Path
import sys
import unittest


# Frozen from 9bddb39. Do not derive required coverage from the current suite.
REQUIRED = frozenset({
    "test_gate.Tests.test_bound_context",
    "test_gate.Tests.test_changed_target",
    "test_gate.Tests.test_concurrent",
    "test_gate.Tests.test_expired_during_verification",
    "test_gate.Tests.test_expiry",
    "test_gate.Tests.test_no_admin",
    "test_gate.Tests.test_no_verifier",
    "test_gate.Tests.test_once",
    "test_gate.Tests.test_redaction",
    "test_gate.Tests.test_replay",
    "test_gate.Tests.test_same_admin",
    "test_gate.Tests.test_second_expiry",
    "test_gate.Tests.test_wrong_digest",
    "test_once.Once.test_crash",
    "test_once.Once.test_missing",
    "test_once.Once.test_race",
    "test_once.Once.test_wire",
    "test_once.Once.test_wrong_pin",
    "test_r2_passkey.Integration.test_backup_registration",
    "test_r2_passkey.Integration.test_different_key",
    "test_r2_passkey.Integration.test_expired",
    "test_r2_passkey.Integration.test_no_user_verification",
    "test_r2_passkey.Integration.test_once",
    "test_r2_passkey.Integration.test_replay",
    "test_r2_passkey.Integration.test_revoked",
    "test_r2_passkey.Integration.test_signed_changes",
    "test_r2_passkey.Integration.test_snapshot_mismatch",
    "test_r2_passkey.Integration.test_untrusted_registration",
    "test_r2_passkey.Integration.test_uv_and_backup_policy",
    "test_r2_passkey.Integration.test_wrong_transaction_and_malformed",
})


class OfflineResult(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.passed = Counter()

    def addSuccess(self, test):
        super().addSuccess(test)
        self.passed[test.id()] += 1


def run_suite(suite):
    expected = suite.countTestCases()
    result = unittest.TextTestRunner(verbosity=2, resultclass=OfflineResult).run(suite)
    missing = REQUIRED.difference(result.passed)
    duplicates = sorted(name for name, count in result.passed.items() if count > 1)
    if missing or duplicates:
        raise SystemExit(f"R2 missing successes: {sorted(missing)}, duplicate IDs: {duplicates}")
    if (not result.wasSuccessful() or result.testsRun != expected
            or result.passed.total() != expected or result.skipped or result.expectedFailures):
        raise SystemExit("R2 offline suite failed, skipped or incomplete")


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
    for module in ("test_gate", "test_once", "test_r2_passkey"):
        cases = unittest.defaultTestLoader.loadTestsFromName(module)
        if unittest.defaultTestLoader.errors:
            raise SystemExit("\n".join(unittest.defaultTestLoader.errors))
        suite.addTests(cases)
    run_suite(suite)


if __name__ == "__main__":
    main()

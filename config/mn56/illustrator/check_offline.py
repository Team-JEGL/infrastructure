"""Run discovery and require positive evidence for each approval regression."""
import unittest


class OfflineResult(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.passed = set()

    def addSuccess(self, test):
        super().addSuccess(test)
        self.passed.add(test.id())


if __name__ == "__main__":
    required = {
        "test_approval.Approval.test_untrusted",
        "test_approval.Approval.test_browser",
        "test_approval.Approval.test_backup_eligible",
        "test_approval.Approval.test_backed_up",
        "test_approval.Approval.test_unknown_flags",
    }
    suite = unittest.defaultTestLoader.discover(".")
    result = unittest.TextTestRunner(verbosity=2, resultclass=OfflineResult).run(suite)
    missing = required - result.passed
    if missing:
        raise SystemExit(f"Approval tests did not pass: {sorted(missing)}")
    raise SystemExit(not result.wasSuccessful() or bool(result.skipped))

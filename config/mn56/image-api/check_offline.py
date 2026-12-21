"""Run all image API tests and require the reviewed baseline to pass."""

import sys
import unittest

# Keep this independent of discovery so a removed or renamed test cannot disappear silently.
REQUIRED = {
    "test_preflight.PreflightTests.test_independent_status",
    "test_preflight.PreflightTests.test_no_config",
    "test_preflight.PreflightTests.test_no_leak",
    "test_preflight.PreflightTests.test_only_reads",
    "test_preflight.SingleProbeTests.test_one_get",
    "test_preflight.SingleProbeTests.test_unavailable",
    "test_service.Tests.test_access",
    "test_service.Tests.test_closed",
    "test_service.Tests.test_collision",
    "test_service.Tests.test_concurrent",
    "test_service.Tests.test_contract",
    "test_service.Tests.test_duplicate_while_submitting",
    "test_service.Tests.test_failed_queue_is_terminal",
    "test_service.Tests.test_failed_status",
    "test_service.Tests.test_http",
    "test_service.Tests.test_lost_put_restart",
    "test_service.Tests.test_no_public_diagnostics",
    "test_service.Tests.test_restart_budget_and_url_refresh",
    "test_service.Tests.test_resume",
    "test_service.Tests.test_unknown",
    "test_totals.TotalsTests.test_all",
    "test_totals.TotalsTests.test_partial",
    "test_trial.TrialTests.test_corrupt",
    "test_trial.TrialTests.test_gates",
    "test_trial.TrialTests.test_ledger",
    "test_trial.TrialTests.test_public_object",
    "test_trial.TrialTests.test_storage_only",
    "test_trial.TrialTests.test_uncertain",
    "test_trial.TrialTests.test_unsigned_message",
    "test_trial.TrialTests.test_unsigned_status",
}


def loopback_only(event, args):
    if event == "socket.getaddrinfo":
        host = args[0]
    elif event in ("socket.connect", "socket.bind"):
        host = args[1][0]
    else:
        return
    if host not in ("127.0.0.1", "::1"):
        raise PermissionError("Offline tests require a loopback address")


class OfflineResult(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.passed = set()

    def addSuccess(self, test):
        super().addSuccess(test)
        self.passed.add(test.id())


# Spawned restart-test processes also load this file as __mp_main__.
if __name__ in ("__main__", "__mp_main__"):
    sys.addaudithook(loopback_only)

if __name__ == "__main__":
    suite = unittest.defaultTestLoader.discover(".")
    result = unittest.TextTestRunner(verbosity=2, resultclass=OfflineResult).run(suite)
    missing = REQUIRED - result.passed
    if missing:
        raise SystemExit(f"Required image API tests did not pass: {sorted(missing)}")
    raise SystemExit(
        not result.wasSuccessful() or bool(result.skipped or result.expectedFailures)
    )

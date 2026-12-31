"""Run all image API tests and require the reviewed baseline to pass."""

import ast
import sys
import unittest
from collections import Counter
from pathlib import Path

# Keep this independent of discovery so a removed or renamed test cannot disappear silently.
REQUIRED = (
    "test_references.ReferenceTests.test_documented_install",
    "test_references.ReferenceTests.test_flag",
    "test_references.ReferenceTests.test_file_symlink",
    "test_references.ReferenceTests.test_hardlink",
    "test_references.ReferenceTests.test_file_mode",
    "test_references.ReferenceTests.test_directory_symlink",
    "test_references.ReferenceTests.test_directory_mode",
    "test_references.ReferenceTests.test_blend",
    "test_references.ReferenceTests.test_size_cap_before_decode",
    "test_references.ReferenceTests.test_exact_price_unit",
    "test_references.ReferenceTests.test_reference_output_size",
    "test_references.ReferenceTests.test_loopback",
    "test_references.ReferenceTests.test_blocked",
    "test_references.ReferenceTests.test_edit",
    "test_references.ReferenceTests.test_uncollected_reference",
    "test_references.ReferenceTests.test_transient_reference_errors",
    "test_startup.StartupTests.test_reference_monitor_startup",
    "test_references.ReferenceTests.test_invalid_inputs",
    "test_references.ReferenceTests.test_file",
    "test_references.ReferenceTests.test_limits",
    "test_references.ReferenceTests.test_unknown_price",
    "test_references.ReferenceTests.test_timeout",
    "test_images.BlocklistTests.test_evasion",
    "test_images.BlocklistTests.test_invalid",
    "test_images.ParseTests.test_modes",
    "test_images.ParseTests.test_rejects",
    "test_images.PlanTests.test_free_plan_and_unknown_template",
    "test_images.PlanTests.test_object_metadata_ascii",
    "test_images.PlanTests.test_tag_png",
    "test_images.PlanTests.test_template_plan",
    "test_images.TemplateTests.test_example_loads",
    "test_images.TemplateTests.test_invalid",
    "test_modes.ModeTests.test_blocked_before_ledger",
    "test_modes.ModeTests.test_daily_limits",
    "test_modes.ModeTests.test_failed_and_unsafe_jobs_count",
    "test_modes.ModeTests.test_fal_safety_report",
    "test_modes.ModeTests.test_free_has_same_policy",
    "test_modes.ModeTests.test_lora_only_from_fal",
    "test_modes.ModeTests.test_old_schema_migrates",
    "test_modes.ModeTests.test_r2_lora_presigned_never_kept",
    "test_modes.ModeTests.test_lora_source_rules",
    "test_modes.ModeTests.test_build_app_wires_r2_signer",
    "test_modes.ModeTests.test_template_round_trip",
    "test_modes.ModeTests.test_unknown_template",
    "test_modes.StartupPolicyTests.test_bad_policy_config_stops",
    "test_modes.StartupPolicyTests.test_defaults_closed",
    "test_images.BlocklistTests.test_review_evasions",
    "test_images.ParseTests.test_direct_construction_validates",
    "test_modes.ModeTests.test_combined_template_prompt_blocked",
    "test_modes.ModeTests.test_direct_generate_invariants",
    "test_images.BlocklistTests.test_rereview_evasions",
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
    "test_service.Tests.test_ledger_sync_on_each_connection",
    "test_service.Tests.test_lost_put_restart",
    "test_service.Tests.test_no_public_diagnostics",
    "test_service.Tests.test_restart_budget_and_url_refresh",
    "test_service.Tests.test_resume",
    "test_service.Tests.test_unknown",
    "test_queue.GenerationTests.test_defaults_sent_and_recorded",
    "test_queue.GenerationTests.test_env_overrides",
    "test_queue.GenerationTests.test_invalid_settings",
    "test_queue.GenerationTests.test_bad_settings_stop_startup",
    "test_queue.GenerationTests.test_submit_rejects_bad_params",
    "test_queue.QueueUrlTests.test_accepts_fal_urls",
    "test_queue.QueueUrlTests.test_rejects_other_urls",
    "test_queue.QueueUrlTests.test_submit_validates_before_storing",
    "test_queue.QueueUrlTests.test_result_uses_stored_urls",
    "test_queue.QueueUrlTests.test_row_without_urls_is_not_guessed",
    "test_startup.StartupTests.test_missing_or_blank_stops_before_clients_and_database",
    "test_startup.StartupTests.test_restart_without_check_files",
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
    "test_references.ReferenceTests.test_keys_never_mixed",
    "test_references.ReferenceTests.test_missing_edit_key",
    "test_references.ReferenceTests.test_missing_text_key",
    "test_references.ReferenceTests.test_restart_keeps_edit_key",
    "test_references.ReferenceTests.test_restart_keeps_text_key",
    "test_references.ReferenceTests.test_queue_404_is_not_expiry",
    "test_references.ReferenceTests.test_text_errors",
    "test_references.ReferenceTests.test_registration_time",
    "test_references.ReferenceTests.test_download_log",
    "test_references.ReferenceTests.test_documented_price_check",
    "test_references.ReferenceTests.test_documented_key_copy",
    "test_references.ReferenceTests.test_documented_open_references",
    "test_loras.ParseTests.test_valid",
    "test_loras.ParseTests.test_rejects",
    "test_loras.FalTests.test_ready_rules",
    "test_loras.FalTests.test_payload_and_presigned_urls_never_kept",
    "test_loras.FalTests.test_single_lora_unchanged",
    "test_loras.PolicyTests.test_lora_version_shows_combination",
    "test_loras.PolicyTests.test_conflicting_or_invalid_blend_not_ready",
    "test_loras.PolicyTests.test_single_version_unchanged",
    "test_loras.PolicyTests.test_build_app_wires_signer_for_blend",
    "test_loras.PreflightTests.test_every_key_checked",
    "test_loras.PreflightTests.test_any_missing_key",
    "test_loras.PreflightTests.test_invalid_blend",
    "test_check_templates.CheckTemplatesTests.test_blocklist",
    "test_check_templates.CheckTemplatesTests.test_example_passes_without_echoing_text",
    "test_check_templates.CheckTemplatesTests.test_rules_beyond_loader",
    "test_check_templates.CheckTemplatesTests.test_unreadable_or_loader_rejected",
    "test_check_templates.CheckTemplatesTests.test_usage",
)


def loopback_only(event, args):
    # Guard against accidental Python network calls, not a sandbox for arbitrary
    # native code or independently launched programs.
    if event in ("socket.getaddrinfo", "socket.gethostbyname", "socket.gethostbyaddr"):
        host = args[0]
    elif event == "socket.getnameinfo":
        host = args[0][0]
    elif event == "socket.sendmsg":
        raise PermissionError("Unsupported address lookup or message in offline tests")
    elif event in ("socket.connect", "socket.bind", "socket.sendto"):
        host = args[1][0]
    else:
        return
    if host not in ("127.0.0.1", "::1"):
        raise PermissionError("Offline tests require a loopback address")


def check_definitions():
    # Discovery cannot see an earlier method overwritten by a later definition.
    for path in Path(".").glob("test*.py"):
        tree = ast.parse(path.read_bytes(), filename=str(path))
        for scope in (
            tree,
            *(node for node in ast.walk(tree) if isinstance(node, ast.ClassDef)),
        ):
            names = set()
            for node in scope.body:
                if not isinstance(
                    node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)
                ):
                    continue
                if node.name in names and (
                    isinstance(node, ast.ClassDef) or node.name.startswith("test")
                ):
                    raise SystemExit(
                        f"Duplicate test definition in {path}: {node.name}"
                    )
                names.add(node.name)


class OfflineResult(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.started = Counter()
        self.passed = Counter()

    def startTest(self, test):
        self.started[test.id()] += 1
        super().startTest(test)

    def addSuccess(self, test):
        super().addSuccess(test)
        self.passed[test.id()] += 1


# Spawned restart-test processes also load this file as __mp_main__.
if __name__ in ("__main__", "__mp_main__"):
    sys.addaudithook(loopback_only)

if __name__ == "__main__":
    if len(REQUIRED) != 123 or len(set(REQUIRED)) != 123:
        raise SystemExit("Expected 123 distinct baseline test IDs")
    check_definitions()
    suite = unittest.defaultTestLoader.discover(".")
    result = unittest.TextTestRunner(verbosity=2, resultclass=OfflineResult).run(suite)
    duplicates = {name for name, count in result.started.items() if count > 1}
    if duplicates:
        raise SystemExit(f"Duplicate image API tests: {sorted(duplicates)}")
    missing = {name for name in REQUIRED if result.passed[name] != 1}
    if missing:
        raise SystemExit(f"Required image API tests did not pass: {sorted(missing)}")
    raise SystemExit(
        not result.wasSuccessful() or bool(result.skipped or result.expectedFailures)
    )

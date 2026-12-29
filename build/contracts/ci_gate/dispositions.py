"""Integration test inventory, selection and lane capacity contracts."""

import re

from .checks import WorkflowChecks
from .inputs import (
    ASYNC_ON_EXIT_ALLOWED_SOURCES,
    ASYNC_SANDBOX_CONFIGURATION_SOURCE,
    CORE_BUILD,
    CORE_TEST_ROOT,
    DATA_CASE,
    FIXED_EXTERNAL_RESOURCE_PATHS,
    INTEGRATION_DISPOSITIONS_BZL,
    INTEGRATION_SHARDS,
    INVENTORY_ROLLUP_TRIGGER_SOURCE,
    PLATFORM_BASELINE,
    ROOT,
    SELECTED_CASE_KINDS,
    SELECTED_MODES,
    SERIAL_COMPOSITE_CHECK_SRCS,
    SERIAL_REASONS,
    SRQL_INTEGRATION_BUILD,
    SRQL_INTEGRATION_HARNESS,
    TEST_SUPPORT,
    fixed_external_resource_sources,
    integration_dispositions,
    module_source_block,
    ordinary_core_test_sources,
    projected_integration_sources,
    projected_serial_module_counts,
)
from .workflow import ordinary_integration_target_comprehension


class IntegrationDispositionContractTest(WorkflowChecks):
    def test_fixed_external_resource_sources_are_serial_data_cases(self):
        self.assertEqual(FIXED_EXTERNAL_RESOURCE_PATHS, fixed_external_resource_sources())

        for relative_path in FIXED_EXTERNAL_RESOURCE_PATHS:
            source = ROOT / "elixir/serviceradar_core" / relative_path
            self.assertEqual(
                1,
                source.read_text(encoding="utf-8").count(
                    "use ServiceRadar.DataCase, async: false"
                ),
                source,
            )

    def test_async_modules_do_not_mutate_vm_global_logger_configuration(self):
        for row in integration_dispositions():
            if row["mode"] != "async":
                continue

            block = module_source_block(row["source"], row["module"])
            self.assertNotIn("Logger.configure(", block, row)

    def test_async_on_exit_callbacks_are_non_database_cleanup_only(self):
        async_sources = {
            row["source"]
            for row in integration_dispositions()
            if row["mode"] == "async"
        }

        def on_exit_lines(source: str) -> tuple[str, ...]:
            return tuple(
                line.strip()
                for line in source.splitlines()
                if re.match(r"^\s*on_exit\s*\(", line)
            )

        sources_with_on_exit = {
            source
            for source in async_sources
            if on_exit_lines(
                (CORE_TEST_ROOT.parent / source).read_text(encoding="utf-8")
            )
        }

        self.assertEqual(ASYNC_ON_EXIT_ALLOWED_SOURCES, sources_with_on_exit)

        runtime_verified_callbacks = {
            "test/serviceradar/event_writer/device_correlation_test.exs",
        }
        allowed_callbacks = {
            "test/serviceradar/integrations/armis_northbound_runner_test.exs": {
                "on_exit(stop_server)": 1,
            },
            "test/serviceradar/inventory/agent_link_repair_worker_test.exs": {
                "on_exit(fn -> :telemetry.detach(handler_id) end)": 9,
                "on_exit(fn -> :telemetry.detach(unresolved_handler) end)": 1,
            },
            "test/serviceradar/notifications/dispatcher_delivery_test.exs": {
                "on_exit(fn -> RateLimiter.reset(channel.id) end)": 2,
            },
            "test/serviceradar/inventory/remediation/netprobe_alias_debris_test.exs": {
                "on_exit(fn -> File.rm(manifest_path) end)": 1,
            },
            "test/serviceradar/plugins/wasm_plugin_rollout_db_test.exs": {
                "on_exit(fn ->": 1,
            },
            "test/serviceradar/event_writer/processors/edge_record_db_test.exs": {
                "on_exit(fn ->": 2,
                "on_exit(fn -> :telemetry.detach(handler) end)": 2,
            },
        }

        self.assertEqual(
            ASYNC_ON_EXIT_ALLOWED_SOURCES,
            runtime_verified_callbacks | set(allowed_callbacks),
        )

        for source, expected_lines in allowed_callbacks.items():
            text = (CORE_TEST_ROOT.parent / source).read_text(encoding="utf-8")
            actual_lines = on_exit_lines(text)
            self.assertEqual(sum(expected_lines.values()), len(actual_lines), source)
            self.assertEqual(set(expected_lines), set(actual_lines), source)
            for line, expected_count in expected_lines.items():
                self.assertEqual(expected_count, actual_lines.count(line), source)

    def test_async_sandbox_bypasses_the_singleton_rollup_lock_with_serial_coverage(self):
        support = TEST_SUPPORT.read_text(encoding="utf-8")
        baseline = PLATFORM_BASELINE.read_text(encoding="utf-8")
        setting = "platform.skip_inventory_rollup"

        self.assertIn(
            'configure_async_sandbox_transaction!(context)',
            support,
        )
        self.assertIn(
            "defp configure_async_sandbox_transaction!(%{async: true})",
            support,
        )
        self.assertEqual(
            1,
            support.count(
                f'ServiceRadar.Repo.query!("SET LOCAL {setting} = \'on\'")'
            ),
        )
        self.assertIn(
            f"current_setting('{setting}', true) = 'on'",
            baseline,
        )

        [configuration_row] = [
            row
            for row in integration_dispositions()
            if row["source"] == ASYNC_SANDBOX_CONFIGURATION_SOURCE
        ]
        self.assertEqual("async", configuration_row["mode"])
        configuration_source = (
            CORE_TEST_ROOT.parent / ASYNC_SANDBOX_CONFIGURATION_SOURCE
        ).read_text(encoding="utf-8")
        self.assertIn("use ServiceRadar.DataCase, async: true", configuration_source)
        self.assertIn(
            "ServiceRadar.TestSupport.checkout_repo!(context)",
            DATA_CASE.read_text(encoding="utf-8"),
        )
        self.assertIn(
            "SELECT current_setting('platform.skip_inventory_rollup', true)",
            configuration_source,
        )
        self.assertIn("DataCase.allow_sandbox(child)", configuration_source)

        [rollup_row] = [
            row
            for row in integration_dispositions()
            if row["source"] == INVENTORY_ROLLUP_TRIGGER_SOURCE
        ]
        self.assertEqual("serial", rollup_row["mode"])
        self.assertEqual("ddl", rollup_row["reason"])

        rollup_source = (
            CORE_TEST_ROOT.parent / INVENTORY_ROLLUP_TRIGGER_SOURCE
        ).read_text(encoding="utf-8")
        self.assertIn("use ServiceRadar.DataCase, async: false", rollup_source)
        self.assertIn("refresh_device_inventory_rollups", rollup_source)
        self.assertIn("device_inventory_counts", rollup_source)

        sandbox_regression = (
            CORE_TEST_ROOT / "serviceradar/test_support_sandbox_test.exs"
        ).read_text(encoding="utf-8")
        self.assertIn("async_total_before", sandbox_regression)
        self.assertIn("^async_total_before", sandbox_regression)
        self.assertIn(
            "serial_total_after == serial_total_before + 1",
            sandbox_regression,
        )

        rollup_tokens = (
            "refresh_device_inventory_rollups",
            "device_inventory_counts",
            "device_inventory_type_counts",
            "device_inventory_vendor_counts",
        )
        async_sources = {
            row["source"]
            for row in integration_dispositions()
            if row["mode"] == "async"
        }
        for source in async_sources:
            text = (CORE_TEST_ROOT.parent / source).read_text(encoding="utf-8")
            for token in rollup_tokens:
                self.assertNotIn(token, text, source)

    def test_integration_disposition_inventory_is_exhaustive_and_concrete(self):
        rows = integration_dispositions()
        selected = [row for row in rows if row["mode"] in SELECTED_MODES]
        load_only = [row for row in rows if row["mode"] == "load_only"]

        # Relations, not three pinned totals. These were 286 / 508 / 794 -- and
        # 286 + 508 == 794, so the only invariant was that selected and load_only
        # partition the inventory. Pinning the absolutes meant every added or
        # removed test file failed this gate even when the inventory was correct,
        # and made two concurrent PRs invalidate each other, since CI tests the
        # MERGE of a branch with its base. The set equality below is the real
        # exhaustiveness check and is not affected by how many tests exist.
        self.assertEqual(
            len(selected) + len(load_only),
            len(rows),
            "selected and load_only must partition the disposition inventory",
        )
        self.assertEqual(
            set(ordinary_core_test_sources()),
            {row["source"] for row in rows},
        )

        # Floors, as a tripwire against a truncated inventory. Deliberately far
        # below the real figures -- these are not counts to maintain.
        self.assertGreater(len(selected), 100, "selected inventory looks truncated")
        self.assertGreater(len(load_only), 100, "load_only inventory looks truncated")

        keys = [(row["source"], row["module"]) for row in rows]
        self.assertEqual(len(keys), len(set(keys)), "duplicate disposition key")

        modes_by_source: dict[str, set[str]] = {}
        for row in rows:
            source = row["source"]
            modes_by_source.setdefault(source, set()).add(row["mode"])
            self.assertTrue(row["evidence"].strip(), row)
            self.assertNotEqual(row["reason"], row["evidence"].strip(), row)
            self.assertFalse(
                {"pending", "legacy", "unknown"}
                & {value.strip().lower() for value in row.values()},
                row,
            )

            if row["mode"] == "load_only":
                self.assertEqual("-", row["module"], row)
                self.assertEqual("not_selected", row["case_kind"], row)
                self.assertEqual("not_selected", row["reason"], row)
                continue

            self.assertIn(row["case_kind"], SELECTED_CASE_KINDS, row)
            self.assertIn(row["mode"], SELECTED_MODES, row)
            if row["mode"] == "async":
                self.assertEqual(
                    "transaction_owner"
                    if row["case_kind"] == "data_case"
                    else "explicit_async",
                    row["reason"],
                    row,
                )
            else:
                self.assertIn(row["reason"], SERIAL_REASONS, row)

        for source, modes in modes_by_source.items():
            selected_modes = modes & SELECTED_MODES
            self.assertLessEqual(len(selected_modes), 1, (source, modes))
            self.assertFalse(
                "load_only" in modes and selected_modes,
                (source, modes),
            )

    def test_selected_module_declarations_match_the_disposition_inventory(self):
        for row in integration_dispositions():
            if row["mode"] == "load_only":
                continue

            block = module_source_block(row["source"], row["module"])
            declarations = re.findall(
                r"(?m)^\s*use\s+(ServiceRadar\.DataCase|ExUnit\.Case),\s*async:\s*(true|false)\s*$",
                block,
            )
            indirect_data_case = re.findall(
                r"(?m)^\s*use\s+ServiceRadar\.Observability\.PluginResultIngestorTestSupport\s*$",
                block,
            )
            self.assertEqual(1, len(declarations) + len(indirect_data_case), row)

            if indirect_data_case:
                case_template, async_value = "ServiceRadar.DataCase", "false"
            else:
                case_template, async_value = declarations[0]

            self.assertEqual(
                "ServiceRadar.DataCase"
                if row["case_kind"] == "data_case"
                else "ExUnit.Case",
                case_template,
                row,
            )
            self.assertEqual(
                "true" if row["mode"] == "async" else "false",
                async_value,
                row,
            )

    def test_fixed_external_dispositions_are_confined_to_serial_zero_inputs(self):
        rows = integration_dispositions()
        fixed_rows = [row for row in rows if row["reason"] == "fixed_external"]

        self.assertEqual(
            set(FIXED_EXTERNAL_RESOURCE_PATHS),
            {row["source"] for row in fixed_rows},
        )
        for row in fixed_rows:
            self.assertEqual("serial", row["mode"], row)
            self.assertEqual("data_case", row["case_kind"], row)

    def test_no_core_lane_pins_an_exact_test_count(self):
        # Per-lane selected-test counts failed BazelCI on every added test case
        # and were removed in #5171. Module counts, which partition the lanes,
        # are a different table and stay.
        sources = (INTEGRATION_DISPOSITIONS_BZL, ROOT / "build/integration_shards.bzl")
        pinned = [
            str(path.relative_to(ROOT))
            for path in sources
            if "SELECTED_TEST_COUNTS" in path.read_text()
        ]
        self.assertEqual([], pinned, "A lane must not pin how many tests it selects.")

    def test_starlark_lane_projection_exactly_matches_the_inventory(self):
        rows = integration_dispositions()
        async_sources = tuple(
            sorted({row["source"] for row in rows if row["mode"] == "async"})
        )
        serial_counts: dict[str, int] = {}
        for row in rows:
            if row["mode"] == "serial":
                serial_counts[row["source"]] = serial_counts.get(row["source"], 0) + 1

        self.assertEqual(
            async_sources,
            projected_integration_sources("ASYNC_INTEGRATION_SRCS"),
        )
        self.assertEqual(serial_counts, projected_serial_module_counts())
        self.assertEqual(
            FIXED_EXTERNAL_RESOURCE_PATHS,
            projected_integration_sources("FIXED_EXTERNAL_INTEGRATION_SRCS"),
        )
        self.assertTrue(set(async_sources).isdisjoint(serial_counts))
        self.assertTrue(
            set(FIXED_EXTERNAL_RESOURCE_PATHS).issubset(serial_counts)
        )

    def test_composite_check_sources_remain_serial_data_cases(self):
        async_sources = set(
            projected_integration_sources("ASYNC_INTEGRATION_SRCS")
        )
        self.assertTrue(set(SERIAL_COMPOSITE_CHECK_SRCS).isdisjoint(async_sources))
        self.assertTrue(
            set(SERIAL_COMPOSITE_CHECK_SRCS).isdisjoint(FIXED_EXTERNAL_RESOURCE_PATHS)
        )

        for relative_path in SERIAL_COMPOSITE_CHECK_SRCS:
            source = (ROOT / "elixir/serviceradar_core" / relative_path).read_text(
                encoding="utf-8"
            )
            self.assertEqual(1, source.count("use ServiceRadar.DataCase, async: false"))
            self.assertEqual(0, source.count("use ServiceRadar.DataCase, async: true"))

    def test_core_integration_targets_share_the_bounded_environment(self):
        core_build = CORE_BUILD.read_text(encoding="utf-8")
        generated_targets = ordinary_integration_target_comprehension(core_build)
        unit_tests = core_build[
            core_build.index('name = "unit_tests"') : core_build.index(
                '[\n    ex_unit_test(\n        name = "integration_tests_{}"'
            )
        ]

        self.assertIn("srcs = INTEGRATION_LANE_SRCS[lane]", generated_targets)
        self.assertIn("env = integration_test_env(lane)", generated_targets)
        self.assertIn("for lane in integration_lane_names()", generated_targets)
        self.assertNotIn("srcs = ALL_TEST_SRCS", generated_targets)
        self.assertNotIn("SERVICERADAR_INTEGRATION_MAX_CASES", unit_tests)

    def test_obsolete_topology_challenger_is_absent(self):
        core_build = CORE_BUILD.read_text(encoding="utf-8")
        shard_build = INTEGRATION_SHARDS.read_text(encoding="utf-8")

        self.assertNotIn("integration_tests_topology_1", core_build)
        self.assertNotIn("one_beam_integration_test_env", shard_build)
        self.assertNotIn("INTEGRATION_MAX_CASES = 2", shard_build)
        self.assertIn("INTEGRATION_ASYNC_MAX_CASES = 8", shard_build)
        self.assertIn("INTEGRATION_SERIAL_MAX_CASES = 1", shard_build)
        self.assertIn("INTEGRATION_REPO_POOL_SIZE = 12", shard_build)
        self.assertIn("INTEGRATION_MAX_BEAMS = 11", shard_build)
        self.assertIn("INTEGRATION_MAX_POOL_SLOTS = 132", shard_build)
        self.assertIn("INTEGRATION_AUXILIARY_CONNECTION_SLOTS = 18", shard_build)
        self.assertIn("INTEGRATION_WORKFLOW_CONNECTION_SLOTS = 150", shard_build)

    def test_workflow_capacity_includes_the_three_selected_srql_harnesses(self):
        srql_build = SRQL_INTEGRATION_BUILD.read_text(encoding="utf-8")
        harness = SRQL_INTEGRATION_HARNESS.read_text(encoding="utf-8")

        self.assertEqual(3, srql_build.count('tags = ["integration_test"]'))
        self.assertIn("max_pool_size: 5", harness)
        self.assertIn("RemoteFixtureGuard::acquire", harness)
        self.assertIn(
            "INTEGRATION_AUXILIARY_CONNECTION_SLOTS = 18",
            INTEGRATION_SHARDS.read_text(encoding="utf-8"),
        )

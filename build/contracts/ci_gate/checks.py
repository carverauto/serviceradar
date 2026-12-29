"""Assertions shared across the hosted database and scale workflow tests."""

import re
import tempfile
import unittest
from pathlib import Path

from .lifecycle import run_lifecycle
from .workflow import (
    assert_test_output_mode,
    database_lifecycle_shell,
    measured_database_lifecycle_shell,
    named_action,
    normalized_shell_lines,
)


class WorkflowChecks(unittest.TestCase):
    # The retired shared-template lifecycle. No active caller may name any of these; the
    # build-graph half of that contract is RetiredLegacyTemplateLifecycleContractTest.
    retired_legacy_targets = (
        "//rust/integration-db:prepare_template",
        "//rust/integration-db:reset_template",
        "//elixir/serviceradar_core:migrate_template",
        "//rust/integration-db:provision_base",
        "//elixir/serviceradar_core:migrate_run",
        "//rust/integration-db:provision_db",
        "//rust/integration-db:provision_db_large_ingestion",
    )
    measured_migrate_command = (
        "bazel test $FLAGS //elixir/serviceradar_core:migrate_generation"
    )
    generation_cleanup = (
        'CLEANUP_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:cleanup_generations)"'
    )
    generation_prepare = (
        'PREPARE_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:prepare_generation)"'
    )
    generation_ready = (
        'READY_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:prepare_generation)"'
    )
    generation_release = (
        'RELEASE_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:release_generation)"'
    )
    ordinary_suite = (
        "bazel test $FLAGS --build_tests_only "
        "--build_tag_filters=integration_test,-large_ingestion_test,-acceptance_test "
        "--test_tag_filters=integration_test,-large_ingestion_test,-acceptance_test //..."
    )
    unit_suite = (
        "scripts/ci/unless_docs_only.sh bazel test -c opt --config=ci --//build:enable_integration_tests "
        "--test_output=errors //... --test_tag_filters=-integration_test,-acceptance_test"
    )
    # One invocation, so every web-ng database owner runs concurrently on its own clone
    # (//build/contracts:web_ng_db_runner_contract_test checks the clones are distinct).
    web_ng_db_targets = (
        "//elixir/web-ng:networks_live_db_test",
        "//elixir/web-ng:topology_atlas_db_test",
        "//elixir/web-ng:plugin_config_cli_db_test",
        "//rust/dgraph-topology:schema_lifecycle_test",
    )
    web_ng_db_suite = "bazel test $FLAGS " + " ".join(web_ng_db_targets)
    web_ng_provision = (
        'PROVISION_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:provision_generation_web_ng)"'
    )
    compile_only_targets = (
        "//rust/netprobe:loaded_tcp_attribution_test",
        "//rust/dgraph-topology:world_worker_test",
        "//elixir/web-ng:bitmap_websocket_transport_test",
    )
    world_worker_suite = "bazel test $FLAGS //rust/dgraph-topology:world_worker_test"
    world_worker_provision = (
        'PROVISION_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:provision_generation_serial_0)"'
    )
    playwright_targets = (
        "//elixir/web-ng/test/playwright:god_view_elk_scene_acceptance",
        "//elixir/web-ng/test/playwright:world_gpu_test",
        "//elixir/web-ng/assets:million_world_browser_test",
    )
    playwright_acceptance = (
        "bazel test -c opt --config=ci "
        + " ".join(playwright_targets)
        + " --test_output=errors --nocache_test_results --flaky_test_attempts=1"
    )
    heavy_provision = (
        'PROVISION_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:provision_generation_large_ingestion)"'
    )
    ordinary_provision = (
        'PROVISION_JSON="$(bazel run -c opt --config=ci '
        "--//build:enable_integration_tests --//build:run_id=$RUN_ID "
        '//rust/integration-db:provision_generation)"'
    )
    heavy_suite = (
        "bazel test $FLAGS "
        "//elixir/serviceradar_core:large_ingestion_release_gate"
    )
    fixture_setup = (
        "bazel run -c opt --config=ci --//build:enable_integration_tests "
        "--//build:run_id=$RUN_ID //:buildbuddy_setup_fixture_env"
    )
    def observer_start(self, required_pool_slots: int, max_seconds: int) -> str:
        return (
            "bazel run -c opt --config=ci --//build:enable_integration_tests "
            "--//build:run_id=$RUN_ID //rust/integration-db:observe_connections -- "
            '--ready-file "$READY_FILE" --suite-complete-file "$SUITE_COMPLETE_FILE" '
            '--quiescent-file "$QUIESCENT_FILE" --stop-file "$STOP_FILE" '
            f"--max-seconds {max_seconds} --required-pool-slots {required_pool_slots} &"
        )
    sweep = "bazel test $FLAGS //rust/integration-db:sweep_stale_dbs"

    def assert_cache_flags(self, action_name: str) -> None:
        action = named_action(action_name)
        shell = database_lifecycle_shell(action)
        measured = measured_database_lifecycle_shell(action)
        measured_flags_start = measured.index('FLAGS="-c opt --config=ci')
        measured_flags_end = measured.index("OBSERVER_DIR=", measured_flags_start)
        flag_blocks = {"measured": measured[measured_flags_start:measured_flags_end]}
        self.assertNotIn("PREFLIGHT_FLAGS", shell)
        unexpected_counts = {
            phase: {
                flag: block.count(flag)
                for flag in (
                    "--nocache_test_results",
                    "--noremote_upload_local_results",
                    "--test_output=errors",
                )
                if block.count(flag) != 1
            }
            for phase, block in flag_blocks.items()
        }
        self.assertEqual(
            {},
            {
                phase: counts
                for phase, counts in unexpected_counts.items()
                if counts
            },
        )

    def assert_exact_measured_execution_order(
        self,
        action: str,
        provision_command: str,
        suite_command: str,
        required_pool_slots: int,
        max_seconds: int,
    ) -> None:
        measured = measured_database_lifecycle_shell(action)
        lines = normalized_shell_lines(measured)
        wait = "wait_for_observer_ready 30 || exit 1"
        self.assertEqual(1, lines.count(wait))
        self.assertNotIn("wait_for_observer_ready 30 || true", lines)
        # The measured lifecycle touches this run's own databases and nothing shared. A
        # retired shared-template target here is the original bug: state every branch reads,
        # advanced from a branch checkout.
        for target in self.retired_legacy_targets:
            self.assertNotIn(target, measured)

        expected = (
            self.fixture_setup,
            self.sweep,
            self.generation_cleanup,
            self.generation_prepare,
            self.measured_migrate_command,
            self.generation_ready,
            self.observer_start(required_pool_slots, max_seconds),
            wait,
            provision_command,
            suite_command,
        )
        positions = []
        for command in expected:
            self.assertEqual(1, lines.count(command), command)
            positions.append(lines.index(command))
        self.assertEqual(sorted(positions), positions)

    def assert_preflight_command_order(self, action: str) -> None:
        shell = database_lifecycle_shell(action)
        lines = normalized_shell_lines(shell)
        positions = [
            lines.index(command)
            for command in (
                self.fixture_setup,
                self.sweep,
                self.generation_cleanup,
                self.generation_prepare,
                self.measured_migrate_command,
                self.generation_ready,
            )
        ]
        self.assertEqual(sorted(positions), positions)
        self.assertIn('if [ "$GENERATION_STATUS" = "needs_migration" ]; then', lines)
        self.assertIn('GENERATION_MIGRATOR_STARTED=0', lines)
        self.assertIn('GENERATION_MIGRATOR_STARTED=1', lines)

    def assert_common_measured_lifecycle(
        self,
        action: str,
        provision_command: str,
        suite_command: str,
        required_pool_slots: int,
    ) -> None:
        for required in (
            'SRQL_FIXTURE_CA_URL: "https://srql-fixture-ca.carverauto.dev/ca.crt"',
            "export BAZEL_PROFILE=ci",
            "export SERVICERADAR_ENV=ci",
            "--strategy=TestRunner=local",
            "--//build:enable_integration_tests",
            "--//build:run_id=$RUN_ID",
            "--flaky_test_attempts=1",
            "--test_output=errors",
            "od -An -tx1 -N4 /dev/urandom",
            "export RUN_ID",
            "//:buildbuddy_setup_fixture_env",
            "//rust/integration-db:observe_connections",
            '--ready-file "$READY_FILE"',
            '--suite-complete-file "$SUITE_COMPLETE_FILE"',
            '--quiescent-file "$QUIESCENT_FILE"',
            '--stop-file "$STOP_FILE"',
            f"--required-pool-slots {required_pool_slots}",
            provision_command,
            suite_command,
        ):
            self.assertIn(required, action)

        assert_test_output_mode(action, "errors")

        environment_bindings = re.findall(
            r"\bSERVICERADAR_ENV=([A-Za-z0-9_-]+)", action
        )
        self.assertTrue(environment_bindings)
        self.assertEqual({"ci"}, set(environment_bindings))

        self.assertNotIn("SERVICERADAR_TEST_SLOWEST", action)

        measured_start = action.index("\n          RUN_ID=")
        measured = action[measured_start:]
        flags = measured.index('FLAGS="-c opt --config=ci')
        cleanup = measured.index("cleanup() {")
        self.assertLess(flags, cleanup)
        for measured_flag in (
            "--strategy=TestRunner=local",
            "--//build:enable_integration_tests",
            "--//build:run_id=$RUN_ID",
            "--test_env=SERVICERADAR_ENV=ci",
            "--flaky_test_attempts=1",
            "--test_output=errors",
        ):
            self.assertIn(measured_flag, measured[flags:cleanup])
        for secret in (
            "SERVICERADAR_SECRET_DATABASE_PASSWORD",
            "SERVICERADAR_SECRET_DATABASE_ADMIN_PASSWORD",
            "SERVICERADAR_SECRET_DGRAPH_ADMIN_PASSWORD",
        ):
            self.assertIn(f"--test_env={secret}", measured[flags:cleanup])
        self.assertIn('FLAGS="$FLAGS $SERVICERADAR_TEST_ENV_FLAGS"', measured)

    def assert_preflight_and_clock_contract(self, action: str) -> None:
        for required in (
            'RUN_DATABASE="sr_core_test_$RUN_ID"',
            'chmod 600 "$SERVICERADAR_FIXTURE_ENV_FILE"',
            "parse_prepare_json",
            self.generation_cleanup,
            self.generation_prepare,
            self.measured_migrate_command,
            self.generation_ready,
            "SERVICERADAR_SCHEMA_GENERATION_PREFLIGHT",
        ):
            self.assertIn(required, action)

        self.assert_clock_contract(action)
        prepare = action.index(self.generation_prepare)
        leased = action.index("GENERATION_LEASED=1", prepare)
        prepare_output = action.index('echo "$PREPARE_JSON"', prepare)
        self.assertLess(prepare, leased)
        self.assertLess(leased, prepare_output)
        for target in self.retired_legacy_targets:
            self.assertNotIn(target, action)

    def assert_clock_contract(self, action: str) -> None:
        """The measured clock starts before the first thing it is supposed to measure.

        Split out of the preflight contract because only the trunk action has a preflight
        now, while every lifecycle has a clock.
        """
        measured_start = action.index("\n          RUN_ID=")
        fixture_setup = action.index("//:buildbuddy_setup_fixture_env", measured_start)
        prepare = action.index('PREPARE_JSON="$(bazel run', fixture_setup)
        ready = action.index('READY_JSON="$(bazel run', prepare)
        start_ns = action.index('START_NS="$(date +%s%N)"', ready)
        observer = action.index("//rust/integration-db:observe_connections", start_ns)
        self.assertLess(measured_start, start_ns)
        self.assertLess(fixture_setup, prepare)
        self.assertLess(prepare, ready)
        self.assertLess(ready, start_ns)
        self.assertLess(start_ns, observer)

    def assert_only_generation_lifecycle_runs(self, action: str) -> None:
        """Only the keyed generation lifecycle runs anywhere in the action.

        The invariant, stated where it can fail. The retired shared-template targets are
        covered workflow-wide by RetiredLegacyTemplateLifecycleContractTest; this asserts the
        positive generation counts the measured lifecycle must show.
        """
        measured = measured_database_lifecycle_shell(action)
        self.assertEqual(2, measured.count("//rust/integration-db:prepare_generation"))
        self.assertEqual(1, measured.count("//elixir/serviceradar_core:migrate_generation"))
        self.assertEqual(1, measured.count("//rust/integration-db:cleanup_generations"))
        self.assertEqual(1, measured.count("//rust/integration-db:release_generation"))

    def assert_observer_and_cleanup_contract(self, action: str) -> None:
        for marker, basename in (
            ("READY_FILE", "ready"),
            ("SUITE_COMPLETE_FILE", "suite-complete"),
            ("QUIESCENT_FILE", "quiescent"),
            ("STOP_FILE", "stop"),
        ):
            self.assertIn(f'{marker}="$OBSERVER_DIR/{basename}"', action)
            self.assertIn(f'test ! -e "${marker}"', action)

        for required in (
            'OBSERVER_DIR="$(mktemp -d "${TMPDIR:-/tmp}/serviceradar-observer.XXXXXX")"',
            'chmod 600 "$SERVICERADAR_FIXTURE_ENV_FILE"',
            "wait_for_observer_ready 30",
            'kill -0 "$OBSERVER_PID"',
            'touch "$SUITE_COMPLETE_FILE"',
            'wait_for_marker "$QUIESCENT_FILE" 30',
            '//rust/integration-db:teardown_db',
            '//rust/integration-db:release_generation',
            'touch "$STOP_FILE"',
            'wait "$OBSERVER_PID"',
            'rm -f "$SERVICERADAR_FIXTURE_ENV_FILE"',
            'rm -rf "$OBSERVER_DIR"',
        ):
            self.assertIn(required, action)

        cleanup = action[action.index("cleanup() {") :]
        cleanup_lines = normalized_shell_lines(cleanup)
        self.assertEqual(
            1,
            cleanup_lines.count("bazel test $FLAGS //rust/integration-db:teardown_db"),
        )
        self.assertEqual(1, cleanup_lines.count(self.generation_release))
        original = cleanup.index("ORIGINAL_STATUS=$?")
        disable_trap = cleanup.index("trap - EXIT", original)
        nonfatal = cleanup.index("set +e", disable_trap)
        suite_complete = cleanup.index('touch "$SUITE_COMPLETE_FILE"', nonfatal)
        quiescent = cleanup.index(
            'wait_for_marker "$QUIESCENT_FILE" 30', suite_complete
        )
        teardown = cleanup.index("//rust/integration-db:teardown_db", quiescent)
        teardown_status = cleanup.index("TEARDOWN_STATUS=$?", teardown)
        release = cleanup.index("//rust/integration-db:release_generation", teardown_status)
        release_status = cleanup.index("RELEASE_STATUS=$?", release)
        end_ns = cleanup.index("END_NS=", release_status)
        stop = cleanup.index('touch "$STOP_FILE"', end_ns)
        observer_wait = cleanup.index('wait "$OBSERVER_PID"', stop)
        self.assertLess(original, disable_trap)
        self.assertLess(disable_trap, nonfatal)
        self.assertLess(suite_complete, quiescent)
        self.assertLess(quiescent, teardown)
        self.assertLess(teardown, teardown_status)
        self.assertLess(teardown_status, release)
        self.assertLess(release, release_status)
        self.assertLess(release_status, end_ns)
        self.assertLess(end_ns, stop)
        self.assertLess(stop, observer_wait)
        self.assertIn("LIFECYCLE_NS=$((END_NS - START_NS))", cleanup)
        self.assertIn("suite_status=$SUITE_STATUS", cleanup)
        self.assertIn("observer_status=$OBSERVER_STATUS", cleanup)
        self.assertIn("teardown_status=$TEARDOWN_STATUS", cleanup)
        self.assertIn("release_status=$RELEASE_STATUS", cleanup)
        self.assertIn("SUITE_STATUS=$ORIGINAL_STATUS", cleanup)

        status_init = action.index("SUITE_STATUS=0")
        cleanup_definition = action.index("cleanup() {", status_init)
        trap_install = action.index("trap cleanup EXIT", cleanup_definition)
        self.assertLess(status_init, cleanup_definition)
        self.assertLess(cleanup_definition, trap_install)

        suite_exit = cleanup.index('exit "$SUITE_STATUS"')
        observer_exit = cleanup.index('exit "$OBSERVER_STATUS"', suite_exit)
        teardown_exit = cleanup.index('exit "$TEARDOWN_STATUS"', observer_exit)
        release_exit = cleanup.index('exit "$RELEASE_STATUS"', teardown_exit)
        self.assertLess(suite_exit, observer_exit)
        self.assertLess(observer_exit, teardown_exit)
        self.assertLess(teardown_exit, release_exit)

    def assert_teardown_suffix_mutations_are_rejected(self, action: str) -> None:
        teardown = "bazel test $FLAGS //rust/integration-db:teardown_db"
        self.assertEqual(1, action.count(teardown))
        for suffix in (" || true", "; true"):
            with self.subTest(teardown_suffix=suffix):
                mutated = action.replace(teardown, f"{teardown}{suffix}", 1)
                with self.assertRaises(AssertionError):
                    self.assert_observer_and_cleanup_contract(mutated)

    def assert_database_action_harness(
        self, action: str, compile_lines: tuple[str, ...], provision: str, suite: str
    ) -> None:
        """Run the lifecycle with stubbed Bazel: compile, then observer, clone and suite."""
        shell = database_lifecycle_shell(action)
        lifecycle = shell[shell.index("\nRUN_ID=") + 1:]
        observer = "run //rust/integration-db:observe_connections"
        with tempfile.TemporaryDirectory() as tmp:
            result = run_lifecycle(lifecycle, tmp)
            self.assertEqual(0, result.returncode, result.stderr)
            calls = Path(tmp, "lifecycle.log").read_text(encoding="utf-8").splitlines()
            self.assertEqual(
                list(compile_lines),
                [call for call in calls if call.startswith("build ")],
            )
            self.assertLess(
                calls.index("run //rust/integration-db:prepare_generation"),
                calls.index(compile_lines[0]),
            )
            self.assertLess(calls.index(compile_lines[-1]), calls.index(observer))
            self.assertLess(calls.index(observer), calls.index(provision))
            self.assertLess(calls.index(provision), calls.index(suite))
        with tempfile.TemporaryDirectory() as tmp:
            result = run_lifecycle(lifecycle, tmp, BUILD_FAILURE="5")
            self.assertEqual(5, result.returncode, result.stderr)
            calls = Path(tmp, "lifecycle.log").read_text(encoding="utf-8").splitlines()
            self.assertIn(compile_lines[0], calls)
            self.assertNotIn(provision, calls)
            self.assertNotIn(observer, calls)
            self.assertEqual(
                ["test //rust/integration-db:teardown_db", "run //rust/integration-db:release_generation"],
                calls[-2:],
            )

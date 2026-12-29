"""Contracts for schema qualification and explicit integration benchmarks."""

import re
import unittest

from .fingerprints import (
    cpu_diagnostic_input_hash,
    cpu_diagnostic_input_paths,
    harness_hash,
    normalized_cpu_diagnostic_action,
)
from .inputs import (
    BENCHMARK_CONTRACT,
    CORE_BUILD,
    CORE_TEST_ROOT,
    INTEGRATION_SHARDS,
    ROOT,
    SELECTED_MODES,
    integration_dispositions,
)
from .workflow import (
    assert_test_output_mode,
    integration_benchmark_action,
    named_action,
    named_starlark_rule,
)


class SchemaTemplateQualificationContractTest(unittest.TestCase):
    def test_recovery_run_id_is_explicit_validated_and_shared_by_all_steps(self):
        action = named_action("SchemaTemplateQualification")
        self.assertIn("triggers: {}", action)
        self.assertIn('pool: "workflows"', action)
        self.assertIn('${SCHEMA_TEMPLATE_QUALIFICATION_RUN_ID:-$(od ', action)
        guard = '[[ "$RUN_ID" =~ ^[a-z0-9]{8,32}$ ]] ||'
        self.assertIn(guard, action)
        self.assertLess(action.index(guard), action.index("//:buildbuddy_setup_fixture_env"))
        self.assertIn("--//build:run_id=$RUN_ID //:buildbuddy_setup_fixture_env", action)
        self.assertIn("--//build:run_id=$RUN_ID --test_env=SERVICERADAR_ENV=ci", action)
        self.assertIn("--strategy=TestRunner=local", action)
        self.assertIn("--noremote_upload_local_results", action)
        self.assertIn("//rust/integration-db:generation_lifecycle_test", action)

    def test_generation_migrator_declares_the_guarded_replay_environment(self):
        replay_env_path = ROOT / "build/schema_template/replay_env.bzl"
        replay_env = replay_env_path.read_text(encoding="utf-8")
        target = named_starlark_rule(
            CORE_BUILD.read_text(encoding="utf-8"),
            "ex_unit_test",
            "migrate_generation",
        )
        manifest = named_starlark_rule(
            (ROOT / "build/schema_template/BUILD.bazel").read_text(encoding="utf-8"),
            "schema_template_manifest",
            "manifest",
        )
        self.assertIn("env = SCHEMA_TEMPLATE_REPLAY_ENV", target)
        self.assertIn('"MIX_ENV": "test"', replay_env)
        self.assertIn('"SERVICERADAR_MIGRATION_ONLY": "true"', replay_env)
        self.assertIn('"replay_env.bzl"', manifest)


class IntegrationBenchmarkContractTest(unittest.TestCase):
    def setUp(self):
        self.action = integration_benchmark_action()

    def test_action_is_explicit_only_and_uses_the_existing_runner(self):
        self.assertIn('pool: "workflows"', self.action)
        self.assertIn(
            "container_image: \"docker://registry.carverauto.dev/serviceradar/buildbuddy-workflow-runner:v1.0.24.7\"",
            self.action,
        )
        self.assertIn('branches:\n          - "benchmark/parallel-core-integration"', self.action)
        self.assertNotIn("pull_request:", self.action)
        self.assertNotIn("merge", self.action.lower())

    def test_cpu_diagnostic_actions_reuse_the_exact_harness_and_pin_one_cpu_size(self):
        self.assertIn("steps: &integration_benchmark_steps", self.action)

        for name, cpu, branch in (
            (
                "IntegrationBenchmarkCPU2",
                "2",
                "benchmark/parallel-core-integration-cpu2",
            ),
            (
                "IntegrationBenchmarkCPU12",
                "12",
                "benchmark/parallel-core-integration-cpu12",
            ),
        ):
            action = named_action(name)
            self.assertIn('pool: "workflows"', action)
            self.assertIn(f'cpu: "{cpu}"', action)
            self.assertIn(f'branches:\n          - "{branch}"', action)
            self.assertIn("steps: *integration_benchmark_steps", action)
            self.assertNotIn("      - run:", action)
            self.assertNotIn("OCI_REGISTRY", action)
            self.assertNotIn("OCI_AUTH_REQUIRED", action)

    def test_cpu_diagnostic_hash_covers_execution_inputs_but_not_production_cpu(self):
        paths = {
            path.relative_to(ROOT).as_posix()
            for path in cpu_diagnostic_input_paths()
        }

        for required in (
            ".bazelrc",
            "build/integration_shards.bzl",
            "build/integration_test_dispositions.bzl",
            "elixir/serviceradar_core/BUILD.bazel",
            "elixir/serviceradar_core/priv/repo/baseline/platform_schema.sql",
            "elixir/serviceradar_core/test/support/test_support.ex",
            "rust/integration-db/src/lib.rs",
            "integration_tests/srql/tests/support/harness.rs",
        ):
            self.assertIn(required, paths)

        selected_sources = {
            row["source"]
            for row in integration_dispositions()
            if row["mode"] in SELECTED_MODES
        }
        self.assertTrue(selected_sources)
        self.assertTrue(
            selected_sources.issubset(
                {
                    path.relative_to(CORE_TEST_ROOT.parent).as_posix()
                    for path in cpu_diagnostic_input_paths()
                    if path.is_relative_to(CORE_TEST_ROOT.parent)
                }
            )
        )

        digest = cpu_diagnostic_input_hash()
        self.assertRegex(digest, r"^[0-9a-f]{64}$")
        self.assertNotEqual(harness_hash(), digest)

        root_build = (ROOT / "build/contracts/BUILD.bazel").read_text(encoding="utf-8")
        hash_rule = named_starlark_rule(
            root_build,
            "py_binary",
            "integration_cpu_diagnostic_input_hash",
        )
        self.assertIn('args = ["--hash-integration-cpu-diagnostic-inputs"]', hash_rule)
        self.assertNotIn("BazelCI", hash_rule)

        with_selected_cpu = self.action.replace(
            '    resource_requests:\n      memory: "50GB"',
            '    resource_requests:\n      cpu: "12"\n      memory: "50GB"',
            1,
        )
        self.assertNotEqual(self.action, with_selected_cpu)
        self.assertEqual(
            normalized_cpu_diagnostic_action(self.action),
            normalized_cpu_diagnostic_action(with_selected_cpu),
        )

    def test_lifecycle_has_the_fixed_measurement_contract(self):
        for required in (
            "SERVICERADAR_BENCHMARK_EXPECTED_SHA",
            "git rev-parse HEAD",
            "BAZEL_PROFILE=ci",
            "--flaky_test_attempts=1",
            "--test_output=all",
            "--strategy=TestRunner=local",
            "integration_test,-large_ingestion_test,-acceptance_test",
            "//rust/integration-db:observe_connections",
            "--max-seconds 1800",
            "--required-pool-slots 150",
            "od -An -tx1 -N4 /dev/urandom",
            "//:buildbuddy_setup_fixture_env",
            "//rust/integration-db:teardown_db",
        ):
            self.assertIn(required, self.action)

        # The measured harness keeps --test_output=all. It is branch-only, so it
        # prints nothing on a PR, and its command block is hashed verbatim.
        assert_test_output_mode(self.action, "all")

        # ExUnit's built-in slowest report implicitly enables trace, which forces
        # max_cases=1 and disables test timeouts. Authoritative benchmark runs must
        # exercise the checked-in integration concurrency cap instead.
        self.assertNotIn("SERVICERADAR_TEST_SLOWEST", self.action)

    def test_benchmark_uses_the_checked_in_async_cap(self):
        shards = INTEGRATION_SHARDS.read_text(encoding="utf-8")
        cap_match = re.search(
            r"^INTEGRATION_ASYNC_MAX_CASES = (\d+)$", shards, re.MULTILINE
        )
        self.assertIsNotNone(cap_match)
        cap = cap_match.group(1)

        benchmark = BENCHMARK_CONTRACT.read_text(encoding="utf-8")
        self.assertIn(
            f"final broad-async implementation commit at `max_cases: {cap}`",
            benchmark,
        )
        self.assertIn(
            f"after revision must report\n`max_cases: {cap}`",
            benchmark,
        )

    def test_expected_sha_is_checked_before_any_build(self):
        sha_check = self.action.index("SERVICERADAR_BENCHMARK_EXPECTED_SHA")
        integration_prebuild = self.action.index("bazel build -c opt --config=ci")
        self.assertLess(sha_check, integration_prebuild)
        self.assertNotIn("//:buildbuddy_setup_docker_auth", self.action)
        self.assertNotIn("OCI_REGISTRY", self.action)
        self.assertNotIn("OCI_AUTH_REQUIRED", self.action)

    def test_prebuild_warms_only_the_measured_integration_targets(self):
        build_start = self.action.index("bazel build -c opt --config=ci")
        lifecycle_start = self.action.index("      - run: |", build_start)
        prebuild = self.action[build_start:lifecycle_start]

        self.assertIn("--//build:enable_integration_tests", prebuild)
        self.assertIn(
            "--build_tag_filters=integration_test,-large_ingestion_test,-acceptance_test",
            prebuild,
        )
        self.assertEqual(1, prebuild.count("//..."))

        manual_prebuild_filter = "--build_tag_filters="
        self.assertEqual(2, prebuild.count(manual_prebuild_filter))
        for target in (
            "//rust/integration-db:observe_connections",
            "//rust/integration-db:sweep_stale_dbs",
            "//rust/integration-db:cleanup_generations",
            "//rust/integration-db:prepare_generation",
            "//rust/integration-db:provision_generation",
            "//rust/integration-db:release_generation",
            "//rust/integration-db:teardown_db",
            "//elixir/serviceradar_core:migrate_generation",
        ):
            self.assertEqual(1, prebuild.count(target), target)

        self.assertRegex(
            prebuild,
            r"--build_tag_filters=\s+//rust/integration-db:observe_connections",
        )
        self.assertEqual(2, prebuild.count("bazel build"))

    def test_the_benchmark_builds_schema_generations_only(self):
        """The measurement branch is still a branch, and shares one fixture with every other.

        Its keyed preflight can publish only the manifest-selected immutable generation, and
        every database it creates is a clone of that generation. The retired shared-template
        lifecycle is guarded by RetiredLegacyTemplateLifecycleContractTest below.
        """
        self.assertIn("--//build:run_id=$RUN_ID", self.action)
        self.assertEqual(3, self.action.count("//rust/integration-db:prepare_generation"))
        self.assertEqual(1, self.action.count("//rust/integration-db:provision_generation)"))
        self.assertIn("//elixir/serviceradar_core:migrate_generation", self.action)

    def test_measured_flags_are_defined_before_each_measured_lifecycle_use(self):
        measured_start = self.action.index("\n          RUN_ID=")
        measured = self.action[measured_start:]
        flags = measured.index('FLAGS="-c opt --config=ci')
        self.assertNotIn("PREFLIGHT_FLAGS", measured)
        for use in (
            "bazel test $FLAGS //rust/integration-db:teardown_db",
            "bazel test $FLAGS //rust/integration-db:sweep_stale_dbs",
            "bazel test $FLAGS //elixir/serviceradar_core:migrate_generation",
            "//rust/integration-db:provision_generation)",
            "bazel test $FLAGS --build_tests_only "
            "--build_tag_filters=integration_test,-large_ingestion_test,-acceptance_test "
            "--test_tag_filters=integration_test,-large_ingestion_test,-acceptance_test //...",
        ):
            self.assertIn(use, measured)
            self.assertLess(flags, measured.index(use))

    def test_database_flags_disable_cache_and_remote_upload(self):
        measured_start = self.action.index('\n          FLAGS="-c opt --config=ci')
        measured_end = self.action.index("OBSERVER_DIR=", measured_start)
        block = self.action[measured_start:measured_end]

        # One flag block covers keyed preflight and measured execution for the same run.
        # Credential-bearing local TestRunner results must not enter the remote cache, and
        # cached results must not contaminate a cohort, so both flags stay pinned once.
        self.assertEqual(1, block.count("--nocache_test_results"))
        self.assertEqual(1, block.count("--noremote_upload_local_results"))
        self.assertEqual(1, block.count("--test_output=all"))

    def test_clock_and_observer_markers_cannot_drift(self):
        self.assertIn("mktemp -d", self.action)
        for marker in ("READY_FILE", "SUITE_COMPLETE_FILE", "QUIESCENT_FILE", "STOP_FILE"):
            self.assertRegex(self.action, rf'{marker}="\$OBSERVER_DIR/')
            self.assertIn(f'[ ! -e "${{{marker}}}" ]', self.action)

        # Schema preparation is outside the clock. Only cloning and the suite are measured.
        start_ns = self.action.index('START_NS="$(date +%s%N)"')
        prepare = self.action.index('PREPARE_JSON="$(bazel run')
        ready = self.action.index('READY_JSON="$(bazel run', prepare)
        provision = self.action.index('PROVISION_JSON="$(bazel run', start_ns)
        self.assertLess(prepare, ready)
        self.assertLess(ready, start_ns)
        self.assertLess(start_ns, provision)
        self.assertNotIn("migrate_template", self.action)

        teardown = self.action.index("//rust/integration-db:teardown_db")
        end = self.action.index("END_NS=", teardown)
        stop = self.action.index("touch \"$STOP_FILE\"", end)
        observer_wait = self.action.index("wait \"$OBSERVER_PID\"", stop)
        self.assertLess(teardown, end)
        self.assertLess(end, stop)
        self.assertLess(stop, observer_wait)

    def test_cleanup_quiesces_before_teardown_and_preserves_status_priority(self):
        cleanup = self.action[self.action.index("cleanup() {") :]
        suite_complete = cleanup.index("touch \"$SUITE_COMPLETE_FILE\"")
        quiescent_wait = cleanup.index("wait_for_marker \"$QUIESCENT_FILE\" 30", suite_complete)
        teardown = cleanup.index("//rust/integration-db:teardown_db", quiescent_wait)
        end = cleanup.index("END_NS=", teardown)
        stop = cleanup.index("touch \"$STOP_FILE\"", end)
        observer_wait = cleanup.index("wait \"$OBSERVER_PID\"", stop)
        self.assertLess(suite_complete, quiescent_wait)
        self.assertLess(quiescent_wait, teardown)
        self.assertLess(teardown, end)
        self.assertLess(end, stop)
        self.assertLess(stop, observer_wait)

        self.assertIn('exit "$SUITE_STATUS"', cleanup)
        self.assertIn('exit "$OBSERVER_STATUS"', cleanup)
        self.assertIn('exit "$TEARDOWN_STATUS"', cleanup)
        self.assertLess(cleanup.index('exit "$SUITE_STATUS"'), cleanup.index('exit "$OBSERVER_STATUS"'))
        self.assertLess(cleanup.index('exit "$OBSERVER_STATUS"'), cleanup.index('exit "$TEARDOWN_STATUS"'))

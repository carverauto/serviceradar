"""Pull request fleet and per-database workflow contracts."""

import tempfile
from pathlib import Path

import yaml

from .checks import WorkflowChecks
from .inputs import (
    BAZEL_CI_OBSERVER_MAX_SECONDS,
    CI_ENVIRONMENT,
    CORE_BUILD,
    CORE_TEST_CONFIG,
    DATABASE_BOOTSTRAP_TEST,
    INTEGRATION_ENV,
    INTEGRATION_ENV_CONFIG,
    OBSERVER_BUILD,
    SRQL_INTEGRATION_BUILD,
    TEST_DATABASE_GUARD,
    WORKFLOW,
    WORKFLOWS_PR_CPUS,
    WORKFLOWS_PR_MEMORY_GIB,
)
from .lifecycle import run_lifecycle
from .workflow import (
    assert_test_output_mode,
    database_lifecycle_shell,
    declared_test_output_modes,
    named_action,
    normalized_bazel_test_commands,
    run_step_shell_lines,
    with_test_output_mode,
)


class WorkflowIntegrationLifecycleContractTest(WorkflowChecks):
    def test_database_flags_disable_cache_and_remote_upload(self):
        for action_name in (
            "BazelCI Core Integration",
            "BazelCI Web-NG DB",
            "LargeIngestionGate",
            "WorldWorkerScale",
        ):
            with self.subTest(action=action_name):
                self.assert_cache_flags(action_name)

    def test_generation_json_uses_the_declared_runner_python_not_jq(self):
        """The minimal workflow image guarantees Python 3 but does not install jq."""
        for action_name in (
            "BazelCI Core Integration",
            "BazelCI Web-NG DB",
            "LargeIngestionGate",
            "WorldWorkerScale",
            "IntegrationBenchmark",
        ):
            with self.subTest(action=action_name):
                shell = named_action(action_name)
                self.assertNotIn("jq", shell)
                for helper in (
                    "validate_cleanup_json()",
                    "parse_prepare_json()",
                    "validate_ready_json()",
                    "validate_lifecycle_json()",
                ):
                    self.assertEqual(1, shell.count(helper), helper)
                self.assertGreaterEqual(shell.count("python3 -c"), 4)
                self.assertIn(
                    "IFS=$'\\t' read -r GENERATION_STATUS GENERATION_DIGEST GENERATION_DATABASE",
                    shell,
                )

    def test_test_output_mode_cannot_drift_in_either_direction(self):
        """Every site is pinned, and flipping any single one is rejected.

        Both directions matter. The lanes must not drift back to `all` and
        restore the 17318-line console; the benchmark harness must not be
        "made consistent" with them, because that rewrites a command block
        hashed verbatim as published benchmark evidence.
        """
        for action_name, expected, drift in (
            ("BazelCI", "errors", "all"),
            ("BazelCI Core Integration", "errors", "all"),
            ("BazelCI Web-NG DB", "errors", "all"),
            ("LargeIngestionGate", "errors", "all"),
            ("WorldWorkerScale", "errors", "all"),
            ("IntegrationBenchmark", "all", "errors"),
        ):
            action = named_action(action_name)
            sites = len(declared_test_output_modes(action))
            self.assertGreater(sites, 0)
            assert_test_output_mode(action, expected)
            for site in range(sites):
                with self.subTest(action=action_name, site=site):
                    drifted = with_test_output_mode(action, site, drift)
                    self.assertNotEqual(action, drifted)
                    with self.assertRaises(AssertionError):
                        assert_test_output_mode(drifted, expected)

    def test_guarded_elixir_suites_cannot_bypass_the_typed_ci_fixture(self):
        preload = INTEGRATION_ENV.read_text(encoding="utf-8")
        resolver = INTEGRATION_ENV_CONFIG.read_text(encoding="utf-8")
        core_build = CORE_BUILD.read_text(encoding="utf-8")
        ci_environment = CI_ENVIRONMENT.read_text(encoding="utf-8")

        self.assertIn("ServiceRadar.DB.IntegrationEnvConfig.configure!(", preload)
        self.assertNotIn('System.get_env("SRQL_TEST_DATABASE_URL")', preload)
        self.assertNotIn(
            'System.get_env("SERVICERADAR_TEST_DATABASE_URL")', preload
        )
        self.assertIn("fixture_resolver \\\\ &FixtureConfig.resolve!/1", resolver)
        self.assertIn("System.put_env(@database_url_env, url)", resolver)
        self.assertIn('"//config/environments:ci_binpb"', core_build)
        self.assertIn('"//config/manager_config/elixir:manager"', core_build)
        self.assertIn('"//config/manager_secret/elixir:secret"', core_build)
        self.assertIn(
            'host: "srql-fixture-rw.srql-fixtures.svc.cluster.local"',
            ci_environment,
        )
        self.assertIn('database: "srql_fixture"', ci_environment)

    def test_every_direct_database_backed_mix_run_is_confined_to_srql_fixtures(self):
        guard = TEST_DATABASE_GUARD.read_text(encoding="utf-8")
        test_config = CORE_TEST_CONFIG.read_text(encoding="utf-8")

        self.assertIn(
            '@fixture_tls_name "srql-fixture-rw.srql-fixtures.svc.cluster.local"',
            guard,
        )
        self.assertIn("sr_core_test_", guard)
        self.assertIn("codex_", guard)
        self.assertIn('ssl_mode != "verify-full"', guard)
        self.assertIn("not ca_configured?", guard)
        self.assertIn("validate_query!(uri.query)", guard)
        self.assertIn("fixture_dial_target?", guard)
        self.assertIn('Code.require_file("test_database_guard.exs", __DIR__)', test_config)
        self.assertIn("alias ServiceRadar.DB.TestDatabaseGuard", test_config)
        self.assertIn("TestDatabaseGuard.validate!", test_config)
        self.assertNotIn("SERVICERADAR_TEST_DATABASE_TEMPLATE_LIFECYCLE", test_config)

    def test_guarded_bazel_database_targets_stage_only_the_ci_fixture_identity(self):
        core_build = CORE_BUILD.read_text(encoding="utf-8")
        integration_db_build = OBSERVER_BUILD.read_text(encoding="utf-8")
        srql_build = SRQL_INTEGRATION_BUILD.read_text(encoding="utf-8")

        for source in (core_build, integration_db_build, srql_build):
            self.assertIn("//config/environments:ci_binpb", source)
            self.assertNotIn("//config/environments:localhost_binpb", source)

    def test_cold_bootstrap_scratch_cleanup_is_outcome_bearing(self):
        source = DATABASE_BOOTSTRAP_TEST.read_text(encoding="utf-8")
        # Indentation-insensitive: the drop may sit inside a conditional setup branch.
        self.assertRegex(
            source,
            r"on_exit\(fn ->\s*drop_database!\(admin_opts, scratch_db\)\s*end\)",
        )
        self.assertIn("defp drop_database!(admin_opts, database) do", source)
        self.assertIn('raise "failed to drop bootstrap scratch database', source)
        self.assertNotIn("sweep_stale_dbs will collect it", source)

    def test_cold_bootstrap_admin_ddl_uses_the_typed_fixture_endpoint(self):
        source = DATABASE_BOOTSTRAP_TEST.read_text(encoding="utf-8")
        self.assertIn('FixtureConfig.admin_url!("postgres")', source)
        self.assertNotIn(
            'System.get_env("SERVICERADAR_TEST_ADMIN_URL")', source
        )
        self.assertNotIn('System.get_env("SRQL_TEST_ADMIN_URL")', source)

    def test_bazel_test_command_extractor_inventories_every_literal_form(self):
        synthetic_action = """  - name: "Synthetic"
    steps:
      - run: |
          cleanup() { :; }
          case "$state" in
            pending) bazel test $PREFLIGHT_FLAGS //example:preflight ;;
          esac
          command   bazel   test   ${FLAGS}   //example:braced && bazel test --config=ci //example:inline
          bazel test ${PREFLIGHT_FLAGS} //example:preflight-braced; command bazel test $FLAGS //example:after-semicolon
"""
        self.assertEqual(
            (
                "bazel test $PREFLIGHT_FLAGS //example:preflight",
                "bazel test $FLAGS //example:braced",
                "bazel test --config=ci //example:inline",
                "bazel test $PREFLIGHT_FLAGS //example:preflight-braced",
                "bazel test $FLAGS //example:after-semicolon",
            ),
            normalized_bazel_test_commands(synthetic_action),
        )

    def assert_pull_request_fleet_action(self, name: str) -> dict:
        """A BazelCI action: pull requests to approved bases, on a workflows-pr runner it fits."""
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        matches = [item for item in workflow["actions"] if item["name"] == name]
        self.assertEqual(1, len(matches), name)
        action = matches[0]
        branches = ["staging", "usp-01-proposal"] if name in ("BazelCI", "BazelCI Core Integration") else ["staging"]
        self.assertEqual({"pull_request": {"branches": branches}}, action["triggers"])
        self.assertIs(True, action["self_hosted"])
        self.assertEqual("workflows-pr", action["pool"])
        self.assertEqual(
            "docker://registry.carverauto.dev/serviceradar/buildbuddy-workflow-runner:v1.0.24.7",
            action["container_image"],
        )
        self.assertEqual(
            {"OSFamily": "linux", "Arch": "amd64", "dockerNetwork": "bridge"},
            action["platform_properties"],
        )
        self.assertEqual("staging", action["env"]["GIT_BASE_BRANCH"])
        # A workflows-pr executor requests 32Gi and 8 CPU; a request above that never schedules.
        resources = action["resource_requests"]
        self.assertLessEqual(int(resources["memory"].removesuffix("GB")), WORKFLOWS_PR_MEMORY_GIB)
        self.assertLessEqual(int(resources["cpu"]), WORKFLOWS_PR_CPUS)
        return action

    def test_bazel_ci_unit_action_runs_the_unit_sweep_without_a_database(self):
        self.assert_pull_request_fleet_action("BazelCI")
        action = named_action("BazelCI")
        self.assertIn("python3 build/ci/detect_docs_only.py", action)
        self.assertIn(
            "scripts/ci/unless_docs_only.sh python3 build/ci/select_integration_actions.py --action go_race",
            action,
        )
        self.assertIn('echo "docs-only change: BazelCI Go race tests skipped"', action)
        self.assertEqual(1, run_step_shell_lines(action).count(self.unit_suite))
        # Manual targets the wildcard skips stay compiled on every pull request.
        compile_only = (
            "scripts/ci/unless_docs_only.sh bazel build -c opt --config=ci --//build:enable_integration_tests "
            + " ".join(self.compile_only_targets)
        )
        self.assertEqual(1, run_step_shell_lines(action).count(compile_only))
        self.assertNotIn("cleanup() {", action)
        self.assertNotIn("//rust/integration-db:", action)

    def test_pull_request_actions_preserve_analysis_cache_configuration(self):
        """Every default-server bazel run/build/test in workflows-pr actions keeps --//build:enable_integration_tests."""
        for name in ("BazelCI", "BazelCI Core Integration", "BazelCI Web-NG DB"):
            for line in run_step_shell_lines(named_action(name)):
                if (
                    ("bazel run " in line or "bazel build " in line or "bazel test " in line)
                    and "--output_base=" not in line
                ):
                    with self.subTest(action=name, line=line):
                        self.assertTrue(
                            "--//build:enable_integration_tests" in line or " $FLAGS " in line,
                            f"missing --//build:enable_integration_tests in {line!r}",
                        )

    def test_bazel_ci_database_actions_skip_only_on_their_own_marker(self):
        for name, selector_action, marker in (
            ("BazelCI Core Integration", "core", "/tmp/serviceradar-skip-core-integration"),
            ("BazelCI Web-NG DB", "web_ng", "/tmp/serviceradar-skip-web-ng-db"),
        ):
            with self.subTest(action=name):
                parsed = self.assert_pull_request_fleet_action(name)
                self.assertEqual(
                    f"python3 build/ci/select_integration_actions.py --action {selector_action}",
                    parsed["steps"][0]["run"],
                )
                shell = database_lifecycle_shell(named_action(name))
                # Run the whole step: its own marker skips every Bazel call; with no
                # marker the lifecycle runs and tears down.
                with tempfile.TemporaryDirectory() as tmp:
                    skip = Path(tmp, "skip")
                    skip.write_text("no affected target\n", encoding="utf-8")
                    result = run_lifecycle(shell, tmp, SERVICERADAR_SKIP_MARKER=str(skip))
                    self.assertEqual(0, result.returncode, result.stderr)
                    self.assertIn("database lifecycle skipped", result.stdout)
                    self.assertFalse(Path(tmp, "lifecycle.log").exists())
                with tempfile.TemporaryDirectory() as tmp:
                    result = run_lifecycle(shell, tmp, SERVICERADAR_SKIP_MARKER=str(Path(tmp, "absent")))
                    self.assertEqual(0, result.returncode, result.stderr)
                    calls = Path(tmp, "lifecycle.log").read_text(encoding="utf-8").splitlines()
                    self.assertEqual("run //rust/integration-db:release_generation", calls[-1])
                self.assertIn(marker, shell)

    def assert_database_action_lifecycle(self, action: str, provision: str, suite: str, pool_slots: int) -> None:
        self.assert_only_generation_lifecycle_runs(action)
        self.assert_common_measured_lifecycle(action, provision, suite, pool_slots)
        self.assertEqual(1, action.count(suite))
        self.assert_clock_contract(action)
        self.assert_exact_measured_execution_order(
            action, provision, suite, pool_slots, BAZEL_CI_OBSERVER_MAX_SECONDS
        )
        self.assert_observer_and_cleanup_contract(action)
        self.assert_teardown_suffix_mutations_are_rejected(action)
        self.assertEqual(
            (
                # The conditional preflight migrator targets the private generation.
                "bazel test $FLAGS //rust/integration-db:teardown_db",
                self.sweep,
                self.measured_migrate_command,
                suite,
            ),
            normalized_bazel_test_commands(action),
        )

    def test_bazel_ci_core_integration_action_measures_the_ordinary_suite(self):
        action = named_action("BazelCI Core Integration")
        self.assert_database_action_lifecycle(action, self.ordinary_provision, self.ordinary_suite, 150)
        self.assertNotIn(
            "bazel test $FLAGS //... "
            "--test_tag_filters=integration_test,-acceptance_test",
            action,
        )
        self.assert_database_action_harness(
            action,
            ("build //...", "build //rust/integration-db:observe_connections"),
            "run //rust/integration-db:provision_generation",
            "test //...",
        )

    def test_bazel_ci_web_ng_db_action_runs_every_web_ng_owner_concurrently(self):
        action = named_action("BazelCI Web-NG DB")
        self.assert_database_action_lifecycle(action, self.web_ng_provision, self.web_ng_db_suite, 113)
        targets = " ".join(self.web_ng_db_targets)
        self.assert_database_action_harness(
            action,
            (f"build {targets} //rust/integration-db:observe_connections",),
            "run //rust/integration-db:provision_generation_web_ng",
            f"test {targets}",
        )

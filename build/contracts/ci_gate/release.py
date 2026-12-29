"""Release and large ingestion workflow contracts."""

import re
import tempfile
from pathlib import Path

import yaml

from .checks import WorkflowChecks
from .inputs import (
    CORE_BUILD,
    DATABASE_BOOTSTRAP_SOURCE,
    DATABASE_BOOTSTRAP_TEST,
    HOSTED_ACTION_CAP_SECONDS,
    INTEGRATION_SHARDS,
    LARGE_INGESTION_OBSERVER_MAX_SECONDS,
    MODULE_FILE,
    OBSERVER_BUILD,
    ORDINARY_EDGE_RECORD_DISCOVERY,
    PLAYWRIGHT_BUILD,
    PLAYWRIGHT_EXECUTOR_IMAGE,
    RELEASE_IDENTIFIER_CARDINALITY,
    STARTUP_MIGRATIONS,
    WORKFLOW,
    WORLD_WORKER_OBSERVER_MAX_SECONDS,
    WORLD_WORKER_SELF_DEADLINE_SECONDS,
    WORLD_WORKER_TEST_SOURCE,
    integration_only_branch,
)
from .lifecycle import run_lifecycle
from .workflow import (
    database_lifecycle_shell,
    named_action,
    named_starlark_rule,
    normalized_bazel_test_commands,
    normalized_shell_lines,
    ordinary_integration_target_comprehension,
    sole_literal_run_body,
)


class ReleaseGateContractTest(WorkflowChecks):
    def test_go_race_step_uses_a_private_output_base_and_shuts_it_down(self):
        """Race flags stay off the parked default Bazel server.

        ci_runner keeps that server alive, and pure/race change its analysis
        cache key. The next pull request then reanalyzes //... . This step
        uses its own output base and shuts that server down after the tests,
        including when they fail. The base sits on the runner home, outside
        the workspace recycle limit. The last command uses the default
        server, because ci_runner repeats its startup options after the action.
        """
        action = named_action("BazelCI")
        output_base = "/home/buildbuddy/output-base-race"
        race_flag = "--@io_bazel_rules_go//go/config:race"
        shell = sole_literal_run_body(
            action,
            f"={output_base}",
            "Go race step on its private output base",
        )
        self.assertNotIn("cleanup() {", shell)
        self.assertNotIn("/buildbuddy-execroot", shell)
        self.assertNotIn("$HOME", shell)
        self.assertNotIn("~", shell)

        lines = normalized_shell_lines(shell)
        assignments = [line for line in lines if line.endswith("=" + output_base)]
        self.assertEqual([f"race_output_base={output_base}"], assignments)
        variable = "race_output_base"
        startup = f'--output_base="${variable}"'
        race_test = (
            f"bazel {startup} test -c opt --config=ci //go/... "
            "--@io_bazel_rules_go//go/config:pure=false "
            f"{race_flag} "
            "--test_tag_filters=-integration_test,-acceptance_test,-benchmark "
            "--test_timeout=600 "
            "--flaky_test_attempts=1 "
            "--test_arg=-test.count=5 "
            "--test_arg=-test.short "
            "--test_arg=-test.shuffle=on"
        )
        shutdown = f"bazel {startup} shutdown"
        guard = (
            '[ -e "${DOCS_ONLY_MARKER:-/tmp/serviceradar-docs-only-marker}" ] && '
            '{ echo "docs-only change: BazelCI Go race tests skipped"; exit 0; }'
        )
        go_race_guard = (
            '[ -e "${GO_RACE_SKIP_MARKER:-/tmp/serviceradar-skip-go-race}" ] && '
            '{ cat "${GO_RACE_SKIP_MARKER:-/tmp/serviceradar-skip-go-race}"; '
            'echo "no Go race target is affected: BazelCI Go race tests skipped"; exit 0; }'
        )
        self.assertEqual(
            (
                "set -euo pipefail",
                guard,
                go_race_guard,
                f"{variable}={output_base}",
                "set +e",
                race_test,
                "status=$?",
                "set -e",
                shutdown,
                "bazel info workspace",
                'exit "$status"',
            ),
            lines,
        )
        self.assertEqual(1, action.count(race_flag))
        self.assertNotIn("bazel shutdown", action)

    def test_god_view_acceptance_runs_only_on_explicit_dispatch(self):
        """The browser acceptance is out of BazelCI and lives in its own explicit-only action.

        It drives a real WebGPU renderer and kept failing PR runs it had nothing to do with,
        so no automatic trigger may run it; dispatching GodViewAcceptance still does.
        """
        bazel_ci = " ".join(named_action("BazelCI").split())
        for target in self.playwright_targets:
            self.assertNotIn(target, bazel_ci)

        action = named_action("GodViewAcceptance")
        self.assertIn("    triggers: {}\n", action)
        self.assertEqual(1, " ".join(action.split()).count(self.playwright_acceptance))

    def test_browser_gate_uses_only_the_digest_pinned_executor_browser(self):
        module_source = MODULE_FILE.read_text(encoding="utf-8")
        target_source = PLAYWRIGHT_BUILD.read_text(encoding="utf-8")

        self.assertNotIn("rules_playwright", module_source)
        self.assertNotIn("@web_ng_playwright", target_source)
        self.assertNotIn("playwright-browsers", target_source)
        self.assertIn('"PLAYWRIGHT_BROWSERS_PATH": "/ms-playwright"', target_source)
        self.assertIn(f'"container-image": "{PLAYWRIGHT_EXECUTOR_IMAGE}"', target_source)
        self.assertIn('"no-local"', target_source)
        self.assertIn('"no-remote-cache"', target_source)

    def test_large_ingestion_gate_has_exact_independent_trigger(self):
        action = named_action("LargeIngestionGate")
        header = action[: action.index("    steps:")]
        self.assertIn(
            '    triggers:\n'
            '      schedule:\n'
            '        crons:\n'
            '          - "0 2 * * *"\n',
            header,
        )
        self.assertNotIn("push:", header)
        self.assertNotIn("pull_request:", header)
        self.assertNotIn("tags:", header)
        self.assertNotIn('"v*"', header)

    def test_large_ingestion_gate_copies_runner_fixture_and_credential_scope(self):
        action = named_action("LargeIngestionGate")
        for required in (
            'OCI_REGISTRY: "registry.carverauto.dev"',
            'OCI_AUTH_REQUIRED: "1"',
            'SRQL_FIXTURE_CA_URL: "https://srql-fixture-ca.carverauto.dev/ca.crt"',
            "self_hosted: true",
            'pool: "workflows-lig"',
            "container_image: \"docker://registry.carverauto.dev/serviceradar/buildbuddy-workflow-runner:v1.0.24.7\"",
            'OSFamily: "linux"',
            'Arch: "amd64"',
            'dockerNetwork: "bridge"',
            'memory: "36GB"',
            'disk: "40GB"',
            "//:buildbuddy_setup_docker_auth",
        ):
            self.assertIn(required, action)
        self.assertNotIn("BUILDBUDDY_API_KEY", action)
        self.assertNotIn("GITHUB_TOKEN", action)
        self.assertNotIn("gh api", action)
        self.assertNotIn("set -x", action)

    def test_large_ingestion_gate_runs_only_the_full_strength_focused_pair(self):
        action = named_action("LargeIngestionGate")
        self.assert_common_measured_lifecycle(
            action,
            self.heavy_provision,
            self.heavy_suite,
            15,
        )
        self.assertEqual(1, action.count(self.heavy_provision))
        self.assertEqual(1, action.count(self.heavy_suite))
        self.assertNotIn(self.ordinary_provision, action)
        self.assertNotRegex(
            action,
            r"bazel test \$FLAGS //\.\.\.\s+--test_tag_filters=integration_test",
        )
        for lowered_workload in (
            "SERVICERADAR_LARGE_INGESTION_DEVICE_COUNT",
            "SERVICERADAR_LARGE_INGESTION_CHUNK_SIZE",
            "SERVICERADAR_IDENTIFIER_CARDINALITY_DEVICE_COUNT",
            "SERVICERADAR_IDENTIFIER_CARDINALITY_ROUNDS",
        ):
            self.assertNotIn(lowered_workload, action)
        self.assert_preflight_and_clock_contract(action)
        self.assert_preflight_command_order(action)
        self.assert_exact_measured_execution_order(
            action,
            self.heavy_provision,
            self.heavy_suite,
            15,
            LARGE_INGESTION_OBSERVER_MAX_SECONDS,
        )
        self.assert_observer_and_cleanup_contract(action)
        self.assert_teardown_suffix_mutations_are_rejected(action)
        commands = normalized_bazel_test_commands(action)
        self.assertEqual(
            (
                "bazel test $FLAGS //rust/integration-db:teardown_db",
                self.sweep,
                self.measured_migrate_command,
                self.heavy_suite,
            ),
            commands,
        )
        self.assertFalse(any("$FLAGS //..." in command for command in commands))
        self.assert_database_action_harness(
            action,
            ("build //rust/integration-db:observe_connections",),
            "run //rust/integration-db:provision_generation_large_ingestion",
            "test //elixir/serviceradar_core:large_ingestion_release_gate",
        )

    def test_world_worker_scale_runs_nightly_and_on_dispatch_only(self):
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        matches = [item for item in workflow["actions"] if item["name"] == "WorldWorkerScale"]
        self.assertEqual(1, len(matches))
        action = matches[0]
        self.assertEqual({"schedule": {"crons": ["30 7 * * *"]}}, action["triggers"])
        self.assertEqual("workflows", action["pool"])
        self.assertIs(True, action["self_hosted"])
        self.assertEqual(
            "docker://registry.carverauto.dev/serviceradar/buildbuddy-workflow-runner:v1.0.24.7",
            action["container_image"],
        )
        self.assertEqual("bridge", action["platform_properties"]["dockerNetwork"])
        self.assertEqual(
            {
                "OCI_REGISTRY": "registry.carverauto.dev",
                "OCI_AUTH_REQUIRED": "1",
                "SRQL_FIXTURE_CA_URL": "https://srql-fixture-ca.carverauto.dev/ca.crt",
            },
            {key: action["env"][key] for key in ("OCI_REGISTRY", "OCI_AUTH_REQUIRED", "SRQL_FIXTURE_CA_URL")},
        )
        self.assertTrue(
            any("//:buildbuddy_setup_docker_auth" in step.get("run", "") for step in action["steps"])
        )

    def test_world_worker_scale_owns_the_world_worker_lifecycle(self):
        action = named_action("WorldWorkerScale")
        self.assert_common_measured_lifecycle(
            action,
            self.world_worker_provision,
            self.world_worker_suite,
            15,
        )
        self.assert_preflight_and_clock_contract(action)
        self.assert_preflight_command_order(action)
        self.assert_exact_measured_execution_order(
            action,
            self.world_worker_provision,
            self.world_worker_suite,
            15,
            WORLD_WORKER_OBSERVER_MAX_SECONDS,
        )
        self.assert_observer_and_cleanup_contract(action)
        self.assert_teardown_suffix_mutations_are_rejected(action)
        self.assertEqual(
            (
                "bazel test $FLAGS //rust/integration-db:teardown_db",
                self.sweep,
                self.measured_migrate_command,
                self.world_worker_suite,
            ),
            normalized_bazel_test_commands(action),
        )
        shell = database_lifecycle_shell(action)
        lifecycle = shell[shell.index("\nRUN_ID=") + 1:]
        with tempfile.TemporaryDirectory() as tmp:
            result = run_lifecycle(lifecycle, tmp)
            self.assertEqual(0, result.returncode, result.stderr)
            calls = Path(tmp, "lifecycle.log").read_text(encoding="utf-8").splitlines()
            self.assertEqual(
                ["build //rust/dgraph-topology:world_worker_test //rust/integration-db:observe_connections"],
                [call for call in calls if call.startswith("build ")],
            )
            self.assertLess(
                calls.index("build //rust/dgraph-topology:world_worker_test //rust/integration-db:observe_connections"),
                calls.index("run //rust/integration-db:observe_connections"),
            )
            self.assertLess(
                calls.index("run //rust/integration-db:provision_generation_serial_0"),
                calls.index("test //rust/dgraph-topology:world_worker_test"),
            )
            self.assertEqual(
                ["test //rust/integration-db:teardown_db", "run //rust/integration-db:release_generation"],
                calls[-2:],
            )
            summaries = [
                line
                for line in result.stdout.splitlines()
                if line.startswith("SERVICERADAR_WORLD_WORKER_SCALE_LIFECYCLE ")
            ]
            self.assertEqual(1, len(summaries), result.stdout)
            self.assertIn("suite_status=0 observer_status=0", summaries[0])

    def test_world_worker_observer_outlasts_the_tests_own_deadline(self):
        source = WORLD_WORKER_TEST_SOURCE.read_text(encoding="utf-8")
        deadlines = [
            deadline
            for line in source.splitlines()
            if not line.strip().startswith("//")
            for deadline in re.findall(r"with_scratch\(Duration::from_secs\((\d+)\)", line)
        ]
        self.assertEqual([str(WORLD_WORKER_SELF_DEADLINE_SECONDS)], deadlines)
        self.assertLessEqual(WORLD_WORKER_OBSERVER_MAX_SECONDS, HOSTED_ACTION_CAP_SECONDS)

    def test_large_ingestion_gate_has_dedicated_sources_and_database(self):
        core_build = CORE_BUILD.read_text(encoding="utf-8")
        integration_db_build = OBSERVER_BUILD.read_text(encoding="utf-8")
        shard_build = INTEGRATION_SHARDS.read_text(encoding="utf-8")
        ordinary_edge_record = ORDINARY_EDGE_RECORD_DISCOVERY.read_text(
            encoding="utf-8"
        )
        release_cardinality = RELEASE_IDENTIFIER_CARDINALITY.read_text(encoding="utf-8")
        all_test_sources = core_build[
            core_build.index("ALL_TEST_SRCS =") : core_build.index(
                "INTEGRATION_LANE_SRCS ="
            )
        ]
        runtime_data = core_build[
            core_build.index("INTEGRATION_RUNTIME_DATA =") : core_build.index(
                "filegroup(\n    name = \"srcs\""
            )
        ]
        generated_targets = ordinary_integration_target_comprehension(core_build)
        release_target = named_starlark_rule(
            core_build, "ex_unit_test", "large_ingestion_release_gate"
        )
        ordinary_provision = integration_db_build[
            integration_db_build.index('[\n    rust_binary(\n        name = name,') :
        ]
        release_provision = ordinary_provision

        self.assertNotIn(
            'test "large Armis sync pages and companion sweep, mapper, and metrics edge records route through EdgeRecordIngestServer and EventWriter into inventory"',
            ordinary_edge_record,
        )
        self.assertIn(
            'test "identifier rows stay bounded across churned ingest rounds"',
            release_cardinality,
        )
        self.assertIn("use ServiceRadar.DataCase, async: false", release_cardinality)
        self.assertIn("@moduletag :integration", release_cardinality)
        self.assertIn("@moduletag :large_ingestion", release_cardinality)
        self.assertIn("@devices 500", release_cardinality)
        self.assertIn("@rounds 3", release_cardinality)
        self.assertIn(
            "//elixir/serviceradar_core:large_ingestion_release_gate",
            release_cardinality,
        )
        self.assertNotIn(
            "test/release_gates/large_ingestion/identifier_cardinality_release_gate_test.exs",
            shard_build,
        )

        # Cold bootstrap is production-startup qualification, not ordinary PR-shard work: one
        # quiet serial run already exceeds the complete 90-second PR lifecycle budget. Keep the
        # full two-pass test intact, but make its source membership structurally exclusive.
        self.assertIn(f'"{DATABASE_BOOTSTRAP_SOURCE}"', all_test_sources)
        self.assertNotIn(DATABASE_BOOTSTRAP_SOURCE, shard_build)
        self.assertEqual(2, core_build.count(f'"{DATABASE_BOOTSTRAP_SOURCE}"'))

        self.assertIn('"test/release_gates/**"', all_test_sources)
        self.assertIn('"test/release_gates/**"', runtime_data)
        self.assertIn('"test/**/*_test.exs"', runtime_data)
        self.assertEqual(
            1, generated_targets.count("data = INTEGRATION_RUNTIME_DATA")
        )

        self.assertEqual(1, core_build.count('name = "large_ingestion_release_gate"'))
        self.assertIn('size = "enormous"', release_target)
        self.assertIn('"test/release_gates/large_ingestion/*_test.exs"', release_target)
        self.assertEqual(1, release_target.count(f'"{DATABASE_BOOTSTRAP_SOURCE}"'))
        self.assertIn("allow_empty = False", release_target)
        self.assertIn("data = INTEGRATION_RUNTIME_DATA", release_target)
        self.assertIn('"test/test_helper.exs"', release_target)
        self.assertLess(
            release_target.index('"test/db/integration_env.exs"'),
            release_target.index('"../../build/elixir_test_config_loader.exs"'),
        )
        self.assertIn("include: [:integration, :requires_app]", integration_only_branch())
        self.assertIn('"SERVICERADAR_ONLY_INTEGRATION": "1"', release_target)
        self.assertIn(
            '"SERVICERADAR_INTEGRATION_MAX_CASES": "1"', release_target
        )
        self.assertIn(
            '"SERVICERADAR_TEST_TOPOLOGY": "large_ingestion"', release_target
        )
        self.assertIn(
            '"SERVICERADAR_TEST_LANE": "large_ingestion"', release_target
        )
        self.assertIn(
            '"SERVICERADAR_TEST_DATABASE_POOL_SIZE": str(LARGE_INGESTION_REPO_POOL_SIZE)',
            release_target,
        )
        self.assertIn(
            '"SERVICERADAR_TEST_DB_SHARD": LARGE_INGESTION_DB_SHARD',
            release_target,
        )
        self.assertIn(
            '"SERVICERADAR_TEST_DATABASE_OWNERSHIP_TIMEOUT_MS": "1800000"',
            release_target,
        )
        self.assertIn('"integration_test",', release_target)
        self.assertIn('"large_ingestion_test",', release_target)
        self.assertIn("target_compatible_with = requires_shared_fixture()", release_target)

        bootstrap = DATABASE_BOOTSTRAP_TEST.read_text(encoding="utf-8")
        self.assertEqual(1, bootstrap.count("|> Keyword.put(:pool_size, 2)"))
        self.assertEqual(
            1,
            bootstrap.count('{"SERVICERADAR_TEST_DATABASE_POOL_SIZE", "2"}'),
        )
        startup_migrations = STARTUP_MIGRATIONS.read_text(encoding="utf-8")
        self.assertEqual(1, startup_migrations.count("case Postgrex.start_link(opts) do"))

        self.assertEqual(
            1,
            integration_db_build.count(
                '("provision_generation_large_ingestion", "clone", LARGE_INGESTION_DB_SHARD)'
            ),
        )
        self.assertIn('srcs = ["src/bin/generation.rs"]', release_provision)
        self.assertIn('args = [operation]', release_provision)
        self.assertIn(
            '"//build/schema_template:manifest"',
            release_provision,
        )
        self.assertIn(
            '"SERVICERADAR_TEST_DB_SHARDS": shards',
            release_provision,
        )
        self.assertIn(
            'target_compatible_with = requires_shared_fixture()',
            release_provision,
        )
        self.assertIn(
            '(\n            "provision_generation",\n            "clone",\n            ",".join(integration_lane_names()),\n        ),',
            ordinary_provision,
        )

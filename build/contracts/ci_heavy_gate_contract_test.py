"""Hosted workflow contracts and integration benchmark fingerprint commands.

The shell harness lives in ci_gate/lifecycle.py. Runner constants and
ordinary_core_test_sources() live in ci_gate/inputs.py.
"""

import re
import sys
import unittest
from pathlib import Path

if not __package__:
    # Direct command-line invocations need the same repository root as Bazel.
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from build.contracts.ci_gate.benchmark import (
    IntegrationBenchmarkContractTest,
    SchemaTemplateQualificationContractTest,
)
from build.contracts.ci_gate.checks import WorkflowChecks
from build.contracts.ci_gate.database import WorkflowIntegrationLifecycleContractTest
from build.contracts.ci_gate.diagnostics import ScaleDiagnosticsContractTest
from build.contracts.ci_gate.dispositions import IntegrationDispositionContractTest
from build.contracts.ci_gate.fingerprints import cpu_diagnostic_input_hash, harness_hash
from build.contracts.ci_gate.inputs import (
    BUILD_FLAGS,
    CORE_BUILD,
    INTEGRATION_DB_BUILD,
    RELEASE_WORKFLOW,
    ROOT,
    TEST_HELPER,
    TEST_SUPPORT,
    WORKFLOW,
    integration_only_branch,
    parsed_integration_lanes,
)
from build.contracts.ci_gate.release import ReleaseGateContractTest
from build.contracts.ci_gate.workflow import named_release_step


class CoreStartupContractTest(WorkflowChecks):
    def test_integration_cap_is_parsed_before_starting_ex_unit(self):
        source = TEST_HELPER.read_text(encoding="utf-8")
        selection = 'if System.get_env("SERVICERADAR_ONLY_INTEGRATION") in ["1", "true", "TRUE"] do'
        branch = integration_only_branch()
        outside_branch = source[: source.index(selection)] + source[source.index(branch) + len(branch) :]

        topology_read = branch.index(
            'System.get_env("SERVICERADAR_TEST_TOPOLOGY", "focused")'
        )
        lane_read = branch.index(
            'System.get_env("SERVICERADAR_TEST_LANE", "focused")'
        )
        parser_assignment = branch.index("integration_max_cases =")
        parser_call = branch.index("ServiceRadar.TestSupport.integration_max_cases!", parser_assignment)
        environment_read = branch.index(
            'System.get_env("SERVICERADAR_INTEGRATION_MAX_CASES")', parser_call
        )
        formatter_env = branch.index(
            'System.get_env("SERVICERADAR_INTEGRATION_SELECTION_OUTPUT")',
            environment_read,
        )
        formatter_config = branch.index(
            "ServiceRadar.IntegrationSelectionFormatter",
            formatter_env,
        )
        self.assertIn("formatters:", branch[formatter_env:formatter_config])
        self.assertIn("ExUnit.CLIFormatter", branch[formatter_env:formatter_config])
        repo_pool_read = branch.index(
            "Keyword.fetch!(:pool_size)", formatter_config
        )
        repo_pool_validation = branch.index(
            "ServiceRadar.TestSupport.integration_repo_pool_size!", repo_pool_read
        )
        runner_marker = branch.index(
            '"SERVICERADAR_INTEGRATION_RUNNER topology=#{topology} lane=#{lane} '
            'max_cases=#{integration_max_cases} schedulers=#{System.schedulers_online()} '
            'repo_pool=#{repo_pool} trace=false timeouts=enabled"',
            repo_pool_validation,
        )
        profiling_marker = branch.index(
            '"SERVICERADAR_INTEGRATION_RUNNER topology=#{topology} lane=#{lane} max_cases=1 '
            'schedulers=#{System.schedulers_online()} repo_pool=#{repo_pool} trace=true '
            'timeouts=infinity profiling_only=true"',
            repo_pool_validation,
        )
        ex_unit_start = branch.index("ExUnit.start(", environment_read)
        max_cases_option = branch.index("max_cases: integration_max_cases", ex_unit_start)
        parser_arguments = branch[parser_call:formatter_env]

        self.assertLess(branch.index(selection), parser_assignment)
        self.assertLess(topology_read, parser_assignment)
        self.assertLess(lane_read, parser_assignment)
        self.assertLess(parser_assignment, parser_call)
        self.assertLess(parser_call, environment_read)
        self.assertLess(environment_read, formatter_env)
        self.assertLess(formatter_env, formatter_config)
        self.assertLess(formatter_config, repo_pool_read)
        self.assertLess(repo_pool_read, repo_pool_validation)
        self.assertLess(repo_pool_validation, runner_marker)
        self.assertLess(runner_marker, profiling_marker)
        self.assertLess(profiling_marker, ex_unit_start)
        self.assertLess(ex_unit_start, max_cases_option)
        self.assertIn("topology,", parser_arguments)
        self.assertIn("lane,", parser_arguments)
        self.assertIn("slowest != []", parser_arguments)
        self.assertNotIn("integration_max_cases!", outside_branch)
        self.assertNotIn("max_cases: integration_max_cases", outside_branch)

        support = TEST_SUPPORT.read_text(encoding="utf-8")
        self.assertIn('{{"async_serial", "async"}, 8}', support)
        self.assertIn('{{"large_ingestion", "large_ingestion"}, 1}', support)
        self.assertIn('{{"focused", "focused"}, 1}', support)
        self.assertIn('{{"async_serial", "serial_#{index}"}, 1}', support)
        self.assertIn("@integration_runner_pool_sizes", support)
        self.assertIn("SERVICERADAR_TEST_SLOWEST cannot be combined", support)
        self.assertIn("unsupported integration runner configuration", support)
        self.assertIn("unsupported integration Repo pool configuration", support)
        self.assertNotIn("def integration_max_cases!(value) do", support)

    def test_repeated_core_startup_does_not_implicitly_mutate_audit_configuration(self):
        support = TEST_SUPPORT.read_text(encoding="utf-8")
        helper = TEST_HELPER.read_text(encoding="utf-8")

        self.assertEqual(
            1,
            support.count(
                "if Keyword.has_key?(opts, :synchronous_audit_writes?) do"
            ),
        )
        self.assertIn(
            "not Keyword.fetch!(opts, :synchronous_audit_writes?)", support
        )
        self.assertNotIn(
            "Keyword.get(opts, :synchronous_audit_writes?", support
        )
        self.assertEqual(1, helper.count("synchronous_audit_writes?: true"))


class RetiredLegacyTemplateLifecycleContractTest(unittest.TestCase):
    """The shared mutable template lifecycle is deleted, and must stay deleted.

    The failure this contract prevents was silent and fleet-wide: a branch ratcheting shared
    schema state that every other branch clones. Every CI database lifecycle now builds
    immutable per-digest sr_tpl_* generations; the retired targets, their sources, and the
    authority flag that gated them must not come back. (The frozen `sr_core_template`
    database they wrote was dropped on 2026-10-04.)
    """

    retired_targets = (
        "//elixir/serviceradar_core:migrate_template",
        "//elixir/serviceradar_core:migrate_run",
        "//rust/integration-db:prepare_template",
        "//rust/integration-db:reset_template",
        "//rust/integration-db:provision_base",
        "//rust/integration-db:provision_db",
        "//rust/integration-db:provision_db_large_ingestion",
    )
    retired_names = tuple(target.split(":")[1] for target in retired_targets)
    retired_sources = (
        ROOT / "build/template_authority.bzl",
        ROOT / "elixir/serviceradar_core/test/db/template_env.exs",
        ROOT / "elixir/serviceradar_core/test/db/migrate_db_test.exs",
        ROOT / "rust/integration-db/src/template.rs",
        ROOT / "rust/integration-db/src/bin/prepare_template.rs",
        ROOT / "rust/integration-db/src/bin/reset_template.rs",
        ROOT / "rust/integration-db/src/bin/provision_base.rs",
        ROOT / "rust/integration-db/tests/provision_db_test.rs",
    )

    def test_retired_targets_are_not_defined_in_either_build_file(self):
        for source, label in (
            (INTEGRATION_DB_BUILD, "rust/integration-db/BUILD.bazel"),
            (CORE_BUILD, "elixir/serviceradar_core/BUILD.bazel"),
        ):
            build = source.read_text(encoding="utf-8")
            for name in self.retired_names:
                with self.subTest(build=label, target=name):
                    self.assertIsNone(
                        re.search(rf'name = "{re.escape(name)}"(?![\w-])', build),
                        f"{label} reintroduces retired target {name}",
                    )
            # The per-lane family is retired with its base target: a reintroduced
            # provision_db_<lane> comprehension is the same lifecycle under a suffixed name.
            self.assertIsNone(
                re.search(r'name = "provision_db_[\w{}\"(). ]+"', build),
                f"{label} reintroduces the retired per-lane provision_db family",
            )

    # Under Bazel the test sees only declared inputs, so a missing retired source proves
    # nothing unless its directory is declared too. Each witness is a current file that only
    # the directory-wide input (//build:starlark_sources, the core integration contract inputs,
    # //rust/integration-db:srcs) provides; if it is absent the existence checks are blind.
    retired_source_witnesses = (
        ROOT / "build/repo_alias.bzl",
        ROOT / "elixir/serviceradar_core/test/db/template_generation.exs",
        ROOT / "rust/integration-db/src/generation.rs",
    )

    def test_the_authority_setting_and_retired_sources_are_gone(self):
        build_flags = BUILD_FLAGS.read_text(encoding="utf-8")
        self.assertIsNone(
            re.search(r'name = "template_authority"(?![\w-])', build_flags),
            "build/BUILD.bazel reintroduces the retired template_authority setting",
        )
        self.assertNotIn("template_authority", build_flags)
        for witness in self.retired_source_witnesses:
            with self.subTest(witness=witness.relative_to(ROOT).as_posix()):
                self.assertTrue(
                    witness.is_file(),
                    f"{witness.name} is not a test input, so a restored sibling would be invisible",
                )
        for path in self.retired_sources:
            with self.subTest(source=path.relative_to(ROOT).as_posix()):
                self.assertFalse(
                    path.exists(),
                    f"retired lifecycle source {path.name} was reintroduced",
                )

    def test_no_workflow_names_a_retired_target_or_the_retired_setting(self):
        workflow_sources = {
            WORKFLOW: "buildbuddy.yaml",
        }
        workflow_dir = ROOT / ".github" / "workflows"
        github_workflows = sorted([*workflow_dir.glob("*.yml"), *workflow_dir.glob("*.yaml")])
        # //:github_workflows must be a declared input; release.yml alone is declared
        # separately, so a second workflow proves the scan sees the whole directory.
        self.assertIn(workflow_dir / "publish-oci.yml", github_workflows)
        for path in github_workflows:
            workflow_sources[path] = path.relative_to(ROOT).as_posix()

        for path, label in workflow_sources.items():
            workflow = path.read_text(encoding="utf-8")
            for target in self.retired_targets:
                with self.subTest(workflow=label, target=target):
                    self.assertNotIn(target, workflow)
            self.assertNotIn("--//build:template_authority", workflow)

    def test_focused_generation_clone_targets_track_the_lane_list(self):
        """provision_generation_<lane> must be generated, never hand-maintained.

        The comprehension is keyed on integration_lane_names(), the same list that generates
        the Elixir lane targets, so the clone set cannot drift from the test set. A hand
        written lane entry (or a re-pointed comprehension) fails here.
        """
        lanes = parsed_integration_lanes()
        self.assertEqual("async", lanes[0])

        db_build = INTEGRATION_DB_BUILD.read_text(encoding="utf-8")
        core_build = CORE_BUILD.read_text(encoding="utf-8")

        comprehension = db_build[db_build.index("    for name, operation, shards in [") :]
        self.assertIn('name = "provision_generation_{}".format(lane)', db_build)
        self.assertIn("for lane in integration_lane_names()", db_build)
        self.assertIn("for lane in integration_lane_names()", core_build)

        for lane in lanes:
            with self.subTest(lane=lane):
                # Generated, not hand-maintained: the literal must NOT appear.
                self.assertNotIn(f'name = "provision_generation_{lane}"', db_build)

        self.assertIn(
            '(\n            "provision_generation",\n            "clone",\n            ",".join(integration_lane_names()),\n        ),',
            comprehension,
        )
        self.assertIn(
            '("provision_generation_large_ingestion", "clone", LARGE_INGESTION_DB_SHARD)',
            comprehension,
        )
        self.assertIn('args = ["clone"]', db_build)
        self.assertIn(
            'env = {"SERVICERADAR_TEST_DB_SHARDS": lane}', db_build
        )


class ReleaseLargeIngestionQualificationContractTest(unittest.TestCase):
    """Verifies release.yml no longer blocks publication on the retired LargeIngestionGate wait."""

    def test_release_workflow_does_not_wait_on_large_ingestion_gate(self):
        workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
        self.assertNotIn("wait_for_large_ingestion_gate.py", workflow)
        self.assertNotIn("Wait for large-ingestion gate", workflow)
        self.assertNotIn("Verify ingestion gate before macOS signing", workflow)
        checkout = named_release_step("Checkout")
        self.assertIn("fetch-depth: 0", checkout)


class DocsOnlyExclusionCoverageContractTest(unittest.TestCase):
    """Verifies that every docs-only path a BUILD or .bzl file names is covered by an exclusion."""

    def test_docs_only_exclusions_cover_all_build_graph_inputs(self):
        from build.ci.detect_docs_only import is_allowlisted, is_excluded

        build_and_bzl_files = []
        for candidate in (
            ROOT / "BUILD.bazel",
            ROOT / "MODULE.bazel",
            ROOT / "build/contracts/BUILD.bazel",
            ROOT / "docs/BUILD.bazel",
        ):
            if candidate.is_file():
                build_and_bzl_files.append(candidate)

        for path in ROOT.glob("build/**/*.bzl"):
            if path.is_file():
                build_and_bzl_files.append(path)

        for path in ROOT.rglob("BUILD*"):
            if path.is_file() and ".git" not in path.parts and path not in build_and_bzl_files:
                build_and_bzl_files.append(path)

        for path in ROOT.rglob("*.bzl"):
            if path.is_file() and ".git" not in path.parts and path not in build_and_bzl_files:
                build_and_bzl_files.append(path)

        uncovered = []
        for file_path in build_and_bzl_files:
            try:
                content = file_path.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError):
                continue
            code_lines = [line.split("#")[0] for line in content.splitlines()]
            code = "\n".join(code_lines)
            literals = re.findall(r"""["']([^"']+)["']""", code)
            pkg_dir = file_path.parent.relative_to(ROOT).as_posix()
            if pkg_dir == ".":
                pkg_dir = ""

            for lit in literals:
                target_path = None
                if lit.startswith("//docs:") or lit.startswith("//docs/"):
                    rel = lit.split(":", 1)[1] if ":" in lit else lit[len("//docs/") :]
                    target_path = f"docs/{rel}"
                    # These labels name a visibility scope and a generated bundle.
                    # Keep checking all file labels, including unavailable runfiles.
                    if lit in {"//docs:__pkg__", "//docs:docs_bundle"} and not (ROOT / target_path).is_file():
                        continue
                elif lit.startswith("//:docs/"):
                    target_path = lit[len("//:") :]
                elif lit.startswith("//openspec:") or lit.startswith("//openspec/"):
                    rel = lit.split(":", 1)[1] if ":" in lit else lit[len("//openspec/") :]
                    target_path = f"openspec/{rel}"
                elif lit.startswith("//:openspec/"):
                    target_path = lit[len("//:") :]
                elif pkg_dir == "docs" or pkg_dir.startswith("docs/"):
                    candidate = f"{pkg_dir}/{lit}"
                    if (ROOT / candidate).is_file():
                        target_path = candidate
                elif pkg_dir == "openspec" or pkg_dir.startswith("openspec/"):
                    candidate = f"{pkg_dir}/{lit}"
                    if (ROOT / candidate).is_file():
                        target_path = candidate
                elif lit.startswith("docs/") and pkg_dir == "":
                    target_path = lit
                elif lit.startswith("openspec/") and pkg_dir == "":
                    target_path = lit
                elif lit.endswith(".md") and lit.startswith("//"):
                    # Markdown anywhere is docs; a label naming one makes it a build input.
                    package, _, name = lit[len("//") :].partition(":")
                    target_path = f"{package}/{name}" if package else name
                elif lit.endswith(".md") and (ROOT / pkg_dir / lit).is_file():
                    target_path = f"{pkg_dir}/{lit}" if pkg_dir else lit

                if target_path and is_allowlisted(target_path):
                    if not is_excluded(target_path):
                        uncovered.append((file_path.relative_to(ROOT).as_posix(), lit, target_path))

        self.assertEqual(
            [],
            uncovered,
            f"Build graph inputs in the docs-only set are not covered by exclusions: {uncovered}",
        )


if __name__ == "__main__":
    if sys.argv[1:] == ["--hash-integration-benchmark"]:
        print(harness_hash())
    elif sys.argv[1:] == ["--hash-integration-cpu-diagnostic-inputs"]:
        print(cpu_diagnostic_input_hash())
    else:
        unittest.main()

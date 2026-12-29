"""Repository paths, runner budgets and integration source inventories."""

import csv
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
BAZELRC = ROOT / ".bazelrc"
MODULE_FILE = ROOT / "MODULE.bazel"
WORKFLOW = ROOT / "buildbuddy.yaml"
# The hosted runner ends a workflow action after one hour. Each BazelCI database
# action reserves part of that hour for the work before its observer starts
# (checkout, change selection, fixture setup, schema preflight, compile); its
# observer window is the remainder. LargeIngestionGate's focused pair finishes
# well inside the original 30-minute window.
HOSTED_ACTION_CAP_SECONDS = 3600
# One workflows-pr executor's requests (Helm release buildbuddy-workflows-pr).
WORKFLOWS_PR_MEMORY_GIB = 32
WORKFLOWS_PR_CPUS = 8
BAZEL_CI_OUTSIDE_OBSERVER_SECONDS = 300
BAZEL_CI_OBSERVER_MAX_SECONDS = HOSTED_ACTION_CAP_SECONDS - BAZEL_CI_OUTSIDE_OBSERVER_SECONDS
LARGE_INGESTION_OBSERVER_MAX_SECONDS = 1800
# WorldWorkerScale's observer covers the world worker's own scratch deadline
# plus provisioning, Bazel startup, the quiescence wait, teardown and release.
WORLD_WORKER_SELF_DEADLINE_SECONDS = 1320
WORLD_WORKER_LIFECYCLE_RESERVE_SECONDS = 480
WORLD_WORKER_OBSERVER_MAX_SECONDS = (
    WORLD_WORKER_SELF_DEADLINE_SECONDS + WORLD_WORKER_LIFECYCLE_RESERVE_SECONDS
)
WORLD_WORKER_TEST_SOURCE = ROOT / "rust/dgraph-topology/tests/world_worker.rs"
PLAYWRIGHT_BUILD = ROOT / "elixir/web-ng/test/playwright/BUILD.bazel"
PLAYWRIGHT_EXECUTOR_IMAGE = (
    "docker://registry.carverauto.dev/serviceradar/playwright-rbe@sha256:"
    "bdfda2a8fdf48707c5e50a49bd3e06d8d0c759153dc8ee057d8a81c3450bb3e9"
)
OBSERVER_SOURCE = ROOT / "rust/integration-db/src/connection_observer.rs"
OBSERVER_BINARY = ROOT / "rust/integration-db/src/bin/observe_connections.rs"
OBSERVER_BUILD = ROOT / "rust/integration-db/BUILD.bazel"
BENCHMARK_CONTRACT = (
    ROOT / "openspec/changes/parallelize-core-integration-tests/benchmark.md"
)
CORE_BUILD = ROOT / "elixir/serviceradar_core/BUILD.bazel"
CORE_TEST_ROOT = ROOT / "elixir/serviceradar_core/test"
INTEGRATION_DISPOSITIONS = CORE_TEST_ROOT / "INTEGRATION_SOURCE_DISPOSITIONS.tsv"
INTEGRATION_SHARDS = ROOT / "build/integration_shards.bzl"
INTEGRATION_DISPOSITIONS_BZL = ROOT / "build/integration_test_dispositions.bzl"
INTEGRATION_TESTS_BZL = ROOT / "build/integration_tests.bzl"
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
RELEASE_GATE_BUILD = ROOT / "build/ci/BUILD.bazel"
TEST_HELPER = ROOT / "elixir/serviceradar_core/test/test_helper.exs"
TEST_SUPPORT = ROOT / "elixir/serviceradar_core/test/support/test_support.ex"
DATA_CASE = ROOT / "elixir/serviceradar_core/test/support/data_case.ex"
PLATFORM_BASELINE = (
    ROOT / "elixir/serviceradar_core/priv/repo/baseline/platform_schema.sql"
)
INVENTORY_ROLLUP_TRIGGER_SOURCE = (
    "test/serviceradar/inventory/sync_ingestor_vendor_type_test.exs"
)
ASYNC_SANDBOX_CONFIGURATION_SOURCE = (
    "test/serviceradar/async_sandbox_configuration_test.exs"
)
INTEGRATION_ENV = ROOT / "elixir/serviceradar_core/test/db/integration_env.exs"
BUILD_FLAGS = ROOT / "build/BUILD.bazel"
INTEGRATION_DB_BUILD = ROOT / "rust/integration-db/BUILD.bazel"
INTEGRATION_ENV_CONFIG = (
    ROOT / "elixir/serviceradar_core/test/db/integration_env_config.exs"
)
TEST_DATABASE_GUARD = (
    ROOT / "elixir/serviceradar_core/config/test_database_guard.exs"
)
CORE_TEST_CONFIG = ROOT / "elixir/serviceradar_core/config/test.exs"
CI_ENVIRONMENT = ROOT / "config/environments/ci.textproto"
SRQL_INTEGRATION_BUILD = ROOT / "integration_tests/srql/BUILD.bazel"
SRQL_INTEGRATION_HARNESS = ROOT / "integration_tests/srql/tests/support/harness.rs"
SRQL_INTEGRATION_ROOT = ROOT / "integration_tests/srql"
INTEGRATION_DB_ROOT = ROOT / "rust/integration-db"
ORDINARY_EDGE_RECORD_DISCOVERY = (
    ROOT
    / "elixir/serviceradar_core/test/serviceradar/event_writer/processors/edge_record_discovery_db_test.exs"
)
RELEASE_IDENTIFIER_CARDINALITY = (
    ROOT
    / "elixir/serviceradar_core/test/release_gates/large_ingestion/identifier_cardinality_release_gate_test.exs"
)
FIXED_EXTERNAL_RESOURCE_PATHS = (
    "test/serviceradar/network_discovery/contained_dgraph_projection_test.exs",
    "test/serviceradar/network_discovery/horizon_egress_prune_dgraph_test.exs",
    "test/serviceradar/network_discovery/mapper_dgraph_projection_test.exs",
    "test/serviceradar/observability/mtr_graph_integration_test.exs",
)
SERIAL_COMPOSITE_CHECK_SRCS = (
    "test/serviceradar/composite_checks/composite_check_test.exs",
    "test/serviceradar/composite_checks/composite_check_rule_test.exs",
    "test/serviceradar/composite_checks/composite_check_input_test.exs",
    "test/serviceradar/composite_checks/device_composite_check_result_test.exs",
)
ASYNC_ON_EXIT_ALLOWED_SOURCES = {
    "test/serviceradar/event_writer/device_correlation_test.exs",
    "test/serviceradar/integrations/armis_northbound_runner_test.exs",
    "test/serviceradar/inventory/agent_link_repair_worker_test.exs",
    "test/serviceradar/notifications/dispatcher_delivery_test.exs",
    "test/serviceradar/inventory/remediation/netprobe_alias_debris_test.exs",
    # Restores a process-global Application env flag; no database cleanup.
    "test/serviceradar/plugins/wasm_plugin_rollout_db_test.exs",
    # Restores the process-global add-on telemetry publisher; no database cleanup.
    "test/serviceradar/event_writer/processors/edge_record_db_test.exs",
}
DATABASE_BOOTSTRAP_SOURCE = (
    "test/serviceradar/cluster/database_bootstrap_integration_test.exs"
)
DATABASE_BOOTSTRAP_TEST = ROOT / "elixir/serviceradar_core" / DATABASE_BOOTSTRAP_SOURCE
STARTUP_MIGRATIONS = (
    ROOT
    / "elixir/serviceradar_core/lib/serviceradar/cluster/startup_migrations.ex"
)

DISPOSITION_FIELDS = (
    "source",
    "module",
    "case_kind",
    "mode",
    "reason",
    "evidence",
)
SELECTED_CASE_KINDS = {"data_case", "non_data_case"}
SELECTED_MODES = {"async", "serial"}
SERIAL_REASONS = {
    "application_env",
    "ddl",
    "fixed_external",
    "global_cache",
    "global_process",
    "global_pubsub",
    "global_registry",
    "global_telemetry",
    "materialized_view",
    "multi_connection",
    "oban_global",
    "shared_global_rows",
    "truncate",
    "unboxed",
    "unmanaged_child",
    "vm_global",
}


def fixed_external_resource_sources() -> tuple[str, ...]:
    source = INTEGRATION_DISPOSITIONS_BZL.read_text(encoding="utf-8")
    match = re.search(
        r"FIXED_EXTERNAL_INTEGRATION_SRCS = \[\n(?P<sources>.*?)\n\]",
        source,
        re.DOTALL,
    )
    if not match:
        raise AssertionError("FIXED_EXTERNAL_INTEGRATION_SRCS is missing")
    return tuple(re.findall(r'^    "([^"]+)",$', match.group("sources"), re.MULTILINE))


def projected_integration_sources(name: str) -> tuple[str, ...]:
    source = INTEGRATION_DISPOSITIONS_BZL.read_text(encoding="utf-8")
    match = re.search(
        rf"{re.escape(name)} = \[\n(?P<sources>.*?)\n\]",
        source,
        re.DOTALL,
    )
    if not match:
        raise AssertionError(f"{name} is missing")
    return tuple(re.findall(r'^    "([^"]+)",$', match.group("sources"), re.MULTILINE))


def projected_serial_module_counts() -> dict[str, int]:
    source = INTEGRATION_DISPOSITIONS_BZL.read_text(encoding="utf-8")
    match = re.search(
        r"SERIAL_INTEGRATION_MODULE_COUNTS = \{\n(?P<entries>.*?)\n\}",
        source,
        re.DOTALL,
    )
    if not match:
        raise AssertionError("SERIAL_INTEGRATION_MODULE_COUNTS is missing")
    return {
        path: int(count)
        for path, count in re.findall(
            r'^    "([^"]+)": ([0-9]+),$', match.group("entries"), re.MULTILINE
        )
    }


def ordinary_core_test_sources() -> tuple[str, ...]:
    excluded_sources = {
        DATABASE_BOOTSTRAP_SOURCE,
        "test/serviceradar/edge/agent_command_bus_rpc_registry_test.exs",
        "test/serviceradar/observability/stateful_alert_engine/peer_readiness_test.exs",
        "test/serviceradar/event_writer/flow_startup_warnings_nats_test.exs",
        "test/serviceradar/flow_attribution/observations_nats_test.exs",
        "test/serviceradar/edge/addon_returns_nats_test.exs",
        "test/serviceradar/event_writer/processors/normalized_log_parity_test.exs",
    }
    sources = []

    for path in CORE_TEST_ROOT.rglob("*_test.exs"):
        source = path.relative_to(CORE_TEST_ROOT.parent).as_posix()
        if source.startswith("test/db/") or source.startswith("test/release_gates/"):
            continue
        if source in excluded_sources:
            continue
        sources.append(source)

    return tuple(sorted(sources))


def integration_dispositions() -> tuple[dict[str, str], ...]:
    with INTEGRATION_DISPOSITIONS.open(encoding="utf-8", newline="") as stream:
        reader = csv.DictReader(stream, delimiter="\t")
        if tuple(reader.fieldnames or ()) != DISPOSITION_FIELDS:
            raise AssertionError(
                f"unexpected disposition fields: {reader.fieldnames!r}; "
                f"expected {DISPOSITION_FIELDS!r}"
            )
        return tuple(reader)


def module_source_block(source: str, module: str) -> str:
    text = (CORE_TEST_ROOT.parent / source).read_text(encoding="utf-8")
    declaration = re.search(
        rf"(?m)^defmodule\s+{re.escape(module)}\s+do\s*$", text
    )
    if not declaration:
        raise AssertionError(f"{source} does not declare {module}")
    next_module = re.search(r"(?m)^defmodule\s+", text[declaration.end() :])
    end = declaration.end() + next_module.start() if next_module else len(text)
    return text[declaration.start() : end]


def integration_only_branch() -> str:
    source = TEST_HELPER.read_text(encoding="utf-8")
    selection = 'if System.get_env("SERVICERADAR_ONLY_INTEGRATION") in ["1", "true", "TRUE"] do'
    start = source.index(selection)
    end = source.index("  else\n    ExUnit.start(", start)
    return source[start:end]


def parsed_integration_lanes() -> list[str]:
    """Compute integration_lane_names() the way build/integration_shards.bzl does.

    Mirrors serial_lane_count_for_capacity with the frozen constants, so the contract can
    prove the focused generation clone targets track the canonical lane list without a
    hand-maintained copy of it.
    """
    shards = INTEGRATION_SHARDS.read_text(encoding="utf-8")

    def constant(name: str) -> int:
        match = re.search(rf"^{name} = (\d+)$", shards, re.MULTILINE)
        assert match, f"{name} is missing from {INTEGRATION_SHARDS}"
        return int(match.group(1))

    dispositions = INTEGRATION_DISPOSITIONS_BZL.read_text(encoding="utf-8")
    counts = re.search(
        r"^SERIAL_INTEGRATION_MODULE_COUNTS = \{$(?P<body>.*?)^\}",
        dispositions,
        re.MULTILINE | re.DOTALL,
    )
    assert counts, "SERIAL_INTEGRATION_MODULE_COUNTS is missing"
    serial_sources = len(re.findall(r'^\s+"[^"]+": \d+,?$', counts.group("body"), re.MULTILINE))

    pool_per_beam = constant("INTEGRATION_REPO_POOL_SIZE")
    max_beams = constant("INTEGRATION_MAX_BEAMS")
    max_pool_slots = constant("INTEGRATION_MAX_POOL_SLOTS")
    usable_slots = constant("FROZEN_FIXTURE_USABLE_CLIENT_SLOTS")

    safe_pool_budget = min(max_pool_slots, (usable_slots * 9) // 10)
    funded_beams = safe_pool_budget // pool_per_beam
    serial_lane_count = min(serial_sources, min(max_beams - 1, funded_beams - 1))

    return ["async"] + [f"serial_{index}" for index in range(serial_lane_count)]
